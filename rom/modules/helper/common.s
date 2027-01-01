; common.s — the computer's half that every job uses
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; REQUIRES BASE 1.0
; REQUIRES DRIVE 1.0
; REQUIRES BUS 1.0
; ZERO_PAGE 21
.include "helper.inc"
.import load, part_identify, part_command, part_start, release_all, sector_error, part_to_dos
.export absent_drive, absent_syncs, pass
.export timed_receive, timed_end, order, index_bit, sent_now, receive_fives, message, its_job, ask, wait_for, pulled, answer_in, answer_there, verdict
.export stored, raw_bytes, crc, limit_start, limit_check, lines_free, send_bits, send_message, sealed, fail_with, need, simple, is_ours, release, hold_others
.export rank, is_right, crc_start, codes
.export ports, gone, part_held, index, drive_y, no_part, it_is, get_part
.export target, has, msg, answer, tail, want, asked, sectors, result_error, place, absent, differs, headers, syncs, tries, number, no_id, absent_track, kept, kept_id, none, drive, track, flags
.export since, count, sector, buffer, block, timeout, piece, its_part, limit, tables_are, operation, made_with, high_held, doing, slow, vars_end
.ifdef VIC
.export high_part, low_part
.endif

.segment "VARS"
has:    .res DRIVES             ; for each address on the bus
msg:    .res 16
answer: .res 16
block:  .res 2                  ; TRANSFER's
fields:                         ; from TRANSFER's block, in the order of offsets
drive:  .res 1
operation: .res 1
count:  .res 1
track:  .res 1
sector: .res 1
flags:  .res 1
timeout: .res 1
set:    .res 2
buffer: .res 2
asked:  .res 3                  ; the sectors of the request.  From here to clear_end each request starts with 0
want:   .res 3                  ; those that aren't right yet
absent: .res 3                  ; those without a header in this place
differs: .res 3                 ; read, but not right
headers: .res 3                 ; the sectors whose right header the drive has seen
syncs:  .res 1                  ; 0 until it has seen a sync mark
pass:   .res 1                  ; the jobs that ended, in this place of the head
place:  .res 1                  ; to read, 0 to 3
result_error: .res 1
kept:   .res 1                  ; the drive that was reset between two tries
clear_end:
kept_id: .res 2                 ; and its disk's ID
absent_track: .res 1            ; a track without any header, and its drive
absent_drive: .res 1
absent_syncs: .res 1            ; and whether it had a sync mark
sectors: .res 1                 ; on the track
tries:  .res 1                  ; one count for the request, with every load and every job that didn't end
target: .res 1                  ; the drive that is loaded
no_id:  .res 1                  ; the drive, if its DOS couldn't read the disk's ID
since:  .res 2                  ; when the request started
limit:  .res 1                  ; in 256 ms
number: .res 1
other:  .res 1
piece:  .res 1
tail:   .res 4                  ; of a sector that is decoded
its_part: .res 1
none:   .res 1                  ; four samples of released lines
tables_are: .res 1              ; 1 if the tables are there to read, and what none was
made_with: .res 1
high_held: .res 1               ; the part in the last 5 pages of the tables, + 1
doing:  .res 1                  ; the job, P_READING or P_WRITING: a write that finds no header needs a read, which puts the head right
fixed:  .res 1
slow:   .res 1                  ; 1 if the drive's bytes take a cycle more in some places
part_held: .res 1               ; the job's code, + 1
vars_end:

.segment "COMMON"
    MODULE 1, 1, 0, 1 << BASE | 1 << DRIVE, 0
    TABLE BASE, 0, 1, base, base_end
    TABLE DRIVE, 0, 1, drives, drives_end
    MODULE_END P_COUNT
base:
    jmp start
    jmp stop
base_end:
drives:
    jmp list
    jmp identify
    jmp transfer
    jmp command
drives_end:

