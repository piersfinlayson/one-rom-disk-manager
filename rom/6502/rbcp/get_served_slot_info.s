; get_served_slot_info.s — GET_SERVED_SLOT_INFO
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; One command to a module, so a host links only what it calls.

.include "rbcp_defs.s"

.import rbcp_issue_cmd

RBCP_CMD_GET_SERVED_SLOT_INFO = $09

.code

; rbcp_cmd_get_served_slot_info: no input.
; On success RBCP_DATA_ADDR holds the flash slot the active RAM slot was loaded
; from, and + 1 the active RAM slot. The flash slot is $FF where the active slot
; has been written to since, or the device can't report it.
;
; Since protocol 0.1.5. It doesn't have argument bytes, so it fails on an older
; device without affecting the session.
.export rbcp_cmd_get_served_slot_info
rbcp_cmd_get_served_slot_info:
    lda #RBCP_GRP_READ
    sta rbcp_zp_0
    lda #RBCP_CMD_GET_SERVED_SLOT_INFO
    sta rbcp_zp_1
    lda #0
    jmp rbcp_issue_cmd
