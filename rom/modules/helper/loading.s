; loading.s — puts our program in a drive
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
.include "helper.inc"
.import simple, limit_check, lines_free, pulled, send_bits, index, drive_y, fail_with
.import since, ports, has, msg, answer, drive, tries, no_id, target, kept, kept_id, its_part, piece, its_job, ask, wait_for, sent_now, answer_in
.export load
.import end_holds
.ifdef VIC
.import high_part
.endif
.segment "LOADING"
u1:     .byte "U1", $1D, "3 0 18 5"      ; $1D is a separator, and U0 with it does nothing in a 1571
u1_length = * - u1
i0:     .byte "I0"
i0_length = * - i0
uj:     .byte "UJ"
uj_length = * - uj
; load: our program in drive.  Carry set if it can't be.  The loader goes to each supported drive first, because one wrong bit can send U7 to another one
load:
    jsr load_it
    php
    HIGH P_EVENTS
    bcs still_held
    jsr end_holds               ; each other drive was on hold for it
still_held:
    plp
    rts
load_it:
    jsr dos_ready_l
    bcs load_dead
    jsr load_once
    bcc started_it
    lda no_id                   ; nothing has started, so the DOS goes on without a reset
    cmp drive
    beq load_fails
    jsr limit_check
    bcs load_fails
    jsr dos_ready_l             ; the loader resets the drive if the core was damaged
    bcs load_dead
    lda #<uj
    ldx #uj_length
    jsr dos_command
    dec tries
    bne load_it
load_fails:
    sec
    rts
load_dead:                      ; the DOS doesn't answer, and A says why.  The ROM's code would wait for it again
    jmp fail_with
started_it:
    jsr index
    ora #HAS_CORE | LOADED
    sta has, y
    lda kept                    ; the same disk as before our own reset
    cmp drive
    bne it_runs
    lda answer + 6
    eor kept_id
    bne another_disk
    lda answer + 7
    eor kept_id + 1
    bne another_disk
it_runs:
    clc
no_load:
    rts
another_disk:
    lda #MEDIA_CHANGED
    jmp fail_with
load_once:
.include "../cbm/each_drive.s"
    lda #<u1                    ; through the ROM, which first stops a 1541's DOS from knocking the head
    ldx #u1_length
    jsr dos_command
    bcs not_loaded_
    lda #6                      ; 18 and 5 have to be at $0006
    ldx #0
    ldy #2
    jsr peek
    bcs not_loaded_
    lda answer
    cmp #18
    bne its_wrong
    lda answer + 1
    cmp #5
    bne its_wrong
    lda #0                      ; last, all of the loader
    ldx #5
    tay
    jsr peek
    bcs not_loaded_
    bcc its_loader              ; always taken
its_wrong:
    sec
not_loaded_:
    rts
its_loader:
    lda drive                   ; U7, the drive's address, its complement and the sum of the ROM
    ora #$20
    sta u7 + 2
    eor #$FF
    sta u7 + 3
    jsr index                   ; one sum for every 1540 and 1541, JiffyDOS included, and one for a 1570 and 1571
    and #NEW_ROM
    lsr a
    lsr a
    tay
    lda sums_lo, y
    sta u7 + 4
    lda sums_hi, y
    sta u7 + 5
    lda #<u7
    ldx #>u7
    ldy #6
    jsr send_command
    bcs load_out
    jsr ports                   ; DRIVE_COMMAND has overwritten them
    jsr lines_free              ; the DOS has released its lines, and the loader pulls DATA when it has compared the ROM: 11 ms
    bcs load_out
    lda #DATA_IN
    ldy #40
    jsr pulled
    bcs load_out
    lda Z_BUSY                  ; CLK pulled: the loader releases DATA within 40 us
    sta PORT_OUT
    ldx #110
seen:
    dex
    bne seen
    ldx #5                      ; whole pages, and the loader has the order
    stx Z_LEFT
    lda #>core
a_page:
    tax
    lda #<core
    ldy #0
    jsr send_bits
    ldx Z_SOURCE + 1
    inx
    txa
    dec Z_LEFT
    bne a_page
    ldx #JOB_STATUS             ; the core releases DATA when it's ready
    jmp simple
load_out:
    rts
