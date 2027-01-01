; early.s — starts the disk manager on a II or II+, and its screen until the others are loaded
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Everything is in capitals, because a II and II+ have no lower case.

    .include "dm_defs.s"
    .include "a2_config.s"
    .include "plat_defs.s"

.import dm_run
.import dm_link
.import image_fault
.import __BSS_RUN__, __BSS_SIZE__
.import __STATUS_RUN__, __STATUS_SIZE__, __FIXED_SIZE__

.export early_start
.export early_link
.export str_number               ; for ../../tools/images.py

TITLE_AT        = TEXT_PAGE + 2 * $80 + 40         ; row 10
LINK_AT         = TEXT_PAGE + 4 * $80 + 40         ; row 12
TEXT_COLS       = 40

; ---------------------------------------------------------------------------
.segment "S1_FIRST"
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; early_start — boot.s jumps to it, the first byte.
; ---------------------------------------------------------------------------

early_start:
    sta TEXT_ON
    sta PAGE_1
    ldx #0
    stx ZP_CLOCK
    stx ZP_CLOCK + 1
    stx ZP_MORE_RAM
    lda #' ' | $80
@clear:
    sta TEXT_PAGE, x
    sta TEXT_PAGE + $100, x
    sta TEXT_PAGE + $200, x
    sta TEXT_PAGE + $300, x
    inx
    bne @clear
    ldx #title_length - 1
@title:
    lda title, x
    sta TITLE_AT, x
    dex
    bpl @title

    ; How much RAM there is, from the last page of each size.  A byte is changed twice, so it keeps
    ; its value.
    ldy #0
    sty DM_PTR
    ldx #2
@size:                          ; from the smallest, so ZP_RAM ends as the largest
    lda last_pages, x
    sta DM_PTR + 1
    lda (DM_PTR), y             ; Y is 0
    eor #$FF
    sta (DM_PTR), y
    cmp (DM_PTR), y
    bne @sized
    eor #$FF
    sta (DM_PTR), y
    cmp (DM_PTR), y
    bne @sized
    stx ZP_RAM
    lda moved, x
    sta ZP_MOVED
    dex
    bpl @size
@sized:
    inx
    cpx #3
    bcs @little

    ldx #<(__STATUS_SIZE__ + __FIXED_SIZE__)
    lda #0
@status:
    sta __STATUS_RUN__ - 1, x
    dex
    bne @status

    ; Clears BSS and whole pages past it, which are dm_buf.
    lda #>__BSS_RUN__
    clc
    adc ZP_MOVED
    sta DM_PTR + 1
    ldx #>(__BSS_SIZE__ + 255 + 255)
    lda #0
    ldy #<__BSS_RUN__
@variables:
    sta (DM_PTR), y
    iny
    bne @variables
    inc DM_PTR + 1
    dex
    bne @variables
    jmp dm_run
@little:
    ldx #STR_RAM
    jsr put_text
@stop:
    jmp @stop

; ---------------------------------------------------------------------------
.segment "S1_CODE"
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; early_link
; Displays dm_link, which is LINK_OPENING, LINK_NO_DEVICE or LINK_NO_IMAGE2 here, and for
; LINK_NO_IMAGE2 which image it is.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

early_link:
    ldx dm_link
    cpx #LINK_NO_IMAGE2
    bne put_text
    lda image_fault
    bmi @version
    sec
    sbc #'2' - STR_ORDINAL
    tax
    jsr put_text                ; X = the column after it
    ldy #str_missing - texts
    bne put_more                ; always taken
@version:
    sta str_number              ; which has bit 7 set
    ldx #STR_VERSION
    ; fall through

; put_text — clears the row and displays the string X in it.  Returns X = the column after it.
; Clobbers A, Y.
put_text:
    ldy #TEXT_COLS - 1
    lda #' ' | $80
@clear:
    sta LINK_AT, y
    dey
    bpl @clear
    iny
@string:
    dex
    bmi put_more
@skip:
    lda texts, y
    iny
    asl a                       ; a string's last character has bit 7 clear
    bcs @skip
    bcc @string                 ; always taken

; put_more — displays the string at offset Y in texts, from column X + 1.
put_more:
@char:
    inx
    lda texts, y
    php
    ora #$80
    sta LINK_AT, x
    iny
    plp
    bmi @char
    rts

; TEXT — a string in capitals, with bit 7 set in all but the last character
.macro TEXT s
.repeat .strlen(s), i
    .if .strat(s, i) >= 'a' .and .strat(s, i) <= 'z'
        .byte (.strat(s, i) - $20) | (i < .strlen(s) - 1) * $80
    .else
        .byte .strat(s, i) | (i < .strlen(s) - 1) * $80
    .endif
.endrepeat
.endmacro

title:
.define TITLE_TEXT "One ROM Disk Manager"
.repeat .strlen(TITLE_TEXT), i
    .if .strat(TITLE_TEXT, i) >= 'a'
        .byte .strat(TITLE_TEXT, i) - $20 | $80
    .else
        .byte .strat(TITLE_TEXT, i) | $80
    .endif
.endrepeat
title_length    = * - title

last_pages:                     ; by ZP_RAM
    .byte $BF, $7F, $3F
moved:
    .byte CONFIG_A2_MOVED

; ---------------------------------------------------------------------------
.segment "S1_TEXT"              ; the last in image 1's part
; ---------------------------------------------------------------------------

texts:                          ; the first two are for LINK_OPENING and LINK_NO_DEVICE
    TEXT "Opening the RBCP session"
    TEXT "One ROM not found"
STR_RAM         = 2
    TEXT "16 KB of RAM required"
STR_VERSION     = 3
    .repeat 13, i
        .byte .strat("DISK MANAGER ", i) | $80
    .endrepeat
str_number:
    .byte '2' | $80
    TEXT "/8: wrong version"
str_missing:
    TEXT " Disk Manager ROM image not found"
STR_ORDINAL     = 5
    TEXT "Second"

; ---------------------------------------------------------------------------
.segment "S0_TEXT"              ; follows it in RAM, once image 2 has been found
; ---------------------------------------------------------------------------

    TEXT "Third"
    TEXT "Fourth"
    TEXT "Fifth"
    TEXT "Sixth"
    TEXT "Seventh"
    TEXT "Eighth"
.assert * - texts < 256, lderror, "put_text's offset is one byte"
