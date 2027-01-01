; dm_config.s — protocol configuration for the Apple IIe disk manager
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

; The version the image is published as.
.define APP_VERSION "0.1.0"

CONFIG_DM_ZP_BASE       = $A0

; Where dm_image2.s looks for image 2 before One ROM's slots.  A IIe has BASIC there, which isn't
; image 2.  See ../../6502/dm_image2.s.
CONFIG_IMAGE2_BASE_HI   = $D0

; Zero page for loading it, 20 bytes, and the build boot.s puts in 4 more.
CONFIG_IMAGE2_ZP_BASE   = $88
CONFIG_IMAGE2_BUILD     = $9C

; A tick is a frame of the video, 16.7 ms on an NTSC machine and 20 ms on a PAL one.  See
; ../src/plat.s.
CONFIG_DM_TICK_MS       = 17
CONFIG_DM_TICK_MASK_HI  = $FF

CONFIG_DM_MAX_COUNT     = 64

; 1KB for the CRC-32 tables.  See ../../6502/dm_crc.s.
CONFIG_DM_CRC_TABLES    = $3C00

; A page for the bytes of a request that is sent again.  See ../../6502/dm_frame.s.
CONFIG_DM_SPARE_PAGE    = $3B00

; The drives don't have a DOS.
CONFIG_DM_NO_DOS        = 1

; What modules have.  See ../../6502/dm_module_defs.s.  The RAM is after image 1's code.
CONFIG_DRV_OPERATIONS   = %11111        ; read, write, write the same, compare, format
CONFIG_MODULE_PAGE      = $29
CONFIG_MODULE_PAGES     = $3A - CONFIG_MODULE_PAGE
CONFIG_MODULE_ZP        = $62
CONFIG_MODULE_ZP_SIZE   = $1E
CONFIG_MODULE_CALL_ZP   = $58
CONFIG_MODULE_LOAD_ZP   = CONFIG_IMAGE2_ZP_BASE
WAIT_AT                 = $60           ; see ../src/drives.s.  Two bytes
.macro MODULE_AREAS
    AREA AREA_RAM, CONFIG_MODULE_PAGE * $100, (CONFIG_MODULE_PAGES) * $100
    AREA AREA_ZERO_PAGE, CONFIG_MODULE_ZP, CONFIG_MODULE_ZP_SIZE
    AREA AREA_RAM, $9800, $0800
.endmacro
.macro MODULE_RAM
.endmacro

; Where dm_module.s's parts go, and what the image's start-up code runs
.define MODULE_START_AT     plat_start
.define MODULE_TABLE        .segment "CODE"
.define MODULE_REQUESTS     .segment "ROMCODE"
.define MODULE_EVENTS       .segment "ROMCODE"
.define MODULE_LOADER       .segment "ROMCODE"
.define MODULE_SCREEN       .segment "ROMCODE"
.define MODULE_VARIABLES    .bss
.define MODULE_VARIABLES_2  .bss
