; screen.s — draws the PET's screens, on 40 or 80 columns
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; ../../cbm-8bit/dm_display.s controls what is displayed, and documents the routines here.
;
; Every character is one the PET has, in its lower case set.  Text is ASCII until it is
; drawn.  80 columns has the same rows as 40, with a wider title and map.

    .include "screen_defs.s"
    .include "dm_config.s"
    .include "rbcp_config.s"
    .include "dm_module_defs.s"
    .include "plat_defs.s"

.importzp scr_which

; SCREEN_INDEX — X = scr_which, or SCR_COUNT for a module's screen
.macro SCREEN_INDEX
    ldx scr_which
    cpx #SCR_COUNT
    bcc :+
    ldx #SCR_COUNT
:
.endmacro
.import put_decimal

.export scr_init
.export scr_begin
.export scr_step
.export scr_at
.export scr_put
.export scr_state
.export scr_space
.export scr_machine
.export screen_block

SCREEN_BASE     = $8000
SCREEN_MIRROR   = $8400         ; the same memory, with 40 columns

PIA1_ROW        = $E810         ; the keyboard's row is bits 0 to 3
PIA1_KEYS       = $E812
VIA_PCR         = $E84C
PCR_LOWER       = $0E           ; the character set with lower case

; Space is on one row of the graphics keyboard and another of the business one.
KEY_ROW_BUSINESS = 8
KEY_ROW_GRAPHICS = 9
KEY_SPACE       = %00000100

; The first byte of BASIC's own ROM, which differs in each version
BASIC_ROM       = $C000
BASIC_IS_1      = $1D
BASIC_IS_2      = $40

SWAP_CASE       = $40           ; between a letter's two screen codes

; Screen codes
CH_SPACE        = $20
CH_RULE         = $40
CH_SHADE        = $66
CH_THIN         = $65
CH_BAR          = $EA
CH_BLOCK        = $A0
CH_STRIP        = $F9
CH_STRIP_THIN   = $64
CH_X            = $18
REVERSE         = $80
GLYPH_BLOCK     = $FF           ; CH_BLOCK, in text

; A text in a row is characters and then 0.  Before them can be a column under 32, or
; TEXT_CENTRE or TEXT_RIGHT with the length.  TEXT_END_ROW ends the row.  TEXT_RULE and
; TEXT_TITLE are each a row.
TEXT_END_ROW    = $FF
TEXT_RULE       = $FE
TEXT_TITLE      = $FD
TEXT_CENTRE     = $80
TEXT_RIGHT      = $C0

STATE_LENGTH    = 13
TITLE_BYTES     = 10            ; a row
ROW_TITLE       = 7

; ---------------------------------------------------------------------------
.segment DISP_CODE_1
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; scr_init
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

scr_init:
    lda #PCR_LOWER
    sta VIA_PCR
    ldx #40
    ldy #0
    sty SCREEN_BASE
    iny
    sty SCREEN_MIRROR
    dey
    lda SCREEN_BASE
    bne @set
    ldx #80
    ldy #MAP_WIDE
@set:
    stx scr_cols
    sty scr_wide
    ldx #0                      ; the character ROM of a PET with BASIC 1 has capitals
    lda BASIC_ROM               ; where the others have lower case
    cmp #BASIC_IS_1
    bne @case
    ldx #SWAP_CASE
@case:
    stx scr_case
    rts

; ---------------------------------------------------------------------------
; scr_begin
; Clobbers: A, X
; ---------------------------------------------------------------------------

scr_begin:
    lda #0
    sta scr_row
    SCREEN_INDEX
    lda texts_lo, x
    sta scr_stream
    lda texts_hi, x
    sta scr_stream + 1
    rts

; ---------------------------------------------------------------------------
; scr_step — draws a row.
; Returns: carry set once the screen is finished
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

scr_step:
    lda scr_row
    ldy #CH_SPACE
    jsr fill_row
    lda scr_row
    beq @tabs
    cmp #ROW_RULE_STATUS
    bne @text
    lda #<text_foot             ; the rest is the same on every screen
    sta scr_stream
    lda #>text_foot
    sta scr_stream + 1
@text:
    jsr draw_text
@next:
    inc scr_row
    lda scr_row
    cmp #SCREEN_ROWS
    rts

@tabs:
    ldx #tabs - texts
    jsr put_text
    SCREEN_INDEX
    ldy tab_cols, x
    lda tab_widths, x
    beq @next                   ; a module's screen has no tab
    tax
@reverse:
    lda SCREEN_BASE, y
    ora #REVERSE
    sta SCREEN_BASE, y
    iny
    dex
    bne @reverse
    beq @next                   ; always taken

