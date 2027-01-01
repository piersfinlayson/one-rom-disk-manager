; rest.s — Drives and About on a VIC-20, packed, and About's video and RAM
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; This is in image 2.  home.s in image 1 unpacks the two.

    .include "dm_defs.s"
    .include "screen_defs.s"
    .include "home.inc"
    .include "rest.inc"

.export scr_machine
.export scr_empty

VIC_H_CENTER        = $9000             ; boot.s sets it for PAL or NTSC
VIC_H_CENTER_PAL    = $0C

; ---------------------------------------------------------------------------
.segment "RESTDATA"
; ---------------------------------------------------------------------------

    REST_SCREENS
.assert <drives_codes = REST_AT .and about_codes - drives_codes = REST_ABOUT .and >about_codes = >drives_codes, lderror, "home.s has them"

; ---------------------------------------------------------------------------
.segment "SCREENS"
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; scr_machine — draws the values on About that don't change.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

scr_machine:
    ldy #3                      ; its video
    lda VIC_H_CENTER
    cmp #VIC_H_CENTER_PAL
    beq @video
    ldy #7
@video:
    ldx #3
@standard:
    lda standards, y
    sta SCREEN_BASE + ROW_VIDEO * SCREEN_COLS + COL_VALUE, x
    dey
    dex
    bpl @standard
    lda expansion               ; and its RAM: 0, 3, 8, 16 or 24 KB
    cmp #3
    bne @size
    lda #32
@size:
    lsr a                       ; carry is clear
    sta scr_tmp
    lsr a
    lsr a
    adc scr_tmp                 ; five for each eight
    adc #4
    tay
    ldx #4
@expansion:
    lda sizes, y
    sta SCREEN_BASE + (ROW_VIDEO + 1) * SCREEN_COLS + COL_VALUE, x
    dey
    dex
    bpl @expansion
    rts

; ---------------------------------------------------------------------------
; scr_empty — clears the rows of a module's screen, from the line under the tabs to the status lines.
; Clobbers: A, X
; ---------------------------------------------------------------------------

scr_empty:
    ldx #0
    lda #' '
@clear:
    sta SCREEN_BASE + ROW_MODULE * SCREEN_COLS, x
    sta SCREEN_BASE + (ROW_STATUS - 1) * SCREEN_COLS - 256, x
    inx
    bne @clear
    ldx #SCREEN_COLS - 1
@tabs:                          ; no tab is for it
    lda #COL_TEXT
    sta COLOUR_RAM, x
    lda #COL_BLUE
    sta COLOUR_RAM + SCREEN_COLS, x
    dex
    bpl @tabs
    rts

; ---------------------------------------------------------------------------
.segment "SCREENDATA"
; ---------------------------------------------------------------------------

standards:
    SCREEN_TEXT "PAL NTSC"
sizes:
    SCREEN_TEXT "None 8 KB 16 KB24 KB3 KB "