start:
.ifdef VIC
    lda #0                      ; nothing is in RAM yet
    sta high_held
    sta part_held
    sta tables_are
.endif
    HIGH P_EVENTS
    bcs its_status
    jmp part_start
stop:
    HIGH P_EVENTS               ; a drive that isn't reset here is reset by the next ATN
    bcs list
    jmp release_all
list:
    clc
    rts
identify:
    sta block
    stx block + 1
    sty drive
    HIGH P_EVENTS
    bcs its_status
    jmp part_identify
command:
    sta block
    stx block + 1
    HIGH P_EVENTS
    bcs its_status
    jmp part_command
its_status:                     ; One ROM doesn't have the part.  A = BAD_MODULE
    rts

; release: Y = a drive less 8.  Our program ends in it, if it runs.  hold: it leaves the bus alone.  Both keep Y and drive
release:
    lda has, y
    bpl nothing
    and #<~(HAS_CORE | HAS_PART | LOADED)
    sta has, y
    ldx #JOB_RESET
    .byte $2C
hold:
    ldx #JOB_HOLD
    sty other
    lda drive
    pha
    jsr drive_y
    jsr simple_ask
    lda Z_RELEASE
    sta PORT_OUT
    pla
    sta drive
    ldy other
nothing:
    rts
; hold_others: every drive with our program but this one leaves the bus alone, because the DOS's protocol uses ATN
hold_others:
    ldy #DRIVES - 1
each_hold:
    lda has, y
    bpl next_hold
    tya
    clc
    adc #FIRST_DRIVE
    cmp drive
    beq next_hold
    jsr hold
next_hold:
    dey
    bpl each_hold
    rts
; index: Y = drive less 8, and A = what it has.  N set if our program runs
index:
    lda drive
    sec
    sbc #FIRST_DRIVE
    tay
    lda has, y
    rts
drive_y:                        ; drive = Y + 8, and A
    tya
    clc
    adc #FIRST_DRIVE
    sta drive
    rts
; is_ours: carry clear if drive is one that we support, and Y = drive less 8
is_ours:
    lda drive
    sec
    sbc #FIRST_DRIVE
    tay
    cmp #DRIVES
    bcs isnt
    lda has, y
    asl a
    asl a
    lda #0
    rol a
    eor #1
    lsr a
isnt:
    rts

; transfer: a job that ends without all of its sectors is done again, 3 times in each of the 4 places of the head.  One that doesn't end is 3 times at most,
; with the loads
transfer:
    sta Z_SOURCE
    stx Z_SOURCE + 1
    sta block
    stx block + 1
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
    cmp #P_WRITING + 1
    bcs leave_it
    jsr zone
    bcs leave_it
    lda sector
    clc
    adc count
    cmp sectors
    beq in_track
    bcs leave_it
in_track:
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
    jsr is_ours
    bcs not_this_one
    lda has, y
    bpl not_this_one
    HIGH P_EVENTS               ; our program runs in it
    bcs not_this_one
    jsr part_to_dos
not_this_one:
    jsr hold_others
    lda #UNSUPPORTED
    sec
    rts
enough:
    lda timeout
    jsr limit_start
    lda #3
    sta tries
    ldx #clear_end - asked - 1
    lda #0
none_yet:
    sta asked, x
    dex
    bpl none_yet
    ldx count
mark:
    dex
    txa
    pha
    ldy set + 1                 ; from $0100 on, or 0 for every sector
    beq marked
    jsr index_bit
    sta Z_TMP
    lda set
    sta Z_SOURCE
    lda set + 1
    sta Z_SOURCE + 1
    txa
    tay
    lda (Z_SOURCE), y
    and Z_TMP
    beq not_marked
marked:
    pla
    pha
    clc
    adc sector
    jsr index_bit
    pha
    ora want, x
    sta want, x
    pla
    ora asked, x
    sta asked, x
