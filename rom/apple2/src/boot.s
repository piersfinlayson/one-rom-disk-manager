; boot.s — an Apple IIe disk manager's ROM image 1
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; The command page and the back channel, the reset code, the vectors and this image's
; part of the disk manager, which is packed.  ../../6502/tools/pack.py describes the packed
; form.  The 16KB image is image 2, and then this.
;
; The disk manager runs from RAM.  The command page is a page of the image, so a
; program fetching its instructions from the image could send command bytes.

    .include "rbcp_config.s"
    .include "dm_config.s"
    .include "a2_config.s"
    .include "plat_defs.s"
    .include "dm_build.inc"     ; DM_BUILD and DM_MAIN_LENGTH, from ../../6502/tools/image2.py

RAM_START       = $0800

; unpack.s's zero page
ZP_FROM         = $88
ZP_TO           = $8A
ZP_LIMIT        = $8C
ZP_BITS         = $8E
ZP_NUMBER       = $8F
ZP_OFFSET       = $90
ZP_BACK         = $92

; ===========================================================================
; FILL segment — the command page, then the back channel
; ===========================================================================

.segment "FILL"

    .res $100 + CONFIG_RBCP_BCH_SIZE, $00

; ===========================================================================
; BOOT segment
; ===========================================================================

.segment "BOOT"

    .byte "ORDM"                ; the mark or-dm reboot looks for

; ---------------------------------------------------------------------------
; boot_entry — the reset vector's target.
; Interrupts are masked here and never unmasked.
; ---------------------------------------------------------------------------

boot_entry:
    sei
    cld
    ldx #$FF
    txs
    ldx #14                     ; main memory, the cards' ROMs, 40 columns
@switch:
    sta IIE_SWITCHES, x
    dex
    dex
    bpl @switch
    lda ROM_ON
.ifdef CONFIG_A2_IIC
    sta INTERNAL_ROM            ; image 2 is there

    ; A IIc Plus, or a Zip Chip, runs at 1 MHz after this.  The drives and RBCP require it.
    lda #$5A
    ldy #4
@unlock:
    sta SPEED
    dey
    bne @unlock
    lda #$08
    sta SPEED
.endif

    ; An 80 column card has 1 KB, which is at every address, or 64 KB.
    inx
    inx                         ; to 0
    stx ZP_MORE_RAM
    sta RAMRD_AUX
    sta RAMWRT_AUX
    lda #$EE
    sta RAM_START
    sta RAM_START + $400
    asl RAM_START + $400
    asl a
    cmp RAM_START + $400
    bne @main
    cmp RAM_START
    beq @main
    inc ZP_MORE_RAM
@main:
    sta RAMRD_AUX - 1
    sta RAMWRT_AUX - 1

    lda #' ' | $80              ; a blank screen until the display is drawn
@clear:
    sta TEXT_PAGE, x
    sta TEXT_PAGE + $100, x
    sta TEXT_PAGE + $200, x
    sta TEXT_PAGE + $300, x
    inx
    bne @clear
    lda PAGE_1
    lda TEXT_ON

    ldx #3
@build:                         ; dm_image2.s requires image 2 to have the same
    lda build, x
    sta CONFIG_IMAGE2_BUILD, x
    dex
    bpl @build

    ldx #setup_length - 1
@setup:
    lda setup, x
    sta ZP_FROM, x
    dex
    bpl @setup
    jsr unpack
    jmp RAM_START

    .include "unpack.s"

setup:
    .word dm_packed             ; ZP_FROM
    .word RAM_START             ; ZP_TO
    .word RAM_START + DM_MAIN_LENGTH    ; ZP_LIMIT
setup_length    = * - setup

build:
    .dword DM_BUILD

; Nothing raises an NMI.
nmi_irq_stub:
    rti

.segment "VECTORS"

    .word nmi_irq_stub          ; $FFFA-$FFFB  NMI
    .word boot_entry            ; $FFFC-$FFFD  RESET
    .word nmi_irq_stub          ; $FFFE-$FFFF  IRQ/BRK

.segment "IMAGE"

dm_packed:
    .incbin "dm_packed.bin"
