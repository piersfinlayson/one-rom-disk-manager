; dm_config.s — protocol configuration for the VIC-20 disk manager
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

; The version the image is published as.
.define APP_VERSION "0.1.0"

CONFIG_DM_ZP_BASE       = $A0

; Code that suspend mode doesn't use stays in the image.
CONFIG_DM_IN_PLACE      = 1

; Where image 2 is served, if One ROM or its other half has it: the BASIC ROM's
; place.  See ../6502/dm_image2.s.
CONFIG_IMAGE2_BASE_HI   = $C0

; Image 2's packed code is in its pages $03 to $07, then $01, $02 and $00.  Those three are
; the back channel and the command page once One ROM serves it, and it is loaded again
; before the code is unpacked.
CONFIG_IMAGE2_PAGES     = $08

; Zero page for loading it, 20 bytes, and the build boot.s puts in 4 more.
CONFIG_IMAGE2_ZP_BASE   = $88
CONFIG_IMAGE2_BUILD     = $9C

; A tick is a period of VIA2's timer 1, 65504 cycles.  That is 59 ms on a PAL
; machine and 64 ms on an NTSC one, so times are up to 8% longer on NTSC.  See
; plat.s.
CONFIG_DM_TICK_MS       = 59
CONFIG_DM_TICK_MASK_HI  = $07

; Nothing takes cycles from the drives.
CONFIG_DM_NEVER_BUSY    = 1

CONFIG_DM_MAX_COUNT     = 64

; How far apart to do a track's sectors, in 256ths of a turn.  dm_drives.s
; rounds up to a sector.  These are the fastest found with a 1541.
CONFIG_DRV_STEP_READ    = 72
CONFIG_DRV_STEP_WRITE   = 60
CONFIG_DRV_STEP_BUFFER  = 31

CONFIG_DRV_OPERATIONS   = %1111         ; read, write, write the same, compare

; Sectors go in a buffer of their own at the start of an 8K or larger expansion, or in dm_buf without one.  It goes
; up to the first page that a loaded module has.  See module_room.
CONFIG_DM_DATA          = $20E8

; What the module API needs.  See ../6502/dm_module_defs.s.  The RAM is an 8K or larger expansion's, after 3 sectors,
; or a 3K expansion.
CONFIG_MODULE_PAGE      = $24
CONFIG_MODULE_ROOM      = 1             ; loaded modules make the requests' buffer smaller
CONFIG_MODULE_ZP        = $58
CONFIG_MODULE_ZP_SIZE   = $18
CONFIG_MODULE_CALL_ZP   = $50
CONFIG_MODULE_LOAD_ZP   = CONFIG_IMAGE2_ZP_BASE
WAIT_AT                 = $56           ; see ../cbm-8bit/dm_drives.s.  Two bytes
; Two bytes in what only suspend mode uses, after susp_next.  See dm_suspend.s
CONFIG_MODULE_VECTOR    = $B9           ; see dm_module.s
CONFIG_MODULE_SLOT_PAGE = $F2           ; from a RAM slot
CONFIG_MODULE_SLOT_PAGES = $0D
CONFIG_MODULE_VARIABLES_MORE = 16       ; in dm_suspend.s
CONFIG_MODULE_OWN_PAGE  = $03           ; the segment SLOTCODE, which the slot has too
CONFIG_MODULE_OWN_PAGES = $0F
CONFIG_MODULE_LOADS_IMAGE = 1           ; One ROM puts them there, with LOAD_SLOT
MODULE_PAGE_3K          = $04
; Without an expansion there is no RAM.
.macro MODULE_AREAS
    AREA AREA_RAM, 0, 0
    AREA AREA_VARIABLES, module_variables, module_variables_end - module_variables
    AREA AREA_VARIABLES, spare_zp, SPARE_ZP_LENGTH
    AREA AREA_WINDOW, CONFIG_MODULE_SLOT_PAGE * $100, CONFIG_MODULE_SLOT_PAGES * $100
    AREA AREA_ZERO_PAGE, CONFIG_MODULE_ZP, CONFIG_MODULE_ZP_SIZE
.endmacro
.macro MODULE_RAM
.local none, set
    lda expansion
    beq none
    ldx #MODULE_PAGE_3K
    cmp #8
    bcc set
    ldx #CONFIG_MODULE_PAGE
set:
    stx dm_buf + INFO_AREAS + 2
    asl a                       ; 4 pages for each KB
    asl a
    cpx #CONFIG_MODULE_PAGE
    bcc whole
    sbc #CONFIG_MODULE_PAGE - $20       ; carry is set
whole:
    sta dm_buf + INFO_AREAS + 4
none:
.endmacro

; Where dm_module.s's parts go, and what the image's start-up code runs
.define MODULE_START_AT     plat_start
.define MODULE_TABLE        .segment "SLOTCODE"
.define MODULE_REQUESTS     .segment "ROMCODE"
.define MODULE_EVENTS       .segment "SLOTCODE"
.define MODULE_SLOT_CODE    .segment "IMG2CODE"
.define MODULE_SCREEN       .segment "SLOTCODE"
.define MODULE_VARIABLES    .segment "STACKBSS"
.define MODULE_VARIABLES_2  .bss
