; speed.s — PAL or NTSC.  It goes on after this file on a PAL VIC-20 and an NTSC C64, and to short on the others
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
longer:
.ifdef VIC
    lda $9001                   ; the ROM sets where the picture is, for PAL or NTSC
    cmp #$26
    bne short
.else
    lda $D011                   ; a PAL VIC-II has lines past 263.  From line 256, because after line 311 comes 0
    bmi longer
to_256:
    lda $D011
    bpl to_256
last_lines:
    lda $D012
    cmp #<270
    bcs short
    lda $D011
    bmi last_lines
.endif
