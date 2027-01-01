; screen.s — draws the Apple II's screens
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; ../../cbm-8bit/dm_display.s selects what is displayed, and lists the routines here.
;
; The screen is hi-res page 2, in white.  A byte is 7 pixels, with bit 0 on the left, so there
; are 40 columns.  tools/screens.py makes the font, the tabs, the states, the logo and the title.
;
; A line's address goes up by $400 for each of the 8 lines of a row.  Rows are $80 apart, and
; the rows from 8 and from 16 are $28 and $50 after those from 0.

    .include "a2_config.s"
    .include "screen_defs.s"
    .include "rbcp_defs.s"
    .include "dm_config.s"
    .include "dm_module_defs.s"
    .include "plat_defs.s"
    .include "screens.inc"

.importzp scr_which

; SCREEN_INDEX — X = scr_which, or SCR_COUNT for a module's screen
.macro SCREEN_INDEX
    ldx scr_which
    cpx #SCR_COUNT
    bcc :+
    ldx #SCR_COUNT
:
.endmacro

.ifdef CONFIG_DM_SLOTS
; ii/serve.s calls these through a table, because a II with less RAM has ii/small.s in their place.
.export big_screen
.export texts_lo
.export texts_hi
.else
.export scr_init
.export scr_begin
.export scr_step
.export scr_at
.export scr_put
.export scr_state
.export scr_space
.export scr_machine
.export screen_block
.endif
.ifdef CONFIG_A2_IIE
.export about_machine
.endif

SCREEN          = $4000
SCREEN_PAGES    = $20
ROW_LINES       = 8
NEXT_LINE       = $04           ; for a line address's high byte

ROW_RULE_TOP    = 2
ROW_BODY        = 3             ; the rows that are different on each screen
ROW_RULE_STATUS = 19
ROW_RULE_FOOT   = 22

RULE_LINE       = 3             ; the rule is this line of its row's 8
WHITE           = $7F

; In a screen's text, in place of a column
TEXT_RULE       = $FE
TEXT_END_ROW    = $FF

GLYPH_COPYRIGHT = $7F

IMAGES          = 2             ; the logo and the title

line_cols       = scr_ptr2      ; for draw_line_of
line_y          = scr_ptr2 + 1

; ---------------------------------------------------------------------------
.segment SCR_CODE_1
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; scr_init
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

scr_init:
    ldy #0
    sty scr_ptr
    lda #>SCREEN
    sta scr_ptr + 1
    ldx #SCREEN_PAGES
    tya
@clear:
    sta (scr_ptr), y
    iny
    bne @clear
    inc scr_ptr + 1
    dex
    bne @clear
    lda #SCREEN_ROWS
    sta rows_to_draw
    lda PAGE_2
    lda HIRES_ON
    lda MIXED_OFF
    lda TEXT_OFF
    rts

; ---------------------------------------------------------------------------
; scr_begin
; Clobbers: A, X
; ---------------------------------------------------------------------------

scr_begin:
    ldx #IMAGES - 1
@image:
    lda images_lo, x
    sta image_lo, x
    lda images_hi, x
    sta image_hi, x
    dex
    bpl @image
    inx
    stx scr_row
    rts

; ---------------------------------------------------------------------------
; scr_step
; Clears a row and draws what doesn't change on it.
; Returns: carry set after the last row
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

scr_step:
    jsr clear_row
    jsr draw_row
    inc scr_row
    lda scr_row
    cmp rows_to_draw
    bcc @out
    ldx #ROW_RULE_STATUS        ; the rows from there are the same on every screen
    stx rows_to_draw
@out:
    rts                         ; carry is set after the last

; draw_row — draws what doesn't change on row scr_row.  Clobbers A, X, Y.
draw_row:
    lda scr_row
    cmp #ROW_RULE_TOP
    bcc draw_tabs
    bne @not_top
    SCREEN_INDEX
    lda texts_lo, x
    sta scr_stream
    lda texts_hi, x
    sta scr_stream + 1
    jsr draw_rule
    jmp draw_underline
@not_top:
    cmp #ROW_RULE_STATUS
    bcs @foot
    jsr draw_text
    lda scr_which
    .assert SCR_HOME = 0, error, "draw_row uses 0 for Home"
    bne @out
    jmp draw_images