not_marked:
    pla
    tax
    bne mark
    lda operation               ; OP_READ is P_READING, and OP_WRITE P_WRITING
    sta doing
    jsr job_code                ; its part, if it isn't in RAM
    bcs go_leave
    lda #0
    sta fixed
    lda track                   ; the last request found no header on it
    cmp absent_track
    bne go
    lda drive
    cmp absent_drive
    bne go
    lda absent_syncs
    sta syncs
go_done:
    jmp all_done
go_leave:
    jmp leave_it
not_loaded:
    lda result_error
    bne go_done
    jsr index                   ; its ROM isn't one of ours, or it has failed 3 times.  Until the next IDENTIFY the DOS does it all
    and #<~SUPPORTED
    sta has, y
    jmp not_this_one
didnt:
    lda result_error
    bne go_done
    dec tries
    beq no_more
    jmp go
no_more:
    lda #DRIVE_TIMEOUT
    sta result_error
    bne go_done                 ; always taken
go:
    lda doing
    jsr job_code
    bcs go_leave
    jsr mask
    beq go_done
    jsr need                    ; our program in the drive
    bcs not_loaded
    jsr JOB_AT
    bcs didnt
    lda operation
    cmp doing
    beq it_ended
    sta doing                   ; the head is right now
    bne go                      ; always taken
it_ended:
    ldx #2
each_missing:                   ; a sector that it wanted and that has no right header isn't asked for again here
    lda answer + 1, x
    pha
    ora headers, x
    sta headers, x
    pla
    eor #$FF
    ora absent, x
    sta absent, x
    dex
    bpl each_missing
    lda answer + 4
    ora syncs
    sta syncs
    lda flags
    and #ONE_TRY
    bne all_done
    inc pass
    lda want
    ora want + 1
    ora want + 2
    beq all_done
    lda operation
    beq more_passes
    lda headers
    ora headers + 1
    ora headers + 2
    ora fixed
    bne more_passes
    inc fixed                   ; no header on the track, so the head can be between two
    ldx #2
    sta doing
no_absent:
    sta absent, x
    dex
    bpl no_absent
    bmi again                   ; always taken
more_passes:
    lda pass
    cmp #3
    bcs its_last
    jsr mask
    beq its_last
again:
    jmp go
its_last:
    lda operation               ; a write has one place of the head
    bne all_done
    ldx #2
    lda #0
    sta pass                    ; the next place
none_absent:
    sta absent, x
    dex
    bpl none_absent
    inc place
    lda place
    cmp #4
    bne again
all_done:
    jmp JOB_AT + 3
offsets: .byte T_DRIVE, T_OPERATION, T_COUNT + 3, T_TRACK + 1, T_SECTOR + 1, T_FLAGS, T_TIMEOUT, T_SET, T_SET + 1, T_BUFFER, T_BUFFER + 1
offsets_end:
; zone: sectors = those on the track.  Carry set if we don't have it
zone:
    jsr side
    cmp #36
    bcs no_zone
    ldy #4
look:
    dey
    cmp zone_tracks, y
    bcc look
    lda zone_sectors, y
    sta sectors
    clc
no_zone:
    rts
; side: A = the track on its side of the disk, and X = $80 for a 1571's second one
side:
    jsr index
    ldx #0
    and #IS_1571
    beq one_side
    lda track
    cmp #36
    bcc one_side
    sbc #35
    ldx #$80
    rts
one_side:
    lda track
    rts
zone_tracks: .byte 1, 18, 25, 31
zone_sectors: .byte 21, 19, 18, 17
; mask: the sectors to ask for, which are wanted and have a header as far as is known, to the message.  Z set if there are none
mask:
    lda #0
    sta Z_TMP
    ldx #2
each_mask:
    lda absent, x
    eor #$FF
    and want, x
    sta msg + 5, x
    ora Z_TMP
    sta Z_TMP
    dex
    bpl each_mask
    lda Z_TMP
    rts
