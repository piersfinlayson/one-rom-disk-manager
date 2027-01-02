; screen.s — draws the C64's screens
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; ../../cbm-8bit/dm_display.s selects what is displayed, and lists the routines here.
;
; The screen is a bitmap.  Text is in the C64's own characters, which are copied from its
; character ROM as they are drawn.  tools/screens.py makes the rest, and the ring around
; the logo is eight sprites.
;
; The VIC-II's bank is $C000-$FFFF.  The bitmap is in the RAM under the image at $E000,
; which the VIC-II reads.  Everything here runs with CPU_PORT_DRAW in the processor's port,
; which plat.s sets.

    .include "screen_defs.s"
    .include "dm_config.s"
    .include "rbcp_config.s"
    .include "dm_module_defs.s"
    .include "screens.inc"

.importzp scr_which
; frame — X = scr_which, or the frame for a module's screen
.macro FRAME
    jsr frame
.endmacro
.importzp scr_colour
.import put_string
.import plat_ring

.export scr_init
.export scr_begin
.export scr_step
.export scr_at
.export scr_put
.export scr_state
.export scr_space
.export screen_put
.export screen_block
.export scr_sid
.export scr_machine

SPRITES         = $C800
MATRIX          = $CC00
SPRITE_POINTERS = MATRIX + $3F8
BITMAP          = $E000
BANK            = $C000
CHARACTERS      = $D800         ; the set with lower case, in the character ROM

VIC_SPRITE_XY   = $D000
VIC_SPRITE_XMSB = $D010
VIC_SPRITE_YEXP = $D017
VIC_MEMSETUP    = $D018
VIC_SPRITE_BACK = $D01B
VIC_SPRITE_MULTI = $D01C
VIC_SPRITE_XEXP = $D01D
VIC_SPRITE_COL  = $D027
VIC_MEMSETUP_VAL = (MATRIX - BANK) / $400 << 4 | (BITMAP - BANK) / $400
SPRITE_X_0      = 24            ; a sprite's position for the screen's first pixel
SPRITE_Y_0      = 50

NMI_VECTOR      = $FFFA

CIA1_PRA        = $DC00
CIA1_PRB        = $DC01
CIA1_DDRA       = $DC02
CIA1_DDRB       = $DC03
CIA2_PRA        = $DD00
CIA2_BANK_BITS  = %00000011     ; both clear for the bank at $C000
KEY_COLUMN      = %01111111     ; Space's column and row
KEY_ROW         = %00010000
RETURN_COLUMN   = %11111110
RETURN_ROW      = %00000010

SID_FREQ_LO     = $D40E         ; voice 3
SID_FREQ_HI     = $D40F
SID_CONTROL     = $D412
SID_OSC         = $D41B
VIC_RASTER      = $D012

COL_YELLOW      = $70
COL_RULE        = $B0           ; dark grey

ROW_RULE_TOP    = 2
ROW_BODY        = 3             ; the rows that are different on each screen
ROW_RULE_STATUS = 20

RULE_LINE       = 3             ; the rule is this line of its row's 8
RULE_BITS       = $FF

; In a screen's text, in place of a column
TEXT_RULE       = $FE
TEXT_END_ROW    = $FF

GLYPH_COPYRIGHT = $7F

; ---------------------------------------------------------------------------
.segment DISP_CODE_1
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; scr_init
; Leaves CPU_PORT_DRAW in the processor's port.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

scr_init:
    lda #<nothing               ; RESTORE's vector while the ROMs are switched out
    sta NMI_VECTOR
    lda #>nothing
    sta NMI_VECTOR + 1
    ; With a 16 KB cartridge, CPU_PORT_CHARS has the RAM in place of the character ROM, so the
    ; characters are copied to the RAM at the same address.
    lda #CPU_PORT_COPY
    sta CPU_PORT
    ldx #0
@characters:
.repeat 4, N
    lda CHARACTERS + N * $100, x
    sta CHARACTERS + N * $100, x
.endrepeat
    inx
    bne @characters
    lda #CPU_PORT_DRAW
    sta CPU_PORT
    lda #SCREEN_ROWS
    sta rows_to_draw