@foot:
    beq draw_rule
    cmp #ROW_RULE_FOOT
    beq draw_rule
    cmp #ROW_FOOT
    bne @out
    lda #<text_foot
    sta scr_stream
    lda #>text_foot
    sta scr_stream + 1
    jmp draw_text
@out:
    rts

; draw_tabs — row scr_row, 0 or 1, of the tabs.  The state is drawn after the screen.
draw_tabs:
    lda #<bm_tabs
    ldy #>bm_tabs
    ldx scr_row
    beq @first
    lda #<(bm_tabs + TABS_COLS * ROW_LINES)
    ldy #>(bm_tabs + TABS_COLS * ROW_LINES)
@first:
    sta scr_src
    sty scr_src + 1
    jsr row_start
    ldx #TABS_COLS
    jmp draw_strip

; draw_rule — a rule across row scr_row.  Clobbers A, X, Y.
draw_rule:
    ldx #0
    lda #RULE_LINE
    jsr row_line
    lda #WHITE
    jmp fill_line

; clear_row — clears row scr_row.  Clobbers A, X, Y.
clear_row:
    jsr row_start
    ldx #ROW_LINES
@line:
    lda #0
    jsr fill_line
    jsr next_line
    dex
    bne @line
    rts

; fill_line — fills the line at scr_ptr with A.  Clobbers Y.
fill_line:
    ldy #SCREEN_COLS
; fill_cols — Y columns of it.
fill_cols:
@byte:
    dey
    sta (scr_ptr), y
    bne @byte                   ; from the dey, which sta doesn't change
    rts

; next_line — moves down a line of the same row.  Clobbers A.
next_line:
    lda scr_ptr + 1
    clc
    adc #NEXT_LINE
    sta scr_ptr + 1
    rts

; row_start — moves to the start of row scr_row.  Clobbers A, X.
row_start:
    ldx #0
; row_at — moves to column X of row scr_row.  Clobbers A, X.
row_at:
    lda scr_row
    ; fall through

; ---------------------------------------------------------------------------
; scr_at
; Input: A = row, X = column
; Returns: scr_ptr -> the first of the row's lines
; Clobbers: A, X.  Keeps Y
; ---------------------------------------------------------------------------

scr_at:
    stx scr_tmp
    pha
    and #7
    lsr a
    ora #>SCREEN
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

; line_at — moves to column X of line A, of the screen's 192.  Clobbers A, X.  Keeps Y.
line_at:
    pha
    lsr a
    lsr a
    lsr a
    jsr scr_at
    pla
    and #7
    asl a
    asl a
    adc scr_ptr + 1             ; carry is clear
    sta scr_ptr + 1
    rts

.assert NEXT_LINE = 4, error, "line_at multiplies by 4"

; ---------------------------------------------------------------------------
; scr_put
; Input: A = ASCII character, or GLYPH_COPYRIGHT
; Clobbers: A.  Keeps X and Y
; ---------------------------------------------------------------------------

scr_put:
    sty scr_tmp
    stx scr_tmp + 1
    jsr glyph
    ldx #0
    ldy #0
@line:
    lda (scr_src), y
    sta (scr_ptr, x)
    lda scr_ptr + 1
    clc
    adc #NEXT_LINE
    sta scr_ptr + 1
    iny
    cpy #ROW_LINES
    bne @line
    sbc #ROW_LINES * NEXT_LINE  ; carry is set
    sta scr_ptr + 1
    inc scr_ptr
    ldx scr_tmp + 1
    ldy scr_tmp
    rts

; glyph — scr_src -> the character in A.  Clobbers A.  Keeps X, Y.
glyph:
    asl a                       ; at most $7F
    sta scr_src
    lda #0
    asl scr_src
    rol a
    asl scr_src
    rol a
    sta scr_src + 1
    lda scr_src
    adc #<(font - ' ' * 8)      ; carry is clear
    sta scr_src
    lda scr_src + 1
    adc #>(font - ' ' * 8)
    sta scr_src + 1
    rts

; draw_strip — draws a row of an image that is X columns wide from scr_src, where scr_ptr is.
; Returns scr_src -> its next row.  Clobbers A, X, Y.
draw_strip:
    stx line_cols
    ldx #ROW_LINES
@line:
    jsr copy_line
    jsr next_line
    dex
    bne @line
    rts

; copy_line — draws the next line_cols columns of an image.  Clobbers A, Y.
copy_line:
    ldy line_cols
    dey
