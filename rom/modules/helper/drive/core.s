; core.s — the drive's core.  It stays in the drive until the drive resets
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
.include "drive.inc"
.export job_done = done
.export where, to_stop
.export looking, next_found
.export limit_one, limit_disk, idle_timer, answer, to_track, sync, crc, send, bursts, reading, next_header, bit_of, taken, wanted, writable, turns
.import PART
.segment "CORE_A"
; Slot 0's job, for the seek and for each tick of the timer
job:
    lda $00
    cmp #$D0
    bne seeked
    dec TICKS
    bne ticked
    ldy MODE
    beq idle
    jsr quiet
    dey
    beq wait                    ; the computer stopped: wait for the next message
    lda #S_TIME                 ; the disk: a byte never came
    cli                         ; for the limits of the answer
    jmp answer
idle:                           ; each 256 ticks, 3.8 s.  So a hold ends after 7.6 to 11.4 s without a change
    lda HOLD
    beq ticked
    dec HOLD
ticked:
    jmp $F99C                   ; the motor, the sensor and the half step
seeked:
    lda #1
    jmp $F969
; limit_one: 65 ms for the computer.  limit_disk: 195 ms for the disk.  Both start the timer
limit_one:
    lda #1
    .byte $2C
limit_disk:
    lda #3
    sta TICKS
    sta MODE
    lda #$FF
    bne timer                   ; always taken
; idle_timer: the DOS's own ticks, 14.8 ms, without a limit
idle_timer:
    lda #0
    sta MODE
    lda #$3A
timer:
    sta TIMER
    lda #$D0
    sta $00
    rts

; wait: for the next message.  CLK is pulled after both lines have been released for 2.5 ms.  Each job ends here, from any depth of the stack
wait:
    ldx #STACK
    txs
    lda #0
    sta BUS
    jsr idle_timer
    cli
again:
    lda HOLD                    ; a change starts the hold again
    beq plain
    lda #3
    sta HOLD
plain:
    ldx #150
still:
    lda BUS
    asl a
    bcs attention
    and #$0A
    bne again
    dex
    bne still
begin:
    lda BUS
    bmi attention
    and #$04
    beq begin
    sta LAST                    ; a tick can take the first 0.3 ms, so the computer holds CLK for 0.5 ms before the first bit
    ldx #M_ADDRESS
    ldy #0
    lda #16
    jsr bits
    bcs wait
    lda #M_ADDRESS
    ldx #0
    ldy #2
    jsr crc
    bne wait
    lda M_ADDRESS
    cmp LISTEN
    beq request
    cmp #EVERY                  ; the computer has started, and has no record of any drive
    beq to_reset
    bne wait                    ; always taken
attention:                      ; ATN.  A pulse shorter than 0.5 ms does nothing
    lda HOLD
    bne held
    ldx #46
pulse:
    lda BUS
    bpl again
    dex
    bne pulse
    beq to_reset                ; always taken
held:                           ; ATNA is as ATN, so the drive's hardware doesn't pull DATA
    lda BUS
    and #$80
    lsr a
    lsr a
    lsr a
    sta BUS
    bne held
    beq again                   ; always taken
to_reset:
    sei
    jsr quiet
    jmp $EAA0
; bits: A bytes to X/Y, a bit for each change of CLK.  The lines are released once it is ready.  Carry set if ATN is pulled
bits:
    stx PTR
    sty PTR + 1
    sta COUNT
    ldy #0
    sty BUS
byte:
    jsr limit_one               ; each byte starts the 65 ms again
    ldx #8
bit_:
    lda BUS
    asl a
    bcs gone
    lsr a
    eor LAST
    and #$04
    beq bit_
    eor LAST
    sta LAST
    lda BUS
    lsr a
    ror VALUE
    dex
    bne bit_
    lda VALUE
    sta (PTR), y
    iny
    cpy COUNT
    bne byte
    clc
gone:
    rts

request:
    lda M_LINE                  ; this drive answers
    sta BUS
    ldx #4
    lda M_JOB
    and #$3F
    cmp #JOB_ANSWER
    beq to_send                 ; the answer was lost.  Its number says which it is
    tay
    lda #0
    sta HOLD
clean:
    sta ANSWER, x
    dex
    bne clean
    lda #S_UNFINISHED           ; this is what the computer gets if the job stops
    sta A_STATUS
    lda M_NUMBER
    sta ANSWER
    sta NUMBER
    cpy HAVE
    beq run
    cpy #JOB_PART
    beq part
    cpy #JOB_ID
    beq identify
    cpy #JOB_RESET
    beq to_reset
    cpy #JOB_HOLD
    bne other
    sty HOLD                    ; the wait sets it to 16.  There is no answer, so the lines are free for the DOS of another drive
to_wait:
    jmp wait
run:
    jmp PART
