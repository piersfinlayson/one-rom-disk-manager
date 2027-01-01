; dm_transfer.s — what is worked out before and after the sectors of a TRANSFER
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Include this in the segment it runs from.  It uses only RAM and RBCP, because a machine that
; runs code in place has it in image 2.

; ---------------------------------------------------------------------------
; transfer_start
; Sets the results in TRANSFER's block, the sectors to do, the drive code's variables and the step between
; sectors.  Call wait_start first.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

transfer_start:
    lda #TB_SIZE
    sta transfer_block + 1
    lda wait_left
    sta tb_timeout
    ldx #3
@address:
    lda results, x
    sta tb_failed, x
    dex
    bpl @address
    lda #0
    sta transfer_block
    sta rs_retried
    sta retries
    sta tb_text_len
    jsr set_to_do
    lda range_device
    sta DOS_DEVICE
    ldx tb_set + 1              ; a set is done in order
    beq @range
    ldx #1
    bne @step                   ; always taken
@range:
    ldy rs_op
.ifdef CONFIG_CBM_IEEE488
    ldx DOS_DEVICE
    lda drv_flags, x
    and #DRV_2031
    beq @not_2031
    lda steps_2031, y
    bne @got                    ; always taken
@not_2031:
.endif
    lda steps, y
@got:
    ; The step, rounded up
    sta DM_TMP
    lda #0
    ldx #8
@multiply:
    lsr DM_TMP
    bcc @no_add
    clc
    adc range_count
@no_add:
    ror a
    dex
    bne @multiply
    tax                         ; the product's high byte
    inx
    lda range_sector
    clc
    adc range_count
    cmp #LONGEST_5_25 + 1
    bcc @step
    ldx #1                      ; a 1581, which reads and writes a whole side of a
@step:                          ; track at a time
    stx rs_step
    ; fall through

; set_drive — the drive code's variables, from TRANSFER's block.  Clobbers A.
set_drive:
    lda range_device
    sta DOS_DEVICE
    lda range_track
    sta DOS_TRACK
    lda range_number
    sta DOS_DRIVE
    rts

; ---------------------------------------------------------------------------
; own_check — whether the ROM's own code can do a TRANSFER that no module did.  If it can, sets the drive code's
; variables again, because a module can have used another drive.
; Returns: A = STATUS
; Clobbers: X, Y
; ---------------------------------------------------------------------------

own_check:
    lda rs_left                 ; a module has done some of it, and it has the data in an order that isn't known
    cmp rs_total
    bne @some
    lda rs_op
    beq @check                  ; OP_READ
    cmp #OP_VERIFY
    beq @check
    bcs @unsupported
.assert OPS = OP_VERIFY + 1, error, "own_check has the last one that the code here does"
    lda range_device
    jsr index_bit
    and media_seen - 1, x
    bne @changed
@check:
    jsr set_drive
    lda #ST_OK
    rts
@some:
    lda #ST_DRIVE_ERROR
    rts
@unsupported:
    lda #ST_UNSUPPORTED
    rts
@changed:
    lda #ST_MEDIA_CHANGED
    rts

; ---------------------------------------------------------------------------
; media_note — after IDENTIFY's block at api_a has the response for drive api_y.  If a module detects that the
; disk is changed, the client doesn't check it before a write.  So own_check doesn't let the ROM's own code write to
; that drive, which can't detect it, until the client identifies the drive again without the module.
; Clobbers: A, X, Y, DM_TMP
; ---------------------------------------------------------------------------

media_note:
    lda api_y
    jsr index_bit
    sta DM_TMP
    ldy #I_DETECTS
    lda (api_a), y
    and #DETECTS_CHANGE
    bne @set
    lda dm_hdr + F_TYPE         ; LIST_DRIVES identifies the drives too
    cmp #REQ_IDENTIFY
    bne @out
    lda DM_TMP
    ora media_seen - 1, x
    eor DM_TMP
    bcs @store                  ; always taken
@set:
    lda DM_TMP
    ora media_seen - 1, x
@store:
    sta media_seen - 1, x
@out:
    rts

results:
    .word bitmaps, bitmaps + BITMAP_SIZE
steps:                          ; by operation
    .byte CONFIG_DRV_STEP_READ, CONFIG_DRV_STEP_WRITE, CONFIG_DRV_STEP_BUFFER, CONFIG_DRV_STEP_READ


.ifdef CONFIG_CBM_IEEE488
.export steps_2031              ; for test/pet_test.lua
steps_2031:                     ; by rs_op, in place of CONFIG_DRV_STEP_
    .byte CONFIG_DRV_2031_READ, CONFIG_DRV_2031_WRITE, CONFIG_DRV_2031_BUFFER
    .byte CONFIG_DRV_2031_VERIFY
.endif


