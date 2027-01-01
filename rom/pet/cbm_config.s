; cbm_config.s — drive code configuration for the PET disk manager
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

CONFIG_CBM_ZP_BASE = $C0

; The drives are on IEEE-488.  A unit can have two, and none has a serial bus speed.
CONFIG_CBM_IEEE488 = 1

; dos_compare is for the drives in compare_drives, which are all on the serial bus.
CONFIG_CBM_NO_COMPARE = 1

; Image 3's segments, for ieee488.s, dos.s and dm_drives.s.
.define CONFIG_CBM_CODE "DRV_CODE"
.define CONFIG_CBM_DATA "DRV_DATA"