other:                          ; only the status, or a job whose part isn't here
    lda #S_NO_PART
    cpy #JOB_PART
    bcc answer
    bcs done                    ; always taken
part:                           ; M_HEAD bytes to M_MASK, which are M_SECTORS fives, their CRC and what is left of a five
    lda #0                      ; so that nothing runs a part that isn't complete
    sta HAVE
    ldx M_MASK
    ldy M_MASK + 1
    lda M_HEAD
    jsr bits
    bcs to_wait
    lda #$08                    ; CLK pulled: now the drive sends
    sta BUS
    lda M_MASK
    ldx M_MASK + 1
    ldy M_SECTORS
    jsr crc
    bne to_send                 ; not finished
    lda M_TRACK
    sta HAVE
    bcc done                    ; always taken: crc leaves carry clear
identify:                       ; the DOS's seek reads a header, and puts the disk's ID at $12
    lda #0
    sta CHANGED                 ; only here
    sta HEADED
    lda #18                     ; and on a 1571's first side, because the other doesn't have it
    sta M_HEAD
    ldy #$B0
    jsr start_seek
    jsr seeking
    lsr a
    beq answer                  ; 1 is right
    ora #S_JOB
    .byte $2C
; answer: A = status.  done is 0
done:
    lda #0
answer:
    sta A_STATUS
to_send:
    jmp send_answer

; to_track: the head on the request's track, the headers of its sectors in TABLE, and its sectors in WANT.  Doesn't return if the disk was changed
to_track:
    jsr wanted
    lda CHANGED
    bne answer_changed
    ldy #$E0
    jsr start_seek
    lda M_TRACK
    cmp HEADED
    beq seeking
    jsr headers                 ; while the head moves
; seeking: until the seek has ended.  Returns its result
seeking:
    lda $00
    bmi seeking
    tay
    jsr limit_disk
    tya
    rts
; start_seek: job Y at the track and side of M_HEAD
start_seek:
    lda PORTA
    and #$FB
    ldx M_HEAD
    bpl side
    ora #$04
side:
    sta PORTA
    txa
    and #$7F
    sta $06
    jsr idle_timer              ; $1C07 is how long each step takes
    sty $00
    rts
; writable: doesn't return if nothing may be written now: another disk, a protected one, or the head between two tracks
writable:
    jsr found                   ; a disk that is taken out covers the sensor
    bcs answer_changed
    lda CTRL
    and #$11
    cmp #$10
    beq it_is
    lda #S_CANT_WRITE
    bne answer                  ; always taken
answer_changed:
    lda #S_CHANGED
    bne answer                  ; always taken

; sync: waits for a sync mark.  Carry set if there is none for 65 ms, or if the sensor changed
sync:
    lda #$EE                    ; a tick turns the signal for each byte off
    sta PCR
    jsr limit_disk
looking:
    bit CTRL
    bpl found
    lda TICKS
    cmp #3
    beq looking
none:
    sec
    rts
found:                          ; the first byte comes 25 cycles after the mark's end at the earliest
    lda DISK
    clv
    lda CTRL
    eor SENSOR
    and #$10
    ora CHANGED
    sta CHANGED
    bne none
    clc
it_is:
    rts
end_a:
    .assert end_a <= $04F4, error, "CORE_F starts at $04F4"

.segment "CORE_F"
send_answer:
    lda CHANGED
    sta A_CHANGED
    lda $12
    sta A_ID
    lda $13
    sta A_ID + 1
    lda CTRL
    sta A_PORT
    lda #$08
    sta BUS
    lda #<ANSWER
    ldx #>ANSWER
    ldy #2
    jsr crc
    lda #<ANSWER
    ldx #>ANSWER
    ldy #4
    jsr send
    jmp wait
; turns: counts TRIES down, once for each 65 ms.  N set once the search has ended
turns:
    lda FLAGS
    asl a
    bpl same_turn
    lda #$FF
    sta TURN
    dec TRIES
same_turn:
    lda TRIES
    rts
; wanted: WANT = the request's sectors
wanted:
    ldx #2
want:
    lda M_MASK, x
    sta WANT, x
    dex
    bpl want
    rts
; bit_of: LEFT's bit, TMP, and X = its byte.  Z set if it isn't in WANT
bit_of:
    lda LEFT
    lsr a
    lsr a
    lsr a
    tax
    lda LEFT
    and #7
    tay
    lda MASKS, y
    sta TMP
    and WANT, x
    rts
end_f:

.segment "CORE_D"
; bursts: Y fives at A/X, in bursts of 20 bytes, and the lines released: ready
bursts:
    sta PTR
    stx PTR + 1
    jsr limit_one
    tya
    lsr a
    lsr a
    sta BURSTS
    lda #0
    sta BUS
    rts
; send: Y fives from A/X
send:
    jsr bursts