@sprite_data:
    lda bm_ring, x
    sta SPRITES, x
    lda bm_ring + $100, x
    sta SPRITES + $100, x
    inx
    bne @sprite_data
    stx VIC_SPRITE_XMSB
    stx VIC_SPRITE_XEXP
    stx VIC_SPRITE_YEXP
    stx VIC_SPRITE_MULTI
    stx VIC_SPRITE_BACK
    stx CIA1_DDRB
    dex
    stx CIA1_DDRA
    ldx #7
@sprite:
    txa
    clc
    adc #(SPRITES - BANK) / 64
    sta SPRITE_POINTERS, x
    lda #COL_YELLOW >> 4
    sta VIC_SPRITE_COL, x
    txa
    asl a
    tay
    txa                         ; two across and four down
    lsr a
    tax
    lda ring_y, x
    sta VIC_SPRITE_XY + 1, y
    lda #SPRITE_X_0 + RING_X
    bcc @left
    adc #24 - 1                 ; carry is set
@left:
    sta VIC_SPRITE_XY, y
    tya
    lsr a
    tax
    dex
    bpl @sprite

    lda CIA2_PRA                ; the serial bus uses the other bits
    and #<~CIA2_BANK_BITS
    sta CIA2_PRA
    lda #VIC_MEMSETUP_VAL
    sta VIC_MEMSETUP
    rts

nothing:
    rti

; ---------------------------------------------------------------------------
; scr_begin
; Clobbers: A
; ---------------------------------------------------------------------------

scr_begin:
    lda #0
    sta scr_row
    sta images_due
    jmp plat_ring

; ---------------------------------------------------------------------------
; scr_step
; Clears a row and draws what doesn't change on it.  Home's images are drawn after the
; rest of their rows.
; Returns: carry set after the last row
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

scr_step:
    lda images_due
    beq @row
    dec images_due
    jsr draw_images
    jmp @next
@row:
    jsr clear_row
    lda scr_row
    cmp #ROW_RULE_TOP
    bcs @body
    jsr draw_tabs
    jmp @next
@body:
    bne @text
    jsr draw_rule
    jsr draw_underline
    FRAME
    jsr start_text
    jmp @next
@text:
    ldx #TEXT_FOOT
    cmp #ROW_RULE_STATUS
    bne @draw
    jsr start_text
@draw:
    jsr draw_text
    .assert SCR_HOME = 0, error, "scr_step uses 0 for Home"
    lda scr_which
    bne @next
    inc images_due              ; draw_images is a step of its own
    clc
    rts

@next:
    inc scr_row
    lda scr_row
    cmp rows_to_draw
    bcc @out
    ldx #ROW_RULE_STATUS        ; the rows from there are the same on every screen
    stx rows_to_draw
    ldx scr_which
    bne @finished
    lda #$FF                    ; the ring
    jsr plat_ring
@finished:
    sec
@out:
    rts

frame:
    ldx scr_which
    cpx #SCR_COUNT
    bcc @out
    ldx #SCR_COUNT
@out:
    rts

; start_text — scr_stream -> text X, a screen's or TEXT_FOOT.  Clobbers A.
start_text:
    lda texts_lo, x
    sta scr_stream
    lda texts_hi, x
    sta scr_stream + 1
    rts

; clear_row — clears row scr_row.  Clobbers A, X, Y.
clear_row:
    jsr row_start
    ldy #SCREEN_COLS
    lda #0
    jsr fill_cells              ; black for the background
    ldx #SCREEN_COLS
    tay
@cell:
.repeat 8
    sta (scr_ptr), y
    iny
.endrepeat
    bne @same_page
    inc scr_ptr + 1
@same_page:
    dex
    bne @cell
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
; Returns: scr_ptr -> the bitmap, scr_ptr2 -> the colour matrix
; Clobbers: A, X.  Keeps Y
; ---------------------------------------------------------------------------

