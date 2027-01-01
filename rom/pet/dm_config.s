; dm_config.s — protocol configuration for the PET disk manager
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

CONFIG_DM_ZP_BASE       = $A0
RAM_PAGES               = $82   ; zero page: the page after the last of the RAM

; A tick is a period of the VIA's timer 1, 65504 cycles at 1 MHz.  See plat.s.
CONFIG_DM_TICK_MS       = 65
CONFIG_DM_TICK_MASK_HI  = $07

; Nothing takes cycles from the drives.
CONFIG_DM_NEVER_BUSY    = 1

CONFIG_DM_MAX_COUNT     = 192   ; a track of a D9090

; How far apart to do a track's sectors, in 256ths of a turn.  dm_drives.s
; rounds up to a sector.  Each is a sector more than the fastest found, or the fastest where
; a sector less isn't much slower.  These are for a 2040 and a 4040.
CONFIG_DRV_STEP_READ    = 164
CONFIG_DRV_STEP_WRITE   = 164
CONFIG_DRV_STEP_BUFFER  = 55
CONFIG_DRV_STEP_COMPARE = 164

; And for a 2031.
CONFIG_DRV_2031_READ    = 18
CONFIG_DRV_2031_WRITE   = 79
CONFIG_DRV_2031_BUFFER  = 18
CONFIG_DRV_2031_VERIFY  = 18

; What modules have.  See ../6502/dm_module_defs.s.  The RAM is after a track of an 8050 in
; dm_buf.  A PET with 16 KB has none.  Variables of modules that run from their slots are in the page
; before it, or in the last page of 16 KB.
CONFIG_DM_LIST_WITH_SCREENS = 1
CONFIG_DRV_OPERATIONS   = %1111         ; read, write, write the same, compare
CONFIG_MODULE_PAGE      = $5C
MODULE_PAGE_16          = $40           ; with 16 KB of RAM, which leaves no pages
CONFIG_MODULE_ZP        = $68
CONFIG_MODULE_ZP_SIZE   = $18
CONFIG_MODULE_CALL_ZP   = $D4
WAIT_AT                 = $DC           ; see ../cbm-8bit/dm_drives.s.  Two bytes
CONFIG_MODULE_LOAD_ZP   = $8E
CONFIG_IMAGE2_BUILD     = $DE           ; the build, 4 bytes, which boot.s puts there

.define MODULE_LOADER       .segment "SCR_CODE"
MODULE_TABLES_LATE  = 1
CONFIG_DM_WAIT_LOOP = 1
MODULE_LAST_PAGE    = $7F       ; bytes of src/last.s
CONFIG_MODULE_SLOT_PAGE = SOCKET + $03  ; from a RAM slot
CONFIG_MODULE_SLOT_PAGES = $0C
CONFIG_MODULE_OWN_PAGE  = $00           ; the JMP that a SYS starts at
CONFIG_MODULE_OWN_PAGES = 1
MODULE_VARIABLES_SIZE   = $FF
.macro MODULE_AREAS
    AREA AREA_RAM, CONFIG_MODULE_PAGE * $100, 0
    AREA AREA_VARIABLES, (CONFIG_MODULE_PAGE - 1) * $100, MODULE_VARIABLES_SIZE
    AREA AREA_WINDOW, CONFIG_MODULE_SLOT_PAGE * $100, CONFIG_MODULE_SLOT_PAGES * $100
    AREA AREA_ZERO_PAGE, CONFIG_MODULE_ZP, CONFIG_MODULE_ZP_SIZE
.endmacro
.macro MODULE_RAM
.local more
    ldx #CONFIG_MODULE_PAGE
    lda RAM_PAGES
    cmp #CONFIG_MODULE_PAGE
    bcs more
    ldx #MODULE_PAGE_16
more:
    stx dm_buf + INFO_AREAS + 2
    sec
    sbc dm_buf + INFO_AREAS + 2
    sta dm_buf + INFO_AREAS + 4
    dex
    stx dm_buf + INFO_AREAS + 6 + 2
.endmacro

; Where dm_module.s's parts go, and what the image's start-up code runs
.define MODULE_START_AT     dm_run
.define MODULE_TABLE        .segment "CODE"
.define MODULE_REQUESTS     .segment "REQ_CODE"
.define MODULE_EVENTS       .segment "REQ_CODE"
.define MODULE_SLOT_CODE    .segment "REQ_CODE"
.define MODULE_SCREEN       .segment "SCR_CODE"
.define MODULE_VARIABLES    .bss
.define MODULE_VARIABLES_2  .bss
