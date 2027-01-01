; a2_config.s — drive code configuration for the Apple II disk manager
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

; For ../../cbm-8bit/dm_display.s
.ifndef CONFIG_APPLE2            ; screen_defs.s and drv_defs.s both include this
CONFIG_APPLE2       = 1

CONFIG_A2_ZP_BASE   = $C0       ; to $EF
CONFIG_A2_ZP_2      = $54       ; four more bytes

; The segments the drive code and the display's code go in.  ../tools/images.py has what each image has.
.define CONFIG_A2_DRV_CODE   "S3_CODE"
.define CONFIG_A2_DRV_DATA   "S3_DATA"
.define CONFIG_A2_DISK_CODE  "S4_CODE"
.define CONFIG_A2_DISK_DATA  "S4_DATA"
.define CONFIG_A2_BLOCK_CODE "S8_CODE"
.define CONFIG_A2_BLOCK_DATA "S8_DATA"
.define CONFIG_A2_BLOCK_BSS  "BIGBSS"

.define DISP_CODE_1 "S5_CODE"
.define DISP_DATA_1 "S5_DATA"
.define DISP_CODE_2 "S6_CODE"
.define DISP_DATA_2 "S6_DATA"
.define DISP_BSS "BSS"
.define DISP_CODE_RBCP "S6_CODE"

.define SCR_CODE_1 "S7_CODE"
.define SCR_DATA_1 "S7_DATA"
.define SCR_TEXT_1 "S5_DATA"
.define SCR_PICTURES "S8_DATA"
.define SCR_CODE_2 "S7_CODE"
.define SCR_DATA_2 "S7_DATA"
.define SCR_TEXT_2 "S5_DATA"

; Addresses and sizes for 48, 32 and 16 KB of RAM.  ../src/ii/link.s describes it.
;
;   SIX, TWO    A track's bytes from the disk: 16 pages, and 16.  With 16 KB, one sector's
;   BUFFER_END  The page after dm_buf
;   SECTORS     The sectors of a READ or a WRITE that fit in dm_buf
;   MOVED       The pages that the variables and dm_buf are moved by
.define CONFIG_A2_SIXES     $B0, $40, $3A
.define CONFIG_A2_TWOS      $A0, $50, $3B
.define CONFIG_A2_BUFFER_ENDS $72, $72, $3A
.define CONFIG_A2_SECTORS   16, 16, 1
.define CONFIG_A2_MOVED     $00, $00, $D7
CONFIG_A2_MAX_SECTORS = 16

; A page for disk.s's tables.
CONFIG_A2_TABLES    = $03
.endif
