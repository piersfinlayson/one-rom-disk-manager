; dm_frame.s — receiving and sending frames
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; dm_buf holds the payload of the last request or of the kept response, not
; both.  A request whose SEQ isn't the kept response's replaces it, because the
; client sends a new request only once it has the last response.  The payload of
; a retransmission is checked but not stored, so the kept response is still
; there to send again.
;
; Bytes are read only as far as the frame being received requires.  A read's
; bytes are lost at the next RBCP command, and a request can send PROGRESS.

    .include "dm_defs.s"

.import crc32_start
.import crc32_block
.import crc16
.import dm_now
.import dm_since
.import pipe_receive
.import pipe_send
.import pipe_data
.import dm_idle

.export frame_receive
.export frame_skip
.export frame_respond
.export frame_resend
.export frame_bad
.ifdef CONFIG_DM_IN_PLACE         ; dm_notify.s is in image 2
.export dm_rsp
.export store_crc
.export finish_header
.export send_header
.else
.export frame_notify
.endif

.export dm_hdr
.export dm_ntf
VAR_EXPORT dm_kept
.ifdef CONFIG_DM_DATA
VAR_EXPORT dm_received
VAR_IMPORT dm_data
VAR_IMPORT dm_payload
.endif

; In dm_status.s
VAR_IMPORT dm_len
VAR_IMPORT dm_buf_size
VAR_IMPORT dm_bad_frames

; ---------------------------------------------------------------------------
VAR_SESSION
; ---------------------------------------------------------------------------

hdr_count:      .res 1          ; bytes of the next header in dm_hdr
dm_kept:        .res 1          ; set if there is a kept response
chunk:          .res 1          ; bytes in the last read, 0 for 256

.ifdef CONFIG_DM_DATA
; ---------------------------------------------------------------------------
VAR_DATA
; ---------------------------------------------------------------------------

dm_received:    .res 1          ; the page of the last request's payload.  See dm_data
.endif

; ---------------------------------------------------------------------------
.bss
; ---------------------------------------------------------------------------

dm_hdr:         .res HDR_LEN    ; the request's header, once it is received

dm_rsp:         .res HDR_LEN    ; the kept response's header, then its PCRC
dm_rsp_crc:     .res 4

dm_ntf:         .res HDR_LEN + LEN_PROGRESS + 4

retransmission: .res 1

; ---------------------------------------------------------------------------
.segment "IMG2CODE"
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; frame_receive
; Waits for a request with a correct header and receives its payload.  Calls
; dm_idle while there is nothing to receive.
;
; A header fails if its HCRC is wrong, its LEN isn't a multiple of 4 or T_IDLE
; passes before it is complete.  Only its SOF is discarded then, and the search
; starts at the byte after it.  A frame whose payload fails is discarded whole.
; Returns: the header in dm_hdr, the payload in dm_buf and its length in dm_len
;          A = FRAME_NEW, FRAME_RETRANSMITTED, FRAME_TOO_LONG or
;          FRAME_BAD_PAYLOAD.  The payload isn't stored for the last three, or
;          read for FRAME_TOO_LONG.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

frame_receive:
    lda #0
    sta hdr_count
@more:
    lda #HDR_LEN
    sec
    sbc hdr_count
    jsr pipe_receive
    bcs @nothing

    ; Add the bytes to dm_hdr.
    sta chunk
    ldx #0
    ldy hdr_count
@add:
    lda pipe_data, x
    sta dm_hdr, y
    iny
    inx
    cpx chunk
    bne @add
    sty hdr_count
@seek:
    jsr seek_sof
    lda hdr_count
    cmp #HDR_LEN
    bne @more

    lda dm_hdr + F_LEN + 1
    and #3
    bne @reject
    lda #<dm_hdr
    sta DM_PTR
    lda #>dm_hdr
    sta DM_PTR + 1
    jsr crc16
    cmp dm_hdr + F_HCRC
    bne @reject
    cpx dm_hdr + F_HCRC + 1
    beq @header

@reject:
    jsr count_bad
    jsr drop_byte
    jmp @seek

