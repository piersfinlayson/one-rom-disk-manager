; cbm_config.s — drive code configuration for the C64 disk manager
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

CONFIG_CBM_ZP_BASE = $C0

; The segments iec.s and dos.s go in.
.define CONFIG_CBM_CODE "ROMCODE"
.define CONFIG_CBM_DATA "ROMDATA"

; dos_compare isn't used.  A sector is read back and compared here.
CONFIG_CBM_NO_COMPARE = 1
