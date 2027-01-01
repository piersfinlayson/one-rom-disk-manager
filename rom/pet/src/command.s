; command.s — sends RBCP commands with retries
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Provides command as ../../6502/dm_image2.s does for the other machines, for dm_pipe.s and for
; images.s in image 1.

    .include "dm_defs.s"
    .include "plat_defs.s"
    .include "rbcp_stage.s"

.import recover

.export command
.export image_fault

COMMAND_TRIES       = 4

; Passes of 5 cycles after a page of the back channel is read.  See RX_PAUSE in
; ../../6502/dm_pipe.s.
PEEK_PAUSE          = 20

COMMAND_STAGE       = DM_TMP    ; the stage a command failed at

; ---------------------------------------------------------------------------
.bss
; ---------------------------------------------------------------------------

image_fault:    .res 1          ; see load_images in images.s

; ---------------------------------------------------------------------------
.segment "ROMCODE"
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; command
; Sends an RBCP command, up to COMMAND_TRIES times.
; Input: A/X = the routine that sends it, which takes its input from rbcp_arg0 to
;        rbcp_arg4
; Returns: carry clear if it worked
;          Otherwise carry set, and Z set if One ROM responded to the last try
; Clobbers: A, X, Y, DM_PTR, DM_TMP
; ---------------------------------------------------------------------------

command:
    sta DM_PTR
    stx DM_PTR + 1
    lda #COMMAND_TRIES
    sta ZP_TRIES
    ldx #COMMAND_ARGS - 1       ; rbcp_recover changes the arguments
@keep:
    lda rbcp_arg0, x
    sta ZP_ARGS, x
    dex
    bpl @keep
@try:
    ldx #PEEK_PAUSE
@pause:
    dex
    bne @pause
    jsr @send
    bcc @out
    lda rbcp_zp_5
    sta COMMAND_STAGE
    cmp #STAGE_REFUSED          ; or above if One ROM responded
    bcs @restore
    jsr recover
@restore:
    ldx #COMMAND_ARGS - 1
@argument:
    lda ZP_ARGS, x
    sta rbcp_arg0, x
    dex
    bpl @argument
    dec ZP_TRIES
    bne @try
    lda COMMAND_STAGE
    cmp #STAGE_REFUSED
    lda #0
    rol a
    eor #1
    sec
@out:
    rts
@send:
    jmp (DM_PTR)