@nothing:
    lda hdr_count
    bne @part
    jsr dm_idle
    jmp @more
@part:
    jsr rx_idle
    bcc @more
    bcs @reject                 ; always taken

@header:
    lda dm_hdr + F_LEN + 1
    sta dm_len
    lda dm_hdr + F_LEN
    sta dm_len + 1

    ; A frame that isn't a request is discarded.
    lda dm_hdr + F_TYPE
    beq @ignore
    cmp #TYPE_REQUEST_LAST + 1
    bcc @request
@ignore:
    jsr frame_skip
    jmp frame_receive

@request:
    ; HELLO is executed even when it has the kept response's SEQ.
    ldx #0
    cmp #REQ_HELLO
    beq @new
    lda dm_kept
    beq @new
    lda dm_hdr + F_SEQ
    cmp dm_rsp + F_SEQ
    bne @new
    lda dm_hdr + F_SEQ + 1
    cmp dm_rsp + F_SEQ + 1
    bne @new
    inx
@new:
    stx retransmission

    lda dm_buf_size
    cmp dm_len
    lda dm_buf_size + 1
    sbc dm_len + 1
    lda #FRAME_TOO_LONG
    bcc @out
    lda dm_len
    ora dm_len + 1
    beq @received
    jsr receive_payload
    bcc @received
    beq @failed
    jmp frame_receive           ; the rest of it didn't arrive
@failed:
    jsr count_bad
    lda #FRAME_BAD_PAYLOAD
@out:
    rts
@received:
    lda retransmission          ; FRAME_NEW or FRAME_RETRANSMITTED
    rts

; ---------------------------------------------------------------------------
; receive_payload
; Receives dm_len bytes and the PCRC, and stores them in dm_buf unless they are
; a retransmission's.
; Returns: carry clear if the PCRC is right
;          Otherwise carry set, and Z set if every byte arrived
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

receive_payload:
    lda retransmission
    bne @start
    sta dm_kept
@start:
    jsr crc32_start
    lda #<dm_buf
    sta DM_PTR
.ifdef CONFIG_DM_DATA
    lda #<DM_BUF_LENGTH         ; one that doesn't fit in dm_buf goes to the data buffer
    cmp dm_len
    lda #>DM_BUF_LENGTH
    sbc dm_len + 1
    lda #>dm_buf
    bcs @fits
    lda dm_data
@fits:
    sta dm_received
.else
    lda #>dm_buf
.endif
    sta DM_PTR + 1
    lda dm_len
    sta DM_COUNT
    lda dm_len + 1
    sta DM_COUNT + 1
@read:
    jsr receive_chunk
    bcs @late
    ldy #0
    lda retransmission
.ifdef CONFIG_DM_CRC_TABLES
    beq @byte
    ldx #>CONFIG_DM_SPARE_PAGE  ; dm_buf has the response, so these bytes go here
    stx DM_PTR + 1
    sty DM_PTR
.else
    bne @check
.endif
@byte:
    lda pipe_data, y
    sta (DM_PTR), y
    iny
    cpy chunk
    bne @byte
@check:
    jsr crc_chunk
    jsr count_chunk
    bne @read

    ; The PCRC, high byte first.  DM_IDX counts down through DM_CRC.
    lda #4
    sta DM_COUNT
    lda #0
    sta DM_TMP + 1              ; the bits that differ
@crc_read:
    jsr receive_chunk
    bcs @late
    ldy #0
@crc_byte:
    ldx DM_COUNT
    lda pipe_data, y
    eor #$FF
    eor DM_CRC - 1, x
    ora DM_TMP + 1
    sta DM_TMP + 1
    dec DM_COUNT
    iny
    cpy chunk
    bne @crc_byte
    lda DM_COUNT
    bne @crc_read
    lda DM_TMP + 1
    cmp #1                      ; carry set if any bit differs
    lda #0
    rts
@late:
    lda #1
    rts

; crc_chunk — adds the bytes of the last read to DM_CRC.  Clobbers A, X, Y.
;
; With CONFIG_DM_CRC_TABLES they are at DM_PTR.  crc32_block then reads across a page, and
; a 6502 reads the page before first.  The page before pipe_data can be the command page.
crc_chunk:
    ldx #3                      ; DM_PTR and DM_COUNT are in use
