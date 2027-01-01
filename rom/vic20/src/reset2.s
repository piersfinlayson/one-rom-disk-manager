; reset2.s — starts the VIC-20 again when a reset happens while another slot is served
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; This is in image 2's last page, which a module's slot has too.

    .include "dm_defs.s"
    .include "dm_module_defs.s"

VIA1_IER        = $911E
VIA2_IER        = $912E

.export reset2
.export nothing
.export last_page

; ---------------------------------------------------------------------------
.segment "RESET2"
; ---------------------------------------------------------------------------

last_page:

reset2:
    sei
    cld
    ldx #$FF
    txs
    lda #$7F
    sta VIA1_IER
    sta VIA2_IER

STUB            = $0200
.define START_IMAGE1 jmp ($FFFC)
    .include "dm_other_slot.s"

nothing:
    rti