.include "../cbm/dos_command.s"
; send_loader: a page to the drive's buffer 2, as the data of a channel, and "#0" for U1.  I0 is first and through the ROM, because OPEN does the same by itself,
; and a 1541's DOS then knocks the head if it can't read track 18
send_loader:
    lda #<i0
    ldx #i0_length
    jsr dos_command
    bcs sent_out
    lda block_ + 6
    cmp #'0'
    beq channels
    lda block_ + 7              ; 22 and 23: the DOS found the sector's header, so it has the disk's ID
    and #<~1
    cmp #'2'
    beq first_open
    lda drive
    cmp target
    bne first_open
    ldx block_ + 7
    cpx #'9'                    ; 29: the DOS took the ID from a header that has another one.  The next try finds another header first
    beq wrong_id
    sta no_id                   ; nothing on the disk would be right without it
wrong_id:
    sec
    rts
first_open:                     ; after a command that failed on the disk the first OPEN fails too
    ldx #$F2
    lda #'2'
    jsr open
channels:
    ldx #$F2                    ; OPEN 2, "#2" and 3, "#0"
    lda #'2'
    jsr open
    bcs sent_out
    ldx #$F3
    lda #'0'
    jsr open
    bcs sent_out
    lda drive
    ldx #$62
    jsr LISTEN
    bcs sent_out
    ldy #1                      ; the second byte first, and the first last
sending:
    ldx #0
    tya
    bne more
    inx                         ; the last
more:
    lda loader, y
    jsr send_y
    bcs sent_out
    iny
    cpy #1
    bne sending
    jmp UNLISTEN
sent_out:
    rts
.include "../cbm/dos.s"
u7:     .byte "U7", 0, 0, 0, 0
sums_lo: .byte <SUM_1541, <SUM_1571
sums_hi: .byte >SUM_1541, >SUM_1571
block_: .res 32
block_size = * - block_

.segment "LOADED"
loader: .incbin "loader"
core:   .incbin "core"

; SENDER: sends a job's part, in pieces of 250 bytes at most, each with a CRC from the build.  A = the first one's place in the table
.macro SENDER name, pieces
name:
    .local a_piece, its_message, no_more, all_pieces
a_piece:
    sta piece
    tax
    ldy #0
its_message:                    ; the job, fives, address, the line and its bytes
    lda pieces, x
    sta msg + 3, y
    inx
    iny
    cpy #7
    bne its_message
    lda pieces, x
    sta Z_OUT
    lda pieces + 1, x
    sta Z_OUT + 1
    lda #JOB_PART
    jsr its_job
    jsr ask
    bcs no_more
    lda #DATA_IN                ; it's ready
    jsr wait_for
    bcs no_more
    lda Z_OUT
    ldx Z_OUT + 1
    ldy msg + 9
    jsr send_bits
    jsr sent_now
    bcs no_more
    jsr answer_in
    bcs no_more
    lda msg + 3
    bne all_pieces
    lda piece
    clc
    adc #9
    bne a_piece                 ; always taken
all_pieces:
    jsr index
    and #<~HAS_PART
    ora its_part
    sta has, y
    clc
no_more:
    rts
.endmacro
; msg + 5, 6 is the address and + 7 isn't used.  A piece's bytes are whole fives and its CRC
.macro PIECES file, its_job_, address, bytes
    .byte its_job_, (bytes - 6) / 5
    .word address               ; a page may only end after a five
    .byte 0, DATA_LINE, bytes
    .word file
.endmacro
.export send_r, send_w
.segment "DRIVE_R"
    SENDER send_r, pieces_r
pieces_r:                       ; the part to write overwrites where
    PIECES where_part, 0, $063D, WHERE_BYTES
    PIECES read_part, JOB_READ, $0551, READ_BYTES
where_part: .incbin "where"
.assert * - where_part = WHERE_BYTES, error, "WHERE_BYTES is the length of where"
read_part: .incbin "read"
.assert * - read_part = READ_BYTES, error, "READ_BYTES is the length of read"
.segment "DRIVE_W"
    SENDER send_w, pieces_w
pieces_w:
    PIECES write_1, 0, $0551, WRITE_1_BYTES
    PIECES write_2, JOB_WRITE, $0605, WRITE_2_BYTES
write_1: .incbin "write_1"
.assert * - write_1 = WRITE_1_BYTES, error, "WRITE_1_BYTES is the length of write_1"
write_2: .incbin "write_2"
.assert * - write_2 = WRITE_2_BYTES, error, "WRITE_2_BYTES is the length of write_2"
