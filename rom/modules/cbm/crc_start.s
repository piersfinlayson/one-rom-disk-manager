; crc_start.s — the start of a CRC
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
; crc_start: what a CRC starts with, to S.  A = $FF.  Clobbers X
crc_start:
    lda #$FF
    ldx #4
ones:
    sta S, x
    dex
    bpl ones
    rts
