; exit_cmd_resp_restore.s — EXIT_CMD_RESP_RESTORE
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; One command to a module, so a host links only what it calls.

.include "rbcp_defs.s"
.include "rbcp_segment.s"

.import rbcp_pause, rbcp_send_cmd

.ifndef RBCP_CMD_EXIT_CMD_RESP_RESTORE
RBCP_CMD_EXIT_CMD_RESP_RESTORE = $06
.endif

; rbcp_cmd_exit_cmd_resp_restore — writes bytes to the start of the back-channel
; region and leaves command-response mode.  Send only, because the region has the
; image's bytes in it afterwards.
; Caller sets: rbcp_arg0 to rbcp_arg7=the bytes.  A = how many, 1 to 8.
; Clobbers: A, X, Y.
.export rbcp_cmd_exit_cmd_resp_restore
rbcp_cmd_exit_cmd_resp_restore:
    sta rbcp_arg8
    lda #RBCP_GRP_CTRL
    sta rbcp_zp_0
    lda #RBCP_CMD_EXIT_CMD_RESP_RESTORE
    sta rbcp_zp_1
    lda #9
    jsr rbcp_send_cmd
    jmp rbcp_pause
