; remote.s — the routines that run in place in the PET's image 4
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; They use only RAM and RBCP.  call.s calls them through the table here, whose offsets are the REMOTE_
; constants in dm_config.s.

    .include "dm_defs.s"
    .include "dm_module_defs.s"
    .include "dos_defs.s"
    .include "plat_defs.s"
    .include "drv_defs.s"
    .include "dm_drives_defs.s"

.import dm_buf
.import dm_clear
.import dm_hdr
VAR_IMPORT dm_len
VAR_IMPORT dm_max_data
.import dm_requests
.import drv_requests
.import crc32_start
.import crc32_block
.import rbcp_issue_cmd
.import rbcp_cmd_get_ram_slot_info_all
.import module_page
.import module_screens
.import module_groups
.import module_slot
.import module_failed
.import module_out
.import module_place
.import module_new
.import transfer_block
.import bit_masks
.import index_bit
.import drv_flags
.import dos_text
VAR_IMPORT dos_text_len
.import dos_drives

.export remotes
.export remote_build

; The library sends it up to 4 times.
.macro SLOT_COMMAND number, group, routine
    lda #group
    sta rbcp_zp_0
    lda #number
    sta rbcp_zp_1
    lda #5
    jsr rbcp_issue_cmd
.endmacro

; ---------------------------------------------------------------------------
.segment "PLACE"
; ---------------------------------------------------------------------------

remotes:                        ; calls the routine that has its address at A in the table.  Keeps X
    tay
    lda @routines + 1, y
    pha
    lda @routines, y
    pha
    rts
@routines:
    .word module_write - 1
    .word module_list - 1
    .word module_check - 1
    .word module_copy - 1
    .word module_part - 1
    .word module_own - 1
    .word module_start_failed - 1
    .word module_writing - 1
    .word req_module_info - 1
    .word req_get_caps - 1
    .word hello_response - 1
    .word list_entry - 1
    .word identify_response - 1

    .include "dm_module_load.s"
    .include "dm_module_info.s"
    .include "dm_caps.s"
    .include "dm_hello.s"
    .include "dm_drive_list.s"

plat_machine:
    .byte "PET             "

remote_build:                   ; tools/images.py puts the build here
    .res 4

; What a SYS to the first byte or a reset starts while this image is served
reset4:
    sei
    cld
    ldx #$FF
    txs
STUB            = $0200
.define START_IMAGE1 jmp CONFIG_SOCKET * $100
    .include "dm_other_slot.s"
.export remote_entry = reset4
.export remote_nothing
remote_nothing:
    rti

; ---------------------------------------------------------------------------
.segment "PLACEEND"
; ---------------------------------------------------------------------------

    .byte MARK_4, 0             ; SLOT_MARK and SLOT_IMAGE1
.if CONFIG_SOCKET = $F0
    .word remote_nothing
    .word reset4
    .word remote_nothing
.endif
