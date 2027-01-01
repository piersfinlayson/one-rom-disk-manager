; dm_set_bits.s — the set of a TRANSFER.  Include this in the segment it runs from
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

; set_bits — sets the bit in rs_done of each sector that isn't in the set at tb_set, and takes it off rs_left.
; Clobbers A, X, Y.
.ifdef CONFIG_DM_SLOTS          ; ii/modules.s calls it
api_set_bits:
.else
set_bits:
.endif
    lda tb_set
    sta DM_PTR
    lda tb_set + 1
    sta DM_PTR + 1
    ldx tb_count
@sector:
    dex
    stx rs_index
    txa
    jsr index_bit
    sta DM_TMP
    txa
    tay
    lda DM_TMP
    and (DM_PTR), y
    bne @next
    lda DM_TMP
    ora rs_done, x
    sta rs_done, x
    dec rs_left
@next:
    ldx rs_index
    bne @sector
    rts
