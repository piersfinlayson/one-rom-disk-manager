; jobs.s — TRANSFER, reading and writing
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
.segment "PART1"
.org OVERLAY * 256
; The loop can't cross a page, so it's first
; send_burst: bytes Y to Z_END at Z_SOURCE, once the drive releases DATA.  CLK released is the start, and CLK is pulled after it.  A byte takes 67 cycles.
; build.py has the place of each two bits.  Carry set if the drive isn't ready within 65 ms.  Clobbers A and X
send_burst:
    lda Z_RELEASE
    sta with_0 + 1
    sta with_1 + 1
    sta with_2 + 1
    sta with_3 + 1
    lda #DATA_IN
    jsr is_ready
    bcs sent_out
    lda Z_RELEASE
    sta PORT_OUT
.macro PAIR with
    and #DATA_OUT | CLK_OUT
with:
    ora #0
    sta PORT_OUT
.endmacro
send_byte:
    lda (Z_SOURCE), y
.ifdef VIC
    asl a                       ; bits 4 and 0
    tax
    PAIR with_0
    txa
    ror a                       ; 5 and 1
    tax
    PAIR with_1
    txa
    lsr a                       ; 6 and 2
    tax
    PAIR with_2
    txa
    lsr a                       ; 7 and 3
    nop
    PAIR with_3
.else
    tax                         ; bits 5 and 4
    PAIR with_0
    txa
    lsr a                       ; 7 and 6
    lsr a
    PAIR with_1
    txa
    asl a                       ; 3 and 2
    asl a
    tax
    PAIR with_2
    txa
    asl a                       ; 1 and 0
    asl a
    PAIR with_3
.endif
    iny
    cpy Z_END
    bne send_byte
    .assert >* = >send_byte, error, "The loop crosses a page"
    PAD 12                      ; the drive has the last two bits
    lda Z_BUSY
    jmp settled
sent_out:
    rts

part_transfer:
    jsr the_block
    ldx #offsets_end - offsets - 1
each_field:
    ldy offsets, x
    lda (Z_SOURCE), y
    sta fields, x
    dex
    bpl each_field
    jsr is_ours
    bcs leave_it
    lda operation               ; the ROM's code does WRITE_SAME and COMPARE
    cmp #WRITE + 1
    bcs leave_it
    lda track
    beq leave_it
    cmp #TRACKS + 1
    bcs leave_it
    lda sector
    clc
    adc count
    cmp #2 * SIDE + 1
    bcs leave_it
    jsr index
    bmi enough
    lda timeout                 ; in UPDATE there isn't time for a load
    cmp #3
    bcc leave_it
    lda operation               ; the ROM's code doesn't write to a drive that a module controls
    bne enough
    lda count                   ; a few sectors take less time through the DOS than the load does
    cmp #LEAST
    bcs enough
leave_it:                       ; the ROM's code does it, through the DOS
    jsr to_dos
    jsr hold_others
    lda #UNSUPPORTED
    sec
    rts
not_loaded:                     ; its ROM isn't ours, or it has failed 3 times.  Until the next IDENTIFY the DOS does it all
    jsr index
    and #<~SUPPORTED
    sta has, y
    lda places_before                  ; but not half of a request
    beq leave_it
    lda #DRIVE_TIMEOUT
transfer_ends:
    sec
    rts
enough:
    lda #0
    sta base_sector
    sta places_before
    sta passes
    sta result_error
each_side:
    jsr mark_side
    beq side_done
    lda timeout
    jsr limit_start
    lda #6
    sta tries
    sta first_message
    jsr do_side
    bcs not_loaded
    jsr side_results
    bcs transfer_ends
side_done:
    lda base_sector
    bne sides_done
    lda #SIDE
    sta base_sector
    jsr all_before
    jmp each_side
sides_done:
    jsr the_block
    ldy #T_RETRIES
    lda passes
    sta (Z_SOURCE), y
    clc
    rts
all_before:                     ; the sectors of the first side
    lda #SIDE
    sta Z_SECTOR
    jsr rank
    sta places_before
    rts
offsets: .byte T_DRIVE, T_OPERATION, T_COUNT + 3, T_TRACK + 1, T_SECTOR + 1, T_FLAGS, T_TIMEOUT, T_SET, T_SET + 1, T_BUFFER, T_BUFFER + 1
offsets_end:

; mark_side: asked and want = the request's sectors on this side.  Z set if there are none
mark_side:
    ldx #side_end - asked - 1
    lda #0
    sta error_number
none_yet:
    sta asked, x
    dex
    bpl none_yet
    ldx #SIDE - 1
    stx Z_SECTOR
mark:
    lda Z_SECTOR
    jsr in_range
    bcs not_marked
    ldy set + 1                 ; from $0100 on, or 0 for every sector
    beq marked
    sty Z_SOURCE + 1
    ldy set
    sty Z_SOURCE
    jsr index_bit
    sta Z_TMP
    txa
    tay
    lda (Z_SOURCE), y
    and Z_TMP
    beq not_marked
