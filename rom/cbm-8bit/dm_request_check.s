; dm_request_check.s — the checks of the requests on Commodore drives
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Include this in the segment it runs from.  It uses only RAM and RBCP, because a machine that
; runs code in place has it in image 2.

; ---------------------------------------------------------------------------
; check_range
; Checks that a drive can be sent the range in TRANSFER's block.  A module checks the address for its own
; drive.  For any other, a track and a sector are at most 255.  SIDE is 0.  Serial bus drives
; have one drive in a unit, so DRIVE_NUMBER is 0 too.  An IEEE-488 unit without a drive 1
; returns an error for it.
; Returns: carry clear, or carry set and A = STATUS
; Clobbers: A, X
; ---------------------------------------------------------------------------

check_range:
    ldx range_device
    bmi @fields
    cpx #DOS_DEVICE_LAST + 1
    lda #ST_NO_DRIVE
    bcs range_out
    lda drv_flags, x
    asl a                       ; DRV_PRESENT
    lda #ST_NO_DRIVE
    bcc range_fails
@fields:
    lda range_size + 1
    ora tb_range + R_COUNT
    ora tb_range + R_COUNT + 1
    ora tb_range + R_COUNT + 2
    bne range_bad
    lda range_count
    beq range_bad
    txa
    bmi range_ok
    lda range_size
    cmp #>SECTOR_SIZE
    bne range_bad
check_address:                  ; for the drive that COPY_TRACK writes to
    lda range_address + A_TRACK
    ora range_address + A_SIDE
.ifndef CONFIG_CBM_IEEE488
    ora range_address + A_DRIVE_NUMBER
.endif
    ora range_address + A_SECTOR
    bne range_past
.ifdef CONFIG_CBM_IEEE488
    lda range_number
    cmp #2
    bcs range_past
.endif
    lda range_sector
    clc
    adc range_count
    bcc range_out
    beq range_ok                ; the last one is 255
range_past:
    lda #ST_OUT_OF_RANGE
    .byte $2C                   ; bit, which skips the next instruction
range_bad:
    lda #ST_BAD_REQUEST
range_fails:
    sec
range_out:
    rts
range_ok:
    lda range_size
    beq range_bad
    clc
    rts

.assert <SECTOR_SIZE = 0, error, "check_range expects a sector size low byte of 0"

; ---------------------------------------------------------------------------
; command_check — a DRIVE_COMMAND request.  Its block is in front of dm_buf.
; Returns: A = STATUS
; Clobbers: Y
; ---------------------------------------------------------------------------

command_check:
    lda dm_buf + C_COMMAND_LEN
    bne @bad
    lda dm_hdr + F_LEN + 1      ; LEN has to be at least 8 + COMMAND_LEN
    sec
    sbc #C_COMMAND
    tay
    lda dm_hdr + F_LEN
    sbc #0
    bne @long_enough
    cpy dm_buf + C_COMMAND_LEN + 1
    bcc @bad
@long_enough:
    lda dm_buf + C_COMMAND_LEN + 1
    beq @bad
    lda dm_buf + C_TIMEOUT
    ora dm_buf + C_TIMEOUT + 1
    beq @bad
    lda #>(256 + CB_REPLY)      ; the block's size
    sta dm_buf - CB_DRIVE
    lda #<(256 + CB_REPLY)
    sta dm_buf - CB_DRIVE + 1
    lda #ST_OK
    rts
@bad:
    lda #ST_BAD_REQUEST
    rts

; ---------------------------------------------------------------------------
; command_start — for DRIVE_COMMAND's block at api_a and api_x: DOS_CMD_PTR, command_length, DOS_BUF_PTR,
; reply_room and the seconds.  The drive's sector buffer is closed, and after a U it is as after a reset.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

command_start:
    lda api_a
    clc
    adc #CB_REPLY
    sta DOS_BUF_PTR
    ldx api_x
    bcc @reply
    inx
    clc
@reply:
    stx DOS_BUF_PTR + 1
    adc #CB_COMMAND - CB_REPLY
    sta DOS_CMD_PTR
    bcc @command
    inx
@command:
    stx DOS_CMD_PTR + 1
    ldy #1                      ; the room for the reply, 0 for 256 or more
    lda (api_a), y
    sec
    sbc #CB_REPLY
    tax
    dey
    lda (api_a), y
    sbc #0
    beq @room
    ldx #0
@room:
    stx reply_room
    ldy #CB_TIMEOUT
    lda (api_a), y
    sta wait_left + 1
    iny
    lda (api_a), y
    sta wait_left
    ldy #CB_LENGTH
    lda (api_a), y
    sta command_length
    ldx DOS_DEVICE
    ldy #CB_COMMAND
    lda (api_a), y
    cmp #'U'                    ; UI and UJ reset the drive
    beq @reset
    lda #<~DRV_READY
    .byte $2C                   ; bit, which skips the next instruction
@reset:
.ifdef CONFIG_CBM_IEEE488
    lda #<~(DRV_READY | DRV_FAST | DRV_STILL)
.else
    lda #<~(DRV_READY | DRV_FAST)
.endif
    and drv_flags, x
    sta drv_flags, x
    rts

; command_end — REPLY_LEN, from command_length and X.  Pads the reply to a multiple of 4, and has the response's
; length in dm_len for a request.  Clobbers A, X, Y.
command_end:
    ldy #CB_REPLY_LEN
    txa
    sta (api_a), y
    iny
    lda command_length
    sta (api_a), y
    iny
    lda #0
    sta (api_a), y
    iny
    sta (api_a), y
    ldy command_length
@pad:
    tya
    and #3
    beq @padded
    lda #0
    sta (DOS_BUF_PTR), y
    iny
    bne @pad
    inx                         ; the padding reached 256
@padded:
    lda dm_hdr + F_TYPE
    cmp #REQ_DRIVE_COMMAND
    bne @out
    stx dm_len + 1
    tya
    clc
    adc #C_REPLY
    sta dm_len
@out:
    rts

; ---------------------------------------------------------------------------
; request_start — what run_sectors has as input, for a new request.  Clobbers A, X.
; ---------------------------------------------------------------------------

request_start:
    ldx #0
    stx failed_drive
    stx drv_failed
    stx tb_text_len             ; no message yet
    inx
    stx rs_counted
    ldx #MARK_NONE
    stx rs_mark
    ; fall through

; clear_bitmaps — for a new request.  Clobbers A, X.
clear_bitmaps:
    ldx #BITMAP_SIZE * 2 - 1
    lda #0
@clear:
    sta bitmaps, x
    dex
    bpl @clear
    rts

