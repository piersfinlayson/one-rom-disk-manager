; hlp_pins.s — the C64's serial bus for the drive helper
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; See iec_pins.s.  CLK in is bit 6 of the port and DATA in is bit 7.

HLP_PORT        = $DD00
HLP_KEEP        = %00000111     ; the port's bits that aren't the serial bus's
HLP_DATA_OUT    = %00100000
HLP_CLK_OUT     = %00010000
HLP_CLK_IN      = %01000000
HLP_DATA_IN     = %10000000

; A C64's VIC-II takes the bus on one line in 8 while its screen is on.  It is the line
; whose low 3 bits are the vertical scroll.
HLP_SCREEN      = 1
VIC_CTRL1       = $D011
VIC_RASTER      = $D012
VIC_SCREEN_ON   = %00010000
VIC_FIRST_LINE  = $33           ; the first line in which it takes the bus, and the last
VIC_LAST_LINE   = $F3
VIC_SCROLL      = 3             ; the vertical scroll, which sets which line it is

; Four samples of CLK and DATA are a byte.
.macro HLP_SHIFT
    lsr a
    lsr a
.endmacro

; The cycles from one sample to the next, for a drive that sends 5 bytes in 320 us.
; HLP_GAP_BYTE is from a byte's last sample to the next byte's first, and HLP_GAP_FIVE
; the same after the fifth.  A PAL C64 needs 315 cycles.  An NTSC one needs 12 more,
; which make_tables adds.
HLP_GAP_1       = 16
HLP_GAP_2       = 15
HLP_GAP_3       = 16
HLP_GAP_BYTE    = 16
HLP_GAP_FIVE    = 16
HLP_GAP_FIRST   = 23            ; from releasing DATA to the first sample

; Which bits of a byte of samples are bits 0 to 7 of the byte the drive sent, inverted.
.define HLP_ORDER $08, $02, $04, $01, $80, $20, $40, $10

; The helper's tables are in the RAM under the BASIC ROM.  HLP_TABLES_IN switches that
; in, and the kernal ROM out, so it needs the NMI vector in RAM.  HLP_TABLES_OUT
; switches the ROMs back in, which RBCP needs.  Clobber A.  Keep carry.
.macro HLP_TABLES_IN
    lda #%00100101
    sta $01
.endmacro
.macro HLP_TABLES_OUT
    lda #%00100111
    sta $01
.endmacro