@keep:
    lda DM_PTR, x
    pha
    dex
    bpl @keep
.ifndef CONFIG_DM_CRC_TABLES
    lda #<pipe_data
    sta DM_PTR
    lda #>pipe_data
    sta DM_PTR + 1
.endif
    lda chunk
    sta DM_COUNT
    ldx #0
    cmp #1                      ; carry clear for 256
    bcs @part
    inx
@part:
    stx DM_COUNT + 1
    jsr crc32_block
    ldx #0
@restore:
    pla
    sta DM_PTR, x
    inx
    cpx #4
    bne @restore
    rts

; ---------------------------------------------------------------------------
; receive_chunk
; Reads up to 256 of the DM_COUNT bytes that are due, where 0 is 65536.
; Returns: carry clear, chunk = the bytes read, 0 for 256
;          Carry set if none arrived for T_IDLE
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

receive_chunk:
    lda DM_COUNT
    ldx DM_COUNT + 1
    beq @read                   ; 65536 reads 256 too
    lda #0
@read:
    jsr pipe_receive
    bcc @got
    jsr rx_idle
    bcc receive_chunk
    rts
@got:
    sta chunk
    rts

; ---------------------------------------------------------------------------
; rx_idle
; Returns: carry set if no byte has arrived for T_IDLE
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

rx_idle:
    ldy #DM_AT_RX
    jsr dm_since
    cpx #>T_IDLE
    bne @out
    cmp #<T_IDLE
@out:
    rts

; ---------------------------------------------------------------------------
; frame_skip
; Discards the payload and PCRC of the frame whose header is in dm_hdr.  Stops
; early if no byte arrives for T_IDLE.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

frame_skip:
    lda dm_hdr + F_LEN + 1
    ora dm_hdr + F_LEN
    beq @out
    lda dm_hdr + F_LEN + 1
    clc
    adc #4
    sta DM_COUNT
    lda dm_hdr + F_LEN
    adc #0
    sta DM_COUNT + 1            ; 0 for 65536, which the count below allows
@read:
    jsr receive_chunk
    bcs @out
    jsr count_chunk
    bne @read
@out:
    rts

; count_chunk — moves DM_PTR past the last read, and takes it off DM_COUNT.  Z set once
; that is 0.  Clobbers A.
count_chunk:
    lda chunk
    bne @part
    inc DM_PTR + 1
    dec DM_COUNT + 1
    jmp @counted
@part:
    clc
    adc DM_PTR
    sta DM_PTR
    bcc @same_page
    inc DM_PTR + 1
@same_page:
    lda DM_COUNT
    sec
    sbc chunk
    sta DM_COUNT
    bcs @counted
    dec DM_COUNT + 1
@counted:
    lda DM_COUNT
    ora DM_COUNT + 1
    rts

; count_bad — counts a bad frame in dm_bad_frames.  Clobbers nothing.
count_bad:
    inc dm_bad_frames
    bne @out
    inc dm_bad_frames + 1
@out:
    rts

; seek_sof — drops the bytes of dm_hdr before its first SOF.  Clobbers A, X.
seek_sof:
    lda hdr_count
    beq seek_out
    lda dm_hdr
    cmp #DM_SOF
    beq seek_out
    jsr drop_byte
    jmp seek_sof

; drop_byte — drops the first byte of dm_hdr.  Clobbers A, X.
drop_byte:
    ldx #0
@move:
    lda dm_hdr + 1, x
    sta dm_hdr, x
    inx
    cpx #HDR_LEN - 1
    bne @move
    dec hdr_count
seek_out:
    rts

; ---------------------------------------------------------------------------
; frame_respond
; Sends the response to the request in dm_hdr and keeps it.
; Input: A = STATUS, dm_len = the payload's length, the payload in dm_buf
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

