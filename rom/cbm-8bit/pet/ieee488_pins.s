; ieee488_pins.s — the PET's IEEE-488 bus pins
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; They are at the same addresses in every PET.  A 0 is a pulled line, for the inputs and
; the outputs.  The VIA's directions are set at power-on, by the PET's own ROMs or by
; hardware.s.
;
;   VIA port B     NDAC, NRFD and DAV in.  NRFD and ATN out.
;   PIA2 port A    The data lines in.  CA2 is NDAC out.
;   PIA2 port B    The data lines out.  CB2 is DAV out.
;   PIA1 port A    EOI in.  CA2 is EOI out, which also blanks the screen of a PET 2001.
;
; VIA port B also has the cassette and the vertical blank, and PIA1 port A the keyboard.
; The macros don't change those.

IEEE_PIA1_A     = $E810
IEEE_PIA1_CRA   = $E811
IEEE_DATA_IN    = $E820
IEEE_PIA2_CRA   = $E821
IEEE_DATA_OUT   = $E822
IEEE_PIA2_CRB   = $E823
IEEE_PORT       = $E840         ; VIA port B

IEEE_NDAC_IN    = %00000001     ; in IEEE_PORT
IEEE_NRFD_OUT   = %00000010
IEEE_ATN_OUT    = %00000100
IEEE_NRFD_IN    = %01000000
IEEE_DAV_IN     = %10000000
IEEE_EOI_IN     = %01000000     ; in IEEE_PIA1_A

IEEE_C2_PULL    = %00110100     ; a PIA's C2 as an output that is 0, with no interrupt
IEEE_C2_RELEASE = %00111100

; Each macro clobbers A and keeps carry, X and Y.

.macro IEEE_INIT
    lda IEEE_PORT
    ora #IEEE_NRFD_OUT | IEEE_ATN_OUT
    sta IEEE_PORT
    lda #IEEE_C2_RELEASE
    sta IEEE_PIA1_CRA
    sta IEEE_PIA2_CRA
    sta IEEE_PIA2_CRB
    lda #$FF
    sta IEEE_DATA_OUT
.endmacro

.macro IEEE_ATN_PULL
    lda IEEE_PORT
    and #<~IEEE_ATN_OUT
    sta IEEE_PORT
.endmacro

.macro IEEE_ATN_RELEASE
    lda IEEE_PORT
    ora #IEEE_ATN_OUT
    sta IEEE_PORT
.endmacro

.macro IEEE_NRFD_PULL
    lda IEEE_PORT
    and #<~IEEE_NRFD_OUT
    sta IEEE_PORT
.endmacro

.macro IEEE_NRFD_RELEASE
    lda IEEE_PORT
    ora #IEEE_NRFD_OUT
    sta IEEE_PORT
.endmacro

.macro IEEE_NDAC_PULL
    lda #IEEE_C2_PULL
    sta IEEE_PIA2_CRA
.endmacro

.macro IEEE_NDAC_RELEASE
    lda #IEEE_C2_RELEASE
    sta IEEE_PIA2_CRA
.endmacro

.macro IEEE_DAV_PULL
    lda #IEEE_C2_PULL
    sta IEEE_PIA2_CRB
.endmacro

.macro IEEE_DAV_RELEASE
    lda #IEEE_C2_RELEASE
    sta IEEE_PIA2_CRB
.endmacro

.macro IEEE_EOI_PULL
    lda #IEEE_C2_PULL
    sta IEEE_PIA1_CRA
.endmacro

.macro IEEE_EOI_RELEASE
    lda #IEEE_C2_RELEASE
    sta IEEE_PIA1_CRA
.endmacro