marked:
    lda Z_SECTOR
    jsr index_bit
    pha
    ora asked, x
    sta asked, x
    pla
    ora want, x
    sta want, x
not_marked:
    dec Z_SECTOR
    bpl mark
    lda asked
    ora asked + 1
    ora asked + 2
    rts
; in_range: A = the place in the request of sector A of this side.  Carry set if it isn't in it
in_range:
    clc
    adc base_sector
    sec
    sbc sector
    bcc before_it
    cmp count
    rts
before_it:
    sec
    rts

; do_side: the sectors in want.  Carry set if our program can't be in the drive and nothing was done.  Errors are in result_error and bad
do_side:
    ldx #2                      ; what is left, without the ones that the drive couldn't do
    lda #0
    sta Z_TMP
each_left:
    lda bad, x
    eor #$FF
    and want, x
    sta msg + 5, x
    sta todo, x
    ora Z_TMP
    sta Z_TMP
    dex
    bpl each_left
    lda Z_TMP
    beq side_ends
    dec tries
    bmi no_more
    lda #0
    sta fresh
    jsr need
    bcs didnt_load
    lda fresh                   ; another program in the drive doesn't have the blocks that were sent before
    beq same_program
    jsr all_again
    jmp do_side
same_program:
    lda track
    sec
    sbc #1
    asl a
    ldx base_sector
    beq its_side
    ora #1
its_side:
    sta msg + 3
    ldx #NO_SIDE
    stx msg + 4
    lda #0
    sta Z_SECTOR
    sta msg + 9
    lda operation
    bne go_write
    lda asked                   ; after a whole side the drive reads the next one, while this one goes to the PC
    and asked + 1
    cmp #$FF
    bne not_ahead
    lda asked + 2
    cmp #$0F
    bne not_ahead
    ldx msg + 3
    inx
    cpx #2 * TRACKS
    bcs not_ahead
    stx msg + 4
not_ahead:
    jsr read_job
    jmp job_over
go_write:
    jsr write_job
job_over:
    lda result_error
    bne side_ends
    inc passes
    jmp do_side
side_ends:
    clc
    rts
no_more:
    lda #DRIVE_TIMEOUT
    sta result_error
    bne side_ends               ; always taken
didnt_load:
    lda result_error
    bne side_ends
    sec
    rts
all_again:                      ; to write, from the first message on
    lda operation
    beq all_wanted
    sta first_message
    ldx #2
each_again:
    lda asked, x
    sta want, x
    dex
    bpl each_again
all_wanted:
    rts

; read_job: one job of the drive.  Every block that is right goes to BUFFER
read_job:
    lda flags
    and #ONE_TRY
    beq its_tries
    lda #ONCE
its_tries:
    ora #JOB_READ
    sta msg + 2
    lda #CLK_LINE
    sta msg + 8
    jsr ask
    bcs read_out
    jsr one_answer
    bcs read_out
    jsr verdict
    bcs read_out
    ldx #2
each_come:                      ; the others can't be read
    lda answer + 1, x
    eor #$FF
    and todo, x
    ora bad, x
    sta bad, x
    lda answer + 1, x
    sta todo, x
    dex
    bpl each_come
    lda error_number
    bne next_block
    lda answer + 4
    sta error_number
next_block:
    jsr next_todo
    bcs read_out
    lda #CLK_IN
    jsr wait_for
    bcs read_out
    jsr receive_block
    bcs read_out
    lda tail + 1
    cmp #NO_SIDE                ; the disk was changed
    beq now_changed
    cmp Z_SECTOR
    bne block_over
    lda Z_SECTOR
    jsr is_right
block_over:
    jsr POLL
    inc Z_SECTOR
    bne next_block              ; always taken
now_changed:
    lda #MEDIA_CHANGED
    sta result_error
read_out:
    rts
; next_todo: Z_SECTOR = the next sector in todo, from Z_SECTOR on.  Carry set if there is none
next_todo:
    lda Z_SECTOR
    cmp #SIDE
    bcs none_left
    jsr index_bit
    and todo, x
    bne one_left
    inc Z_SECTOR
    bne next_todo               ; always taken
one_left:
    clc
none_left:
    rts
; its_place: A/X = the place of Z_SECTOR in BUFFER, and Z_SOURCE
its_place:
    jsr rank
    clc
    adc places_before
    adc buffer + 1
    tax
    stx Z_SOURCE + 1
    lda buffer
    sta Z_SOURCE
    rts
; receive_block: to BUFFER and tail.  Carry set if the drive stops.  A wrong one has another sector in tail + 1
receive_block:
    jsr its_place
    ldy #0
block_burst:
    jsr burst_end
    lda Z_SOURCE
    ldx Z_SOURCE + 1
    jsr receive
    bcs stopped
    tya
    bne block_burst
    jsr tail_burst
    jsr receive
    bcs stopped
    ldx #5
its_crc:
    lda tail + 5, x
    pha
    dex
    bpl its_crc
    jsr block_crc
    ldx #0
    stx Z_TMP
