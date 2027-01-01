; cbm_config.s — drive code configuration for the VIC-20 disk manager
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

CONFIG_CBM_ZP_BASE = $C0

; The segments iec.s and dos.s go in.
.define CONFIG_CBM_CODE "SLOTCODE"
.define CONFIG_CBM_DATA "SLOTDATA"

; dos_compare isn't used.
CONFIG_CBM_NO_COMPARE = 1
