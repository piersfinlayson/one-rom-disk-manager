; host.s — the ROM's tables for the simulator: iec.s as it is in the ROM, and a DRIVE_COMMAND like the ROM's.  sim.py does what traps have
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
    .setcpu "6502"
.import bus_listen, bus_unlisten, bus_talk, bus_untalk, bus_send, bus_recv
.export bus_start, bus_waiting
.export t_time, a_receive, get, t_find, found, table_base, table_drive, table_bus, table_screen, table_command, t_poll, t_clock, t_part, t_result, t_done, t_wait
BUS_END = $CD
P = $D0
.segment "CODE"
table_base:
    jmp t_poll
    jmp t_clock
    jmp t_part
table_drive:
    jmp t_done
    jmp t_done
    jmp t_done
    jmp drive_command
    jmp t_result
table_screen:
table_command:
table_bus:
    jmp a_listen
    jmp a_send
    jmp a_unlisten
    jmp a_talk
    jmp a_receive
    jmp a_untalk
t_poll:   rts
t_clock:  rts
t_part:   rts
t_result: rts
t_done:   rts
t_find:   rts
t_time:   rts
bus_waiting:
t_wait:   rts
bus_start: clc
    rts
status: bcc ok
    cmp #$80
    beq absent
    lda #$21
    sec
ok: rts
absent: lda #$23
    sec
    rts
a_listen: jsr bus_listen
    jmp status
a_unlisten: jsr bus_unlisten
    jmp status
a_talk: jsr bus_talk
    jmp status
a_untalk: jsr bus_untalk
    jmp status
a_send: cpx #1
    jsr bus_send
    jmp status
a_receive: jsr bus_recv
    bcs status
    ldx #0
    bit BUS_END
    bpl :+
    inx
:   rts
; drive_command: A/X = the block
drive_command:
    jmp t_find                  ; sim.py does what the ROM's head_find does, and goes on at found
found:
    sta P
    stx P + 1
    ldx #$50                    ; the zero page for modules is lost
    lda #$5A
:   sta 0, x
    inx
    bpl :-
    lda #<still
    sta P + 2
    lda #>still
    sta P + 3
    lda #7
    sta P + 4
    jsr send
    bcs status
    jsr t_time                  ; TIMEOUT counts from here
    lda P
    clc
    adc #10
    sta P + 2
    lda P + 1
    adc #0
    sta P + 3
    ldy #7
    lda (P), y
    sta P + 4
    jsr send
    bcs status
again:
    ldy #2
    lda (P), y
    ldx #$6F
    jsr bus_talk
    bcs failed
    ldy #6
get:
    jsr bus_recv
    bcs failed
    tax
    tya
    dey
    dey
    dey
    ldy #1
    cmp (P), y
    tay
    txa
    bcs full
    sta (P), y
    iny
full:
    bit BUS_END
    bpl get
    jsr bus_untalk
    jmp status
failed:
    jmp status
send:
    ldy #2
    lda (P), y
    ldx #$6F
    jsr bus_listen
    bcs out
    ldy #0
byte:
    lda (P + 2), y
    iny
    cpy P + 4
    jsr bus_send
    bcs out
    cpy P + 4
    bne byte
    jmp bus_unlisten
out: rts
still: .byte "M-W", $6A, 0, 1, $CF
