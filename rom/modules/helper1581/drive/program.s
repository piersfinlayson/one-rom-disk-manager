; program.s — our program in a 1581.  It stays there until the drive resets
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
.include "drive.inc"
.export start, burst_over, no_burst
.import send_burst, get_burst, send_order, get_order
.import __LATER_LOAD__, __LATER_RUN__, __LATER_SIZE__
.segment "PROGRAM"
; start: from the loader, once, with interrupts off
start:
    tsx
    stx STACK
    lda #$10                    ; ATN is polled, so it has no interrupt
    sta $400D
    lda #$80                    ; a job ends with a copy of its sector to its buffer.  In ROM that changes nothing
    sta BUFFER
    sta VERIFY                  ; and a write is compared with the disk
    ldy #0
move:                           ; from the page that the tables go over
    lda __LATER_LOAD__, y
    sta __LATER_RUN__, y
    iny
    cpy #<__LATER_SIZE__
    bne move
    ldx #0
each_byte:                      ; ORDER and ARRIVED
    stx VALUE
    txa
    ldy #7
from_send:
    lda send_order, y
    and VALUE
    cmp #1
    rol TMP
    lda get_order, y
    and VALUE
    cmp #1
    rol LOW
    dey
    bpl from_send
    lda TMP
    sta ORDER, x
    lda LOW
    sta ARRIVED, x
    inx
    bne each_byte
    stx CHANGED                 ; the DOS sets it when it starts
    stx M_NUMBER
    stx HOLD + 2
    dex
    stx OWNER                   ; no side, so nothing is pending
    jsr nothing_read

; wait: for the next message.  CLK is pulled after both lines have been released for 2.5 ms.  Each job ends here, from any depth of the stack
wait:
    ldx STACK
    txs
    lda #FREE
    sta BUS
    cli
again:
    ldx #0
still:
    lda BUS
    bmi attention
    and #$05
    bne again
    nop
    nop
    nop
    dex
    bne still
begin:
    lda BUS
    bmi attention
    and #$04
    bne message
    lda HOLD + 2                ; a hold ends after about 8 s without ATN
    beq begin
    inc HOLD
    bne begin
    inc HOLD + 1
    bne begin
    inc HOLD + 2
    jmp begin
attention:                      ; ATN.  A pulse shorter than 0.5 ms does nothing
    lda HOLD + 2
    bne hold_again
    ldx #100
pulse:
    lda BUS
    bpl again
    dex
    bne pulse
to_reset:                       ; it releases the lines
    sei
    jmp (RESET)
hold_again:
    lda #HOLDS
    sta HOLD + 2
held:                           ; ATNA follows ATN, so the drive's hardware doesn't pull DATA
    lda BUS
    asl a
    lda #0
    bcs atna
    lda #FREE
atna:
    sta BUS
    beq held
    bne again                   ; always taken
message:
    sta LAST                    ; the computer holds CLK for 0.5 ms before the first bit
    sei
    jsr bits
    bcs to_wait
    lda #<M_ADDRESS
    ldx #>M_ADDRESS
    ldy #2
    jsr crc
    bne to_wait
    lda M_ADDRESS
    cmp LISTEN
    beq request
    cmp #EVERY                  ; the computer has started, and has no record of any drive
    beq to_reset
to_wait:
    jmp wait
; bits: 16 bytes to M_ADDRESS, a bit for each change of CLK.  Carry set if ATN is pulled, or if a bit doesn't come for 65 ms
bits:
    ldy #0
byte:
    ldx #8
bit_:
    lda #0
    sta LIMIT
    lda #20
    sta LIMIT + 1
no_change:
    dec LIMIT
    bne in_time
    dec LIMIT + 1
    beq gone
in_time:
    lda BUS
    bmi gone
    eor LAST
    and #$04
    beq no_change
    eor LAST
    sta LAST
    lda BUS
    lsr a
    ror VALUE
    dex
    bne bit_
    lda VALUE
    sta M_ADDRESS, y
    iny
    cpy #16
    bne byte
    clc
    rts
gone:
    sec
    rts

