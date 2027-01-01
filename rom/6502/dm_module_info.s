; dm_module_info.s — MODULE_INFO
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Include this in the segment it runs from.  It uses only RAM and RBCP, because a machine that
; runs code in place has it in image 2.  A machine's dm_config.s has MODULE_AREAS, the records of its
; memory for modules, and MODULE_RAM, which changes them for the RAM that there is.

INFO_BUILD          = 0
INFO_SLOT           = 4             ; the first free RAM slot
INFO_SLOTS          = 5             ; and how many there are from it
INFO_AREAS          = LEN_INFO_HEAD + 6 * INFO_GROUPS
LEN_INFO_HEAD       = 12

; An area's record: its kind, a reserved byte, and its address and size, each high byte first
.macro AREA kind, address, size
    .byte kind, 0, >(address), <(address), >(size), <(size)
.endmacro
; A group's: its number, its version, a bit for each operation that TRANSFER has for the ROM's own drives,
; and its table's address, high byte first
.macro GROUP number, operations, table, minor
    .byte number, GROUP_MAJOR
.ifblank minor
    .byte GROUP_MINOR
.else
    .byte minor
.endif
    .byte operations, >table, <table
.endmacro

.import table_base
.import table_drive
.import table_screen
.import table_command
.ifndef CONFIG_DM_NO_DOS
.import table_bus
.endif

.ifdef CONFIG_DM_IN_PLACE
.importzp spare_zp             ; for modules that run from their slots
.importzp SPARE_ZP_LENGTH
.endif

req_module_info:
    ldx #LEN_INFO
    stx dm_len
@copy:
    lda module_info - 1, x
    sta dm_buf - 1, x
    dex
    bne @copy
    ldx #3
@build:
    lda CONFIG_IMAGE2_BUILD, x
    sta dm_buf, x
    dex
    bpl @build
    MODULE_RAM
    jsr first_slot
    bcs @no_slots
    stx dm_buf + INFO_SLOT
    lda RBCP_DATA_ADDR          ; the slots it has
    sec
    sbc dm_buf + INFO_SLOT
    bcc @no_slots
    sta dm_buf + INFO_SLOTS
@no_slots:
    lda #ST_OK
    rts

; first_slot — X = the first RAM slot that the ROM doesn't use, and the back channel has GET_RAM_SLOT_INFO_ALL's response.
; Returns carry set if One ROM doesn't answer.  Clobbers A, Y.
first_slot:
.if .defined(CONFIG_DM_SLOTS)
    jsr ram_slots
.elseif .defined(REMOTE_info)
    jsr rbcp_cmd_get_ram_slot_info_all
.else
    lda #<rbcp_cmd_get_ram_slot_info_all
    ldx #>rbcp_cmd_get_ram_slot_info_all
    jsr command
.endif
    bcs @out
.ifdef CONFIG_MODULE_SLOT_PAGE  ; the slot that is served can be image 2's
    ldx image1_slot
.else
    ldx RBCP_DATA_ADDR + 1      ; the slot that is served.  The other images were loaded in slot 0
.endif
    bne @after                  ; or 1, whichever isn't
    inx
@after:
    inx
@out:
    rts

module_info:
    .byte 0, 0, 0, 0            ; the build
    .byte 0, 0                  ; the slots
    .byte >CONFIG_ROM_SIZE      ; the pages of a RAM slot
    .byte MODULES               ; places for modules
    .byte INFO_GROUPS, 6, AREAS, 6      ; how many records there are of each, and a record's length
groups:
    GROUP GROUP_BASE, 0, table_base
    GROUP GROUP_DRIVE, CONFIG_DRV_OPERATIONS, table_drive, DRIVE_MINOR
    GROUP GROUP_SCREEN, 0, table_screen
    GROUP GROUP_COMMAND, 0, table_command
.ifndef CONFIG_DM_NO_DOS
    GROUP GROUP_BUS, 0, table_bus
.endif
.ifdef CONFIG_DM_NO_DOS
.import table_card
    GROUP GROUP_CARD, 0, table_card
.endif
INFO_GROUPS         = (* - groups) / 6
areas:
    MODULE_AREAS
AREAS               = (* - areas) / 6
    .res (* - module_info) .mod 4, 0    ; a payload's length is a multiple of 4
LEN_INFO            = * - module_info
