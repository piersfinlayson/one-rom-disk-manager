; digits.s — numbers in a message
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
two_digits:                     ; a comma and A, at X
    pha
    lda #','
    sta msg, x
    inx
    pla
    ldy #'0'
ten:
    cmp #10
    bcc under_ten
    sbc #10
    iny
    bne ten                     ; always taken
under_ten:
    ora #'0'
    sta msg + 1, x
    tya
    sta msg, x
    inx
    inx
    rts
