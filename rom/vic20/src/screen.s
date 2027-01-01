; screen.s — draws the VIC-20's screens
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; ../../cbm-8bit/dm_display.s decides what is displayed, and describes the routines here.
; Everything is in the VIC-20's own characters, the set with lower case.
;
; This is in image 2 and runs in place.

    .include "dm_defs.s"
    .include "dm_module_defs.s"
    .include "screen_defs.s"

.importzp scr_colour
.import put_decimal

.export scr_at
.export scr_put
.export scr_state
.export scr_space


; ---------------------------------------------------------------------------
.segment "SCREENS"
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; scr_at
; Input: A = row, X = column
; Clobbers: A, X
; ---------------------------------------------------------------------------

scr_at:
    stx scr_ptr
    sta scr_ptr2                ; 22 times the row
    asl a
    asl a
    adc scr_ptr2
    asl a
    adc scr_ptr2
    asl a
    ldx #>SCREEN_BASE
    bcc @column
    inx
    clc
@column:
    adc scr_ptr
    sta scr_ptr
    sta scr_ptr2
    bcc @page
    inx
@page:
    stx scr_ptr + 1
    txa
    clc
    adc #>COLOUR_RAM - >SCREEN_BASE
    sta scr_ptr2 + 1
    rts

; ---------------------------------------------------------------------------
; scr_put
; Input: A = an ASCII character
; Returns: Z clear
; Clobbers: A
; ---------------------------------------------------------------------------

scr_put:
    cmp #'a'
    bcc @put
    sbc #$60                    ; lower case is 1 to 26, and capitals are ASCII
@put:
    sty scr_tmp
    ldy #0
    sta (scr_ptr), y
    lda scr_colour
    sta (scr_ptr2), y
    ldy scr_tmp
    inc scr_ptr
    inc scr_ptr2
    bne @out
    inc scr_ptr + 1
    inc scr_ptr2 + 1
@out:
    rts

; ---------------------------------------------------------------------------
; scr_state
; Draws the block at the top right, which is there while a session is open.
; Input: A = STATE_
; Clobbers: A, X
; ---------------------------------------------------------------------------

scr_state:
    ldx #COL_OK
    stx COLOUR_RAM + ROW_STATE * SCREEN_COLS + COL_STATE
    sta SCREEN_BASE + ROW_STATE * SCREEN_COLS + COL_STATE
    rts

; ---------------------------------------------------------------------------
; scr_space
; Returns: A = KEY_SPACE_CODE or KEY_RETURN_CODE if that is pressed, or 0 and Z set
; Clobbers: X
; ---------------------------------------------------------------------------

scr_space:
    lda VIA2_PRA
    and #KEY_ROW
    beq @space
    lda #RETURN_COLUMN
    sta VIA2_PRB
    lda VIA2_PRA
    ldx #KEY_COLUMN
    stx VIA2_PRB
    and #RETURN_ROW
    beq @return
    lda #0
    rts
@space:
    lda #KEY_SPACE_CODE
    rts
@return:
    lda #KEY_RETURN_CODE
    rts

; ---------------------------------------------------------------------------
.segment "SCREENDATA"
; ---------------------------------------------------------------------------