request:
    lda M_LINE                  ; this drive answers
    ora #FREE
    sta BUS
    cli
    lda M_JOB
    and #$0F
    cmp #JOB_ANSWER
    beq send_answer             ; the answer was lost.  Its number says which it is
    tay
    ldx #9
    lda #0
    sta HOLD + 2
clean:
    sta ANSWER, x
    dex
    bne clean
    lda #S_UNFINISHED           ; this is what the computer gets if the job stops
    sta A_STATUS
    lda M_NUMBER
    sta ANSWER
    dey
    bne :+
    jmp read
:   dey
    bne :+
    jmp write
:   cpy #JOB_RESET - 2
    bne :+
    jmp to_reset
:
    cpy #JOB_ID - 2
    beq identify
    cpy #JOB_HOLD - 2
    bne done
    lda #HOLDS                  ; there is no answer, so the lines are free for the DOS of another drive
    sta HOLD + 2
    jmp wait
identify:                       ; the side with the disk's ID and its map
    lda #0
    sta CHANGED                 ; only here
    jsr nothing_read
    lda #2 * 39
    sta M_SIDE
    jsr read_job
    cmp #2
    bcc done
    ora #S_JOB
    bne answer                  ; always taken
disk_changed:
    lda #S_CHANGED
    bne answer                  ; always taken
; answer: A = status.  done is 0
done:
    lda #0
answer:
    sta A_STATUS
send_answer:
    jsr its_answer
    jmp wait
its_answer:
    jsr changed
    sta A_CHANGED
    lda BUS
    sta A_PORT
    lda #PULL_CLK
    sta BUS
    lda #<ANSWER
    ldx #>ANSWER
    ldy #2
    jsr crc
    lda #0                      ; PTR is still ANSWER
    ldx #16
; send: bytes A to X at PTR, in one burst
send:
    sta LAST
    stx COUNT
    sei
    lda #1
    jsr until                   ; the computer pulls DATA between bursts
    lda #FREE
    sta BUS
    jmp send_burst
burst_over:                     ; CLK pulled is busy when the drive sends, and DATA when the computer does
    lda M_LINE
    ora #FREE
    sta BUS
    cli
    rts
; until: the computer pulls line A.  It gives up after 65 ms
until:
    ldx #0
    ldy #40
isnt:
    bit BUS
    bne pulled
    dex
    bne isnt
    dey
    bne isnt
no_burst:                       ; the computer has stopped
    jmp wait
pulled:
job_ended:
    rts

; read_job: the DOS's job to read the side of M_SIDE, and again if it fails, as the DOS does.  It reads a header first, and can fail there before it has moved the head.  A
; protected disk can leave a bit in the controller's status that fails each header's read until a sector is read.  A = its result
read_job:
    jsr once
    cmp #2
    bcc job_ended
    sta LEFT                    ; any sector.  Its bytes don't count
    jsr one_sector
once:
    lda #JOB_READ_SIDE
; side_job: the DOS's job A on the side of M_SIDE.  A = its result.  2 or more is an error
side_job:
    pha
    lda M_SIDE
    lsr a
    tax
    inx
    stx RESULTS_AT
    ldx #0
    bcc first_side
    ldx #SECTORS
first_side:
    stx RESULTS_AT + 1
    ldx #0
    pla
    jmp DO_JOB

; read: the side, its answer, and a block for each sector that was asked for and is right.  Then the next side
read:
    jsr changed
    bne was_changed
    jsr read_side
    jsr changed
    beq the_same
was_changed:
    jmp disk_changed
the_same:
    lda WORST
    sta A_ERROR
    ldx #2
right_ones:
    lda RIGHT, x
    and M_MASK, x
    sta A_MASK, x
    sta M_MASK, x
    dex
    bpl right_ones
    lda #0
    sta A_STATUS
    jsr its_answer
    lda #0
    sta LEFT
each_block:
    ldx #0
    jsr in_mask
    beq next_block
    jsr block_crc
    jsr store_crc
    jsr changed                 ; a block with no sector's number ends it
    beq same_disk
    lda #$FF
    sta TAIL + 1
    jsr tail_crc
    jsr store_crc
