; home.s — the VIC-20's Home, a module's screen, and what is displayed without image 2
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; This is in image 1.  screen_defs.s describes the two.

    .include "dm_defs.s"
    .include "dm_module_defs.s"
    .include "drv_defs.s"
    .include "screen_defs.s"
    .include "home.inc"

VAR_IMPORT dm_link
VAR_IMPORT dm_lost
VAR_IMPORT drv_activity
.import unpack
.import get_page
.importzp IMG2_LEFT
.importzp IMG2_STACK

.export display_start
.export draw_screen
.export screen_at
.export screen_put
.export screen_block
.export draw_message
.export drive_texts
.export drive_lengths
.export firmware
.export rbcp_version

; Text here is all on the second page of the screen.
TEXT_PAGE           = $100

ROW_SLOW            = 12        ; three rows


; ---------------------------------------------------------------------------
.bss
; ---------------------------------------------------------------------------

drive_lengths:  .res DRIVES_SHOWN       ; with drive_texts

; ../../cbm-8bit/dm_versions.s has these for About.
firmware:       .res VERSION_SIZE + 1   ; ends in 0
rbcp_version:   .res 3                  ; 0.0.0 if it isn't known

; ---------------------------------------------------------------------------
.segment DISP_BSS
; ---------------------------------------------------------------------------

; ../../cbm-8bit/dm_display.s has these for Drives.
drive_texts:    .res DRIVES_SHOWN * DRIVE_TEXT_SIZE

; ---------------------------------------------------------------------------
.segment "ROMCODE"
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; display_start
; Draws Home when the disk manager starts.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

display_start:
    lda #SCR_HOME + 1
    sta screen_due
    jsr draw_screen
    jmp draw_message

; ---------------------------------------------------------------------------
; draw_screen
; Draws a screen of the ROM's, all but what changes, and sets screen_due to 0.
; Input: screen_due = the screen and 1
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

draw_screen:
    tsx                         ; if image 2 can't be read, unpack returns from here
    stx IMG2_STACK
    ldx screen_due
    lda #0
    sta screen_due
    dex
    beq @memory                 ; SCR_HOME
    lda #>SCREENS_BASE & $1F
    sta IMG2_AT_PAGE
    lda #REST_AT
    dex
    beq @drives
    lda #REST_AT + REST_ABOUT
@drives:
    pha
    jsr get_page
    pla
    bcs no_page
    sta IMG2_LEFT
    adc ZP_FROM                 ; where the page is, from get_page
    sta ZP_FROM
.assert REST_AT + REST_ABOUT + <RBCP_DATA_ADDR < 256, error, "About starts after the back channel's first page"
    bne @unpack                 ; always taken
@memory:
    lda #<home_codes
    sta ZP_FROM
    lda #>home_codes
    sta ZP_FROM + 1
    lda #0
    sta IMG2_AT_PAGE
@unpack:
    ldx #>SCREEN_BASE
    jsr unpack_screen
    ldx #>COLOUR_RAM            ; the colours are after the characters

.assert <SCREEN_BASE = 0 && <COLOUR_RAM = 0, error, "The screen starts a page"

; unpack_screen — unpacks characters or colours to the screen that starts at page X.
; Clobbers A, X, Y.
unpack_screen:
    stx ZP_TO + 1
    inx
    stx ZP_LIMIT + 1
    lda #0
    sta ZP_TO
    lda #<SCREEN_CELLS
    sta ZP_LIMIT
    jmp unpack
no_page:
    rts

; ---------------------------------------------------------------------------
; draw_message
; Draws the status lines while image 2 can't be used: until it is loaded, while
; One ROM isn't answering, and in suspend mode.  There is no block at the top right.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

draw_message:
    ldx #2 * SCREEN_COLS
    lda #' '
    sta SCREEN_BASE + ROW_STATE * SCREEN_COLS + COL_STATE
@clear:
    sta SCREEN_BASE + ROW_STATUS * SCREEN_COLS - 1, x
    dex
    bne @clear
    ldx #MESSAGE_LOST
    lda dm_lost
    bne @got
    ldx #MESSAGE_DETECTING
    lda drv_activity
    cmp #ACT_DETECTING
    beq @got
    ldx dm_link
@got:
    ldy messages, x
    cpy #<(text_lost - texts)
    bne put_text
    jsr put_text
    bne put_text                ; always taken.  It has two lines

; ---------------------------------------------------------------------------
; put_text
; Draws a string.
; Input: Y = its offset in texts
; Returns: Y = the next string's, with Z clear
; Clobbers: A, X
; ---------------------------------------------------------------------------

