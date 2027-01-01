; dm_config.s — protocol configuration for the Apple II disk manager
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

; The version the images are published as.
.define APP_VERSION "0.1.0"

CONFIG_DM_ZP_BASE       = $A0
ZP_RAM                  = $9E   ; 0 for 48 KB of RAM or more, 1 for 32 KB, 2 for 16 KB
RAM_16                  = 2

; The images the disk manager is in.  Image 1 has only the code that loads the others.  See ../src/ii/link.s.
CONFIG_DM_SLOTS         = 8

; Zero page for loading the other images, 20 bytes, and before it the build, 4 bytes, which boot.s
; puts there.
CONFIG_IMAGE2_ZP_BASE   = $8A
CONFIG_IMAGE2_BUILD     = $86

; An Apple II has no clock.  A tick is TICK_PARTS RBCP commands of about 1 ms each, and the drive
; code adds the time it waits.  See ../src/ii/plat.s.
CONFIG_DM_TICK_MS       = 16
CONFIG_DM_TICK_MASK_HI  = $FF

CONFIG_DM_MAX_COUNT     = 64

; 1KB for the CRC-32 tables.  See ../../6502/dm_crc.s.
CONFIG_DM_CRC_TABLES    = $3C00

; A page for the bytes of a request that is sent again.  See ../../6502/dm_frame.s.
CONFIG_DM_SPARE_PAGE    = $0200

; The drives don't have a DOS.
CONFIG_DM_NO_DOS        = 1

; What modules have.  See ../../6502/dm_module_defs.s.  A II with 16 KB of RAM can't load one.  See
; ../src/ii/modules.s.
CONFIG_DRV_OPERATIONS   = %11111        ; read, write, write the same, compare, format
CONFIG_MODULE_PAGE      = $7B
CONFIG_MODULE_PAGES     = $88 - CONFIG_MODULE_PAGE
CONFIG_MODULE_ZP        = $62
CONFIG_MODULE_ZP_SIZE   = $1E
CONFIG_MODULE_CALL_ZP   = $58
CONFIG_MODULE_LOAD_ZP   = CONFIG_IMAGE2_ZP_BASE
WAIT_AT                 = $60           ; see ../src/drives.s.  Two bytes
.macro MODULE_AREAS
    AREA AREA_RAM, CONFIG_MODULE_PAGE * $100, (CONFIG_MODULE_PAGES) * $100
    AREA AREA_ZERO_PAGE, CONFIG_MODULE_ZP, CONFIG_MODULE_ZP_SIZE
    AREA AREA_RAM, $3400, $0800
    AREA AREA_RAM, $9A00, $0600
.endmacro
MODULE_PAGES_32         = $80 - CONFIG_MODULE_PAGE      ; with 32 KB
.macro MODULE_RAM
.local out
    lda ZP_RAM
    beq out
    lda #MODULE_PAGES_32
    sta dm_buf + INFO_AREAS + 4
    lda #0
    sta dm_buf + INFO_AREAS + 18 + 4
out:
.endmacro

; Where dm_module.s's parts go
.define MODULE_TABLE        .segment "AP_CODE"
.define MODULE_REQUESTS     .segment "AP_CODE"
.define MODULE_EVENTS       .segment "AP_CODE"
.define MODULE_LOADER       .segment "AP_CODE"
.define MODULE_SCREEN       .segment "AP_CODE"
.define MODULE_VARIABLES    .segment "AP_BSS"
.define MODULE_VARIABLES_2  .segment "AP_BSS"
