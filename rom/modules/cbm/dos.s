; dos.s — the DOS without DRIVE_COMMAND
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
; send_y: SEND, which changes Y
send_y:
    sty piece
    jsr SEND
    ldy piece
    rts
open:
    sta msg
    lda drive
    jsr LISTEN
    bcs open_out
    lda #'#'
    ldx #0
    jsr SEND
    bcs open_out
    lda msg
    ldx #1
    jsr SEND
    bcs open_out
    jmp UNLISTEN
open_out:
    rts
; send_command: Y bytes at A/X to the drive's DOS, without reading its status
send_command:
    sta Z_SOURCE
    stx Z_SOURCE + 1
    sty Z_LAST
    lda drive
    ldx #$6F
    jsr LISTEN
    bcs peek_out
    ldy #0
command_byte:
    lda (Z_SOURCE), y
    iny
    ldx #0
    cpy Z_LAST
    bne not_last
    inx
not_last:
    jsr send_y
    bcs peek_out
    cpy Z_LAST
    bne command_byte
    jmp UNLISTEN
; peek: Y bytes from X/A of the drive's memory with M-R, 0 for 256.  Two go to answer, and 256 are compared with the loader.  Carry set if they differ
peek:
    sta peek_command + 3
    stx peek_command + 4
    sty peek_command + 5
    lda #<peek_command
    ldx #>peek_command
    ldy #6
    jsr send_command
    bcs peek_out
    lda drive
    ldx #$6F
    jsr TALK
    bcs peek_out
    ldy #0
    sty Z_CHECK
    sty Z_LAST
each_byte:
    sty piece
    jsr RECEIVE
    bcs peek_out
    ldy piece
    stx Z_LEFT
    ldx peek_command + 5
    beq compare_it
    cpy #2
    bcs extra
    sta answer, y
    bcc extra                   ; always taken
compare_it:
    eor loader, y
    ldx Z_LAST                  ; not the carriage return after the 256
    bne extra
    ora Z_CHECK
    sta Z_CHECK
extra:
    iny
    bne not_all
    inc Z_LAST
not_all:
    lda Z_LEFT
    beq each_byte
    jsr UNTALK
    lda Z_CHECK
    cmp #1                      ; carry set if it isn't 0
peek_out:
    rts
    READY dos_ready_l
peek_command: .byte "M-R", 0, 0, 0
