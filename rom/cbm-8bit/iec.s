; iec.s — the Commodore serial bus, for a computer controlling its drives
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Provides the routines in bus_defs.s.  The pins are in each machine's
; iec_pins.s.
;
; The bus has three open-collector lines.  A line is low while any device
; pulls it and high once every device has released it.
;
;   ATN   Pulled by the computer while it sends commands to every device.
;   CLK   Pulled and released by the talker.
;   DATA  Pulled and released by the listener between bytes, and by the talker
;         for each bit.
;
; A byte is sent as follows:
;
;   1. The talker releases CLK when it has a byte to send.
;   2. The listener releases DATA when it can receive it.
;   3. For the last byte, the talker waits.  The listener pulls DATA after
;      200 us and releases it again.
;   4. The talker pulls CLK.  Then for each bit, the least significant first,
;      it puts the bit on DATA, releases CLK and pulls CLK.  A released DATA
;      is a 1.
;   5. The listener pulls DATA within 1 ms.
;
; The delays are counted in processor cycles.  The slowest machine here is a
; PAL C64 at 0.985 MHz and the fastest is a PAL VIC-20 at 1.108 MHz.  Each
; delay is long enough on the fastest.  With its screen on, a C64 loses up to
; 43 cycles at a time to the VIC-II, which only makes a delay longer.

    .include "bus_defs.s"
    .include "iec_pins.s"

.import bus_waiting
.import bus_start

.export bus_init
.export bus_listen
.export bus_unlisten
.export bus_talk
.export bus_untalk
.export bus_send
.export bus_recv
.ifndef CONFIG_CBM_NO_COMPARE
.export bus_pause
.endif

IEC_CMD_LISTEN      = $20
IEC_CMD_UNLISTEN    = $3F
IEC_CMD_TALK        = $40
IEC_CMD_UNTALK      = $5F

; Counts for iec_delay, which takes 5 cycles for each and 14 more.
IEC_DELAY_ATN       = 230       ; 1 ms, for every device to see ATN
IEC_DELAY_SETTLE    = 24        ; 120 us, for a device to act on ATN's release
IEC_DELAY_END       = 16        ; 80 us, the reply to the last byte

; The count for IEC_DELAY_BIT, 5 cycles for each.  With the instructions around it, CLK is
; pulled for 73 us or more in each bit.  A 1541 checks for a pulled CLK only about every
; 60 us, and bits are lost with 25 cycles less.
IEC_BIT_SETUP       = 4
IEC_DATA_RISE       = 10

; Passes of bus_recv's loop before a released CLK means the last byte.  A pass
; is 13 cycles on a C64 and 15 on a VIC-20.  The talker starts any other byte
; within 200 us.
IEC_PASSES_END      = 22

; For send_byte.  A device that was reset after ATN was pulled doesn't see it, so
; each second of the wait releases ATN and pulls it again.
;
; CLK stays released until every device has seen the release.  A device that isn't
; busy takes a pulled CLK as the start of a byte, and doesn't look at ATN until the
; byte is over.
;
; A 1571 that isn't busy doesn't look at ATN until the busy device is ready either.
; It then acts on the second pull late, and pulls DATA for up to 0.7 ms after the
; command.  So once the busy device is ready, ATN is released and pulled once more
; before the byte is sent.
SEND_AGAIN          = %01000000
SEND_LATE           = %00100000 ; ATN was pulled again

.macro IEC_DELAY_BIT count
    ldx #count
:   dex
    bne :-
.endmacro

; ---------------------------------------------------------------------------
.segment CONFIG_CBM_CODE
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; bus_init
; Sets up the pins and releases every line.
; Clobbers: A
; ---------------------------------------------------------------------------

bus_init:
    IEC_INIT
    rts

; ---------------------------------------------------------------------------
; bus_listen
; Makes a device the listener.  bus_send then sends to it.
; Input: A = address, X = secondary address
; Returns: carry clear, or carry set and A = BUS_ERR_
; Clobbers: A, X
; ---------------------------------------------------------------------------

bus_listen:
    jsr bus_start
    bcs bus_no_time
    ora #IEC_CMD_LISTEN
    jsr iec_attention
    bcs iec_out
    jsr atn_settle
    IEC_SAMPLE                  ; only the listener still pulls DATA
    bcs iec_absent
iec_out:
    rts

; ---------------------------------------------------------------------------
; bus_talk
; Makes a device the talker.  bus_recv then receives from it.
; Input: A = address, X = secondary address
; Returns: carry clear, or carry set and A = BUS_ERR_
; Clobbers: A, X
; ---------------------------------------------------------------------------

bus_talk:
    jsr bus_start
    bcs bus_no_time
    ora #IEC_CMD_TALK
    jsr iec_attention
    bcs iec_out
    jsr data_pull
    jsr atn_release
    jsr clk_release
    ldx #0
@turnaround:                    ; the talker pulls CLK once it takes over
    jsr iec_out                 ; a longer pass, and time for CLK to rise
    IEC_SAMPLE
    bpl @taken
    dex
    bne @turnaround
    beq iec_absent              ; always taken
