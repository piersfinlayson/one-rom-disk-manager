; dm_module_ram.s — the module loader on a machine that runs it from RAM
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

    .include "dm_defs.s"
    .include "dm_module_defs.s"
    .include "plat_defs.s"
.ifndef CONFIG_DM_NO_DOS
    .include "bus_defs.s"
.endif

.import dm_buf
.import dm_hdr
VAR_IMPORT dm_len
VAR_IMPORT dm_buf_size
.import crc32_start
.import crc32_block
.import command
.ifndef CONFIG_DM_SLOTS
.import rbcp_cmd_slot_peek
.import rbcp_cmd_slot_poke
.endif

.import module_page
.import module_screens
.import module_groups
.import module_slot
.import module_failed
.import module_out
.import module_place
.import module_new
.import dm_progress_begin
.import bit_masks
.import index_bit
.import dm_clear
.ifndef CONFIG_DM_SLOTS
.import rbcp_cmd_get_ram_slot_info_all
.else
.import ram_slots
.endif
.export get_header
.export req_module_info

.export module_write
.export module_list
.export module_check
.export module_copy
.export module_part
.export module_start_failed
.ifdef CONFIG_MODULE_SLOT_PAGE
.export module_own
.export module_writing
.endif

.macro SLOT_COMMAND number, group, routine
.ifdef CONFIG_DM_SLOTS
    ldx #number
    ldy #group
    lda #5
.else
    lda #<routine
    ldx #>routine
.endif
    jsr command
.endmacro

; ---------------------------------------------------------------------------
MODULE_LOADER
; ---------------------------------------------------------------------------

    .include "dm_module_load.s"
    .include "dm_module_info.s"
.ifdef CONFIG_DM_SLOTS
    .include "dm_run_start.s"
.export run_start
VAR_IMPORT run_block
VAR_IMPORT failed_drive
.import dm_progress_begin
.endif
