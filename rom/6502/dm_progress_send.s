; dm_progress_send.s — sends PROGRESS.  Include this in the segment it runs from
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

progress_send:
    ldx #LEN_PROGRESS - 1
    lda #0
@clear:
    sta dm_ntf + HDR_LEN, x
    dex
    bpl @clear
    lda #NTF_PROGRESS
    sta dm_ntf + HDR_LEN
    lda dm_done
    sta dm_ntf + HDR_LEN + 7
    lda progress_total
    sta dm_ntf + HDR_LEN + 11
    jsr frame_notify
    ldy #DM_AT_PROG
    jmp dm_now
