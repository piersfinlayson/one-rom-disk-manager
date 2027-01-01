; boot.s — the C64 disk manager's ROM image
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; The command page and the back channel, the reset code, the vectors and this image's
; part of the disk manager, which is packed.  ../6502/tools/pack.py describes the packed
; form.  The combined image has image 2 as its BASIC half.
;
; The disk manager runs from RAM.  The command page is a page of the image, so a
; program fetching its instructions from the image could send command bytes.

    .include "rbcp_config.s"
    .include "dm_config.s"
    .include "dm_build.inc"     ; DM_BUILD and DM_MAIN_LENGTH, from tools/image2.py

RAM_START       = $0500

CPU_DDR         = $00
CPU_PORT        = $01
CPU_DDR_VAL     = %00101111
CPU_PORT_VAL    = %00100111     ; the ROMs and I/O visible, cassette motor off

VIC_CTRL1       = $D011
VIC_CTRL2       = $D016
VIC_MEMSETUP    = $D018
VIC_BORDER      = $D020
VIC_BACKGROUND  = $D021

VIC_CTRL1_OFF   = %00001011
VIC_CTRL2_VAL   = %00001000     ; 40 columns
VIC_MEMSETUP_VAL = %00010110    ; screen at $0400, the lower case characters
COL_BLACK       = 0

CIA1_ICR        = $DC0D
CIA2_PRA        = $DD00
CIA2_DDRA       = $DD02
CIA2_ICR        = $DD0D

CIA_ICR_NONE    = $7F           ; disables every interrupt
CIA2_DDRA_VAL   = %00000011
CIA2_PRA_VAL    = %00000011     ; VIC-II bank 0

; unpack.s's zero page
ZP_FROM         = $80
ZP_TO           = $82
ZP_LIMIT        = $84
ZP_BITS         = $86
ZP_NUMBER       = $87
ZP_OFFSET       = $88
ZP_BACK         = $8A

; ===========================================================================
; FILL segment — the command page, then the back channel
; ===========================================================================

.segment "FILL"

    .res $100 + CONFIG_RBCP_BCH_SIZE, $00

.ifdef COMBINED
.segment "IMAGE2"
    .incbin "image2.bin", $100 + CONFIG_RBCP_BCH_SIZE

; Image 2's bytes for the back channel's place.  See ../6502/dm_image2.s.
.segment "CONTINUED"
    .incbin "image2.bin", $100, CONFIG_RBCP_BCH_SIZE
.endif

; ===========================================================================
; BOOT segment
; ===========================================================================

.segment "BOOT"

; ---------------------------------------------------------------------------
; boot_entry — the reset vector's target.
; Interrupts are masked here and never unmasked.
; ---------------------------------------------------------------------------

boot_entry:
    sei
    cld
    ldx #$FF
    txs
    lda #CPU_PORT_VAL
    sta CPU_PORT
    lda #CPU_DDR_VAL
    sta CPU_DDR
    lda #CIA_ICR_NONE
    sta CIA1_ICR
    sta CIA2_ICR
    lda #CIA2_PRA_VAL
    sta CIA2_PRA
    lda #CIA2_DDRA_VAL
    sta CIA2_DDRA
    lda #VIC_CTRL1_OFF          ; until the display is drawn
    sta VIC_CTRL1
    lda #VIC_CTRL2_VAL
    sta VIC_CTRL2
    lda #VIC_MEMSETUP_VAL
    sta VIC_MEMSETUP
    lda #COL_BLACK
    sta VIC_BORDER
    sta VIC_BACKGROUND

    ldx #3
@build:                         ; dm_image2.s requires image 2 to have the same
    lda build, x
    sta CONFIG_IMAGE2_BUILD, x
    dex
    bpl @build

    lda #<dm_packed
    sta ZP_FROM
    lda #>dm_packed
    sta ZP_FROM + 1
    lda #<RAM_START
    sta ZP_TO
    lda #>RAM_START
    sta ZP_TO + 1
    lda #<DM_RAM_END
    sta ZP_LIMIT
    lda #>DM_RAM_END
    sta ZP_LIMIT + 1
    jsr unpack
    jmp RAM_START

    .include "unpack.s"

build:
    .dword DM_BUILD

; RESTORE raises an NMI, which can't be masked.
nmi_irq_stub:
    rti

.segment "VECTORS"

    .word nmi_irq_stub          ; $FFFA-$FFFB  NMI
    .word boot_entry            ; $FFFC-$FFFD  RESET
    .word nmi_irq_stub          ; $FFFE-$FFFF  IRQ/BRK

.segment "IMAGE"

dm_packed:
    .incbin "dm_packed.bin"
DM_RAM_END = RAM_START + DM_MAIN_LENGTH
