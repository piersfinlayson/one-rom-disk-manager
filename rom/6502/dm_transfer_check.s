; dm_transfer_check.s — TRANSFER's block from a module, and its results.  Include this in the segment it runs from
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

; ---------------------------------------------------------------------------
; transfer_check — copies the block at api_a and api_x that a module called TRANSFER with, and checks it.
; Returns: A = STATUS
; Clobbers: X, Y
;
; transfer_results — copies the results back.  Clobbers A, Y.
; ---------------------------------------------------------------------------

transfer_check:
    ldy #TB_SIZE - 1
@in:
    lda (api_a), y
    sta transfer_block, y
    dey
    bpl @in
    jsr check_range
    bcs @out
    lda #CONFIG_DM_MAX_COUNT
    cmp tb_count
    lda #ST_BAD_REQUEST
    bcc @out
    lda tb_flags
    cmp #FLAGS_SECTORS
    lda #ST_UNSUPPORTED
    bcs @out
    ldx #0
    lda tb_flags
    lsr a                       ; FLAG_END
    bcc @go_on
    dex                         ; MARK_NONE
@go_on:
    stx rs_mark
    eor #FLAG_NOT_COUNTED / 2
    and #FLAG_NOT_COUNTED / 2
    sta rs_counted
    jsr clear_bitmaps
    lda #ST_OK
@out:
    rts

transfer_results:
    ldy #TB_RESULTS
@out:
    lda transfer_block, y
    sta (api_a), y
    iny
    cpy #TB_SIZE
    bne @out
    rts

