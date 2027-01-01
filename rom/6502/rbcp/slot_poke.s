; slot_poke.s — SLOT_POKE
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; One command to a module, so a host links only what it calls.

.include "rbcp_defs.s"
.include "rbcp_segment.s"

.import rbcp_issue_cmd

; rbcp_cmd_slot_poke — writes a byte to a RAM slot, in command-response mode.
; Caller sets: rbcp_arg0=byte, rbcp_arg1/2/3=24-bit slot offset (little-endian),
; rbcp_arg4=RAM slot.
; Returns: carry clear if it worked.  Clobbers: A, X, Y.
.export rbcp_cmd_slot_poke
rbcp_cmd_slot_poke:
    lda #RBCP_GRP_MODIFY
    sta rbcp_zp_0
    lda #RBCP_CMD_SLOT_POKE
    sta rbcp_zp_1
    lda #5
    jmp rbcp_issue_cmd