put_text:
    ldx texts, y
    iny
    lda texts, y
    sta scr_tmp
@char:
    iny
    lda texts, y
    beq @end
    sta SCREEN_BASE + TEXT_PAGE, x
    lda scr_tmp
    sta COLOUR_RAM + TEXT_PAGE, x
    inx
    bne @char                   ; always taken
@end:
    iny
    rts

; ---------------------------------------------------------------------------
.segment "SLOTCODE"
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; screen_at — AT, for a module.
; Input: A = row, X = column, Y = 0 for text, 1 for an error, 2 for a label or 3 for a heading
; Clobbers: A, X
; ---------------------------------------------------------------------------

screen_at:
    pha
    lda at_colours, y
    sta SCR_COLOUR_AT
    pla
    stx scr_ptr
    cmp #ROW_RATE
    bne @row
    lda #ROW_STATUS + 1 - ROW_MODULE
@row:
    clc
    adc #ROW_MODULE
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
    clc
    rts
.assert SCREEN_COLS = 22, error, "screen_at multiplies by 22"

; ---------------------------------------------------------------------------
; screen_put — PUT, for a module.
; Input: A = an ASCII character
; Clobbers: A
; ---------------------------------------------------------------------------

screen_put:
    cmp #'a'
    bcc put_code
    sbc #$60
put_code:
    sty scr_tmp
    ldy #0
    sta (scr_ptr), y
    lda SCR_COLOUR_AT
    sta (scr_ptr2), y
    ldy scr_tmp
    inc scr_ptr
    inc scr_ptr2
    bne @out
    inc scr_ptr + 1
    inc scr_ptr2 + 1
@out:
    clc
    rts

; ---------------------------------------------------------------------------
; screen_block — BLOCK, for a module.
; Input: A = 0 not used, 1 done, 2 in progress or 3 failed.  X = 0 for the whole cell, 1 for its lower
;        half, 2 for its upper half, or 3 for the whole cell without the gap on its right
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

screen_block:
    tay
    lda block_colours, y
    sta SCR_COLOUR_AT
    lda block_codes, x
    bne put_code                ; always taken

; ---------------------------------------------------------------------------
.segment "LOWDATA"
; ---------------------------------------------------------------------------

    HOME_SCREEN

; ---------------------------------------------------------------------------
.segment "SLOTDATA"
; ---------------------------------------------------------------------------

at_colours:
    .byte COL_TEXT, COL_RED, COL_TEXT, COL_HEADING
block_colours:
    .byte COL_TRACK, COL_TRACK_DONE, COL_TRACK_NOW, COL_ERROR
block_codes:
    .byte $61, $7B, $7E, $A0

; ---------------------------------------------------------------------------
.segment "ROMDATA"
; ---------------------------------------------------------------------------

; What is displayed for each LINK_.  Image 2 draws two of them, so their places are
; used for others.
MESSAGE_DETECTING   = LINK_CLOSED
MESSAGE_LOST        = LINK_OPEN
messages:
    .byte <(text_opening - texts), <(text_not_found - texts), <(text_incompatible - texts)
    .byte <(text_detecting - texts), <(text_lost - texts), <(text_suspended - texts)
    .byte <(text_no_image2 - texts)

; A string: where it goes, its colour, and its screen codes, which end in 0.
.macro TEXT row, col, colour, text
    .assert ((row) * SCREEN_COLS + col) / 256 = TEXT_PAGE / 256, error, "put_text can't draw on this row"
    .assert col + .strlen(text) <= SCREEN_COLS, error, "The string is too long"
    .byte <((row) * SCREEN_COLS + col)
    .byte colour
    SCREEN_TEXT text
    .byte 0
.endmacro

texts:
text_opening:       TEXT ROW_STATUS, 0, COL_TEXT, "Opening RBCP session"
text_not_found:     TEXT ROW_STATUS, 0, COL_RED, "One ROM not found"
text_incompatible:  TEXT ROW_STATUS, 0, COL_RED, "Incompatible firmware"
text_detecting:     TEXT ROW_STATUS, 0, COL_TEXT, "Looking for drives"
text_lost:          TEXT ROW_STATUS, 0, COL_RED, "The device stopped"
                    TEXT ROW_STATUS + 1, 0, COL_RED, "answering"
text_suspended:     TEXT ROW_STATUS, 0, COL_TEXT, "Suspended"
text_no_image2:     TEXT ROW_STATUS, 0, COL_RED, "Second image not found"
.assert * - texts <= 256, error, "messages has one byte for each offset"