frame_respond:
    sta dm_rsp + F_STATUS
    lda dm_len
    sta dm_rsp + F_LEN + 1
    lda dm_len + 1
    sta dm_rsp + F_LEN
    lda #<dm_rsp
    ldx #>dm_rsp
    jsr respond_header

    jsr point_at_payload
    beq @keep
    jsr crc32_start
    jsr crc32_block
    ldx #dm_rsp_crc - dm_rsp
    jsr store_crc
@keep:
    lda #1
    sta dm_kept
    ; fall through

; ---------------------------------------------------------------------------
; frame_resend
; Sends the kept response.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

frame_resend:
    lda #<dm_rsp
    ldx #>dm_rsp
    ldy #HDR_LEN
    jsr send_short
    bcs @out
    jsr point_at_payload
    beq @out
    jsr pipe_send
    bcs @out
    lda #<dm_rsp_crc
    ldx #>dm_rsp_crc
    ldy #4
    jsr send_short
@out:
sent:
    ldy #DM_AT_SESS
    jmp dm_now

; ---------------------------------------------------------------------------
; frame_bad
; Sends BAD_FRAME for the request in dm_hdr.  It isn't kept.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

frame_bad:
    lda #ST_BAD_FRAME
    sta dm_ntf + F_STATUS
    lda #0
    sta dm_ntf + F_LEN
    sta dm_ntf + F_LEN + 1
    lda #<dm_ntf
    ldx #>dm_ntf
    jsr respond_header
    ldy #HDR_LEN
    jsr send_header
    jmp sent

.ifndef CONFIG_DM_IN_PLACE
    .include "dm_notify.s"
.endif

; send_short — sends Y bytes from A/X.  Carry as from pipe_send.
send_short:
    sta DM_PTR
    stx DM_PTR + 1
send_header:                    ; once DM_PTR -> the header
    sty DM_COUNT
    lda #0
    sta DM_COUNT + 1
    jmp pipe_send

; store_crc — the PCRC from DM_CRC, high byte first, at dm_rsp + X.  Clobbers
; A, X, Y.
store_crc:
    ldy #3
@byte:
    lda DM_CRC, y
    eor #$FF
    sta dm_rsp, x
    inx
    dey
    bpl @byte
    rts

; point_at_payload — DM_PTR and DM_COUNT = the kept response's payload.  Z set if it has
; none.  Clobbers A.
point_at_payload:
    lda #<dm_buf
    sta DM_PTR
.ifdef CONFIG_DM_DATA
    lda dm_payload
.else
    lda #>dm_buf
.endif
    sta DM_PTR + 1
    lda dm_rsp + F_LEN + 1
    sta DM_COUNT
    lda dm_rsp + F_LEN
    sta DM_COUNT + 1
    ora DM_COUNT
    rts

; ---------------------------------------------------------------------------
; respond_header, finish_header
; Complete a header whose STATUS and LEN are set.  respond_header sets TYPE for
; a response to the request in dm_hdr, and finish_header leaves it.  Both set the
; request's SEQ.
; Input: A/X -> header, or DM_PTR for finish_header
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

respond_header:
    sta DM_PTR
    stx DM_PTR + 1
    ldy #F_TYPE
    lda dm_hdr + F_TYPE
    ora #TYPE_RESPONSE
    sta (DM_PTR), y
finish_header:
    ldy #F_SOF
    lda #DM_SOF
    sta (DM_PTR), y
    ldy #F_SEQ
    lda dm_hdr + F_SEQ
    sta (DM_PTR), y
    iny
    lda dm_hdr + F_SEQ + 1
    sta (DM_PTR), y
    lda #0
    ldy #F_FLAGS
    sta (DM_PTR), y
    ldy #F_LEN + 2
@reserved:
    sta (DM_PTR), y
    iny
    cpy #F_HCRC
    bne @reserved
    jsr crc16
    ldy #F_HCRC
    sta (DM_PTR), y
    iny
    txa
    sta (DM_PTR), y
    rts

; ---------------------------------------------------------------------------
.segment "BUFFER"
; ---------------------------------------------------------------------------

; The linker puts this after everything else in RAM.  Its length is
; dm_buf_size.
.export dm_buf
                .res 4          ; the start of IDENTIFY's block and DRIVE_COMMAND's
dm_buf:         .res DM_BUF_LENGTH