same_disk:
    jsr its_page
    lda #0
send_bursts:
    pha
    clc
    adc #BURST
    tax
    pla
    jsr send
    lda COUNT
    bne send_bursts
    jsr its_tail
    lda #1
    ldx #11
    jsr send
next_block:
    inc LEFT
    lda LEFT
    cmp #SECTORS
    bne each_block
    lda M_NEXT                  ; read ahead.  CLK stays pulled
    cmp #$FF
    beq no_next
    sta M_SIDE
    jsr changed
    bne no_next
    jsr whole_side
no_next:
    jmp wait

; read_side: the side of M_SIDE to the cache, if it isn't there.  RIGHT = the sectors that could be read, and WORST
read_side:
    jsr whole_side
    bcc all_right
    jmp each_sector
; whole_side: the same with the DOS's job.  Carry set if it fails
whole_side:
    lda M_SIDE
    cmp HAVE
    clc
    beq all_right
    lda #$FF
    sta HAVE
    jsr read_job
    sta WORST
    cmp #2
    bcs all_right
have_all:                       ; the cache has all of the side.  Carry clear
    ldx #$FF
    stx RIGHT
    stx RIGHT + 1
    lda #$0F
    sta RIGHT + 2
    lda M_SIDE
    sta HAVE
    clc
all_right:
    rts
; each_sector: each sector of the disk by itself, because the DOS's job fails for a whole side.  One without a header would take 0.8 s, so the headers
; are read first
each_sector:
    jsr find_headers
    lda #0
    sta RIGHT
    sta RIGHT + 1
    sta RIGHT + 2
    sta WORST
    sta LEFT
each_pair:
    lda #3
    sta TRIES
    lda M_JOB
    cmp #ONE_TRY | JOB_READ
    bne a_try
    lda #1
    sta TRIES
a_try:
    jsr has_header
    lda #2                      ; the DOS's number for a sector without a header
    bcc cant_read
    ldx #0                      ; to the cache
    jsr one_sector
    cmp #2
    bcc pair_right
    dec TRIES
    bne a_try
cant_read:
    ldx WORST
    bne next_pair
    sta WORST
    beq next_pair               ; always taken: Z is WORST's
pair_right:
    ldx #RIGHT - M_MASK
    jsr set_pair
next_pair:
    inc LEFT
    inc LEFT
    lda LEFT
    cmp #SECTORS
    bne each_pair
    lda M_SIDE
    sta HAVE
    jmp motor_off

; in_mask: LEFT's bit of the mask at M_MASK + X, and TMP.  Z set if it's 0.  Clobbers A, X and Y
in_mask:
    txa
    pha
    lda LEFT
    lsr a
    lsr a
    lsr a
    sta TMP
    lda LEFT
    and #7
    tay
    pla
    clc
    adc TMP
    tax
    lda bit_table, y
    sta TMP
    and M_MASK, x
    rts
bit_table: .byte 1, 2, 4, 8, 16, 32, 64, 128
; set_pair: the bits of LEFT, which is even, and the sector after it in the mask at M_MASK + X.  clear_pair: clears them
set_pair:
    jsr in_mask
    asl a
    lda TMP
    asl a
    ora TMP
    ora M_MASK, x
    sta M_MASK, x
    rts
clear_pair:
    jsr in_mask
    lda TMP
    asl a
    ora TMP
    eor #$FF
    and M_MASK, x
    sta M_MASK, x
    rts
; in_pair: as in_mask, for LEFT and the sector after it
in_pair:
    jsr in_mask
    lda TMP
    asl a
    ora TMP
    and M_MASK, x
    rts
; block_crc: the CRC of sector LEFT in the cache with its number and the request's, to S.  Then PTR is TAIL.  They go into TAIL too
block_crc:
    lda LEFT
    sta TAIL + 1
    lda M_NUMBER
    sta TAIL + 2
    lda #0
    sta TAIL + 3
    sta TAIL + 4
tail_crc:
    jsr its_page
    jsr crc_start
    ldx #51
    jsr fives
    lda (PTR), y                ; Y = 255
    sta TAIL
    jsr its_tail
    ldx #1
    jmp fives
