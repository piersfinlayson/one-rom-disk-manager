; dos_command.s — commands for the DOS
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
; dos_command: a command of X bytes at A, in this page of texts, with the ROM's DRIVE_COMMAND.  The reply is in block_
dos_command:
    sta Z_SOURCE
    lda #>u1
    .assert >u1 = >(uj + uj_length), lderror, "The commands are in one page"
    sta Z_SOURCE + 1
    stx block_ + 7
    ldy #6
    lda #0
clear:
    sta block_, y
    dey
    bpl clear
    sta block_ + 8
    sta block_ + 9
    lda #block_size
    sta block_ + 1
    lda drive
    sta block_ + 2
    jsr CLOCK                   ; the seconds that the request has left, 17 less those that have gone.  U1 can take 15 on an unformatted disk
    sec
    sbc since
    txa
    sbc since + 1
    lsr a
    lsr a
    eor #$FF
    clc
    adc #18
    beq a_second
    bcs its_time
a_second:
    lda #1
its_time:
    sta block_ + 5
    ldy #0
its_byte:
    lda (Z_SOURCE), y
    sta block_ + 10, y
    iny
    cpy block_ + 7
    bne its_byte
    lda #<block_
    ldx #>block_
    jmp DRIVE_COMMAND