same_crc:                       ; block_crc has put the right one there
    pla
    eor tail + 5, x
    ora Z_TMP
    sta Z_TMP
    inx
    cpx #6
    bne same_crc
    lda tail + 2
    eor msg + 1
    ora Z_TMP
    beq block_right
    lda #SIDE                   ; no sector's
    sta tail + 1
block_right:
    clc
stopped:
    rts
burst_end:
    tya
    clc
    adc #32
    sta Z_END
    rts
tail_burst:
    lda #11
    sta Z_END
    lda #<tail
    ldx #>tail
    ldy #1
    rts
; block_crc: the CRC of the 256 bytes at Z_SOURCE and the sector and the number in tail, to tail + 5.  Clobbers A, X and Y
block_crc:
    ldy #255
    lda (Z_SOURCE), y
    sta tail
    jsr crc_start
    ldx #51
    sec
    jsr crc_fives
    lda Z_SOURCE + 1
    pha
    lda Z_SOURCE
    pha
    lda #<tail
    sta Z_SOURCE
    lda #>tail
    sta Z_SOURCE + 1
    ldx #1
    lda S + 4
    jsr crc_fives
    pla
    sta Z_SOURCE
    pla
    sta Z_SOURCE + 1
    jmp to_tail
crc_fives:
    ldy #0
block_five:
    .repeat 5, C
    eor (Z_SOURCE), y
    eor S + C
    rol a
    sta S + C
    iny
    .endrepeat
    dex
    bne block_five
    rts
to_tail:
    lda #0
    rol a
    sta S + 5
    ldx #5
each_crc:
    lda S, x
    sta tail + 5, x
    dex
    bpl each_crc
    rts

; write_job: one job of the drive.  It writes once it has every block of the request
write_job:
    lda #JOB_WRITE
    ldx first_message
    beq not_first
    lda #JOB_WRITE | ONCE
not_first:
    sta msg + 2
    lda #DATA_LINE              ; because the computer sends next
    sta msg + 8
    jsr ask
    bcs write_out
each_send:
    jsr next_todo
    bcs all_sent
    lda #DATA_IN
    jsr wait_for
    bcs write_out
    jsr send_block
    bcs write_out
    jsr POLL
    inc Z_SECTOR
    bne each_send               ; always taken
all_sent:
    jsr sent_now
    bcs write_out
    jsr answer_in
    bcs not_written
    ldx #2
each_written:
    lda answer + 1, x
    sta bad, x
    and asked, x
    sta want, x
    dex
    bpl each_written
    lda answer + 4
    sta error_number
write_out:
    rts
not_written:
    lda result_error
    bne write_out
    lda answer + 9
    cmp #S_MISSING
    bne go_again
    ldx #2
each_missing:
    lda answer + 1, x
    sta want, x
    dex
    bpl each_missing
    inx                         ; 0
    lda #0
    sta first_message
    rts
go_again:
    jmp all_again
; send_block: sector Z_SECTOR.  Carry set if the drive stops
send_block:
    lda Z_SECTOR
    sta tail + 1
    lda msg + 1
    sta tail + 2
    lda #0
    sta tail + 3
    sta tail + 4
    jsr its_place
    ldy #0
to_stage:                       ; BUFFER can start anywhere, and the send loop would take a cycle more after a page's end
    lda (Z_SOURCE), y
    sta STAGE, y
    iny
    bne to_stage
    sty Z_SOURCE
    lda #>STAGE
    sta Z_SOURCE + 1
    jsr block_crc
    ldy #0
send_bursts:
    jsr burst_end
    jsr send_burst
    bcs sent_out_
    tya
    bne send_bursts
    jsr tail_burst
    sta Z_SOURCE
    stx Z_SOURCE + 1
    jmp send_burst
sent_out_:
    rts

; side_results: each sector's result.  Carry set if the request ends, with A = its STATUS
side_results:
    lda #0
    sta Z_SECTOR
each_result:
    lda Z_SECTOR
    jsr index_bit
    sta Z_TMP
    and asked, x
    beq no_result
    lda Z_TMP
    and want, x
    beq tell                    ; 0: right
    lda result_error
    bne no_result               ; the error is for the ones that aren't right
    lda operation
    bne it_failed
    jsr its_place
    ldy #0
    tya
zero:                           ; a sector that can't be read
    sta (Z_SOURCE), y
    iny
    bne zero
it_failed:
    lda #1
tell:
    pha
    lda Z_SECTOR
    pha                         ; the zero page for modules can be lost
    jsr in_range
    tay
    pla
    sta piece
    pla
    tax
    tya
    jsr SECTOR_RESULT
    lda piece
    sta Z_SECTOR
    bcs its_error
no_result:
    inc Z_SECTOR
    lda Z_SECTOR
    cmp #SIDE
    bne each_result
    lda result_error
    cmp #1                      ; carry set if there is one
    rts
its_error:                      ; the request ends, and its message is in the other part
    pla
    pla
    jmp transfer_error
tail:   .res 11                 ; the end of a block: its last byte, the sector, the number, 2 of 0 and the CRC
.assert * <= STAGE, error, "The part with the jobs is too long"