burst:
    lda #$FF                    ; the two waits and the burst are less than 65 ms
    sta TIMER
    lda #20
    sta CNT
    lda #1
pulled:                         ; the computer pulls DATA between bursts
    bit BUS
    beq pulled
    ldy #0
ready:                          ; until it releases it
    bit BUS
    bne ready
snd:
    lda (PTR), y                ; 5
    tax                         ; 2
    and #$0F                    ; 2
    sta BUS                     ; 4  bits 3 and 1
    asl a                       ; 2
    and #$0F                    ; 2
    iny                         ; 2
    nop
    nop
    nop
    sta BUS                     ; 4  bits 2 and 0
    txa                         ; 2
    lsr a
    lsr a
    lsr a
    lsr a
    nop
    sta BUS                     ; 4  bits 7 and 5
    asl a                       ; 2
    and #$0F                    ; 2
    bit PAD                     ; 3
    dec CNT                     ; 5
    sta BUS                     ; 4  bits 6 and 4
    bne snd                     ; 3
    .assert >* = >snd, error, "the send loop crosses a page"
    nop
    nop
    lda PTR
    clc
    adc #20
    sta PTR
    lda #0
    sta BUS
    bcc same_page
    inc PTR + 1
same_page:
    dec BURSTS
    bne burst
    lda #$08                    ; busy
    sta BUS
    rts
quiet:                          ; releases the lines, and stops writing
    lda #0
    sta BUS
reading:
    lda #$EE
    sta PCR
    lda #0
    sta DISKDIR
    rts
; to_stop: the head to the stop, which is track 1, with the DOS's own job.  It needs no disk.  The next job waits until the head is there
to_stop:
    ldy #$C0
    jsr start_seek
    jmp seeking
end_d:

.segment "CORE_B"
; crc: of Y fives from A/X, to S, and into the 6 bytes after them.  Z set if those were right.  Carry clear.  26 cycles a byte.  A page may only end after a five
crc:
    stx PTR + 1
    sty COUNT
    tay
    lda #0                      ; so that Y is 0 at the end of a page
    sta PTR
    lda #$FF
    ldx #4
ones:
    sta S, x
    dex
    bpl ones
    sec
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
    tya
    bne same
    inc PTR + 1
same:
    lda S + 4
    dec COUNT
    bne five
    lda #0
    sta DIFFER
    rol a
    sta S + 5
    ldx #$FA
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
end_b:

.segment "CORE_C"
; headers: of the track in A, with the DOS's own routine
headers:
    sta HEADED
    sta $18
    lda $12
    sta $16
    eor $13
    eor $18
    sta TMP
    lda $13
    sta $17
    ldx M_SECTORS
    dex
header:
    stx LEFT
    stx $19
    txa
    eor TMP
    sta $1A
    sei                         ; a tick would set $31 while the DOS has it at 0
    jsr $F934
    cli
    lda LEFT
    asl a
    asl a
    adc LEFT
    tax
    ldy #0
copy:
    lda $24, y
    sta TABLE, x
    inx
    iny
    cpy #5
    bne copy
    ldx LEFT
    dex
    bpl header
    ldx #2
common:
    lda $29, x
    sta COMMON, x
    dex
    bpl common
    rts
end_c:

.segment "CORE_E"
; next_header: the next header that is right in all of its 8 bytes and is of a sector in WANT.  LEFT = the sector, TMP its bit and X = its byte in WANT.  Each
; right one goes into the answer.  Carry set after TRIES, or if sync returns it.  From its last byte to the next sync it takes 326 cycles of the 416 or
; more that there are
next_header:
    jsr turns
    bmi over
    jsr sync
    bcs over
next_found:                     ; after a sync mark that was found already
    ldy #0
header_byte:
    bvc header_byte
    clv
    lda DISK
    sta HEAD, y
    iny
    cpy #8
    bne header_byte
    inc A_SYNC                  ; the check counts them
    lda HEAD + 3
    asl a
    lda HEAD + 2
    rol a
    and #$1F
    tay
    lda CODES_HIGH, y
    sta LEFT
    lda HEAD + 3
    lsr a
    lsr a
    and #$1F
    tay
    lda CODES, y
    ora LEFT
    cmp M_SECTORS
    bcs next_header
    sta LEFT
    asl a                       ; all of it has to be as in TABLE
    asl a
    adc LEFT
    tax
    ldy #0
first:
    lda HEAD, y
    cmp TABLE, x
    bne next_header
    inx
    iny
    cpy #5
    bne first
    ldx #2
second:
    lda HEAD + 5, x
    cmp COMMON, x
    bne next_header
    dex
    bpl second
    jsr bit_of
    lda A_HEADERS, x
    ora TMP
    sta A_HEADERS, x
    lda TMP
    and WANT, x
    beq next_header
    clc
    rts
