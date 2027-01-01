; boot.s — the PET disk manager's image 1
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Image 1 contains the command page, the back channel, this code and its part of the disk
; manager, packed.  This code runs in place, and also loads the other images.  One ROM serves
; image 1 until they are loaded.
;
; In the kernal's socket the reset vector starts it.  In $9000 and $A000 a SYS to the first
; byte does.  Nothing goes back to BASIC so all of the PET's RAM is free.

    .include "dm_defs.s"
    .include "dm_module_defs.s"
    .include "plat_defs.s"
    .include "rbcp_stage.s"
    .include "dm_build.inc"     ; from tools/images.py

RAM_START       = $0500
RAM_FIRST       = $10           ; the first page tested.  Every PET has it
RAM_LEAST       = $40           ; 16 KB
RAM_STEP        = 4

SCREEN_BASE     = $8000
SCREEN_COLUMNS  = 40
PCR_CAPITALS    = $0C           ; the character set without lower case

VIA_T1CL        = $E844
VIA_T1CH        = $E845
VIA_T1LL        = $E846
VIA_T2CL        = $E848
VIA_T2CH        = $E849
VIA_ACR         = $E84B
ACR_VAL         = %01000000     ; timer 1 runs continuously, timer 2 counts cycles

; MAX_DATA in sectors.  A client reads a disk fastest with a track in each request.  A PET
; without RAM for the first of these does a sector in each.
MAX_SECTORS     = 29            ; the longest track of an 8050

WRITE_FIELDS    = 16            ; the bytes before a WRITE's data in dm_buf

.segment "FILL"

    jmp boot_entry              ; the command page, so only this can be here
    .res $100 + CONFIG_RBCP_BCH_SIZE - 3, $00

.segment "BOOT"

signature:                      ; the start of the other images' too.  See plat_reboot
    .byte "ORDMIMG"

start:

    ; The first page that isn't RAM.  Tests a byte of each KB with its inverse and then itself.
    ldy #0
    sty ZP_TO
    lda #RAM_FIRST
@page:
    sta ZP_TO + 1
    ldx #2
@write:
    lda (ZP_TO), y
    eor #$FF
    sta (ZP_TO), y
    cmp (ZP_TO), y
    bne @end
    dex
    bne @write
    lda ZP_TO + 1
    adc #RAM_STEP - 1           ; carry is set
    bpl @page                   ; the screen is at $8000
    sta ZP_TO + 1
@end:
    lda ZP_TO + 1
    sta RAM_PAGES
    cmp #RAM_LEAST
    bcs @enough

    lda #' '
@clear:                         ; Y is 0
    sta SCREEN_BASE, y
    sta SCREEN_BASE + $100, y
    sta SCREEN_BASE + $200, y
    sta SCREEN_BASE + $300, y
    iny
    bne @clear
    lda #PIA_C2_HIGH            ; or the screen of a PET 2001 is blank
    sta PIA1_CRA
    lda #PCR_CAPITALS
    sta VIA_PCR
    ldx #message_length - 1
@message:
    lda message, x
    sta SCREEN_BASE + 12 * SCREEN_COLUMNS + (SCREEN_COLUMNS - message_length) / 2, x
    dex
    bpl @message
@stop:
    bmi @stop                   ; always taken

@enough:
    ldx #UNPACK_MAIN_LENGTH - 1
@main:
    lda unpack_main, x
    sta ZP_FROM, x
    dex
    bpl @main
    jsr unpack

    ldx #3
@build:
    lda build, x
    sta CONFIG_IMAGE2_BUILD, x
    dex
    bpl @build
    lda #0                      ; Y is 0
    sta image1_mark             ; recover uses it before plat_serve
@bss:
    sta BSS_START, y
    sta BSS_START + $100, y
    sta BSS_START + $200, y
    iny
    bne @bss
.assert BSS_END <= BSS_START + $300, error, "The variables are longer than the pages cleared"

    jmp setup

.segment "LOWCODE"              ; after the back channel, before the signature

UNPACK_PAGE     = 1
    .include "unpack.s"
.assert unpack = UNPACK_AT, error, "plat_defs.s has another address for unpack"

; next_page — unpack calls this after 256 bytes.  Image 1's own code is in one piece, so it does
; nothing for that.
next_page:
    php
    pha
    lda ZP_FROM + 1
    cmp #>RBCP_DATA_ADDR + 2
    bcs @same
    jmp next_page_ram
@same:
    pla
    plp
    rts

.segment "BOOT"

PIA1_CRA        = $E811
PIA_C2_HIGH     = $3C
VIA_PCR         = $E84C

unpack_main:                    ; ZP_FROM, ZP_TO and ZP_LIMIT
    .word dm_packed, RAM_START, RAM_START + DM_MAIN_LENGTH
UNPACK_MAIN_LENGTH = * - unpack_main

build:                          ; the other images' IH_BUILD
    .dword DM_BUILD

; In the screen codes of the character set that every PET has.
.define MESSAGE_TEXT "16 KB OF RAM REQUIRED"
message:
.repeat .strlen(MESSAGE_TEXT), i
    .if .strat(MESSAGE_TEXT, i) >= 'A'
    .byte .strat(MESSAGE_TEXT, i) - $40
    .else
    .byte .strat(MESSAGE_TEXT, i)
    .endif
.endrepeat
message_length  = * - message

.segment "IMAGE"

dm_packed:
    .incbin "dm_packed.bin"

.segment "LAST"                 ; last.s has a module's slot's, with these at the same addresses

interrupt:                      ; IRQs are masked and nothing in a PET raises an NMI
    rti
boot_entry:
    sei
    cld
    ldx #$FF
    txs
    jmp start

.segment "MARK"

    .byte 0, 0                  ; SLOT_MARK and SLOT_IMAGE1

.if CONFIG_SOCKET = $F0
.segment "VECTORS"

    .word interrupt             ; $FFFA  NMI
    .word boot_entry            ; $FFFC  reset
    .word interrupt             ; $FFFE  IRQ and BRK
.endif
