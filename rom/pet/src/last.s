; last.s — the last page of a slot that a module runs from, up to SLOT_MARK
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; The module loader writes this to the slot.  It starts the PET again after a reset or a SYS while that slot is
; served.  boot.s has image 1's.

    .include "dm_defs.s"
    .include "dm_module_defs.s"
    .include "plat_defs.s"

.export last_page

.segment "DRV_DATA"

last_page:
    .org CONFIG_ROM_BASE_HI * $100 + CONFIG_ROM_SIZE - $100
    rti
    sei
    cld
    ldx #$FF
    txs
STUB            = $0200
.define START_IMAGE1 jmp CONFIG_ROM_BASE_HI * $100
    .include "dm_other_slot.s"
.export last_page_length
last_page_length = * - last_page
