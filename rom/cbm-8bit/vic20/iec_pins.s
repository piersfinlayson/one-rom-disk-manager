; iec_pins.s — the VIC-20's serial bus pins
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; ATN out and both inputs are on VIA1 port A.  CLK out and DATA out are VIA2's
; CA2 and CB2, set through its peripheral control register.  An output goes
; through an inverter, so a high output pulls its line low.  An input reads
; the line itself.
;
; Port A also reads the joystick and the cassette switch.  The control
; register also sets the edges VIA2's CA1 and CB1 detect.  Every macro leaves
; those bits alone.

IEC_PORT        = $911F         ; VIA1 port A, without the CA1 handshake
IEC_DDR         = $9113
IEC_PCR         = $912C         ; VIA2 peripheral control register
IEC_LINES       = IEC_PCR       ; has the outputs CLK and DATA

IEC_ATN_OUT     = %10000000     ; in IEC_PORT
IEC_INS         = %00000011     ; in IEC_PORT.  CLK is bit 0, DATA is bit 1.

IEC_CLK_OUT     = %00000010     ; in IEC_PCR
IEC_DATA_OUT    = %00100000     ; in IEC_PCR
IEC_PCR_IDLE    = %11001100     ; CA2 and CB2 as outputs, both low

; Each macro here clobbers A and keeps carry, X and Y.  IEC_SAMPLE sets carry.

.macro IEC_INIT
    lda #IEC_PCR_IDLE
    sta IEC_PCR
    lda #0
    sta IEC_PORT
    lda #IEC_ATN_OUT            ; the port's other pins are inputs
    sta IEC_DDR
.endmacro

.macro IEC_ATN_PULL
    lda #IEC_ATN_OUT
    sta IEC_PORT
.endmacro

.macro IEC_ATN_RELEASE
    lda #0
    sta IEC_PORT
.endmacro

; Reads both lines at once.  N = CLK and carry = DATA, each set while the line
; is released.
.macro IEC_SAMPLE
    lda IEC_PORT
    lsr a
    ror a
.endmacro

; Sets Z if CLK is pulled.  Keeps carry.
.macro IEC_CLK_IN
    lda IEC_PORT
    and #%00000001
.endmacro

; The same, and goes to other unless two looks at the lines are the same.
.macro IEC_SAMPLE_TWICE other
    lda IEC_PORT
    cmp IEC_PORT
    bne other
    lsr a
    ror a
.endmacro