scr_at:
    stx scr_tmp
    sta scr_ptr                 ; the row's first cell is 40 * row
    asl a
    asl a
    adc scr_ptr                 ; carry is clear, because it is at most 24 * 4
    asl a                       ; 10 * row, at most 240
    ldx #0
    stx scr_ptr + 1
    asl a
    rol scr_ptr + 1
    asl a
    rol scr_ptr + 1
    adc scr_tmp                 ; carry is clear
    sta scr_ptr
    sta scr_ptr2
    lda scr_ptr + 1
    adc #0
    sta scr_ptr + 1
    adc #>MATRIX                ; carry is clear
    sta scr_ptr2 + 1
    ldx #3
@eight:
    asl scr_ptr
    rol scr_ptr + 1
    dex
    bne @eight
    lda scr_ptr + 1
    clc
    adc #>BITMAP
    sta scr_ptr + 1
    rts

.assert <MATRIX = 0 .and <BITMAP = 0, error, "scr_at adds only the high bytes"

; ---------------------------------------------------------------------------
; scr_put
; Input: A = ASCII character, or GLYPH_COPYRIGHT, and scr_colour
; Clobbers: A.  Keeps X and Y
; ---------------------------------------------------------------------------

scr_put:
    sty scr_tmp
    cmp #GLYPH_COPYRIGHT
    bne @character
    ldy #7
@copy:
    lda copyright, y
    sta (scr_ptr), y
    dey
    bpl @copy
    bmi @colour                 ; always taken
@character:
    cmp #'a'
    bcc @code
    sbc #$60                    ; lower case is 1 to 26, and capitals are ASCII
@code:
    ldy #>CHARACTERS >> 3
    sty scr_src + 1
    asl a
    rol scr_src + 1
    asl a
    rol scr_src + 1
    asl a
    rol scr_src + 1
    sta scr_src
    lda #CPU_PORT_CHARS
    sta CPU_PORT
    ldy #7
.repeat 8
    lda (scr_src), y
    sta (scr_ptr), y
    dey
.endrepeat
    lda #CPU_PORT_DRAW
    sta CPU_PORT
@colour:
    iny                         ; to 0
    lda scr_colour
    sta (scr_ptr2), y
    ldy scr_tmp
    ; fall through

; next_cell — moves to the next column.  Clobbers A.
next_cell:
    lda scr_ptr
    clc
    adc #8
    sta scr_ptr
    bcc @matrix
    inc scr_ptr + 1
@matrix:
    inc scr_ptr2
    bne @out
    inc scr_ptr2 + 1
@out:
    rts

.assert <CHARACTERS = 0 .and (>CHARACTERS & 7) = 0, error, "scr_put shifts the high byte"

; ---------------------------------------------------------------------------
; draw_picture
; Draws row scr_row of the screen's part of a picture, if it has that row.
; Input: X = PIC_
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

draw_picture:
    lda scr_row
    sec
    sbc pic_row, x
    bcc @out
    asl a
    asl a
    asl a
    cmp pic_lines, x
    bcs @out
    adc pic_lo, x
    sta scr_src
    lda pic_hi, x
    adc #0
    sta scr_src + 1
    lda pic_colour, x
    sta scr_colour
    lda pic_lines, x            ; from a cell to the one on its right
    sta scr_tmp + 1
    lda pic_cols, x
    pha
    lda pic_col, x
    tax
    jsr row_at
    pla
    tax
@cell:
    ldy #7
@line:
    lda (scr_src), y
    sta (scr_ptr), y
    dey
    bpl @line
    iny
    lda scr_colour
    sta (scr_ptr2), y
    lda scr_src
    clc
    adc scr_tmp + 1
    sta scr_src
    bcc @same_page
    inc scr_src + 1
@same_page:
    jsr next_cell
    dex
    bne @cell
@out:
    rts

; draw_tabs — row scr_row, 0 or 1, of the tabs, with the current screen's in yellow.  The
; state is drawn after the screen.
draw_tabs:
    ldx #PIC_TABS
    jsr draw_picture
    ; fall through

; tab_cells — makes the cells of row scr_row by the current screen's tab yellow, and moves
; to the first.  Clobbers A, X, Y.
tab_cells:
    jsr frame
    txa
    tay
    ldx tab_cols, y
    jsr row_at
    lda #COL_YELLOW
    sta scr_colour
    FRAME
    ldy tab_widths, x
    ; fall through

