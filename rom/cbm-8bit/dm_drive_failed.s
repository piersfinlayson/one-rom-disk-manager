; dm_drive_failed.s — the response to a request that a drive failed
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Include this in the segment it runs from.  It uses only RAM and RBCP, because a machine that
; runs code in place has it in image 2.

; ---------------------------------------------------------------------------
; drive_failed
; Input: A = STATUS, or api_a on a machine that runs code in place.  X = 1 for DONE to be the sectors that were
;        done before the first that wasn't, or 0.  The drive's message in TRANSFER's block
; Returns: A = STATUS
; Clobbers: X, Y
; ---------------------------------------------------------------------------

drive_failed:
.ifdef CONFIG_DM_IN_PLACE
    lda api_a
.endif
    pha
    ldy #1
    sty drv_failed
    pha
    txa
    beq @counted
    ldx #0
@count:
    stx DM_IDX
    txa
    jsr index_bit
    and rs_done, x
    beq @got
    ldx DM_IDX
    inx
    cpx range_count
    bne @count
@got:
    lda DM_IDX
@counted:
    sta DM_IDX                  ; DONE
    pla
    cmp #ST_DRIVE_ERROR
    bcc @out                    ; a STATUS before that has no payload
    ldx #0
    jsr dm_clear
    jsr dm_elapsed
    stx dm_buf + 6
    sta dm_buf + 7
    lda failed_drive
    sta dm_buf + 3
    lda DM_IDX
    sta dm_buf + 5
    lda retries
    sta dm_buf + 9
    lda tb_text
    sta DM_PTR
    lda tb_text + 1
    sta DM_PTR + 1
    ldy tb_text_len
    sty dm_buf + 11
    tya
    clc
    adc #LEN_FAILURE + 3
    and #$FC
    sta dm_len
    bne @next                   ; always taken
@message:
    lda (DM_PTR), y
    sta dm_buf + LEN_FAILURE, y
@next:
    dey
    bpl @message
@out:
    pla
    rts
