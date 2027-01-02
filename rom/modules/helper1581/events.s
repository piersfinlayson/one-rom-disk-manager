; events.s — START, IDENTIFY and DRIVE_COMMAND
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
.segment "PART8"
.org OVERLAY * 256
; part_start: no drive has anything as far as is known.  One can still have our program, from before the machine started, so each gets a reset
part_start:
    ldx #DRIVES - 1
    lda #0
forget:
    sta has, x
    dex
    bpl forget
    jsr limit_start             ; A is 0, so it's a second
    lda #3
    sta tries
every:
    lda #EVERY
    sta msg
    lda #JOB_RESET
    sta msg + 2
    jsr sealed
    jsr send_message
    lda Z_RELEASE
    sta PORT_OUT
    dec tries
    bne every
    clc
    rts

; part_identify: the ROM has just reset drive, which has its message in the block, for example 73,COPYRIGHT CBM DOS V10 1581,00,00
part_identify:
    ldy drive
    cpy #FIRST_DRIVE
    bcc not_ours
    cpy #FIRST_DRIVE + DRIVES
    bcs not_ours
    lda #0
    sta has - FIRST_DRIVE, y
    jsr the_block
    ldy #I_CONTROLLED
    lda (Z_SOURCE), y
    bne not_ours
    ldy #I_MODEL + I_MODEL_LENGTH
last:                           ; the model is before ,00,00
    dey
    lda (Z_SOURCE), y
    cmp #' '
    beq last
    tya
    sec
    sbc #6
    tay
    ldx #model_length - 1
its_model:
    lda (Z_SOURCE), y
    cmp model, x
    bne another_model
    dey
    dex
    bpl its_model
    clc
    rts
; identified: its ROM is ours too
identified:
    jsr the_block
    ldy drive
    lda #SUPPORTED
    sta has - FIRST_DRIVE, y
    ldy #I_DETECTS
    lda (Z_SOURCE), y
    ora #$08                    ; a change of the disk is detected
    sta (Z_SOURCE), y
    ldy #I_CYLINDERS + 1        ; those that are written without the DOS
    lda #TRACKS
    sta (Z_SOURCE), y
    clc
    rts
another_model:                  ; a 1540 to 1571 has CBM DOS or JIFFYDOS first
    ldy #I_MODEL + 4
    lda (Z_SOURCE), y
    cmp #'B'
    beq one_of_those
    cmp #'I'
    bne not_ours
one_of_those:
    ldy drive
    lda #ANOTHERS
    sta has - FIRST_DRIVE, y
not_ours:
    lda #UNSUPPORTED
    sec
    rts
model:  .byte "1581"
model_length = * - model

; sector_error: the DOS's message for the sector in piece to TRANSFER's block
sector_error:
    ldx #read_length - 1
    ldy #read_length - 1
    lda error_number
    cmp #E_DIFFERS
    bne its_text
    ldx #read_length + write_length - 1
    iny
its_text:
    lda read_text, x
    sta msg, y
    dex
    dey
    bpl its_text
    lda error_number
    cmp #2
    bcs its_digit
    lda #2
    sec
its_digit:
    adc #'0' - 3                ; carry is set
    sta msg + 1
    ldx #read_length
    lda error_number
    cmp #E_DIFFERS
    bne its_number
    inx
its_number:
    lda track
    jsr two_digits
    lda piece
    clc
    adc base_sector
    jsr two_digits
    stx Z_LEFT
    jsr the_block
    ldy #T_MESSAGE_LENGTH
    lda Z_LEFT
    sta (Z_SOURCE), y
    ldy #T_MESSAGE
    lda #<msg
    sta (Z_SOURCE), y
    iny
    lda #>msg
    sta (Z_SOURCE), y
    lda #DRIVE_ERROR
    sec
    rts
.include "../cbm/digits.s"
read_text: .byte "20,READ ERROR"
read_length = * - read_text
write_text: .byte "25,WRITE ERROR"
write_length = * - write_text
.assert msg + 32 = answer + 16, error, "The message goes over both"

absent_track = no_id
.include "../cbm/end_holds.s"
.include "../cbm/release_all.s"
part_stop:                      ; piece is 1 for STOP and 0 for LIST
    lda piece
    beq end_holds
    jmp release_all
.include "../cbm/command.s"
places_lo: .byte $01, $25       ; $4001 for the protection, and in the DOS's zero page whether the disk was changed
places_hi: .byte $40, $00
places_at: .byte 8, 5