store_crc:
    ldx #5
its_crc:
    lda S, x
    sta TAIL + 5, x
    dex
    bpl its_crc
    rts
; crc: of Y fives at A/X, and into the 6 bytes after them.  Z set if those were right
crc:
    sta PTR
    stx PTR + 1
    tya
    pha
    jsr crc_start
    pla
    tax
    jsr fives
    ldx #$FA
    lda #0
    sta DIFFER
compare:
    lda (PTR), y
    eor <(S - $FA), x
    ora DIFFER
    sta DIFFER
    lda <(S - $FA), x
    sta (PTR), y
    iny
    inx
    bne compare
    lda DIFFER
    rts
crc_start:
    lda #$FF
    ldx #4
ones:
    sta S, x
    dex
    bpl ones
    lda #1
    sta S + 5
    rts
; fives: X fives from PTR on into the CRC.  Y = the bytes
fives:
    stx DIFFER
    ldy #0
    lsr S + 5
    lda S + 4
five:
    ldx #$FB
column:
    eor (PTR), y
    eor <(S - $FB), x
    rol a
    sta <(S - $FB), x
    iny
    inx
    bne column
    dec DIFFER
    bne five
    rol S + 5                   ; it was 0
    rts

; write: receives the blocks into the cache.  Nothing is written until every one is there.  The first message of a request has all of its sectors
write:
    lda #PULL_DATA
    sta BUS
    bit M_JOB
    bvc more_blocks
    jsr changed
    bne any_block               ; the answer says so, once the computer has sent them all
    lda #0
    sta HOLES
    lda M_MASK
    and M_MASK + 1
    cmp #$FF
    bne a_part
    lda M_MASK + 2
    cmp #$0F
    beq any_block
a_part:                         ; the cache needs the others
    jsr read_side
    ldx #2
each_hole:
    lda RIGHT, x
    ora M_MASK, x
    eor #$FF
    cpx #2
    bne whole_byte
    and #$0F
whole_byte:
    ora HOLES
    sta HOLES
    dex
    bpl each_hole
any_block:
    ldx #2
all_pending:
    lda M_MASK, x
    sta PENDING, x
    sta ASKED, x
    dex
    bpl all_pending
    lda M_SIDE
    sta OWNER
more_blocks:
    jsr nothing_read            ; the cache isn't what the disk has
    lda #0
    sta LEFT
each_get:
    ldx #0
    jsr in_mask
    beq next_get
    jsr its_page
    lda #0
get_bursts:
    pha
    clc
    adc #BURST
    tax
    pla
    jsr get
    lda COUNT
    bne get_bursts
    jsr its_tail
    lda #1
    ldx #11
    jsr get
    lda TAIL + 1
    cmp LEFT
    bne next_get
    lda TAIL + 2
    cmp M_NUMBER
    bne next_get
    jsr its_page
    ldy #255
    lda (PTR), y
    sta TAIL
    jsr tail_crc
    ldx #5
same_crc:
    lda S, x
    cmp TAIL + 5, x
    bne next_get
    dex
    bpl same_crc
    ldx #PENDING - M_MASK
    jsr in_mask
    beq next_get
    eor M_MASK, x
    sta M_MASK, x
next_get:
    inc LEFT
    lda LEFT
    cmp #SECTORS
    bne each_get
    lda #PULL_CLK               ; now the drive sends
    sta M_LINE
    sta BUS
    lda M_SIDE
    cmp OWNER
    bne out_of_order
    ldx #2
still_missing:
    lda PENDING, x
    sta A_MASK, x
    dex
    bpl still_missing
    ora A_MASK + 1
    ora A_MASK + 2
    beq to_disk
    lda #S_MISSING
    .byte $2C
out_of_order:
    lda #S_OUT_OF_ORDER
    .byte $2C
is_protected:
    lda #S_CANT_WRITE
to_answer:
    jmp answer
is_changed:
    jmp disk_changed
; get: bytes A to X to PTR, in one burst
get:
    sta LAST
    stx COUNT
    sei
    lda #4
    jsr until                   ; the computer pulls CLK between bursts
    lda #FREE
    sta BUS
    jmp get_burst