@taken:
    clc
    rts

; ---------------------------------------------------------------------------
; bus_unlisten, bus_untalk
; End bus_listen and bus_talk.  Every line is released afterwards.
; Returns: carry clear, or carry set and A = BUS_ERR_
; Clobbers: A, X
; ---------------------------------------------------------------------------

bus_untalk:
    lda #IEC_CMD_UNTALK
    bne iec_end                 ; always taken
bus_unlisten:
    lda #IEC_CMD_UNLISTEN
iec_end:
    ldx #0                      ; no secondary address
    jsr iec_attention
    bcs iec_out
    jsr atn_settle
    jsr clk_release
    clc
    rts

; ---------------------------------------------------------------------------
; iec_absent, iec_timeout
; Release every line and return an error.  Reached by a branch or a jump, in
; place of the routine's own rts.
; Returns: carry set, A = BUS_ERR_
; ---------------------------------------------------------------------------

bus_no_time:                    ; nothing has been pulled
    lda #BUS_ERR_TIMEOUT
    rts                         ; carry is set
iec_absent:
    ldx #BUS_ERR_ABSENT
    bne iec_fail                ; always taken
iec_timeout:
    ldx #BUS_ERR_TIMEOUT
iec_fail:
    jsr atn_release
    jsr clk_release
    jsr data_release
    txa
    sec
    rts

; ---------------------------------------------------------------------------
; iec_attention
; Pulls ATN and sends a command byte to every device, then a secondary address.
; Leaves ATN and CLK pulled.
; Input: A = command byte, X = secondary address, or 0 for none
; Returns: carry clear, or carry set and A = BUS_ERR_
; Clobbers: A, X
; ---------------------------------------------------------------------------

iec_attention:
    sta BUS_BYTE
    stx BUS_TMP0
    jsr iec_pull_atn
    IEC_SAMPLE
    bcs iec_absent              ; any device pulls DATA when ATN is pulled
    lda BUS_BYTE                ; carry is clear, so not the last byte
    ldx #SEND_AGAIN
    jsr send_byte
    bcs @failed
    lda BUS_TMP0
    beq @out
    jsr bus_send                ; carry is still clear
    bcc @out
@failed:
    ; A device that wasn't addressed ignores the secondary address, so with no
    ; device at the address nothing receives it.  A 1581 that wasn't addressed
    ; also releases DATA about 20 us after the command byte, which can be before
    ; bus_send looks for it.
    bit BUS_TMP2                ; bit 7 set if a device was ready for it
    bmi iec_absent
    lda #BUS_ERR_TIMEOUT
@out:
    rts

; ---------------------------------------------------------------------------
; bus_send
; Sends a byte to the listener.  CLK is pulled at the start and at the end.
; While the listener is busy it calls bus_waiting about once a second.  CLK is
; pulled during the call, because a listener takes a CLK left released for 200 us
; as the start of the last byte.
; Input: A = byte, carry set if it is the last
; Returns: carry clear, or carry set and A = BUS_ERR_
; Clobbers: A, X
; ---------------------------------------------------------------------------

bus_send:
    ldx #0
send_byte:
    sta BUS_BYTE
    ror BUS_TMP1                ; bit 7 = last byte
    stx BUS_TMP2
    KEY_LOOK
@release:
    jsr clk_release
    ldx #0
    stx BUS_TMP3
@ready:                         ; the two loops take about a second
    IEC_SAMPLE
    bcs @go
    nop
    dex
    bne @ready
    KEY_LOOK                    ; much shorter than the 200 us in which CLK has to be pulled
    dec BUS_TMP3
    bne @ready

    bit BUS_TMP2
    bvs @again
    jsr clk_pull
    ldx #IEC_DELAY_SETTLE
    jsr iec_delay
    IEC_SAMPLE                  ; the listener may have become ready as CLK was
    bcs @go                     ; pulled, and then it takes the byte as started
    jsr iec_waiting
    bcc @release
@timeout:
    jmp iec_timeout

@again:                         ; SEND_AGAIN
    jsr atn_rest                ; every line is released
    jsr iec_waiting
    bcs @timeout
    lda #SEND_AGAIN | SEND_LATE
@pull:
    sta BUS_TMP2
    jsr iec_pull_atn
    jmp @release
@late:
    jsr atn_rest
    lda #SEND_AGAIN
    bne @pull                   ; always taken

@go:
    lda BUS_TMP2
    and #SEND_LATE
    bne @late
    sec
    ror BUS_TMP2                ; carry is set
    bit BUS_TMP1
    bpl @bits
    jsr data_low
    bcs @timeout
    ldx #0
@end_release:
    IEC_SAMPLE
    bcs @bits
    dex
    bne @end_release
    beq @timeout                ; always taken

@bits:
    jsr clk_pull
    sec                         ; a 1 behind bit 7 marks the end of the byte
    ror BUS_BYTE
