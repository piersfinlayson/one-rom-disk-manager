; cable.s — measures wrong bits between a PET and an IEEE-488 drive
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Sends 256 random bytes to the drive's sector buffer, reads them back and counts the bits that
; are wrong, for as long as it runs.  Nothing on a disk is read or written.  It uses the
; drive routines of the disk manager, and starts as ../meter does, whose boot.s and plat.s
; these are.
;
; Every 64 blocks it sends a line over the first pipe to the PC, and displays it:
;
;   BYTES 16384 EACH WAY, WRONG BITS 0
;
; There is a line for each of the first 20 wrong bytes too, and for a drive's error.

    .include "stress_defs.s"
    .include "dos_defs.s"

.import start_line, put_text, put, put_hex, put_number, send_line, find_pipe
.import row
.import plat_init, plat_cls
.import num_val
.import bus_init, bus_listen, bus_unlisten, bus_send, bus_talk, bus_untalk, bus_recv, bus_pause
.import dos_find, dos_open, dos_command, dos_status, dos_send_buffer, dos_read_memory, find_dos_one
.import dos_text, dos_text_len, dos_jobs, reply_room

.export stress_run              ; where plat.s starts
.export bus_waiting
.export bus_start
.export got                     ; for cable_test.lua
.export texts
.export is_dos_1_2, dos_read_once, dos_one_head, dos_at_stop

CHANNEL         = 2             ; DOS_CH_DATA in dos.s
DOS_ONE_BUFFER  = $1200
WAIT_LIMIT      = 30            ; seconds
START_PAUSES    = 20            ; of 250 ms
WRONG_LINES     = 20
ROW_LINE        = 2
ROW_WRONG       = 5

; ---------------------------------------------------------------------------
.bss
; ---------------------------------------------------------------------------

sent:           .res 256
got:            .res 256
pointer:        .res 7          ; the B-P command
random:         .res 2
blocks:         .res 4          ; of 256 bytes
wrong:          .res 4          ; bits
lines_left:     .res 1
waits:          .res 1
index:          .res 1          ; in sent and got
dos_at_stop:    .res 1

; ---------------------------------------------------------------------------
.code
; ---------------------------------------------------------------------------

stress_run:
    jsr plat_init
    jsr plat_cls
    lda #0
    sta row
    sta dos_jobs
    ldx #3
@clear:
    sta blocks, x
    sta wrong, x
    dex
    bpl @clear
    lda #WRONG_LINES
    sta lines_left
    lda #$A5
    sta random
    sta random + 1
    jsr find_pipe
    ldx #title - texts
    jsr start_line
    jsr send_line
    lda #ROW_LINE
    sta row
    jsr bus_init

; A drive switched on with the PET is still testing its memory, and one that is sent a command then
; doesn't answer until the wait runs out.
    ldy #START_PAUSES           ; bus_pause keeps Y
@start:
    lda #250
    jsr bus_pause
    dey
    bne @start

find:
    lda #0
    sta waits
    sta reply_room              ; 256
    lda #DOS_DEVICE_FIRST
    jsr dos_find                ; sets DOS_DEVICE
    bcs error
    lda #0
    sta DOS_DRIVE
    lda #<sent
    sta DOS_BUF_PTR
    lda #>sent
    sta DOS_BUF_PTR + 1
    jsr find_dos_one            ; sets DOS_ONE
    bcs error
    jsr dos_open
    bcs error

block:
    lda #0
    sta waits
    tax
@fill:
    jsr next_random
    sta sent, x
    inx
    bne @fill
    jsr send_buffer
    bcs error
    jsr read_back
    bcs error
    jsr compare
    ldx #0
@count:
    inc blocks, x
    bne @counted
    inx
    cpx #4
    bne @count
@counted:
    lda blocks
    and #63
    bne block
    jsr report
    jmp block

; error — a line with the error, and the drive's own text if there is one.  Then it finds the drive
; again.
error:
    pha
    ldx #failed - texts
    jsr start_line
    pla
    jsr put_hex
    lda #' '
    jsr put
    ldx #0
@text:
    cpx dos_text_len
    beq @end
    lda dos_text, x
    jsr put
    inx
    cpx #24
    bne @text
@end:
    lda #ROW_WRONG + 1
    sta row
    jsr send_line
    lda #ROW_LINE
    sta row
    jmp find

; read_back — reads the buffer into got.  Returns carry clear, or carry set and A = error.
; A DOS 1 drive's B-P goes to byte 1 at least, so its byte 0 is read from its memory.
read_back:
    lda DOS_ONE
    ora #'0'
    jsr position
    bcs @out
    lda DOS_DEVICE
    ldx #BUS_SA_DATA | CHANNEL
    jsr bus_talk
    bcs @out
    ldy DOS_ONE
