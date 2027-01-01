; small.s — draws the screens of a II with less than 48 KB of RAM
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; The hi-res screen is at $4000.  A II with 16 KB doesn't have RAM there, and one with 32 KB has the
; variables and dm_buf there, so this uses the text page.  ../../../cbm-8bit/dm_display.s selects what
; is displayed, and lists the routines here.
; The text and its rows are ../screen.s's.  It is all in capitals, because a II has no lower case.
;
; Suspend mode's code goes over this.  See plat.s.

    .include "dm_defs.s"
    .include "dm_module_defs.s"
    .include "a2_config.s"
    .include "screen_defs.s"
    .include "plat_defs.s"

.importzp scr_which
.import texts_lo
.import texts_hi

.export small_screen

; SCREEN_INDEX — X = scr_which, or SCR_COUNT for a module's screen
.macro SCREEN_INDEX
    ldx scr_which
    cpx #SCR_COUNT
    bcc :+
    ldx #SCR_COUNT
:
.endmacro

NORMAL          = $80           ; set in a character that isn't inverse
INVERSE         = $3F           ; a mask

ROW_TABS        = 0
ROW_RULE_TOP    = 2
ROW_TITLE       = 9             ; above Disk Manager
COL_TITLE       = 18
ROW_RULE_STATUS = 19
ROW_RULE_FOOT   = 22
ROW_TRACKS      = 10            ; the map's first of ROWS_TRACKS rows
ROWS_TRACKS     = 2
COL_STATE       = 27

TEXT_RULE       = $FE           ; in ../screen.s's text, in place of a column
TEXT_END_ROW    = $FF

; ---------------------------------------------------------------------------
.segment "SM_CODE"
; ---------------------------------------------------------------------------

; In the order of serve.s's vectors
small_screen:
    .word init, begin, step, at, put, state, space, machine, screen_block

; init — the machine starts with the text page on.
init:
    lda #SCREEN_ROWS
    sta rows_to_draw
    rts

begin:
    SCREEN_INDEX
    lda tab_marks, x
    sta tab_now
    lda #0
    sta scr_row
    rts

; ---------------------------------------------------------------------------
; step
; Clears a row and draws what doesn't change on it.
; Returns: carry set after the last row
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

step:
    jsr row_start
    lda #' ' | NORMAL
    jsr fill
    lda scr_row
    beq tabs                    ; ROW_TABS
    cmp #ROW_RULE_TOP
    bcc next
    beq top
    cmp #ROW_RULE_STATUS
    bcc text
    beq rule
    cmp #ROW_RULE_FOOT
    beq rule
    cmp #ROW_FOOT
    bne next
    ldx #foot_length - 1
@foot:
    lda foot, x
    sta foot_at, x
    dex
    bpl @foot
    bmi next                    ; always taken
top:
    SCREEN_INDEX
    lda texts_lo, x
    sta scr_stream
    lda texts_hi, x
    sta scr_stream + 1
rule:
    lda #'_' | NORMAL
    jsr fill
    jmp next
text:
    jsr draw_text
    lda scr_which
    .assert SCR_HOME = 0, error, "step uses 0 for Home"
    bne next
    lda scr_row
    cmp #ROW_TITLE
    bne next
    ldx #title_length - 1
@title:
    lda title, x
    sta title_at, x
    dex
    bpl @title
    bmi next                    ; always taken
tabs:
    ldy #tabs_length - 1
@tab:
    lda tab_text, y
    cmp tab_now                 ; the current screen's is inverse
    beq @own
    cmp #4
    bcs @character
    lda #' ' | NORMAL
@character:
    sta (scr_ptr), y
    dey
    bpl @tab
    bmi next                    ; always taken
@own:
    lda #' ' & INVERSE
@inverse:
    sta (scr_ptr), y
    dey
    bmi next
    lda tab_text, y
    cmp #4
    and #INVERSE
    bcs @inverse
    lda #' ' & INVERSE
    sta (scr_ptr), y
    dey
    bpl @tab
next:
    inc scr_row
    lda scr_row
    cmp rows_to_draw
    bcc @out
    ldx #ROW_RULE_STATUS        ; the rows from there are the same on every screen
    stx rows_to_draw
@out:
    rts                         ; carry is set after the last

; fill — fills the row at scr_ptr with A.  Clobbers Y.
fill:
    ldy #SCREEN_COLS - 1
@column:
    sta (scr_ptr), y
    dey
    bpl @column
    rts

; draw_text — as in ../screen.s.  Clobbers A, X, Y.
draw_text:
    jsr stream_byte
    cmp #TEXT_END_ROW
    beq fill_out
    cmp #TEXT_RULE
    bne @column
    jsr row_start
    lda #'_' | NORMAL
    bne fill                    ; always taken
@column:
    tax
    lda scr_row
    jsr at
@character:
    jsr stream_byte
    beq draw_text
    jsr put
    jmp @character
fill_out:
    rts

