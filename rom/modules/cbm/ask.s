; ask.s — requests to a drive, and the limits
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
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