to_disk:
    lda #$FF                    ; a message that isn't a request's first starts nothing again
    sta OWNER
    jsr changed
    bne is_changed
    lda BUS
    and #$40
    beq is_protected
    lda HOLES
    beq whole
    jmp one_by_one
whole:
    jsr write_job
    bcc side_written
    jsr changed                 ; the second try isn't for another disk
    bne is_changed
    jsr write_job
    bcs its_error
side_written:
    jsr have_all
    jsr changed
    bne is_changed
    jmp done
; half_and_motor: how the controller writes on this half of the disk, which only the DOS's job to write sets, and the motor
half_and_motor:
    lda M_SIDE
    lsr a
    jsr SET_HALF
    jmp MOTOR_ON
; write_job: the DOS's job to write the cache to the side of M_SIDE.  It compares the side with the disk too.  A = its result, and carry set if it failed
write_job:
    lda M_SIDE
    lsr a
    sta CACHED
    lda #0
    rol a
    sta CACHED_SIDE
    lda #$80
    sta UNWRITTEN
    lda #JOB_WRITE_SIDE
    jsr side_job
    cmp #2
    rts
its_error:
    cmp #8
    beq is_protected
    jmp one_by_one

.segment "LATER"
; changed: A isn't 0 if the disk was changed or taken out.  Clobbers nothing else
changed:
    lda PORTA
    asl a
    lda CHANGED
    bcs still_in
    lda #1
    sta CHANGED
still_in:
    cmp #0
    rts
nothing_read:
    lda #$FF
    sta HAVE
    lda #0
    sta UNWRITTEN
    lda #NOT_CACHED
    sta CACHED
    rts
; its_page: PTR = the page of sector LEFT in the cache.  its_tail: PTR = TAIL
its_page:
    lda LEFT
    clc
    adc #>CACHE
    sta PTR + 1
    lda #<CACHE
    sta PTR
    rts
its_tail:
    lda #<TAIL
    sta PTR
    lda #>TAIL
    sta PTR + 1
    rts

; one_by_one: writes the sectors of the disk that differ from the cache, and then compares them all again, because a write can destroy the header after it
one_by_one:
    jsr nothing_read
    jsr find_headers
    lda #3
    sta TRIES
each_pass:
    jsr check_all
    lda A_MASK
    ora A_MASK + 1
    ora A_MASK + 2
    beq wrote_all
    lda TRIES
    beq wrote_all               ; what's wrong now is reported
    dec TRIES
    lda #0
    sta LEFT
each_write:
    ldx #0
    jsr in_answer
    beq next_write
    jsr has_header              ; without one it would take 0.8 s, 3 times
    bcc next_write
    jsr changed
    bne now_changed
    jsr write_sector
next_write:
    inc LEFT
    inc LEFT
    lda LEFT
    cmp #SECTORS
    bne each_write
    jmp each_pass
wrote_all:
    jsr motor_off
    jsr changed
    bne now_changed
    jmp done
now_changed:
    jmp disk_changed
; in_answer: A = the bits of LEFT and the sector after it in A_MASK
in_answer:
    jsr in_mask
    lda TMP
    asl a
    ora TMP
    and A_MASK, x
    rts
; check_all: A_MASK = the sectors of the request that aren't on the disk as they are in the cache, and A_ERROR for the first of them
check_all:
    ldx #4
    lda #0
none_wrong:
    sta A_MASK - 1, x
    dex
    bne none_wrong
    stx LEFT
each_check:
    ldx #ASKED - M_MASK
    jsr in_pair
    beq next_check
    jsr has_header
    lda #2
    bcc its_wrong
    ldx #1                      ; compared
    jsr one_sector
    cmp #2
    bcc next_check
its_wrong:
    ldx A_ERROR
    bne has_first
    sta A_ERROR
has_first:
    ldx #ASKED - M_MASK
    jsr in_pair
    pha
    ldx #0
    jsr in_mask
    pla
    ora A_MASK, x
    sta A_MASK, x