; colour_cells — sets Y cells from scr_ptr2 to scr_colour.  Clobbers A, Y.
colour_cells:
    lda scr_colour
fill_cells:
@cell:
    dey
    sta (scr_ptr2), y
    bne @cell                   ; from the dey, which sta doesn't change
    rts

; draw_rule — a rule across row scr_row.  Clobbers A, X, Y.
draw_rule:
    jsr row_start
    lda #COL_RULE
    sta scr_colour
    ldy #SCREEN_COLS
    jsr colour_cells
    ldx #SCREEN_COLS
    ; fall through

; rule_cells — draws the rule in X cells from scr_ptr.  Clobbers A, X, Y.
rule_cells:
    ldy #RULE_LINE
rule_cell:
    lda #RULE_BITS
    sta (scr_ptr), y
    jsr next_cell
    dex
    bne rule_cell
    rts

; draw_underline — the thicker yellow rule under the current screen's tab.
draw_underline:
    jsr tab_cells
    jsr frame
    ldy tab_widths, x
    tya
    tax
    ldy #RULE_LINE - 1
    bne rule_cell               ; always taken

; draw_images — row scr_row of the logo and the title.
draw_images:
    ldx #PIC_TITLE
    jsr draw_picture
    ldx #PIC_LOGO
    jsr draw_picture
    lda scr_row                 ; its colours, a column at a time
    sec
    sbc #LOGO_ROW
    cmp #LOGO_ROWS
    bcs @out
    tay
    jsr row_start
    tya
    tax
    ldy #0
@colour:
    lda bm_logo_colours, x
    sta (scr_ptr2), y
    txa
    clc
    adc #LOGO_ROWS
    tax
    iny
    cpy #LOGO_COLS
    bne @colour
@out:
    rts

.assert LOGO_COLS * LOGO_ROWS < 256, error, "draw_images has one byte for an offset"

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
    jsr stream_byte
    sta scr_colour
@char:
    jsr stream_byte
    beq draw_text
    jsr scr_put
    jmp @char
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
    lda scr_row
    pha
    lda #STATE_ROWS - 1
    sta scr_row
@row:
    ldx state_drawn             ; the first PIC_s are the STATE_s
    jsr draw_picture
    dec scr_row
    bpl @row
    pla
    sta scr_row
    rts

; ---------------------------------------------------------------------------
.segment DISP_CODE_2
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; scr_space
; Returns: A = KEY_SPACE_CODE or KEY_RETURN_CODE if that is pressed, or 0 and Z set
; Clobbers: X
; ---------------------------------------------------------------------------

scr_space:
    lda #KEY_COLUMN
    ldx #KEY_SPACE_CODE
    sta CIA1_PRA
    lda CIA1_PRB
    and #KEY_ROW
    beq @key
    lda #RETURN_COLUMN
    ldx #KEY_RETURN_CODE
    sta CIA1_PRA
    lda CIA1_PRB
    and #RETURN_ROW
    beq @key
    ldx #0
@key:
    lda #KEY_COLUMN             ; for KEY_LOOK
    sta CIA1_PRA
    txa
    rts

; ---------------------------------------------------------------------------
; screen_put — PUT, for a module.  scr_put leaves the ROMs switched out, which it draws with.
; ---------------------------------------------------------------------------

screen_put:
    jsr scr_put
roms:
    lda #CPU_PORT_ROMS
    sta CPU_PORT
    rts

; ---------------------------------------------------------------------------
; screen_block — BLOCK, for a module.
; Input: A = 0 not used, 1 done, 2 in progress or 3 failed.  X = 0 for the whole cell, 1 for its lower
;        half, 2 for its upper half, or 3 for the whole cell without the gap on its right
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

screen_block:
    tay
    lda #CPU_PORT_DRAW
    sta CPU_PORT
    lda block_colours, y
    pha
    ldy block_last, x
@line:
    lda block_bits, x
    sta (scr_ptr), y
    dey
    tya
    cmp block_before, x
    bne @line
    ldy #0
    pla
    sta (scr_ptr2), y
    jsr next_cell
    jmp roms

