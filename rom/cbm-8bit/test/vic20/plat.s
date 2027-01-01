; plat.s — the VIC-20 side of the drive test
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Reset entry, the vectors and the copy into RAM.  The image is a kernal, so
; the machine boots into it.  The code runs from RAM, as it does in a ROM that
; uses RBCP.

.import test_run
.import __CODE_LOAD__, __CODE_RUN__, __CODE_SIZE__
.import __RODATA_SIZE__

VIA1_IER        = $911E
VIA2_IER        = $912E
VIA_IER_NONE    = $7F           ; clears every enable

.segment "BOOT"

boot_entry:
    sei
    cld
    ldx #$FF
    txs
    lda #VIA_IER_NONE           ; RESTORE is an interrupt from VIA1
    sta VIA1_IER
    sta VIA2_IER

    .include "copy.s"

nmi_irq_stub:
    rti

.segment "VECTORS"

    .word nmi_irq_stub
    .word boot_entry
    .word nmi_irq_stub
