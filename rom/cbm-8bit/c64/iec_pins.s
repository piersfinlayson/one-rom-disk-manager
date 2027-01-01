; iec_pins.s — the C64's serial bus pins
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Every line is on CIA2 port A.  An output goes through an inverter, so a set
; bit pulls its line low.  An input reads the line itself.
;
; Port A also selects the VIC-II's bank and is an RS-232 output.  Every macro
; leaves those bits alone.

IEC_PORT        = $DD00
IEC_LINES       = IEC_PORT      ; has the outputs CLK and DATA
IEC_DDR         = $DD02

IEC_ATN_OUT     = %00001000
IEC_CLK_OUT     = %00010000
IEC_DATA_OUT    = %00100000
IEC_OUTS        = IEC_ATN_OUT | IEC_CLK_OUT | IEC_DATA_OUT
IEC_INS         = %11000000     ; CLK is bit 6 and DATA is bit 7

; Each macro here clobbers A and keeps carry, X and Y.  IEC_SAMPLE sets carry.

.macro IEC_INIT
    lda IEC_PORT
    and #<~IEC_OUTS
    sta IEC_PORT
    lda IEC_DDR
    ora #IEC_OUTS
    and #<~IEC_INS
    sta IEC_DDR
.endmacro

.macro IEC_ATN_PULL
    lda IEC_PORT
    ora #IEC_ATN_OUT
    sta IEC_PORT
.endmacro

.macro IEC_ATN_RELEASE
    lda IEC_PORT
    and #<~IEC_ATN_OUT
    sta IEC_PORT
.endmacro

; Reads both lines at once.  N = CLK and carry = DATA, each set while the line
; is released.
.macro IEC_SAMPLE
    lda IEC_PORT
    asl a
.endmacro

; Sets Z if CLK is pulled.  Keeps carry.
.macro IEC_CLK_IN
    lda IEC_PORT
    and #%01000000
.endmacro

; The same, and goes to other unless two looks at the lines are the same.
.macro IEC_SAMPLE_TWICE other
    lda IEC_PORT
    cmp IEC_PORT
    bne other
    asl a
.endmacro
