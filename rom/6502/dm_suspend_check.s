; dm_suspend_check.s — the fields of a SUSPEND request
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Include this in the segment it runs from.  It uses only RAM and RBCP, because a machine that
; runs code in place has it in image 2.

; ---------------------------------------------------------------------------
; susp_check
; Checks a SUSPEND request and keeps its fields.
; Input: DM_PTR -> payload, dm_hdr = its header
; Returns: carry clear if the request is allowed
; Clobbers: A, X, Y, DM_TMP, DM_COUNT, DM_IDX, DM_CRC
; ---------------------------------------------------------------------------

susp_check:
    lda dm_hdr + F_LEN          ; the payload's end, or 255.  The fields end before that,
    beq @short                  ; and anything after them is ignored
    lda #$FF
    bne @end                    ; always taken
@short:
    lda dm_hdr + F_LEN + 1
@end:
    sta DM_COUNT
    ldy #SP_FIELDS
    ldx #V_RESUME
    jsr susp_field
    bcs @bad_field
    beq @bad_field              ; a RESUME_VALUE of length 0
    sta susp_len
    ldx #V_REBOOT
    jsr susp_field
    bcs @bad_field
    cmp susp_len
    bne @bad_field
    ldx #V_RESTORE
    jsr susp_field
    bcs @bad_field
    sta susp_restore_len
    beq @restore
    cmp susp_len
    beq @restore
@bad_field:
    sec
    rts
@restore:
    ldy #SP_CMD_RESP
    lda (DM_PTR), y
    cmp #3
    bcs @bad
    sta susp_mode
    iny
    .assert SP_RAM_SLOT = SP_CMD_RESP + 1, error, "susp_check uses iny"
    lda (DM_PTR), y
    cmp #RAM_SLOT_INVALID
    beq @bad
    sta susp_slot

    ldy #SP_OFFSET
    lda (DM_PTR), y
    iny
    ora (DM_PTR), y
    bne @bad
    iny
    lda (DM_PTR), y
    cmp #>CONFIG_ROM_SIZE
    bcs @bad
    cmp #>BCH_END
    bcc @bad
    sta susp_offset + 1
    iny
    lda (DM_PTR), y
    sta susp_offset
    sta susp_at
.if CONFIG_ROM_SIZE = $0800 .or <BCH_END <> 0
    cmp #<BCH_END
    lda susp_offset + 1
    sbc #>BCH_END
    bcc @bad
    lda susp_offset + 1
    cmp #CONFIG_RBCP_CMD_PAGE_REL
    beq @bad
.endif
    ldx susp_len                ; susp_offset + susp_len - 1 has to be in the same 8K
    dex
    txa
    clc
    adc susp_offset
    lda susp_offset + 1
    adc #0
    eor susp_offset + 1
.if CONFIG_ROM_SIZE > $0800
    and #$E0
.endif                          ; in a 2KB image it is in one page
    bne @bad
    lda susp_offset + 1
    clc
.if CONFIG_ROM_SIZE > $2000 .and CONFIG_RBCP_CMD_PAGE_REL = 0
    cmp #$20
    bcc @first_half
    adc #$E0 - $20 - CONFIG_ROM_BASE_HI - 1     ; carry is set
    clc
@first_half:
.endif
    adc #CONFIG_ROM_BASE_HI
    sta susp_at + 1

    ; RESUME_VALUE can't equal REBOOT_VALUE, and neither can be in the image.
    ldx susp_len
@same:
    lda susp_values + V_RESUME - 1, x
    cmp susp_values + V_REBOOT - 1, x
    bne @differ
    dex
    bne @same
@bad:
    sec
    rts
@differ:
.ifndef REMOTE_suspend          ; image 2 is served now, so req_suspend does this
    ldx #V_RESUME
    jsr susp_match
    beq @bad
    ldx #V_REBOOT
    jsr susp_match
    beq @bad
.endif
    clc
    rts
