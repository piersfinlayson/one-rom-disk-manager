; drives.s — the drives with our program
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
; release: Y = a drive less 8.  Our program ends in it, if it runs.  hold: it leaves the bus alone.  Both keep Y and drive
release:
    lda has, y
    bpl nothing
    and #<~(HAS_CORE | HAS_PART | LOADED)
    sta has, y
    ldx #JOB_RESET
    .byte $2C
hold:
    ldx #JOB_HOLD
    tya
    pha
    lda drive
    pha
    jsr drive_y
    jsr simple_ask
    lda Z_RELEASE
    sta PORT_OUT
    pla
    sta drive
    pla
    tay
nothing:
    rts
; hold_others: every drive with a program but this one, also another module's, leaves the bus alone, because the DOS's protocol uses ATN.
; Nothing if this one is another module's, which does the request or holds them itself
hold_others:
    jsr index
    cmp #ANOTHERS
    beq none_held
    sty Z_SECTOR
    ldy #DRIVES - 1
each_hold:
    lda has, y
    bmi its_hold
    cmp #ANOTHERS
    bne next_hold
its_hold:
    cpy Z_SECTOR
    beq next_hold
    jsr hold
next_hold:
    dey
    bpl each_hold
none_held:
    rts
; index: Y = drive less 8, and A = what it has.  N set if our program runs
index:
    lda drive
    sec
    sbc #FIRST_DRIVE
    tay
    lda has, y
    rts
drive_y:                        ; drive = Y + 8, and A
    tya
    clc
    adc #FIRST_DRIVE
    sta drive
    rts
; is_ours: carry clear if drive is one that we support, and Y = drive less 8
is_ours:
    jsr index
    cpy #DRIVES
    bcs isnt
    asl a
    asl a
    lda #0
    rol a
    eor #1
    lsr a
isnt:
    rts

