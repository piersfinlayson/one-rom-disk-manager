; dm_versions.s — One ROM's versions, for the disk manager's About screen
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

    .include "dm_defs.s"
    .include "screen_defs.s"

.import plat_pipe
.import rbcp_issue_cmd
.import rbcp_cmd_get_protocol_version

.export read_versions

.ifdef SCR_LATE                  ; image 1 has them
.import firmware
.import rbcp_version
.else

.export firmware
.export rbcp_version

; ---------------------------------------------------------------------------
.segment DISP_BSS
; ---------------------------------------------------------------------------

firmware:       .res VERSION_SIZE + 1   ; ends in 0
rbcp_version:   .res 3                  ; 0.0.0 if it isn't known

.endif

; ---------------------------------------------------------------------------
.segment DISP_CODE_RBCP
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; read_versions
; Reads the versions from One ROM.  They are 0 until then.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

read_versions:
    jsr plat_pipe
    lda #RBCP_GRP_READ          ; the library's own routine for this would be in CODE
    sta rbcp_zp_0
    lda #RBCP_CMD_GET_DEVICE_VERSION
    sta rbcp_zp_1
    lda #0
    jsr rbcp_issue_cmd
    bcs @protocol
    ldx #0
    ldy #0
    lda RBCP_DATA_ADDR          ; About displays versions without a v
    cmp #'v'
    bne @char
    iny
@char:
    lda RBCP_DATA_ADDR, y
    sta firmware, x
    beq @protocol
    iny
    inx
    cpx #VERSION_SIZE
    bne @char
@protocol:
    jsr plat_pipe
    jsr rbcp_cmd_get_protocol_version
    bcs @out
    ldx #2
@part:
    lda RBCP_DATA_ADDR, x
    sta rbcp_version, x
    dex
    bpl @part
@out:
    rts