; index_bit: A = the bit of number A in its byte, and X = the byte's index
index_bit:
    pha
    lsr a
    lsr a
    lsr a
    tax
    pla
    and #7
    tay
    lda bits, y
    rts
bits:   .byte 1, 2, 4, 8, 16, 32, 64, 128
; rank: A and Z_INDEX = how many of the request's sectors are before sector Z_SECTOR, which is its place in BUFFER.  Clobbers X and Y
rank:
    lda #0
    sta Z_INDEX
    ldy Z_SECTOR
before:
    dey
    bmi counted
    tya
    pha
    jsr index_bit
    and asked, x
    beq not_asked
    inc Z_INDEX
not_asked:
    pla
    tay
    bpl before                  ; always taken
counted:
    lda Z_INDEX
    rts
; is_right: sector A isn't wanted any more.  Clobbers A, X and Y
is_right:
    jsr index_bit
    eor #$FF
    and want, x
    sta want, x
    rts
; crc_start: what a CRC starts with, to S.  A = $FF.  Clobbers X
crc_start:
    lda #$FF
    ldx #4
ones:
    sta S, x
    dex
    bpl ones
    rts
codes:  .byte $0A, $0B, $12, $13, $0E, $0F, $16, $17, $09, $19, $1A, $1B, $0D, $1D, $1E, $15
; job_code: A = P_READING or P_WRITING.  Its part in RAM.  Carry set if One ROM doesn't have it, and then nothing has changed
job_code:
    clc
    adc #1
    cmp part_held
    beq have_it
    pha
    lda #0
    sta part_held
    pla
    pha
    sec
    sbc #1
    jsr get_part
    pla
    bcs no_part
    sta part_held
have_it:
    clc
no_part:
    rts
.ifdef VIC
; high_part: part A, which goes in the last 5 pages of the tables
high_part:
    clc
    adc #1
    cmp high_held
    beq have_it
    pha
    lda #0
    sta high_held
    pla
    pha
    sec
    sbc #1
    jsr low_part
    tax
    pla
    bcs its_code
    sta high_held
    rts
its_code:
    txa
    rts
; low_part: part A, which goes in the pages of the tables before those
low_part:
    ldy #0
    sty tables_are
.endif
get_part:                       ; from One ROM's RAM slot
    tay
    lda #<header
    ldx #>header
    jmp PART
; ports: the port's values, which are lost when a routine of the module ends
ports:
    lda PORT_OUT
    and #KEEP
    ora #IDLE_BITS
    sta Z_RELEASE
    ora #DATA_OUT
    sta Z_PULL
    lda Z_RELEASE
    ora #CLK_OUT
    sta Z_BUSY
.ifdef VIC
    lda PORT_IN
    and #CONST
    ora #CLK_IN | DATA_IN
.else
    lda Z_RELEASE
    ora #CLK_IN | DATA_IN
.endif
    sta Z_LAST
    lda #0
    ldx #4
sample:
    SHIFT
    eor Z_LAST
    dex
    bne sample
    sta none
    rts

; need: our program in drive.  Carry set if it isn't, and result_error if that is an error
need:
    jsr index
    bmi has_it
    and #LOADED                 ; it has gone, so the drive was switched off or reset, perhaps with another disk
    bne gone
    lda timeout                 ; in UPDATE there isn't time for a load, for example after a reset here
    cmp #3
    bcc gone
    jsr hold_others
    LOW P_LOADING
    bcs need_out
    jmp load
has_it:
    clc
need_out:
    rts
gone:
    lda #DRIVE_TIMEOUT
fail_with:
    sta result_error
    sec
    rts

; ask: the request in msg to drive, until it pulls its line.  Carry set if it doesn't within 0.13 s, and then it hasn't our program any more.  A drive that
; gave up an exchange listens again after 65 ms
ask:
    inc number
    lda number
    and #$7F
    sta msg + 1