over:
    sec
    rts
; taken: the sector of the last bit_of isn't wanted any more.  Z set if none is
taken:
    lda WANT, x
    eor TMP
    sta WANT, x
    lda WANT
    ora WANT + 1
    ora WANT + 2
    rts
end_e:

.segment "CORE_G"
; where: reads a header of any track without a step.  Z set if the request is to be tried again.  The first time in a request it sets CYLINDER and the phase
; from the header, if that isn't of the request's track.  If the head isn't there the second time either, it goes to the stop, unless it has been there in
; this job.  Without a header nothing moves.  Each zone has its own speed, so it's read as on the track after it, on the track and on the one before
where:
    lda HEADER_ID               ; the DOS sets it from the header
    pha
    lda HEADER_ID + 1
    pha
    lda M_HEAD
    pha
    inc M_HEAD
    lda #3
    sta TRIES
as_on:
    lda M_HEAD
    and #$7F
    sta CYLINDER
    ldy #$B0
    jsr start_seek
    jsr seeking
    cmp #1
    beq a_header
    dec M_HEAD
    dec TRIES
    bne as_on
a_header:                       ; carry set if it read one
    tax                         ; 1 if it read one
    pla
    sta M_HEAD
    and #$7F
    sta CYLINDER
    pla
    sta HEADER_ID + 1
    pla
    sta HEADER_ID
    inc SOUGHT
    dex
    bne not_found
    lda HEADER_TRACK            ; the second side has other numbers in its headers, so only the difference counts
    sbc M_TRACK
    beq ends
    ldx SOUGHT
    dex
    bne lost
    clc
    adc CYLINDER
    sta CYLINDER
    jsr phase
again_:
    lda #0
not_found:
    rts
lost:
    bit M_JOB
    bpl ends
    lda #$80
    sta A_HEADERS + 2           ; the computer counts it
    jsr to_stop
    bne again_                  ; always taken: the job's result
ends:
    lda #1
    rts
; phase: the stepper's phase for CYLINDER, which is 0 on an odd track and 2 on an even one.  The DOS's reset sets phase 0 wherever the head is, and the next
; step can then go the wrong way.  Nothing if CYLINDER is 0, because no header has been read
phase:
    lda CYLINDER
    beq no_phase
    lsr a
    lda CTRL
    and #$FC
    bcs its_phase
    ora #$02
its_phase:
    sta CTRL
no_phase:
    rts
end_g:

.segment "CORE_V"                 ; $02A0 to $02B0, which a 1570's and 1571's interrupt uses: what $FF82 sets for one side, and bit 7 of $02AF, which stops the
    .res 9                      ; DOS from going back to 2 MHz.  A 1541 doesn't use them
    .byte $88, $9D
    .res 4
    .byte $88, 0
.segment "CORE_H"
    .res 7                      ; and HALF

.segment "START"
; start: from the loader, once.  A 1570 and 1571 can be at 2 MHz.  Four pieces go where they run, and this isn't used again.  The DOS sets $1C when it starts
.import __CORE_B_RUN__, __CORE_B_SIZE__, __CORE_E_LOAD__, __CORE_E_RUN__, __CORE_E_SIZE__, __CORE_F_RUN__, __CORE_F_SIZE__, __CORE_G_RUN__, __CORE_G_SIZE__
FROM = $69
TO   = $6B
.export start
start:
    ldx #STACK
    txs
    lda #$02                    ; ATN is polled
    sta $180E
    lda PORTA
    and #$DB
    sta PORTA
    lda #$05
    sta $62
    lda #$FA
    sta $63
    .assert <__CORE_E_LOAD__ = 0, lderror, "FROM starts at a page"
    ldx #0
    stx FROM
    lda #>__CORE_E_LOAD__
    sta FROM + 1
piece:
    lda pieces, x
    sta TO
    lda pieces + 1, x
    sta TO + 1
    ldy #0
move:
    lda (FROM), y
    sta (TO), y
    iny
    tya
    cmp pieces + 2, x
    bne move
    clc
    adc FROM
    sta FROM
    bcc no_page
    inc FROM + 1
no_page:
    inx
    inx
    inx
    cpx #pieces_end - pieces
    bne piece
    jsr phase
    jsr quiet                   ; A = 0
    ldx #HAVE - NUMBER
clear:
    sta NUMBER, x
    dex
    bpl clear
    sta CHANGED
    jmp wait
pieces:
    .word __CORE_E_RUN__
    .byte <__CORE_E_SIZE__
    .word __CORE_B_RUN__
    .byte <__CORE_B_SIZE__
    .word __CORE_F_RUN__
    .byte <__CORE_F_SIZE__
    .word __CORE_G_RUN__         ; last, because it goes where the first two were
    .byte <__CORE_G_SIZE__
pieces_end:
end_start:
