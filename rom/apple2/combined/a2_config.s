; a2_config.s — drive code configuration for the Apple II disk manager's 16KB image
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

; For ../../cbm-8bit/dm_display.s
.ifndef CONFIG_APPLE2            ; screen_defs.s and drv_defs.s both include this
CONFIG_APPLE2       = 1
CONFIG_A2_IIE       = 1         ; a IIe's own switches and memory
CONFIG_A2_IIC       = 1         ; or a IIc, which plat.s looks for
CONFIG_A2_COUNTED   = 1         ; the clock doesn't use the video.  See ../src/plat.s

CONFIG_A2_ZP_BASE   = $C0       ; to $EF
CONFIG_A2_ZP_2      = $54       ; four more bytes

; The segments the drive code goes in.
.define CONFIG_A2_DRV_CODE   "IMG2CODE"
.define CONFIG_A2_DRV_DATA   "IMG2DATA"
.define CONFIG_A2_DISK_CODE  "IMG2CODE"
.define CONFIG_A2_DISK_DATA  "IMG2DATA"
.define CONFIG_A2_BLOCK_CODE "ROMCODE"
.define CONFIG_A2_BLOCK_DATA "ROMDATA"
.define CONFIG_A2_BLOCK_BSS  "BSS"

; The segments the display's code goes in.  The first two in each work before image 2 has been
; loaded.
.define DISP_CODE_1 "ROMCODE"
.define DISP_DATA_1 "ROMDATA"
.define DISP_CODE_2 "IMG2CODE"
.define DISP_DATA_2 "IMG2DATA"
.define DISP_BSS "BSS"
.define DISP_CODE_RBCP "IMG2CODE"

.define SCR_CODE_1 "ROMCODE"
.define SCR_DATA_1 "ROMDATA"
.define SCR_TEXT_1 "ROMDATA"
.define SCR_PICTURES "ROMDATA"
.define SCR_CODE_2 "IMG2CODE"
.define SCR_DATA_2 "IMG2DATA"
.define SCR_TEXT_2 "IMG2DATA"

; A track's bytes from the disk: 16 pages, and 16.  See ../src/disk.s.
CONFIG_A2_SIX       = $B0
CONFIG_A2_TWO       = $A0

; A page for disk.s's tables.
CONFIG_A2_TABLES    = $3A

; The page after dm_buf, and the sectors it has room for.  Modules have the pages up to $9FFF.
CONFIG_A2_BUFFER_END = $98
CONFIG_A2_MAX_SECTORS = 16
.endif
