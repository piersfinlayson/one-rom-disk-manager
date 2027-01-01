; plat.s — the C64 side of the drive test
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Reset entry, the vectors and the copy into RAM.  The image is a kernal, so
; the machine boots into it.  The code runs from RAM, as it does in a ROM that
; uses RBCP.

.import test_run
.import __CODE_LOAD__, __CODE_RUN__, __CODE_SIZE__
.import __RODATA_SIZE__

CPU_DDR         = $00
CPU_PORT        = $01
CPU_DDR_VAL     = %00101111
CPU_PORT_VAL    = %00100111

VIC_CTRL1       = $D011
VIC_CTRL2       = $D016
VIC_MEMSETUP    = $D018
VIC_CTRL1_VAL   = %00011011     ; screen on, 25 rows
VIC_CTRL2_VAL   = %00001000
VIC_MEMSETUP_VAL = %00010100    ; screen at $0400

CIA2_PRA        = $DD00
CIA2_DDRA       = $DD02
CIA2_DDRA_VAL   = %00000011
CIA2_PRA_VAL    = %00000011     ; bank 0

.segment "BOOT"

boot_entry:
    sei
    cld
    ldx #$FF
    txs
    lda #CPU_PORT_VAL
    sta CPU_PORT
    lda #CPU_DDR_VAL
    sta CPU_DDR
    lda #CIA2_PRA_VAL
    sta CIA2_PRA
    lda #CIA2_DDRA_VAL
    sta CIA2_DDRA
    lda #VIC_CTRL1_VAL
    sta VIC_CTRL1
    lda #VIC_CTRL2_VAL
    sta VIC_CTRL2
    lda #VIC_MEMSETUP_VAL
    sta VIC_MEMSETUP

    .include "copy.s"

nmi_irq_stub:
    rti

.segment "VECTORS"

    .word nmi_irq_stub
    .word boot_entry
    .word nmi_irq_stub
