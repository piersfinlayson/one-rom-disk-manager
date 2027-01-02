; sets.s — sets of sectors
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
; index_bit: A = the bit of number A in its byte, and X = the byte's index
index_bit:
    pha
    lsr a
    lsr a
    lsr a
    tax
    pla
    and #7
    tay
    lda bits, y
    rts
bits:   .byte 1, 2, 4, 8, 16, 32, 64, 128
; rank: A and Z_INDEX = how many of the request's sectors are before sector Z_SECTOR, which is its place in BUFFER.  Clobbers X and Y
rank:
    lda #0
    sta Z_INDEX
    ldy Z_SECTOR
before:
    dey
    bmi counted
    tya
    pha
    jsr index_bit
    and asked, x
    beq not_asked
    inc Z_INDEX
not_asked:
    pla
    tay
    bpl before                  ; always taken
counted:
    lda Z_INDEX
    rts
; is_right: sector A isn't wanted any more.  Clobbers A, X and Y
is_right:
    jsr index_bit
    eor #$FF
    and want, x
    sta want, x
    rts