; fill_row — fills row A with Y.  Returns scr_ptr -> the row.  Clobbers A, X, Y.
fill_row:
    ldx #0
    jsr scr_at
    tya
    ldy scr_cols
@cell:
    dey
    sta (scr_ptr), y
    bne @cell                   ; from the dey
    rts

; ---------------------------------------------------------------------------
; scr_at
; Input: A = row, X = column
; Returns: scr_ptr -> the cell
; Clobbers: A, X.  Keeps Y
; ---------------------------------------------------------------------------

scr_at:
    stx scr_tmp
at_column:                      ; the same with the column in scr_tmp
    sta scr_ptr                 ; 40 * row
    asl a
    asl a
    adc scr_ptr                 ; carry is clear, because it is at most 24 * 4
    asl a                       ; 10 * row, at most 240
    ldx #0
    stx scr_ptr + 1
    ldx #2
    bit scr_cols                ; 80 has bit 6 set, and 40 doesn't
    bvc @double
    inx
@double:
    asl a
    rol scr_ptr + 1
    dex
    bne @double
    adc scr_tmp                 ; carry is clear
    sta scr_ptr
    lda scr_ptr + 1
    adc #>SCREEN_BASE
    sta scr_ptr + 1
    rts

.assert <SCREEN_BASE = 0, error, "scr_at adds only the high byte"

; ---------------------------------------------------------------------------
; scr_put
; Input: A = ASCII character
; Clobbers: A.  Keeps X and Y
; ---------------------------------------------------------------------------

scr_put:
    cmp #'A'
    bcc put_code                ; digits and signs are the same in ASCII
    cmp #GLYPH_BLOCK
    beq @block
    cmp #'a'
    bcc @letter
    sbc #$60                    ; lower case is 1 to 26, and capitals are ASCII
@letter:
    eor scr_case
    jmp put_code
@block:
    lda #CH_BLOCK
; put_code — the same for the screen code in A.
put_code:
    sty scr_tmp
    ldy #0
    sta (scr_ptr), y
    ldy scr_tmp
    inc scr_ptr
    bne @out
    inc scr_ptr + 1
@out:
    rts

; put_text — draws the text at offset X of texts, which ends in 0.  Clobbers A, X.
put_text:
    lda texts, x
    beq @out
    jsr scr_put
    inx
    bne put_text                ; always taken
@out:
    rts

; ---------------------------------------------------------------------------
; draw_text
; Draws the text of row scr_row from scr_stream, and moves scr_stream to the next row's.
; scr_ptr -> the row's start.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

draw_text:
    jsr stream_byte
    cmp #TEXT_TITLE
    bcc @column
    beq draw_title
    cmp #TEXT_RULE
    bne @out                    ; TEXT_END_ROW
    ldy #CH_RULE
    lda scr_row
    jmp fill_row
@column:
    cmp #TEXT_CENTRE
    bcs @length
    cmp #' '
    bcs @first
    tax
    bcc @at                     ; always taken
@length:
    tax
    and #$3F                    ; the length
    sta scr_tmp
    lda scr_cols
    sec
    sbc scr_tmp
    cpx #TEXT_RIGHT
    bcs @got
    lsr a
@got:
    tax
@at:
    lda scr_row
    jsr scr_at
@char:
    jsr stream_byte
@first:
    cmp #0
    beq draw_text
    jsr scr_put
    jmp @char
@out:
    rts

; stream_byte — A = the next byte of scr_stream.  Clobbers Y.
stream_byte:
    ldy #0
    lda (scr_stream), y
    inc scr_stream
    bne @out
    inc scr_stream + 1
@out:
    rts

; ---------------------------------------------------------------------------
; draw_title
; Draws row scr_row of the title.  With 80 columns each character is drawn as two, so a pixel is
; a whole column wide.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

draw_title:
    lda scr_cols                ; the title is half the screen's width
    lsr a
    lsr a
    tax
    lda scr_row
    jsr scr_at
    lda scr_row
    sec
    sbc #ROW_TITLE
    asl a
    sta scr_src
    asl a
    asl a
    adc scr_src                 ; carry is clear
    tax
    lda #TITLE_BYTES
    sta scr_src
@byte:
    lda title, x
    lsr a
    lsr a
    lsr a
    lsr a
    jsr title_char
    lda title, x
    jsr title_char
    inx
    dec scr_src
    bne @byte
    rts

; title_char — draws the character in the low four bits of A.  Clobbers A, Y.
title_char:
    and #$0F
    tay
    bit scr_cols                ; 80 has bit 6 set, and 40 doesn't
    bvc @draw
    pha
    jsr @half
    pla
    lsr a                       ; the right half