ask_the_same:
    lda drive
    ora #$20
    sta msg
    jsr sealed
    lda #8
    sta Z_BURSTS
ask_again:
    jsr send_message
    bcs ask_out
    ldx #CLK_IN                 ; the line that it answers with
    lda Z_PULL                  ; DATA pulled: not ready to receive
    ldy msg + 8
    cpy #CLK_LINE
    beq its_line
    ldx #DATA_IN
    lda Z_BUSY
its_line:
    sta PORT_OUT
    txa
    ldy #1
    jsr pulled
    bcc ask_out
    lda Z_RELEASE
    sta PORT_OUT
    dec Z_BURSTS
    bne ask_again
    jsr index                   ; LOADED stays, so need finds out
    and #<~(HAS_CORE | HAS_PART)
    sta has, y
    sec
ask_out:
    rts
; simple: request X without anything more, and its answer
simple:
    jsr simple_ask
    bcs ask_out
    jmp answer_in
simple_ask:                     ; the drive pulling its line is all the answer that a reset and a hold have
    txa
    jsr its_job
    lda #CLK_LINE
    sta msg + 8
    jmp ask
sealed:                         ; the message's CRC, and the port's values
    lda #<msg
    ldx #>msg
    ldy #2
    jsr crc
    jmp ports
; send_message: once both lines have been released.  CLK is pulled for 0.5 ms first, because a tick can keep the drive from seeing it
send_message:
    jsr lines_free
    bcs ask_out
    lda Z_BUSY
    sta PORT_OUT
    ldx #110
held:
    dex
    bne held
    lda #<msg
    ldx #>msg
    ldy #16
; send_bits: Y bytes from A/X, a bit for each change of CLK, from the lowest.  Carry clear
send_bits:
    sta Z_SOURCE
    stx Z_SOURCE + 1
    sty Z_LAST
    ldy #0
bits_byte:
    lda (Z_SOURCE), y
    sta Z_TMP
    ldx #BYTE_LOOPS
byte_time:
    dex
    bne byte_time
    ldx #8
bits_bit:
    lda PORT_OUT
    and #<~DATA_OUT
    lsr Z_TMP
    bcc bit_0
    ora #DATA_OUT
bit_0:
    sta PORT_OUT                ; DATA first, and then the change of CLK
    eor #CLK_OUT
    sta PORT_OUT
    lda #BIT_LOOPS
    sec
bit_time:
    sbc #1
    bne bit_time
    dex
    bne bits_bit
    iny
    cpy Z_LAST
    bne bits_byte
    clc
    rts
; pulled: until the drive pulls line A, Y times 3 ms at most.  Carry set if it doesn't
pulled:
    ldx #0
looking:
    bit PORT_IN
    beq it_is
    dex
    bne looking
    dey
    bne looking
    sec
    rts
it_is:
    clc
    rts
; sent_now: the computer has sent, and the drive sends next.  It pulls CLK first
sent_now:
    lda Z_PULL
    sta PORT_OUT
    lda #CLK_IN
    ldy #4
    bne pulled                  ; always taken
; lines_free: waits until both lines are released for 3 ms.  Carry set after the limit
lines_free:
    lda Z_RELEASE
    sta PORT_OUT
free_again:
    ldx #FREE_LOOPS
free:
    lda PORT_IN
    and #CLK_IN | DATA_IN
    cmp #CLK_IN | DATA_IN
    bne not_free
    dex
    bne free
    clc
    rts
not_free:
    jsr limit_check
    bcc free_again
    rts
; wait_for: until line A is released.  Carry set after the limit
wait_for:
    ldx #0
waiting:
    bit PORT_IN
    bne it_is
    dex
    bne waiting
    pha
    jsr limit_check
    pla
    bcc waiting
    rts
; limit_start: the one limit of a request, 20 s, or 1 if A is less than 3
limit_start:
    ldx #20 * 1000 / 256
    cmp #3
    bcs not_idle
    ldx #1000 / 256
