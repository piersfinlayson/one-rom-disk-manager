; each_drive.s — the loader in each drive
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
    lda drive
    sta target
    lda #0
    sta no_id
    ldy #DRIVES - 1
each_drive:
    lda has, y
    and #HAS_CORE | SUPPORTED
    cmp #SUPPORTED
    bne not_this
    sty its_part
    jsr drive_y
    jsr send_loader
    ldy its_part
    bcc not_this
    jsr UNLISTEN                ; it's switched off
    ldy its_part
    lda target
    cmp drive
    sec
    beq drive_back              ; that is the one to load
    lda #0                      ; and the others are left out until they are identified again
    sta has, y
not_this:
    dey
    bpl each_drive
    clc
drive_back:
    lda target
    sta drive
    bcs no_load
