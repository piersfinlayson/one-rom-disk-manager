; dm_config.s — protocol configuration for the C64 disk manager
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

; The version the image is published as.
.define APP_VERSION "0.1.0"

CONFIG_DM_ZP_BASE       = $A0

; Where image 2 is served, if One ROM or its other half has it: the BASIC ROM's
; place.  See ../6502/dm_image2.s.
CONFIG_IMAGE2_BASE_HI   = $A0

; Zero page for loading it, 20 bytes, and the build boot.s puts in 4 more.
CONFIG_IMAGE2_ZP_BASE   = $88
CONFIG_IMAGE2_BUILD     = $9C

; A tick is a timeout of CIA1's timer A.  See plat.s.
CONFIG_DM_TICK_MS       = 64
CONFIG_DM_TICK_MASK_HI  = $FF

CONFIG_DM_MAX_COUNT     = 64

; 1KB for the CRC-32 tables.  See ../6502/dm_crc.s.
CONFIG_DM_CRC_TABLES    = $C000

; A page for the bytes of a request that is sent again.  See ../6502/dm_frame.s.
CONFIG_DM_SPARE_PAGE    = $C400

; How far apart to do a track's sectors, in 256ths of a turn.  dm_drives.s
; rounds up to a sector.  These are the fastest found with a 1541.
CONFIG_DRV_STEP_READ    = 218
CONFIG_DRV_STEP_WRITE   = 36
CONFIG_DRV_STEP_BUFFER  = 46

; What modules have.  See ../6502/dm_module_defs.s.  The first RAM is after a 1581's track
; in dm_buf, and the second is under the BASIC ROM's place.
CONFIG_DRV_OPERATIONS   = %1111         ; read, write, write the same, compare
CONFIG_MODULE_PAGE      = $74
CONFIG_MODULE_PAGES     = $9F - CONFIG_MODULE_PAGE       ; an RTS at $9FFF would read the command page at $A000
CONFIG_MODULE_ZP        = $54
CONFIG_MODULE_ZP_SIZE   = $2C
CONFIG_MODULE_CALL_ZP   = $D4
WAIT_AT                 = $DC           ; see ../cbm-8bit/dm_drives.s.  Two bytes
CONFIG_MODULE_LOAD_ZP   = CONFIG_IMAGE2_ZP_BASE
.macro MODULE_AREAS
    AREA AREA_RAM, CONFIG_MODULE_PAGE * $100, (CONFIG_MODULE_PAGES) * $100
    AREA AREA_UNDER, $A000, $2000
    AREA AREA_ZERO_PAGE, CONFIG_MODULE_ZP, CONFIG_MODULE_ZP_SIZE
.endmacro
; With a cartridge's ROM at $8000 the first RAM is after a 1541's track in dm_buf, and ends at $7FFF.
.define MODULE_PAGE_CARTRIDGE >(dm_buf + 21 * 256 + 16 + 255)
.macro MODULE_RAM
.local out
    lda dm_buf_size + 1         ; dm_buf ends where the RAM for modules starts
    cmp #<(CONFIG_MODULE_PAGE - >(dm_buf + 255))
    beq out
    lda #MODULE_PAGE_CARTRIDGE
    sta dm_buf + INFO_AREAS + 2
    lda #<($80 - MODULE_PAGE_CARTRIDGE)
    sta dm_buf + INFO_AREAS + 4
out:
.endmacro

; Where dm_module.s's parts go, and what the image's start-up code runs
.define MODULE_START_AT     plat_start
.define MODULE_TABLE        .segment "CODE"
.define MODULE_REQUESTS     .segment "ROMCODE"
.define MODULE_EVENTS       .segment "ROMCODE"
.define MODULE_LOADER       .segment "IMG2CODE"
.define MODULE_SCREEN       .segment "IMG2CODE"
.define MODULE_VARIABLES    .bss
.define MODULE_VARIABLES_2  .bss