@half:
    and #%0101                  ; its left pixels, which are copied to the right ones
    sta scr_tmp
    asl a
    ora scr_tmp
    tay
@draw:
    lda quarters, y
    jmp put_code

; ---------------------------------------------------------------------------
; scr_state
; Input: A = STATE_
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

scr_state:
    pha
    lda scr_cols
    sec
    sbc #STATE_LENGTH
    tax
    lda #0
    jsr scr_at
    pla
    tax
    lda state_texts, x
    tax
    bmi @late
    jmp put_text
@late:
    and #$7F
    tax
    jmp put_late

; ---------------------------------------------------------------------------
.segment DISP_CODE_2
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; scr_space
; Return is in another row on each of the two keyboards, and is a key on the other that has no harm.
; Returns: A = KEY_SPACE_CODE or KEY_RETURN_CODE if that is pressed, or 0 and Z set
; Clobbers: X
; ---------------------------------------------------------------------------

scr_space:
    ldx #KEYS - 3
@next:
    lda keys, x
    sta PIA1_ROW
    lda PIA1_KEYS
    and keys + 1, x
    beq @pressed
    dex
    dex
    dex
    bpl @next
    lda #0
    rts
@pressed:
    lda keys + 2, x
    rts
keys:                           ; a row, a key's bit and its code
    .byte 6, %00100000, KEY_RETURN_CODE
    .byte 3, %00010000, KEY_RETURN_CODE
    .byte KEY_ROW_GRAPHICS, KEY_SPACE, KEY_SPACE_CODE
    .byte KEY_ROW_BUSINESS, KEY_SPACE, KEY_SPACE_CODE
KEYS            = * - keys

; ---------------------------------------------------------------------------
; screen_block — BLOCK, for a module.
; Input: A = 0 not used, 1 done, 2 in progress or 3 failed.  X = 0 for the whole cell, 1 for its lower
;        half, 2 for its upper half, or 3 for the whole cell without the gap on its right
; Clobbers: A, X
; ---------------------------------------------------------------------------

screen_block:
    cpx #1                      ; 4 * X, and A
    bcc @got
    adc #3                      ; carry is set
    dex
    bpl screen_block            ; always taken
@got:
    tax
    lda blocks, x
    jmp put_code

; ---------------------------------------------------------------------------
; scr_machine
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

scr_machine:
    lda #ROW_BASIC
    jsr at_value
    ldx #basic_1 - late_texts
    lda BASIC_ROM
    cmp #BASIC_IS_1
    beq @basic
    ldx #basic_2 - late_texts
    cmp #BASIC_IS_2
    beq @basic
    ldx #basic_4 - late_texts
@basic:
    jsr put_late
    lda #ROW_BASIC + 1
    jsr at_value
    lda scr_cols
    jsr put_decimal
    ldx #columns - late_texts
    jsr put_late
    lda #ROW_BASIC + 2
    jsr at_value
    lda RAM_PAGES
    lsr a
    lsr a
    jsr put_decimal
    ldx #kilobytes - late_texts
    ; fall through

put_late:
    lda late_texts, x
    beq @out
    jsr scr_put
    inx
    bne put_late                ; always taken
@out:
    rts

at_value:
    ldx #COL_VALUE
    jmp scr_at

; ---------------------------------------------------------------------------
.segment DISP_DATA_1
; ---------------------------------------------------------------------------

.segment DISP_DATA_2
blocks:                         ; the whole cell, its lower half, its upper half, and without the gap
    .byte CH_THIN, CH_BAR, CH_SHADE, CH_X
    .byte CH_STRIP_THIN, $62, $68, CH_X
    .byte CH_STRIP_THIN, CH_STRIP, CH_SHADE, CH_X
    .byte CH_THIN, CH_BLOCK, CH_SHADE, CH_X
late_texts:                     ; put_late's
state_open:         .byte "  ", GLYPH_BLOCK, " Connected", 0
state_suspended:    .byte "    Suspended", 0
basic_1:            .byte "1.0", 0
basic_2:            .byte "2.0", 0
basic_4:            .byte "4.0", 0
columns:            .byte " columns", 0
kilobytes:          .byte " KB", 0
.segment DISP_DATA_1

; put_text's offsets are from texts.
texts:
tabs:               .byte " Home   Drives   About", 0
state_closed:       .byte "Not connected", 0
state_error:        .byte "        Error", 0
.assert * - texts < 256, error, "put_text has one byte for an offset"