@byte:
    lda (scr_src), y
    sta (scr_ptr), y
    dey
    bpl @byte
    lda scr_src
    clc
    adc line_cols
    sta scr_src
    bcc @out
    inc scr_src + 1
@out:
    rts

; row_line — moves to column X of line A of row scr_row.  Clobbers A, X.
row_line:
    sta line_y
    lda scr_row
    asl a
    asl a
    asl a
    ora line_y
    jmp line_at

; draw_underline — the line above the rule, under the current screen's tab.
draw_underline:
    ldy scr_which
    cpy #SCR_COUNT              ; a module's screen has no tab
    bcs no_tab
    ldx tab_cols, y
    lda #RULE_LINE - 1
    jsr row_line
    ldx scr_which
    ldy tab_widths, x
    lda tab_lasts, x            ; the column it ends in
    sta (scr_ptr), y
    lda #WHITE
    jmp fill_cols
no_tab:
    rts

; draw_images — the lines of the logo and the title on row scr_row.
draw_images:
    lda scr_row
    asl a
    asl a
    asl a
    sta line_y
@line:
    ldx #IMAGES - 1
@image:
    lda line_y
    sec
    sbc image_tops, x
    cmp image_lines, x
    bcs @next                   ; it isn't on this line
    stx image_now
    lda image_lo, x
    sta scr_src
    lda image_hi, x
    sta scr_src + 1
    lda image_widths, x
    sta line_cols
    lda image_cols, x
    tax
    lda line_y
    jsr line_at
    jsr copy_line
    ldx image_now
    lda scr_src
    sta image_lo, x
    lda scr_src + 1
    sta image_hi, x
@next:
    dex
    bpl @image
    inc line_y
    lda line_y
    and #ROW_LINES - 1
    bne @line
    rts

; ---------------------------------------------------------------------------
; draw_text
; Draws the text of row scr_row from scr_stream, and moves scr_stream to the next row's.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

draw_text:
    jsr stream_byte
    cmp #TEXT_END_ROW
    beq @out
    cmp #TEXT_RULE
    beq @rule
    tax
    jsr row_at
@char:
    jsr stream_byte
    beq draw_text
    jsr scr_put
    beq @char                   ; always taken.  It keeps Y, which is 0
@rule:
    jmp draw_rule               ; nothing else is on its row
@out:
    rts

; stream_byte — A = the next byte of scr_stream, and Z.  Clobbers Y.
stream_byte:
    ldy #0
    lda (scr_stream), y
    inc scr_stream
    bne @out
    inc scr_stream + 1
@out:
    cmp #0
    rts

; ---------------------------------------------------------------------------
; scr_state
; Input: A = STATE_
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

scr_state:
    sta state_drawn
    tax
    lda state_lo, x
    sta scr_src
    lda state_hi, x
    sta scr_src + 1
    lda #0
    jsr @row
    lda #1

; Clears row A of the state, and draws it.  It is right-aligned.
@row:
    pha
    ldx #STATE_COL
    jsr scr_at
    ldx #ROW_LINES
@clear:
    lda #0
    ldy #SCREEN_COLS - STATE_COL
    jsr fill_cols
    jsr next_line
    dex
    bne @clear
    ldy state_drawn
    ldx state_cols, y
    pla
    jsr scr_at
    ldy state_drawn
    lda #SCREEN_COLS
    sec
    sbc state_cols, y
    tax
    jmp draw_strip

; ---------------------------------------------------------------------------
.segment SCR_CODE_2
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; scr_space
; Returns: A = KEY_SPACE_CODE or KEY_RETURN_CODE if that is pressed, or 0 and Z set
; ---------------------------------------------------------------------------

scr_space:
    lda KBD
    bpl @held
    and #$7F
    cmp #KEY_SPACE_CODE
    beq @key
    cmp #KEY_RETURN_CODE
    beq @key
    lda #0
    beq @set                    ; always taken
@key:
    bit KBDSTRB
@set:
.ifdef CONFIG_A2_IIE
    sta space_down
@held:
    lda KBDSTRB                 ; bit 7 is 1 while any key is down
    bmi @same
    lda KBD
    bmi @same
    lda #0
    sta space_down
@same:
    lda space_down
    rts
.else
    cmp #0
    rts
@held:
    lda #0
    rts
.endif

; ---------------------------------------------------------------------------
; screen_block — BLOCK, for a module.
; Input: A = 0 not used, 1 done, 2 in progress or 3 failed.  X = 0 or 3 for the whole cell, 1 for its lower
;        half, or 2 for its upper half
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

