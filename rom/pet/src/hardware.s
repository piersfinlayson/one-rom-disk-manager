; hardware.s — what the PET's own ROMs set up at power-on
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Included by an image's start-up code, which defines ZP_FROM, two bytes of zero page.  It also
; runs after a SYS, when the PET's ROMs have done the same.

EDITOR_ROM      = $E0           ; pages
EDITOR_END      = $E8

PIA1_PORT_A     = $E810         ; the keyboard's row, and EOI in
PIA1_CRA        = $E811
PIA1_PORT_B     = $E812         ; the keyboard's keys
PIA1_CRB        = $E813
PIA2_PORT_A     = $E820         ; IEEE-488 data in
PIA2_CRA        = $E821
PIA2_PORT_B     = $E822         ; IEEE-488 data out
PIA2_CRB        = $E823
VIA_PORT_B      = $E840
VIA_DDRB        = $E842
VIA_PCR         = $E84C
VIA_IER         = $E84E
CRTC_REGISTER   = $E880
CRTC_VALUE      = $E881

PIA1_A_OUT      = $0F
PIA_C2_HIGH     = $3C           ; C2 is an output and 1, the port is selected, no interrupts
VIA_B_OUT       = $1E           ; NRFD, ATN, and the cassettes' data and second motor
VIA_IER_NONE    = $7F
PCR_LOWER       = $0E           ; the character set with lower case

; ---------------------------------------------------------------------------
; hardware
; Sets up the I/O chips and the screen.  Interrupts are masked, and stay so.
; Clobbers: A, X, Y, ZP_FROM
; ---------------------------------------------------------------------------

hardware:
    ldx #IO_LENGTH - 2
@io:
    ldy io, x
    lda io + 1, x
    sta IO_BASE, y
    dex
    dex
    bpl @io

    ; A PET with a screen chip has the chip's values in its editor ROM.  They depend on the
    ; columns and on 50 or 60 Hz.  Each ROM has two tables, and this is the one without blank
    ; lines between the rows of characters.
    lda #0
    sta ZP_FROM
    lda #EDITOR_ROM
    sta ZP_FROM + 1
@table:
    ldy #CRTC_KNOWN + CRTC_KNOWN_LENGTH - 1
@same:
    lda (ZP_FROM), y
    cmp crtc_known - CRTC_KNOWN, y
    bne @next
    dey
    cpy #CRTC_KNOWN
    bcs @same
    ldy #CRTC_REGISTERS - 1
@set:
    lda (ZP_FROM), y
    sty CRTC_REGISTER
    sta CRTC_VALUE
    dey
    bpl @set
    rts
@next:
    inc ZP_FROM
    bne @table
    inc ZP_FROM + 1
    lda ZP_FROM + 1
    cmp #EDITOR_END
    bne @table
    rts                         ; this PET doesn't have the chip

; Each register's low address and its value, last first.  After a reset a PIA's port is its
; direction.
IO_BASE         = $E800
.macro IO register, value
    .byte <register, value
.endmacro
io:
    IO VIA_PCR, PCR_LOWER
    IO VIA_DDRB, VIA_B_OUT
    IO VIA_PORT_B, VIA_B_OUT
    IO PIA2_PORT_B, $FF         ; releases every data line
    IO PIA2_CRB, PIA_C2_HIGH
    IO PIA2_CRA, PIA_C2_HIGH
    IO PIA1_CRB, PIA_C2_HIGH
    IO PIA1_CRA, PIA_C2_HIGH    ; C2 low blanks the screen of a PET 2001
    IO PIA2_PORT_B, $FF
    IO PIA1_PORT_A, PIA1_A_OUT
    IO PIA2_PORT_A, 0
    IO PIA1_PORT_B, 0
    IO PIA2_CRB, 0
    IO PIA2_CRA, 0
    IO PIA1_CRB, 0
    IO PIA1_CRA, 0
    IO VIA_IER, VIA_IER_NONE
IO_LENGTH       = * - io

; The registers from CRTC_KNOWN have these values in every table for the chip.
CRTC_REGISTERS  = 18
CRTC_KNOWN      = 8
crtc_known:
    .byte 0, 7, 0, 0, 16, 0
CRTC_KNOWN_LENGTH = * - crtc_known
