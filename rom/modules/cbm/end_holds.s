; end_holds.s — the end of a hold, after a load and after the ROM has used a drive's DOS
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
; end_holds: each drive with a program, also another module's, waits for messages again, where ATN ends the program.  One
; whose program has gone isn't asked again.  The request's limit and error stay.  Returns carry clear.
; Clobbers A, X, Y.
end_holds:
    lda result_error
    pha
    lda since
    pha
    lda since + 1
    pha
    lda limit
    pha
    lda #0
    jsr limit_start             ; a second
    lda drive
    pha
    ldy #DRIVES - 1
each_end:
    lda has, y
    bmi end_its_hold
    cmp #ANOTHERS
    bne next_end
end_its_hold:
    asl a                       ; carry set if it's ours
    tya
    pha
    php
    jsr drive_y
    ldx #JOB_STATUS             ; any message but a hold ends one
    plp
    bcs ours_ends
    jsr simple_ask              ; the answer of another module's program isn't in our form
    jmp end_told
ours_ends:
    jsr simple
end_told:
    lda Z_RELEASE
    sta PORT_OUT
    pla
    tay
next_end:
    dey
    bpl each_end
    pla
    sta drive
    pla
    sta limit
    pla
    sta since + 1
    pla
    sta since
    pla
    sta result_error
    clc
    rts