screen_block:
    asl a
    asl a
    asl a
    adc #<shapes                ; carry is clear
    sta scr_src
    lda #0
    adc #>shapes
    sta scr_src + 1
    lda scr_ptr + 1
    pha
    clc
    adc block_down, x
    sta scr_ptr + 1
    lda block_after, x
    sta scr_tmp
    ldy block_first, x
    ldx #0
@line:
    lda (scr_src), y
    sta (scr_ptr, x)
    jsr next_line
    iny
    cpy scr_tmp
    bne @line
    pla
    sta scr_ptr + 1
    inc scr_ptr
    rts

; ---------------------------------------------------------------------------
; scr_machine
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

scr_machine:
    lda #ROW_PROCESSOR
    ldx #COL_VALUE
    jsr scr_at
    ldx #value_6502 - values
    lda #0
    .byte $1A                   ; INC A.  A 6502 does nothing for it
    beq @processor
    ldx #value_65c02 - values
@processor:
    jsr @value
    lda #ROW_PROCESSOR + 1
    ldx #COL_VALUE
    jsr scr_at
    ldx #value_ram - values
    lda ZP_MORE_RAM
    beq @value
    ldx #value_more_ram - values
@value:
    lda values, x
    beq @out
    jsr scr_put
    inx
    bne @value                  ; always taken
@out:
    rts

; ---------------------------------------------------------------------------
.segment DISP_BSS
; ---------------------------------------------------------------------------

rows_to_draw:   .res 1
state_drawn:    .res 1
image_lo:       .res IMAGES     ; its next line
image_hi:       .res IMAGES
image_now:      .res 1
lines_left:     .res 1
column:         .res 1
.ifdef CONFIG_A2_IIE
space_down:     .res 1
.endif
label_row:      .res 1

; ---------------------------------------------------------------------------
.segment SCR_DATA_1
; ---------------------------------------------------------------------------

thirds:
    .byte $00, $28, $50

tab_cols:
    .byte TAB_HOME, TAB_DRIVES, TAB_ABOUT
tab_widths:
    .byte TAB_HOME_COLS, TAB_DRIVES_COLS, TAB_ABOUT_COLS
tab_lasts:
    .byte TAB_HOME_LAST, TAB_DRIVES_LAST, TAB_ABOUT_LAST

.define STATES bm_not_connected, bm_connected, bm_error, bm_suspended
state_lo:
    .lobytes STATES
state_hi:
    .hibytes STATES
state_cols:
    .byte STATE_NOT_CONNECTED_COL, STATE_CONNECTED_COL, STATE_ERROR_COL, STATE_SUSPENDED_COL

.define IMAGE_LIST bm_logo, bm_title
images_lo:
    .lobytes IMAGE_LIST
images_hi:
    .hibytes IMAGE_LIST
image_tops:
    .byte LOGO_TOP, TITLE_TOP
image_lines:
    .byte LOGO_LINES, TITLE_LINES
image_cols:
    .byte LOGO_COL, TITLE_COL
image_widths:
    .byte LOGO_COLS, TITLE_COLS
.assert LOGO_TOP >= ROW_BODY * ROW_LINES .and TITLE_TOP >= ROW_BODY * ROW_LINES, error, "draw_images starts at ROW_BODY"

; ---------------------------------------------------------------------------
.segment SCR_TEXT_1
; ---------------------------------------------------------------------------

.define TEXTS text_home, text_drives, text_about, text_blank
texts_lo:
    .lobytes TEXTS
texts_hi:
    .hibytes TEXTS

text_home:
    .repeat 11 - ROW_BODY
    .byte TEXT_END_ROW
    .endrepeat
    .byte 18, "Disk Manager", 0, TEXT_END_ROW
    .byte TEXT_END_ROW, TEXT_END_ROW
    .byte 18, "onerom.org/u/dm", 0, TEXT_END_ROW
    .repeat ROW_RULE_STATUS - 15
    .byte TEXT_END_ROW
    .endrepeat

text_blank:                     ; a module's
    .res ROW_RULE_STATUS - ROW_RULE_TOP - 1, TEXT_END_ROW
text_foot:
    .byte 22, GLYPH_COPYRIGHT, " 2026 piers.rocks", 0, TEXT_END_ROW

; ---------------------------------------------------------------------------
.segment SCR_DATA_1
; ---------------------------------------------------------------------------

