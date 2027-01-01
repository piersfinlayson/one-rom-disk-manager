; cbm_config.s — drive code configuration for the drive test
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; The test masks interrupts on entry and never calls the kernal, so the whole
; of zero page is free.

CONFIG_CBM_ZP_BASE = $C0

; The segments iec.s and dos.s go in.
.define CONFIG_CBM_CODE "CODE"
.define CONFIG_CBM_DATA "RODATA"