@byte:
    jsr bus_recv
    bcs @out
    sta got, y
    iny
    bne @byte
    jsr bus_untalk
    bcs @out
    lda DOS_ONE
    beq @good
    ldx #<DOS_ONE_BUFFER
    lda #>DOS_ONE_BUFFER
    ldy #1
    jsr dos_read_memory
    bcs @out
    lda dos_text
    sta got
@good:
    clc
@out:
    rts

; send_buffer — writes sent to the drive's buffer.  A DOS 1 drive's next byte goes to
; position 1 of the buffer at the earliest, so byte 0 is sent last and goes round to the start.
; Returns: carry clear, or carry set and A = error
; Clobbers: A, X, Y
send_buffer:
    lda DOS_ONE
    bne @one
    jmp dos_send_buffer
@one:
    lda #'1'
    jsr position
    bcs @out
    lda DOS_DEVICE
    ldx #BUS_SA_DATA | CHANNEL
    jsr bus_listen
    bcs @out
    ldy #1
@byte:
    clc
    cpy #0                      ; byte 0 goes last
    bne @send
    sec                         ; carry set for the last byte
@send:
    lda sent, y
    jsr bus_send
    bcs @out
    iny
    cpy #1
    bne @byte
    jmp bus_unlisten
@out:
    rts

; position — sends B-P with A as the position, '0' or '1', and reads the status.
; Returns: carry clear, or carry set and A = error
; Clobbers: A, X, Y
position:
    sta pointer + 6
    ldx #5
@text:
    lda to_start, x
    sta pointer, x
    dex
    bpl @text
    lda #<pointer
    sta DOS_CMD_PTR
    lda #>pointer
    sta DOS_CMD_PTR + 1
    lda #7
    jsr dos_command
    bcs @out
    jsr dos_status
@out:
    rts

; compare — counts the wrong bits in got.  Clobbers A, X, Y.
compare:
    ldy #0
@byte:
    lda got, y
    eor sent, y
    beq @next
    ldx #0
@bit:
    lsr a
    bcc @right
    pha
    txa
    pha
    ldx #0
@count:
    inc wrong, x
    bne @counted
    inx
    cpx #4
    bne @count
@counted:
    pla
    tax
    pla
@right:
    cmp #0
    bne @bit
    sty index
    lda lines_left
    beq @next
    dec lines_left
    jsr report_wrong
    ldy index
@next:
    iny
    bne @byte
    rts

report_wrong:
    ldx #wrong_byte - texts
    jsr start_line
    lda index
    jsr put_hex
    ldx #was_sent - texts
    jsr put_text
    ldx index
    lda sent, x
    jsr put_hex
    ldx #and_got - texts
    jsr put_text
    ldx index
    lda got, x
    jsr put_hex
    lda #ROW_WRONG
    sta row
    jsr send_line
    lda #ROW_LINE
    sta row
    rts

report:
    ldx #bytes - texts
    jsr start_line
    lda #0                      ; the bytes are the blocks and a low byte of 0
    sta num_val
    lda blocks
    sta num_val + 1
    lda blocks + 1
    sta num_val + 2
    lda blocks + 2
    sta num_val + 3
    jsr put_number
    ldx #wrong_bits - texts
    jsr put_text
    ldx #3
@copy:
    lda wrong, x
    sta num_val, x
    dex
    bpl @copy
    jsr put_number
    jmp send_line

; next_random — A = the next random byte.  Keeps X, Y.
next_random:
    lda random
    asl a
    rol random + 1
    bcc @no_carry
    eor #$2D
@no_carry:
    sta random
    eor random + 1
    rts

; bus_start — there is always time.
bus_start:
    clc
    rts

; bus_waiting — ends a wait after WAIT_LIMIT calls, about a second each, in a block.
bus_waiting:
    inc waits
    lda waits
    cmp #WAIT_LIMIT
    rts

; What dos.s uses of ieee488_id.s, for things this doesn't do.
dos_read_once:
    clc
    rts
is_dos_1_2:
dos_one_head:
    sec
    rts

; ---------------------------------------------------------------------------
.rodata
; ---------------------------------------------------------------------------

to_start:       .byte "B-P:2 "
texts:
title:          .byte "IEEE-488 CABLE TEST", 0
bytes:          .byte "BYTES ", 0
wrong_bits:     .byte " EACH WAY, WRONG BITS ", 0
wrong_byte:     .byte "WRONG BYTE ", 0
was_sent:       .byte " SENT ", 0
and_got:        .byte " GOT ", 0
failed:         .byte "ERROR ", 0
.assert * - texts < 256, error, "A text's offset is one byte"