; ---------------------------------------------------------------------------
; scr_sid
; Voice 3 starts at the highest frequency from a reset oscillator.  A 6581's sawtooth is
; an odd number then, and an 8580's an even one.  This waits for a line below the picture,
; because the VIC-II takes cycles on some lines of it.
; Returns: sid_6581 = 1 for a 6581, or 0
; Clobbers: A
; ---------------------------------------------------------------------------

scr_sid:
    lda #$FF
@line:
    cmp VIC_RASTER
    bne @line
    sta SID_CONTROL
    sta SID_FREQ_LO
    sta SID_FREQ_HI
    lda #$20
    sta SID_CONTROL
    lda SID_OSC
    lsr a
    lda #0
    sta SID_CONTROL
    rol a
    sta sid_6581
    rts

; ---------------------------------------------------------------------------
; scr_machine
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

scr_machine:
    lda #COL_TEXT
    sta scr_colour
    lda #ROW_VIDEO
    ldx #COL_VALUE
    jsr scr_at
    ldx #0
    lda ZP_PAL
    bne @video
    ldx #value_ntsc - values
@video:
    jsr @value
    lda #ROW_VIDEO + 1
    ldx #COL_VALUE
    jsr scr_at
    ldx #value_6581 - values
    lda sid_6581
    bne @value
    ldx #value_8580 - values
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

block_height:   .res 1          ; rows left
block_row:      .res 1
block_col:      .res 1
images_due:     .res 1
rows_to_draw:   .res 1
state_drawn:    .res 1
sid_6581:       .res 1

; ---------------------------------------------------------------------------
.segment DISP_DATA_1
; ---------------------------------------------------------------------------

ring_y:
    .byte SPRITE_Y_0 + RING_Y, SPRITE_Y_0 + RING_Y + 21, SPRITE_Y_0 + RING_Y + 42, SPRITE_Y_0 + RING_Y + 63

tab_cols:
    .byte TAB_HOME, TAB_DRIVES, TAB_ABOUT
    .byte 0                     ; a module's screen has no tab
tab_widths:
    .byte TAB_HOME_COLS, TAB_DRIVES_COLS, TAB_ABOUT_COLS
    .byte 0

; The pictures: where each is, the lines in a column of it, its first row and column, its
; columns and its colour.  The logo's cells have colours of their own.
.define PICTURES bm_not_connected, bm_connected, bm_error, bm_suspended, bm_tabs, bm_logo, bm_title
STATE_ROWS      = 2
STATE_COLS      = SCREEN_COLS - STATE_COL
PIC_TABS        = 4
PIC_LOGO        = 5
PIC_TITLE       = 6
pic_lo:
    .lobytes PICTURES
pic_hi:
    .hibytes PICTURES
pic_lines:
    .byte STATE_ROWS * 8, STATE_ROWS * 8, STATE_ROWS * 8, STATE_ROWS * 8, 2 * 8, LOGO_ROWS * 8, TITLE_ROWS * 8
pic_row:
    .byte 0, 0, 0, 0, 0, LOGO_ROW, TITLE_ROW
pic_col:
    .byte STATE_COL, STATE_COL, STATE_COL, STATE_COL, 0, 0, TITLE_COL
pic_cols:
    .byte STATE_COLS, STATE_COLS, STATE_COLS, STATE_COLS, TABS_COLS, LOGO_COLS, TITLE_COLS
pic_colour:
    .byte $C0, COL_OK, COL_ERROR, COL_SUSPENDED, COL_LABEL, 0, COL_YELLOW
.assert STATE_CLOSED = 0 && STATE_OPEN = 1 && STATE_ERROR = 2 && STATE_SUSPENDED = 3, error, "PICTURES has the states in another order"

copyright:
    .byte $3C, $42, $99, $A1, $A1, $99, $42, $3C

TEXT_FOOT       = SCR_COUNT + 1
.define TEXTS text_home, text_drives, text_about, text_blank, text_foot
texts_lo:
    .lobytes TEXTS
texts_hi:
    .hibytes TEXTS
text_blank:
    .res ROW_RULE_STATUS - ROW_BODY, TEXT_END_ROW

