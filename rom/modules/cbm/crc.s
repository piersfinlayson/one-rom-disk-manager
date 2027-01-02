; crc.s — the CRC of a message
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
; crc: of Y fives from A/X, to S, and into the 6 bytes after them.  Z set if those were right.  The drive's has the same
crc:
    sta Z_SOURCE
    stx Z_SOURCE + 1
    sty Z_LAST
    jsr crc_start
    ldy #0
    sec
crc_five:
    ldx #$FB
crc_column:
    eor (Z_SOURCE), y
    eor <(S - $FB), x
    rol a
    sta <(S - $FB), x
    iny
    inx
    bne crc_column
    dec Z_LAST
    bne crc_five
    lda #0
    sta Z_CHECK
    rol a
    sta S + 5
    ldx #$FA
crc_compare:
    lda (Z_SOURCE), y
    eor <(S - $FA), x
    ora Z_CHECK
    sta Z_CHECK
    lda <(S - $FA), x
    sta (Z_SOURCE), y
    iny
    inx
    bne crc_compare
    lda Z_CHECK
    rts

