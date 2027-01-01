; dm_caps.s — GET_CAPABILITIES
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Include this in the segment it runs from.  It uses only RAM and RBCP, because a machine that
; runs code in place has it in image 2.

CAP_COMMANDS        = 0
CAP_NOTIFICATIONS   = 16
CAP_MAX_COUNT       = 48
CAP_MAX_DATA        = 52
LEN_CAPS            = 56

req_get_caps:
.ifdef CONFIG_MODULE_ROOM
    jsr module_room
.endif
    ldx #LEN_CAPS
    stx dm_len
    jsr dm_clear
    lda #<dm_requests
    ldx #>dm_requests
    jsr set_commands
    lda #<drv_requests
    ldx #>drv_requests
    jsr set_commands
    lda #1 << NTF_PROGRESS
    sta dm_buf + CAP_NOTIFICATIONS
    lda #CONFIG_DM_MAX_COUNT
    sta dm_buf + CAP_MAX_COUNT + 3
    lda dm_max_data
    sta dm_buf + CAP_MAX_DATA + 3
    lda dm_max_data + 1
    sta dm_buf + CAP_MAX_DATA + 2

    lda #ST_OK
    rts

; set_commands — sets the bit in dm_buf for each request in the table at A/X.
set_commands:
    sta DM_PTR
    stx DM_PTR + 1
    ldy #0
@entry:
    lda (DM_PTR), y
    beq @out
    jsr set_command
    iny
    iny
    iny
    iny
    bne @entry                  ; always taken
@out:
    rts

; set_command — sets bit A in dm_buf.  Clobbers A, X, DM_TMP.
set_command:
    pha
    lsr a
    lsr a
    lsr a
    sta DM_TMP                  ; the byte
    pla
    and #7
    tax
    lda bit_masks, x
    ldx DM_TMP
    ora dm_buf, x
    sta dm_buf, x
    rts
