; plat.s — the PET side of the reliability meter
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; It is one 4KB image, like ../../src/boot.s's.

    .include "stress_defs.s"

.import stress_run

.export plat_init
.export plat_cls
.export plat_row
.export plat_put
.export plat_key

VIA_PCR         = $E84C         ; selects the character set
LOWER_CASE      = $0E

SPACE           = $20

; ---------------------------------------------------------------------------
.segment "ENTRY"                ; the first byte of the code, which boot.s jumps to
; ---------------------------------------------------------------------------

    jmp stress_run

; ---------------------------------------------------------------------------
.code
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; plat_init — finds the screen's width.  A 40 column PET has 1K of screen RAM, which is
; also at $8400.
; Clobbers: A
; ---------------------------------------------------------------------------

plat_init:
    lda #LOWER_CASE
    sta VIA_PCR
    lda #1
    sta ZP_WIDE
    lda #$55
    sta SCREEN_BASE
    lda #$AA
    sta SCREEN_BASE + $400
    cmp SCREEN_BASE
    bne @wide
    dec ZP_WIDE
@wide:
    rts

; plat_cls — a blank screen.  Clobbers A, X.
plat_cls:
    lda #SPACE
    ldx #0
@byte:
    .repeat 8, i
    sta SCREEN_BASE + i * $100, x
    .endrepeat
    inx
    bne @byte
    rts

; ---------------------------------------------------------------------------
; plat_row — points the screen writer at a row.
; Input: A = row
; Clobbers: A, X
; ---------------------------------------------------------------------------

plat_row:
    sta ZP_SCR
    ldx #0
    stx ZP_SCR + 1
    lda #3
    clc
    adc ZP_WIDE
    tax
    lda ZP_SCR
    asl a                       ; A * 40 is (A * 4 + A) * 8
    asl a
    clc
    adc ZP_SCR
@shift:
    asl a
    rol ZP_SCR + 1
    dex
    bne @shift
    sta ZP_SCR
    lda ZP_SCR + 1
    clc
    adc #>SCREEN_BASE
    sta ZP_SCR + 1
    rts

; ---------------------------------------------------------------------------
; plat_put
; Input: A = ASCII, Y = column, X = a COLR_ role
; Clobbers: A
; ---------------------------------------------------------------------------

plat_put:
    cmp #'a'
    bcc @coded
    cmp #'z' + 1
    bcs @coded
    sec
    sbc #$60
@coded:
    cpx #COLR_TITLE
    bcc @write
    ora #$80
@write:
    sta (ZP_SCR), y
    rts

; plat_key — the meter has no keys on a PET.
plat_key:
    lda #KEY_NONE_CODE
    rts