next_check:
    inc LEFT
    inc LEFT
    lda LEFT
    cmp #SECTORS
    bne each_check
    rts

; motor_off: as the DOS does after a job, a while later
motor_off:
    lda MOTOR
    ora #$10
    sta MOTOR
    lda #$FF
    sta MOTOR_TIME
    lda #$04
    sta MOTOR_TIME + 1
    rts

.segment "DISK"
; The sectors of the disk, with our own routines.  Each has two of the DOS's
; find_headers: SEEN = a bit for each sector of the disk that has a header on this track.  The head is there and the motor runs after the DOS's job
find_headers:
    lda M_SIDE                  ; a job that fails at its first header hasn't set the side
    and #$01
    jsr SET_SIDE
    jsr half_and_motor
    lda #0
    sta SEEN
    sta SEEN + 1
    lda #12
    sta TRIES
each_header:
    sei
    lda #$C8                    ; the next header
    jsr DO_COMMAND
    ldy #0
header_byte:
    lda COMMAND
    lsr a
    bcc header_over
    lsr a
    bcc header_byte
    lda BYTE
    sta TAIL, y
    iny
    bne header_byte             ; always taken
header_over:
    jsr command_over            ; a wrong header only costs the time to look for its sector
    lda M_SIDE
    lsr a
    cmp TAIL
    bne not_this
    ldx TAIL + 2
    beq not_this
    cpx #11
    bcs not_this
    lda #0
    sta TMP
    sec
its_bit:
    rol a
    rol TMP
    dex
    bne its_bit
    ora SEEN
    sta SEEN
    lda TMP
    ora SEEN + 1
    sta SEEN + 1
not_this:
    dec TRIES
    bne each_header
    rts
; has_header: carry set if sector LEFT has one.  Clobbers A and X
has_header:
    lda LEFT
    lsr a
    tax
    lda SEEN + 1
    sta TMP
    lda SEEN
shifted:
    lsr TMP
    ror a
    dex
    bpl shifted
    rts
; set_sector: the controller's registers for LEFT, and PTR
set_sector:
    jsr MOTOR_ON
    jsr its_page
    lda M_SIDE
    lsr a
    sta TRACK
    lda LEFT
    lsr a
    adc #1                      ; LEFT is even, so carry is clear
    sta SECTOR
    ldx #20                     ; the controller is slow to have them
settle:
    dex
    bne settle
    ldy #0
    rts
; one_sector: LEFT's to the cache if X is 0, or compared with it.  A = the DOS's number for the error, or 7 if it differs
one_sector:
    stx LOW
    lda #0
    sta DIFFER
    sei
    jsr set_sector
    lda #$88
    jsr DO_COMMAND
    ldx LOW
read_byte:
    lda COMMAND
    lsr a
    bcc read_over
    lsr a
    bcc read_byte
    lda BYTE
    cpx #0
    bne compare_it
    sta (PTR), y
next_read:
    iny
    bne read_byte
    inc PTR + 1
    bne read_byte               ; always taken
compare_it:
    eor (PTR), y
    beq next_read
    sta DIFFER
    jmp next_read
read_over:
    jsr command_over
    cmp #2
    bcs it_failed
    lda DIFFER
    beq it_failed
    lda #7
it_failed:
    rts
; write_sector: LEFT's from the cache
write_sector:
    sei
    jsr set_sector
    lda ONE_SECTOR
    and #$EF
    jsr DO_COMMAND
write_byte:
    lda COMMAND
    lsr a
    bcc write_over
    lsr a
    bcc write_byte
    lda (PTR), y
    sta BYTE
    iny
    bne write_byte
    inc PTR + 1
    bne write_byte              ; always taken
write_over:
; command_over: waits until the controller's command has ended.  A = the DOS's number for its error, 0 or 1 for none.  The DOS's own routine leaves a byte on
; the stack if a byte was lost, which happens when the disk is taken out.  Clobbers X
command_over:
    jsr WAIT_COMMAND
    cli
    lda COMMAND
    lsr a
    lsr a
    lsr a
    and #$0B
    tax
    lda ERRORS, x
    bcc not_lost
    lda #9
not_lost:
    rts
