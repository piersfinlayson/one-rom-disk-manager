; exit_cmd_resp_ack.s — EXIT_CMD_RESP_ACK
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; One command to a module, so a host links only what it calls.

.include "rbcp_defs.s"
.include "rbcp_segment.s"

.import rbcp_issue_cmd

; rbcp_cmd_exit_cmd_resp_ack — leaves command-response mode.
; Returns: carry clear if it worked.  Clobbers: A, X, Y.
.export rbcp_cmd_exit_cmd_resp_ack
rbcp_cmd_exit_cmd_resp_ack:
    lda #RBCP_GRP_CTRL
    sta rbcp_zp_0
    lda #RBCP_CMD_EXIT_CMD_RESP_ACK
    sta rbcp_zp_1
    lda #0
    jmp rbcp_issue_cmd