not_idle:
    stx limit
    jsr CLOCK
    sta since
    stx since + 1
    rts
; limit_check: carry set after it, and that is the request's error.  Sends PROGRESS too.  Keeps nothing
limit_check:
    jsr POLL
    bcs over
    jsr CLOCK
    sec
    sbc since
    txa
    sbc since + 1
    cmp limit
    bcs over
    rts
over:
    jmp gone

; answer_in: the drive's answer.  Until it's right, or the limit.  Carry set if there is none, or if its status isn't 0
answer_in:
    lda #CLK_IN
    jsr wait_for
    bcs answer_out
    TABLES_IN
    ldy #0
    lda #4
    jsr receive_fives
    jsr answer_there
    bcc verdict
stored:                         ; the drive still has it, also after a job that ended while the computer was sending
    jsr limit_check
    bcs answer_out
    lda #JOB_ANSWER
    jsr its_job
    lda #CLK_LINE
    sta msg + 8
    jsr ask_the_same
    bcc answer_in
answer_out:
    rts
; verdict: what the answer means.  The disk was changed, before anything else
verdict:
    lda answer + 3
    bpl not_there
    and #$7F
    sta answer + 3
    lda block                   ; the ROM counts it too
    sta Z_SOURCE
    lda block + 1
    sta Z_SOURCE + 1
    ldy #T_FLAGS
    lda (Z_SOURCE), y
    ora #KNOCKED
    sta (Z_SOURCE), y
    sta flags
not_there:
    lda #MEDIA_CHANGED
    ldx answer + 5
    bne is_error
    lda answer + 9
    bne a_status
    clc
    rts
a_status:
    jsr index
    and #<~HAS_PART             ; the next try sends the part again
    sta has, y
    lda answer + 9
    cmp #S_CANT_WRITE
    bne try_again
    lda answer + 8
    and #$10
    bne release_here            ; the head is between two tracks.  A reset puts it on one
    lda #WRITE_PROTECTED
is_error:
    jmp fail_with
release_here:                   ; the next load has to find the same disk
    lda drive
    sta kept
    lda answer + 6
    sta kept_id
    lda answer + 7
    sta kept_id + 1
    jsr index
    jsr release
try_again:
    sec
    rts
; answer_there: it's in RAW.  Carry set if it's damaged or another one
answer_there:
    lda #0
    ldx #16
    jsr raw_bytes
    TABLES_OUT
    lda Z_RELEASE
    sta PORT_OUT
    lda #<answer
    ldx #>answer
    ldy #2
    jsr crc
    bne try_again
    lda answer
    eor msg + 1
    cmp #1
    rts
; receive_fives: from five Y until Y = A, in bursts of 4
receive_fives:
    sta Z_END
a_burst:
    ldx #4
    jsr timed_receive
    ldx #12                     ; the drive has to see DATA pulled
is_seen:
    dex
    bne is_seen
    cpy Z_END
    bcc a_burst
    rts
; message: a request of job A for the track, with its side and the sectors of mask
message:
    jsr its_job
    lda sectors
    sta msg + 4
    lda track
    sta msg + 3
    jsr side
    stx msg + 9
    ora msg + 9
    sta msg + 9
    jmp mask
its_job:
    sta msg + 2
    rts
; raw_bytes: X bytes of the samples from five A, to answer
raw_bytes:
    stx Z_LAST
    sta Z_END
    ldy #0
raw_five:
    ldx #0
raw_column:
    lda column_lo, x
    sta Z_OUT
    lda column_hi, x
    sta Z_OUT + 1
    stx Z_INDEX
    sty Z_TMP
    ldy Z_END
    lda (Z_OUT), y
    eor none                    ; a line that is pulled is a 1, and order has the sample for each bit
    ldy #7