stream_byte:
    ldy #0
    lda (scr_stream), y
    inc scr_stream
    bne @out
    inc scr_stream + 1
@out:
    cmp #0
    rts

; row_start — moves to the start of row scr_row.  Clobbers A, X.
row_start:
    ldx #0
    lda scr_row
    ; fall through

; ---------------------------------------------------------------------------
; at
; Input: A = row, X = column
; Returns: scr_ptr -> it
; Clobbers: A, X.  Keeps Y
; ---------------------------------------------------------------------------

at:
    stx scr_tmp
    pha
    and #7
    lsr a
    ora #>TEXT_PAGE
    sta scr_ptr + 1
    lda #0
    ror a                       ; $80 for an odd row
    sta scr_ptr
    pla
    lsr a
    lsr a
    lsr a
    tax
    lda thirds, x
    ora scr_ptr
    clc
    adc scr_tmp                 ; at most $D0 + 40
    sta scr_ptr
    rts

; ---------------------------------------------------------------------------
; put
; Input: A = ASCII character
; Clobbers: A.  Keeps X and Y
; ---------------------------------------------------------------------------

put:
    cmp #'a'
    bcc @capital
    sbc #$20
@capital:
    ora #NORMAL
put_code:
    sty scr_tmp
    ldy #0
    sta (scr_ptr), y
    inc scr_ptr
    ldy scr_tmp
    rts

; ---------------------------------------------------------------------------
; state
; Input: A = STATE_
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

state:
    tax
    ldy state_ends, x
    ldx #SCREEN_COLS - 1
@character:
    dey
    lda states, y
    bpl @clear                  ; the start of this one
    sta TEXT_PAGE, x
    dex
    bne @character              ; always taken
@clear:
    cpx #COL_STATE - 1
    beq @out
    lda #' ' | NORMAL
    sta TEXT_PAGE, x
    dex
    bne @clear                  ; always taken
@out:
    rts

; screen_block — BLOCK, for a module.  A = 0 not used, 1 done, 2 in progress or 3 failed.  Clobbers A, X.
screen_block:
    tax
    lda shapes, x
    jmp put_code

; space — Returns A = KEY_SPACE_CODE or KEY_RETURN_CODE if that is pressed, or 0 and Z set.
space:
    lda KBD
    bpl @none
    and #$7F
    cmp #KEY_SPACE_CODE
    beq @key
    cmp #KEY_RETURN_CODE
    bne @none
@key:
    bit KBDSTRB
    cmp #0
    rts
@none:
    lda #0
    rts

; ---------------------------------------------------------------------------
; machine — the RAM.  The text has the rest.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

machine:
    lda #'3' | NORMAL
    ldy #'2' | NORMAL
    ldx ZP_RAM
    dex
    beq @ram
    lda #'1' | NORMAL
    ldy #'6' | NORMAL
@ram:
    sta ram_at
    sty ram_at + 1
    rts

; Rows of the text page that are written to directly
title_at        = TEXT_PAGE + (ROW_TITLE & 7) * $80 + (ROW_TITLE >> 3) * $28 + COL_TITLE
foot_at         = TEXT_PAGE + (ROW_FOOT & 7) * $80 + (ROW_FOOT >> 3) * $28 + SCREEN_COLS - foot_length
ram_at          = TEXT_PAGE + ((ROW_PROCESSOR + 1) & 7) * $80 + ((ROW_PROCESSOR + 1) >> 3) * $28 + COL_VALUE

; ---------------------------------------------------------------------------
.segment DISP_BSS
; ---------------------------------------------------------------------------

rows_to_draw:   .res 1
tab_now:        .res 1          ; from tab_marks

; ---------------------------------------------------------------------------
.segment "SM_DATA"
; ---------------------------------------------------------------------------

; TEXT — characters as the screen has them
.macro TEXT s
.repeat .strlen(s), i
    .byte .strat(s, i) | NORMAL
.endrepeat
.endmacro

thirds:
    .byte $00, $28, $50

; Each tab has its number before and after it.
tab_text:
    .byte 1
    TEXT "HOME"
    .byte 1, 2
    TEXT "DRIVES"
    .byte 2, 3
    TEXT "ABOUT"
    .byte 3
tabs_length     = * - tab_text
tab_marks:
    .byte 1, 2, 3, 4            ; a module's screen has no tab

states:
    .byte 0
    TEXT "NOT CONNECTED"
state_1:
    .byte 0
    TEXT "CONNECTED"
state_2:
    .byte 0
    TEXT "ERROR"
state_3:
    .byte 0
    TEXT "SUSPENDED"
state_4:
state_ends:
    .byte state_1 - states, state_2 - states, state_3 - states, state_4 - states

shapes:                         ; by COL_
    .byte '.' | NORMAL, ' ' & INVERSE, '#' | NORMAL, 'X' & INVERSE

title:                          ; graphics have a picture
    TEXT "ONE ROM"
title_length    = * - title

foot:
    TEXT "(C) 2026 PIERS.ROCKS"
foot_length     = * - foot