state_texts:
    .byte state_closed - texts, $80 | (state_open - late_texts), state_error - texts, $80 | (state_suspended - late_texts)

tab_cols:
    .byte 0, 7, 16, 0
tab_widths:
    .byte 6, 8, 7, 0

; "One ROM" in 20 characters by 3, two to a byte.  A character is two pixels by two: bit 0 is the
; top left, bit 1 the top right, bit 2 the bottom left and bit 3 the bottom right.
title:
    .byte $EB, $40, $00, $00, $00, $A7, $D8, $7D, $AD, $8F
    .byte $FA, $5F, $B4, $EB, $40, $AD, $7A, $5F, $A7, $7F
    .byte $BE, $1F, $A5, $BD, $40, $A7, $D2, $D7, $A5, $0F

; The character for each value of the four bits
quarters:
    .byte $20, $7E, $7C, $E2, $7B, $61, $FF, $EC, $6C, $7F, $E1, $FB, $62, $FC, $FE, $A0

.define TEXTS text_home, text_drives, text_about, text_blank
texts_lo:
    .lobytes TEXTS
texts_hi:
    .hibytes TEXTS

text_home:
    .byte TEXT_RULE
    .byte TEXT_END_ROW, TEXT_END_ROW, TEXT_END_ROW, TEXT_END_ROW, TEXT_END_ROW
    .byte TEXT_TITLE, TEXT_TITLE, TEXT_TITLE
    .byte TEXT_END_ROW
    .byte TEXT_CENTRE | 12, "Disk Manager", 0, TEXT_END_ROW
    .byte TEXT_END_ROW, TEXT_END_ROW
    .byte TEXT_CENTRE | 15, "onerom.org/u/dm", 0, TEXT_END_ROW
    .byte TEXT_END_ROW, TEXT_END_ROW, TEXT_END_ROW, TEXT_END_ROW, TEXT_END_ROW

text_blank:                     ; a module's
    .byte TEXT_RULE
    .res ROW_RULE_STATUS - ROW_RULE_TOP - 1, TEXT_END_ROW
text_foot:                      ; from ROW_RULE_STATUS
    .byte TEXT_RULE, TEXT_END_ROW, TEXT_END_ROW, TEXT_RULE
    .byte TEXT_RIGHT | 20, "(c) 2026 piers.rocks", 0, TEXT_END_ROW

; ---------------------------------------------------------------------------
.segment DISP_DATA_2
; ---------------------------------------------------------------------------

text_drives:
    .byte TEXT_RULE
    .byte TEXT_END_ROW, TEXT_END_ROW, TEXT_END_ROW, TEXT_END_ROW
    .byte TEXT_RULE
    .byte "Floppy disk map:", 0, TEXT_END_ROW
    .byte TEXT_END_ROW, TEXT_END_ROW, TEXT_END_ROW, TEXT_END_ROW, TEXT_END_ROW, TEXT_END_ROW, TEXT_END_ROW
    .byte TEXT_RULE
    .byte "Activity since reset:", 0, TEXT_END_ROW
    .byte "Read", 0, COL_TOTAL, "0 KB", 0, TEXT_END_ROW
    .byte "Written", 0, COL_TOTAL, "0 KB", 0, TEXT_END_ROW
    .byte "Errors", 0, TEXT_END_ROW

.macro VALUE label, value
    .byte label, 0, COL_VALUE, value, 0, TEXT_END_ROW
.endmacro

text_about:
    .byte TEXT_RULE
    .byte "Commodore PET:", 0, TEXT_END_ROW
    .byte "BASIC", 0, TEXT_END_ROW
    .byte "Screen", 0, TEXT_END_ROW
    .byte "RAM", 0, TEXT_END_ROW
.if SOCKET = $F0
    VALUE "Socket", "Kernal"
.elseif SOCKET = $90
    VALUE "Socket", "$9000"
.else
    VALUE "Socket", "$A000"
.endif
    VALUE "Image", "4 KB"
    .byte TEXT_RULE
    .byte "Versions:", 0, TEXT_END_ROW
    VALUE "Disk Manager ROM", "0.1.0"
    VALUE "Protocol", "1.0"
    .byte "One ROM firmware", 0, TEXT_END_ROW
    .byte "RBCP", 0, TEXT_END_ROW
    .byte TEXT_RULE
    .byte "Errors since reset:", 0, TEXT_END_ROW
    .byte "Bad frames", 0, TEXT_END_ROW
    .byte "RBCP resets", 0, TEXT_END_ROW
    .byte TEXT_RULE
    .byte "https://onerom.org/u/dm", 0, TEXT_END_ROW
