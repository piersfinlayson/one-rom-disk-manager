; dm_status.s — RUN's block, TRANSFER's block, and the results that both can have
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

    .include "rbcp_defs.s"
    .include "dm_config.s"
    .include "vars.s"
    .include "dm_module_defs.s"
.ifndef CONFIG_DM_NO_DOS
    .include "dos_defs.s"
.endif

VAR_EXPORT run_block
VAR_EXPORT failed_drive
VAR_EXPORT dm_len
VAR_EXPORT status_payload
VAR_EXPORT dm_payload
VAR_EXPORT status_data
VAR_EXPORT dm_data
VAR_EXPORT dm_buf_size
VAR_EXPORT dm_max_data
VAR_EXPORT dm_bad_frames
VAR_EXPORT dm_resets
.ifndef CONFIG_DM_NO_DOS
VAR_EXPORT wait_left
VAR_EXPORT dos_text_len
.endif
.export bitmaps

; ---------------------------------------------------------------------------
.ifdef VARS_IN_ZP
.segment "STATUS" : zeropage
.else
.segment "STATUS"
.endif
; ---------------------------------------------------------------------------

; RUN's block
run_block:      .res 3          ; its size, high byte first, and a reserved byte
failed_drive:   .res 1          ; FAILED
dm_len:         .res 2          ; the request's length, and then the response's
status_payload: .res 1          ; the address of the request, and then of the response
dm_payload:     .res 1
status_data:    .res 1          ; the address of the buffer for sectors
dm_data:        .res 1
dm_buf_size:    .res 2          ; and its size
.assert * - run_block = LEN_RUN, error, "RUN's block has another length"

dm_max_data:    .res 2
dm_bad_frames:  .res 2
dm_resets:      .res 2
.ifndef CONFIG_DM_NO_DOS
wait_left:      .res 2          ; seconds left for a wait on the bus

; ---------------------------------------------------------------------------
VAR_CALL
; ---------------------------------------------------------------------------

dos_text_len:   .res 1
.endif

; ---------------------------------------------------------------------------
.segment "FIXED"
; ---------------------------------------------------------------------------

BITMAP_SIZE         = (CONFIG_DM_MAX_COUNT + 31) / 32 * 4
bitmaps:        .res 2 * BITMAP_SIZE
.ifndef CONFIG_DM_NO_DOS
.export dos_text
dos_text:       .res DOS_TEXT_ROOM
.ifndef CONFIG_CBM_IEEE488
.export command_text
.export command_bytes
command_text:   .res 6          ; M-R, for dos_1541.s
command_bytes:  .res 35
.endif
.endif

.ifndef CONFIG_DM_IN_PLACE
; ---------------------------------------------------------------------------
.bss
; ---------------------------------------------------------------------------

.export transfer_block
transfer_block: .res TB_SIZE
.endif
