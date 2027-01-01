; dm_notify.s — sending a notification.  Include this in the segment it runs from
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

; ---------------------------------------------------------------------------
; frame_notify
; Sends the notification whose LEN_PROGRESS byte payload is after the header in
; dm_ntf.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

frame_notify:
    lda #0
    sta dm_ntf + F_STATUS
    sta dm_ntf + F_LEN
    lda #LEN_PROGRESS
    sta dm_ntf + F_LEN + 1
    sta DM_COUNT
    lda #0
    sta DM_COUNT + 1
    lda #<(dm_ntf + HDR_LEN)
    sta DM_PTR
    lda #>(dm_ntf + HDR_LEN)
    sta DM_PTR + 1
    jsr crc32_start
    jsr crc32_block
    ldx #<(dm_ntf + HDR_LEN + LEN_PROGRESS - dm_rsp)
    jsr store_crc
    lda #TYPE_NOTIFICATION
    sta dm_ntf + F_TYPE
    lda #<dm_ntf
    sta DM_PTR
    lda #>dm_ntf
    sta DM_PTR + 1
    jsr finish_header
    ldy #HDR_LEN + LEN_PROGRESS + 4
    jmp send_header