text_home:
    .repeat 12 - ROW_BODY
    .byte TEXT_END_ROW
    .endrepeat
    .byte 17, COL_LABEL, "Disk Manager", 0, TEXT_END_ROW
    .byte TEXT_END_ROW, TEXT_END_ROW
    .byte 17, COL_YELLOW, "onerom.org/u/dm", 0, TEXT_END_ROW
    .repeat ROW_RULE_STATUS - 16
    .byte TEXT_END_ROW
    .endrepeat

; From ROW_RULE_STATUS
text_foot:
    .byte TEXT_RULE
    .byte TEXT_END_ROW, TEXT_END_ROW
    .byte TEXT_RULE
    .byte 22, COL_LABEL, GLYPH_COPYRIGHT, " 2026 piers.rocks", 0, TEXT_END_ROW

SCREENS_HOME

; ---------------------------------------------------------------------------
.segment DISP_DATA_2
; ---------------------------------------------------------------------------

SCREENS_REST

text_drives:
    .byte 0, COL_YELLOW, "8", 0, TEXT_END_ROW
    .byte 0, COL_YELLOW, "9", 0, TEXT_END_ROW
    .byte 0, COL_YELLOW, "10", 0, TEXT_END_ROW
    .byte 0, COL_YELLOW, "11", 0, TEXT_END_ROW
    .byte TEXT_RULE
    .byte 0, COL_TEXT, "Floppy disk map:", 0, TEXT_END_ROW
    .byte TEXT_END_ROW, TEXT_END_ROW, TEXT_END_ROW, TEXT_END_ROW, TEXT_END_ROW, TEXT_END_ROW
    .byte TEXT_RULE
    .byte 0, COL_TEXT, "Activity since reset:", 0, TEXT_END_ROW
    .byte 0, COL_LABEL, "Read", 0, COL_TOTAL, COL_TEXT, "0 KB", 0, TEXT_END_ROW
    .byte 0, COL_LABEL, "Written", 0, COL_TOTAL, COL_TEXT, "0 KB", 0, TEXT_END_ROW
    .byte 0, COL_LABEL, "Errors", 0, TEXT_END_ROW

.macro VALUE label, value
    .byte 0, COL_LABEL, label, 0, COL_VALUE, COL_TEXT, value, 0, TEXT_END_ROW
.endmacro

text_about:
    .byte 0, COL_TEXT, "Commodore 64:", 0, TEXT_END_ROW
    .byte 0, COL_LABEL, "Video", 0, TEXT_END_ROW
    .byte 0, COL_LABEL, "SID", 0, TEXT_END_ROW
    VALUE "RAM", "64 KB"
.if CONFIG_ROM_SIZE > $2000
    VALUE "Image", "16 KB"
.else
    VALUE "Image", "8 KB"
.endif
    .byte TEXT_RULE
    .byte 0, COL_TEXT, "Versions:", 0, TEXT_END_ROW
    VALUE "Disk Manager ROM", APP_VERSION
    VALUE "Protocol", "1.0"
    .byte 0, COL_LABEL, "One ROM firmware", 0, TEXT_END_ROW
    .byte 0, COL_LABEL, "RBCP", 0, TEXT_END_ROW
    .byte TEXT_RULE
    .byte 0, COL_TEXT, "Errors since reset:", 0, TEXT_END_ROW
    .byte 0, COL_LABEL, "Bad frames", 0, TEXT_END_ROW
    .byte 0, COL_LABEL, "RBCP resets", 0, TEXT_END_ROW
    .byte TEXT_RULE
    .byte 0, COL_YELLOW, "https://onerom.org/u/dm", 0, TEXT_END_ROW

block_colours:
    .byte COL_TRACK, COL_TRACK_DONE, COL_TRACK_NOW, COL_ERROR
block_last:                     ; the last line
    .byte 7, 7, 3, 7
block_before:                   ; the line before the first
    .byte $FF, 3, $FF, $FF
block_bits:
    .byte %01111110, %01111110, %01111110, %01111111

values:
value_pal:      .byte "PAL", 0
value_ntsc:     .byte "NTSC", 0
value_6581:     .byte "6581", 0
value_8580:     .byte "8580", 0

