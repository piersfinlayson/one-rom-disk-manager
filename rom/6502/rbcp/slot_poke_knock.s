; slot_poke_knock.s — SLOT_POKE, in command mode
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; One command to a module, so a host links only what it calls.

.include "rbcp_defs.s"
.include "rbcp_segment.s"

.import rbcp_knock, rbcp_pause, rbcp_send_cmd

; rbcp_cmd_slot_poke_knock — as rbcp_cmd_slot_poke, in command mode.  Send only,
; because there is no back channel to read a result from.
; Clobbers: A, X, Y.
.export rbcp_cmd_slot_poke_knock
rbcp_cmd_slot_poke_knock:
    lda #RBCP_GRP_MODIFY
    sta rbcp_zp_0
    lda #RBCP_CMD_SLOT_POKE
    sta rbcp_zp_1
    jsr rbcp_knock
    lda #5
    jsr rbcp_send_cmd
    jmp rbcp_pause