@bit:
    bcs @one
    jsr data_pull
    bcc @clock                  ; always taken
@one:
    jsr data_release
@clock:
    IEC_DELAY_BIT IEC_BIT_SETUP
    jsr clk_release             ; for 28 us or more
    nop
    nop
    nop
    jsr clk_pull
    lsr BUS_BYTE
    bne @bit

    jsr data_release
    IEC_DELAY_BIT IEC_DATA_RISE
    jsr data_low
    bcs @timeout
iec_done:
    rts

; data_low — carry clear once a device pulls DATA, or set if none does.  Clobbers A, X.
data_low:
    ldx #0
@pass:
    IEC_SAMPLE
    bcc @out
    dex
    bne @pass
@out:
    rts

; ---------------------------------------------------------------------------
; bus_recv
; Receives a byte from the talker.  DATA is pulled at the start and at the end.
; While the talker is busy it calls bus_waiting about once a second.
; Returns: carry clear, A = byte and bit 7 of BUS_END set if it is the last
;          Otherwise carry set and A = BUS_ERR_
; Clobbers: A, X
; ---------------------------------------------------------------------------

bus_recv:
    KEY_LOOK
    ldx #0
    stx BUS_TMP3
@ready:                         ; the two loops take about a second
    IEC_SAMPLE
    bmi @go
    nop
    dex
    bne @ready
    KEY_LOOK
    dec BUS_TMP3
    bne @ready
    jsr iec_waiting
    bcc bus_recv
@fail:
    jmp iec_timeout

@go:
    lda #0
    sta BUS_END
    jsr data_release
    ldx #IEC_PASSES_END
@start:
    IEC_SAMPLE
    bpl @bits
    dex
    bne @start
    bit BUS_END                 ; the talker had its reply and sent nothing
    bmi @fail
    dec BUS_END
    jsr data_pull
    ldx #IEC_DELAY_END
    jsr iec_delay
    jsr data_release
    jmp @start                  ; X is 0, so 256 passes this time

@bits:
    lda #$80                    ; the 1 reaches carry with the eighth bit
    sta BUS_BYTE
@bit:
    ldx #0
@rise:                          ; twice, as another line's pulse can change DATA
    IEC_SAMPLE_TWICE @again
    bmi @sampled
@again:
    dex
    bne @rise
    beq @fail                   ; always taken
@sampled:
    ror BUS_BYTE
    ldx #0
@fall:
    IEC_CLK_IN
    beq @fallen
    dex
    bne @fall
    beq @fail                   ; always taken
@fallen:
    bcc @bit
    jsr data_pull
    lda BUS_BYTE
    clc
    rts

.ifndef CONFIG_CBM_NO_COMPARE
; ---------------------------------------------------------------------------
; bus_pause
; Leaves the bus alone.
; Input: A = milliseconds, 1 or more
; Clobbers: A, X
; ---------------------------------------------------------------------------

bus_pause:
    jsr delay_atn               ; 1 ms
    sec
    sbc #1
    bne bus_pause
    rts

.endif

; ---------------------------------------------------------------------------
; iec_pull_atn
; Pulls ATN and CLK, releases DATA and waits for every device to see it.
; Clobbers: A, X
; ---------------------------------------------------------------------------

iec_pull_atn:
    IEC_ATN_PULL
    jsr clk_pull
    jsr data_release
    jmp delay_atn

; ---------------------------------------------------------------------------
; iec_waiting
; Calls bus_waiting and keeps Y.
; Returns: carry from bus_waiting
; Clobbers: A, X
; ---------------------------------------------------------------------------

iec_waiting:
    tya
    pha
    jsr bus_waiting
    pla
    tay
    rts

; ---------------------------------------------------------------------------
; atn_settle, atn_rest, delay_atn, iec_delay
; atn_settle and atn_rest release ATN first, and wait for IEC_DELAY_SETTLE or
; IEC_DELAY_ATN.
; Input: iec_delay, X = count, 5 cycles each
; Returns: X = 0
; Clobbers: atn_settle and atn_rest, A
; ---------------------------------------------------------------------------

atn_settle:
    jsr atn_release
    ldx #IEC_DELAY_SETTLE
    bne iec_delay               ; always taken
atn_rest:
    jsr atn_release
delay_atn:
    ldx #IEC_DELAY_ATN
iec_delay:
    dex
    bne iec_delay
    rts

; ---------------------------------------------------------------------------
; The lines.  Each clobbers A, and keeps carry.
; ---------------------------------------------------------------------------

atn_release:
    IEC_ATN_RELEASE
    rts

clk_pull:
    lda #IEC_CLK_OUT
    bne iec_pull                ; always taken
data_pull:
    lda #IEC_DATA_OUT
iec_pull:
    ora IEC_LINES
    sta IEC_LINES
    rts

clk_release:
    lda #<~IEC_CLK_OUT
    bne iec_release             ; always taken
data_release:
    lda #<~IEC_DATA_OUT
iec_release:
    and IEC_LINES
    sta IEC_LINES
    rts
