; remote.s — the parts of requests that run from image 2 on a VIC-20
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; They use only RAM and RBCP, as the screens do.  Image 1 calls them through screens.s's table.

    .include "dm_defs.s"
    .include "dm_module_defs.s"
    .include "dos_defs.s"
    .include "screen_defs.s"

.import dm_buf
.import dm_clear
.import dm_hdr
VAR_IMPORT dm_len
VAR_IMPORT dm_max_data
.import dm_requests
.import drv_requests
.import dm_since
.import dm_now
.import dm_ntf
.import crc32_start
.import crc32_block
.import dm_rsp
.import store_crc
.import finish_header
.import send_header
.import progress_total
VAR_IMPORT dm_done
.import transfer_block
.import get_header
.import module_variables
.import module_variables_end
.import module_groups
.import rbcp_cmd_get_ram_slot_info_all
VAR_IMPORT failed_drive
VAR_IMPORT run_block
.import dm_progress_begin
VAR_IMPORT drv_activity
VAR_IMPORT wait_left
VAR_IMPORT dm_data
VAR_IMPORT dm_payload
VAR_IMPORT dm_received
VAR_IMPORT reply_room
.import bitmaps
.import rs_done
.import drv_flags
.import media_seen
VAR_IMPORT rs_mark
VAR_IMPORT rs_step
VAR_IMPORT rs_left
VAR_IMPORT rs_total
VAR_IMPORT rs_counted
VAR_IMPORT rs_index
VAR_IMPORT rs_retried
.import request_pages
VAR_IMPORT command_length
VAR_IMPORT drv_failed
.import bit_masks
.import dos_text
VAR_IMPORT dos_text_len
.import susp_field
.import susp_match
.import susp_values
VAR_IMPORT susp_mode
VAR_IMPORT susp_slot
VAR_IMPORT susp_offset
VAR_IMPORT susp_at
VAR_IMPORT susp_len
VAR_IMPORT susp_restore_len

.export req_get_caps
.import module_room
.export remote_suspend
.export list_entry
.export identify_response
.export drive_failed
.export transfer_start
.export progress_send
.export own_check
.export media_note
.export transfer_check
.export request_check
.export request_done
.export command_check
.export command_start
.export command_end
.export transfer_results
.export run_start
.export index_bit
.export request_start
.export req_module_info
.export first_slot
.export hello_response
.export find_model

    .include "drv_defs.s"
    .include "dm_drives_defs.s"

; ---------------------------------------------------------------------------
.segment "SCREENS"
; ---------------------------------------------------------------------------

; remote_suspend — susp_check.  Returns A = 0 if the request is allowed.  Clobbers X, Y.
remote_suspend:
    jsr susp_check
    lda #0
    rol a
    rts

    .include "dm_suspend_defs.s"
    .include "dm_suspend_check.s"
    .include "dm_caps.s"
    .include "dm_hello.s"
    .include "dm_models.s"
    .include "dm_drive_list.s"
    .include "dm_elapsed.s"
    .include "dm_run_start.s"
    .include "dm_progress_send.s"
    .include "dm_notify.s"
    .include "dm_drive_failed.s"
    .include "dm_transfer.s"
    .include "dm_request_check.s"
    .include "dm_request.s"
    .include "dm_transfer_check.s"

; index_bit — as dm_drives.s's.
index_bit:
    pha
    and #7
    tay
    pla
    lsr a
    lsr a
    lsr a
    tax
    lda bit_masks, y
    rts
    .include "dm_module_info.s"

plat_machine:
    .byte "VIC-20          "
