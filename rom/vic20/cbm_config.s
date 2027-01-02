; cbm_config.s — drive code configuration for the VIC-20 disk manager
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

CONFIG_CBM_ZP_BASE = $C0

; The segments iec.s and dos.s go in.
.define CONFIG_CBM_CODE "SLOTCODE"
.define CONFIG_CBM_DATA "SLOTDATA"

; dos_compare isn't used.
CONFIG_CBM_NO_COMPARE = 1

; Space's row, which KEY_LOOK in ../cbm-8bit/bus_defs.s reads, and dm_display.s's key_seen
CONFIG_KEY_PORT     = $912F
CONFIG_KEY_ROW      = %00000001
CONFIG_KEY_SEEN     = $2C
