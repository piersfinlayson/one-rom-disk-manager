; loading.s — puts our program in a drive
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
.include "helper.inc"
.import simple, limit_check, lines_free, pulled, send_bits, index, drive_y, fail_with
.import since, ports, has, msg, answer, drive, tries, no_id, target, kept, kept_id, its_part, piece, its_job, ask, wait_for, sent_now, answer_in
.export load
.segment "LOADING"
u1:     .byte "U1", $1D, "3 0 18 5"      ; $1D is a separator, and U0 with it does nothing in a 1571
u1_length = * - u1
i0:     .byte "I0"
i0_length = * - i0
uj:     .byte "UJ"
uj_length = * - uj
; load: our program in drive.  Carry set if it can't be.  The loader goes to each supported drive first, because one wrong bit can send U7 to another one
load:
    jsr dos_ready_l
    bcs load_fails
    jsr load_once
    bcc started_it
    lda no_id                   ; nothing has started, so the DOS goes on without a reset
    cmp drive
    beq load_fails
    jsr limit_check
    bcs load_fails
    jsr dos_ready_l             ; the loader resets the drive if the core was damaged
    bcs load_fails
    lda #<uj
    ldx #uj_length
    jsr dos_command
    dec tries
    bne load
load_fails:
    sec
    rts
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
    sta no_id                   ; nothing on the disk would be right without it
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