raw_bit:
    pha
    and order, y
    cmp #1
    rol Z_CHECK
    pla
    dey
    bpl raw_bit
    lda Z_CHECK
    ldy Z_TMP
    sta answer, y
    iny
    cpy Z_LAST
    beq raw_out
    ldx Z_INDEX
    inx
    cpx #5
    bne raw_column
    inc Z_END
    bne raw_five                ; always taken
raw_out:
    rts
column_lo: .byte <RAW, <RAW_1, <RAW_2, <RAW_3, <RAW_4
column_hi: .byte >RAW, >RAW_1, >RAW_2, >RAW_3, >RAW_4
order:  .byte ORDER
; crc: of Y fives from A/X, to S, and into the 6 bytes after them.  Z set if those were right.  The drive's has the same
crc:
    sta Z_SOURCE
    stx Z_SOURCE + 1
    sty Z_LAST
    jsr crc_start
    ldy #0
    sec
crc_five:
    ldx #$FB
crc_column:
    eor (Z_SOURCE), y
    eor <(S - $FB), x
    rol a
    sta <(S - $FB), x
    iny
    inx
    bne crc_column
    dec Z_LAST
    bne crc_five
    lda #0
    sta Z_CHECK
    rol a
    sta S + 5
    ldx #$FA
crc_compare:
    lda (Z_SOURCE), y
    eor <(S - $FA), x
    ora Z_CHECK
    sta Z_CHECK
    lda <(S - $FA), x
    sta (Z_SOURCE), y
    iny
    inx
    bne crc_compare
    lda Z_CHECK
    rts

; timed_receive: receives 5 bytes, X times, from index Y.  No branch in the loop is taken, so it takes the same time wherever it is
; GAP: the rest of a gap of n cycles, of which the code round it takes used.  START changes each bit $FE to two nops, which take a cycle more, on a PAL VIC-20 and
; an NTSC C64
.macro GAP n, longer, used
    .repeat longer
        bit $FE
    .endrepeat
    PAD (n) - (used) - 3 * (longer)
.endmacro
.ifdef VIC
FIRST_GAP = 25                  ; from releasing DATA to the first sample
.macro RX_GAP i, used
  .if i = 0 .or i = 6 .or i = 10 .or i = 14 .or i = 18
    GAP 16, 1, used
  .elseif i = 3 .or i = 7 .or i = 9 .or i = 11 .or i = 15
    GAP 17, 1, used
  .elseif i = 19
    GAP 18, 0, used
  .else
    GAP 16, 2, used
  .endif
.endmacro
.else
FIRST_GAP = 23
.macro RX_GAP i, used
  .if ((i) .mod 4) = 1
    GAP 15, 1, used
  .elseif ((i) .mod 4) = 3 .and (i) < 19 .or (i) = 12 .or (i) = 16 .or (i) = 18
    GAP 16, 1, used
  .else
    GAP 16, 0, used
  .endif
.endmacro
.endif
timed_receive:
    lda Z_RELEASE
    sta PORT_OUT                ; DATA released: ready
    PAD FIRST_GAP
timed_five:
    .repeat 5, B
    lda PORT_IN
    SHIFT
    .if B < 4
        RX_GAP B * 4, 8
    .else
        iny                     ; early, so the address it is stored at is one less
        RX_GAP B * 4, 10
    .endif
    eor PORT_IN
    SHIFT
    RX_GAP B * 4 + 1, 8
    eor PORT_IN
    SHIFT
    RX_GAP B * 4 + 2, 8
    eor PORT_IN
    .if B < 4
        sta RAW + B * FIVES + (B / 3) * ($100 - 3 * FIVES), y
        RX_GAP B * 4 + 3, 9
    .else
        sta RAW_4 - 1, y
    .endif
    .endrepeat
    dex
    beq timed_end
    RX_GAP 19, 16
    jmp timed_five
timed_end:
    lda Z_PULL
    sta PORT_OUT                ; DATA pulled: not ready
    rts
