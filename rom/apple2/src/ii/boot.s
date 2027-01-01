; boot.s — an Apple II disk manager's image 1
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; The back channel, the code here, which runs in place, and image 1's part of the disk
; manager, packed.  unpack.s is used again for the other images.  It is outside the command
; page, so it can run while the session is open.

    .include "dm_config.s"
    .include "rbcp_config.s"
    .include "a2_config.s"
    .include "plat_defs.s"
    .include "dm_build.inc"     ; DM_BUILD, DM_MAIN and DM_MAIN_LENGTH, from ../../tools/images.py

ZP_FROM         = CONFIG_IMAGE2_ZP_BASE + 0
ZP_TO           = CONFIG_IMAGE2_ZP_BASE + 2
ZP_LIMIT        = CONFIG_IMAGE2_ZP_BASE + 4
ZP_BITS         = CONFIG_IMAGE2_ZP_BASE + 6
ZP_NUMBER       = CONFIG_IMAGE2_ZP_BASE + 7
ZP_OFFSET       = CONFIG_IMAGE2_ZP_BASE + 8
ZP_BACK         = CONFIG_IMAGE2_ZP_BASE + 10
IMG2_LEFT       = CONFIG_IMAGE2_ZP_BASE + 12

RESET_BYTE      = CONFIG_RBCP_CMD_PAGE * $100 + $AA

.segment "BCH"

    .res CONFIG_RBCP_BCH_SIZE, $00

.segment "BOOT"

    .assert * = IMAGE_MARK, lderror, "IMAGE_MARK is where the mark is"
    .byte "ORDM"                ; the mark or-dm reboot looks for

UNPACK_PAGE     = 1

    .assert * = UNPACK_AT, lderror, "UNPACK_AT is where unpack is"
    .include "unpack.s"
    .assert get_byte = GET_BYTE_AT, lderror, "GET_BYTE_AT is where get_byte is"

; next_page — the page after the one being unpacked.  Image 1 is in one piece, so nothing has to
; be done for it.  images.s has the other.
next_page:
    jmp (ZP_NEXT_PAGE)

.segment "CARDS"

    .assert * = $FF58, lderror, "A card calls the RTS at $FF58.  See ../blocks.s"
    rts

boot_entry:
    sei
    cld
    ldx #$FF
    txs
    lda ROM_ON

    ; Leaves a session that was open when the machine was reset.  One ROM can be waiting for
    ; up to 9 more bytes of a command, then accepts RESET, which is two bytes.
    ldy #6
@reset:
    lda RESET_BYTE
    lda RESET_BYTE
    ldx #0
@pause:
    dex
    bne @pause
    dey
    bne @reset

    ldx #setup_length - 1
@setup:
    lda setup, x
    sta ZP_NEXT_PAGE, x
    dex
    bpl @setup
    jsr unpack
    jmp DM_MAIN

setup:
    .word unpack_out            ; ZP_NEXT_PAGE.  An RTS
    .dword DM_BUILD             ; CONFIG_IMAGE2_BUILD
    .word dm_packed             ; ZP_FROM
    .word DM_MAIN               ; ZP_TO
    .word DM_MAIN + DM_MAIN_LENGTH      ; ZP_LIMIT
setup_length    = * - setup
.assert ZP_NEXT_PAGE + 2 = CONFIG_IMAGE2_BUILD, error, "setup is copied in one piece"
.assert CONFIG_IMAGE2_BUILD + 4 = ZP_FROM, error, "setup is copied in one piece"

; Interrupts are masked, and nothing raises an NMI.
interrupt:
    rti

.segment "IMAGE"

dm_packed:
    .incbin "dm_packed.bin"

.segment "VECTORS"

    .word interrupt             ; $FFFA  NMI
    .word boot_entry            ; $FFFC  reset
    .word interrupt             ; $FFFE  IRQ and BRK
