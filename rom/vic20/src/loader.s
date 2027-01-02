; loader.s — the module loader on a VIC-20, in image 2
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Image 1 calls these through screens.s's table.

    .include "dm_defs.s"
    .include "dm_module_defs.s"
    .include "bus_defs.s"
    .include "screen_defs.s"

.import dm_buf
.import dm_hdr
VAR_IMPORT dm_len
VAR_IMPORT dm_received
.import crc32_start
.import crc32_block
.import rbcp_issue_cmd
.import last_page
.import image1_flash
.import image1_loaded

.import module_page
VAR_IMPORT dm_buf_size
VAR_IMPORT dm_max_data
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

.export module_write
.export module_room
.import first_slot
.export get_header
.export module_list
.export module_check
.export module_copy
.export module_part
.export module_own
.export module_writing
.export module_start_failed

; The library sends it up to 4 times.
.macro SLOT_COMMAND number, group, routine, arguments
    lda #group
    sta rbcp_zp_0
    lda #number
    sta rbcp_zp_1
.ifblank arguments
    lda #5
.else
    lda #arguments
.endif
    jsr rbcp_issue_cmd
.endmacro

; ---------------------------------------------------------------------------
.segment "SCREENS"
; ---------------------------------------------------------------------------

    .include "dm_module_load.s"