SCREENS_FONT

; ---------------------------------------------------------------------------
.segment SCR_PICTURES
; ---------------------------------------------------------------------------

SCREENS_HOME

; ---------------------------------------------------------------------------
.segment SCR_DATA_2
; ---------------------------------------------------------------------------

SCREENS_REST

; ---------------------------------------------------------------------------
.segment SCR_TEXT_2
; ---------------------------------------------------------------------------

text_drives:
    .byte TEXT_END_ROW, TEXT_END_ROW, TEXT_END_ROW, TEXT_END_ROW
    .byte TEXT_RULE
    .byte 0, "Floppy disk map:", 0, TEXT_END_ROW
    .byte TEXT_END_ROW, TEXT_END_ROW, TEXT_END_ROW, TEXT_END_ROW, TEXT_END_ROW
    .byte TEXT_RULE
    .byte 0, "Activity since reset:", 0, TEXT_END_ROW
    .byte 0, "Read", 0, COL_TOTAL, "0 KB", 0, TEXT_END_ROW
    .byte 0, "Written", 0, COL_TOTAL, "0 KB", 0, TEXT_END_ROW
    .byte 0, "Errors", 0, TEXT_END_ROW

.macro VALUE label, value
    .byte 0, label, 0, COL_VALUE, value, 0, TEXT_END_ROW
.endmacro

text_about:
.ifdef CONFIG_A2_IIE
    .byte 0
about_machine:                  ; plat.s changes it for a IIc
    .byte "Apple IIe:", 0, TEXT_END_ROW
.else
    .byte 0, "Apple II:", 0, TEXT_END_ROW
.endif
.ifdef CONFIG_DM_SLOTS
    VALUE "Processor", "6502"
    .byte 0, "RAM", 0, COL_VALUE + 3, "KB", 0, TEXT_END_ROW
.else
    .byte 0, "Processor", 0, TEXT_END_ROW
    .byte 0, "RAM", 0, TEXT_END_ROW
.endif
.if .defined(CONFIG_A2_IIC)
    VALUE "Image", "16 KB"
.elseif .defined(CONFIG_A2_IIE)
    VALUE "Image", "8 KB"
.else
    VALUE "Image", "2 KB"
.endif
    .byte TEXT_RULE
    .byte 0, "Versions:", 0, TEXT_END_ROW
    VALUE "Disk Manager ROM", APP_VERSION
    VALUE "Protocol", "1.0"
    .byte 0, "One ROM firmware", 0, TEXT_END_ROW
    .byte 0, "RBCP", 0, TEXT_END_ROW
    .byte TEXT_RULE
    .byte 0, "Errors since reset:", 0, TEXT_END_ROW
    .byte 0, "Bad frames", 0, TEXT_END_ROW
    .byte 0, "RBCP resets", 0, TEXT_END_ROW
    .byte TEXT_RULE
    .byte 0, "https://onerom.org/u/dm", 0, TEXT_END_ROW

; ---------------------------------------------------------------------------
.segment SCR_DATA_2
; ---------------------------------------------------------------------------

values:
value_6502:     .byte "6502", 0
value_65c02:    .byte "65C02", 0
.ifdef CONFIG_A2_IIE
value_ram:      .byte "64 KB", 0
value_more_ram: .byte "128 KB", 0
.else
value_ram:      .byte "48 KB", 0
value_more_ram: .byte "64 KB", 0
.endif

; The 8 lines of a track's shape, by COL_.  Nothing is one pixel wide, so a colour monitor
; displays it in white.
block_first:                    ; line
    .byte 0, 4, 0, 0
block_after:                    ; the line after the last
    .byte 8, 8, 4, 8
block_down:                     ; and what the first adds to an address's high byte
    .byte 0, 4 * NEXT_LINE, 0, 0
shapes:
    .byte $03, $03, $03, $03, $03, $03, $03, $03
    .byte $1F, $1F, $1F, $1F, $1F, $1F, $1F, $1F
    .byte $1F, $1F, $00, $00, $1F, $1F, $00, $00
    .byte $1B, $1B, $0E, $0E, $0E, $1B, $1B, $00
.ifdef CONFIG_DM_SLOTS
; In the order of ii/serve.s's vectors.
big_screen:
    .word scr_init, scr_begin, scr_step, scr_at, scr_put, scr_state, scr_space, scr_machine, screen_block
.endif
