; ieee488.s — the IEEE-488 bus, for a computer controlling its drives
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Provides the routines in bus_defs.s.  The pins are in each machine's
; ieee488_pins.s.
;
; A line is low while any device pulls it.  A data line is pulled for a 1.  The others:
;
;   ATN   Pulled by the computer while it sends commands to every device.
;   DAV   Pulled by the talker while the data lines have a byte.
;   NRFD  Pulled by a listener until it is ready for a byte.
;   NDAC  Pulled by a listener until it has read the byte.
;   EOI   Pulled by the talker with the last byte.
;
; Each step of sending a byte waits for the one before, so none has a time limit:
;
;   1. The talker puts the byte on the data lines and waits for NRFD to be released.
;   2. It pulls DAV.
;   3. The listener pulls NRFD, reads the byte and releases NDAC.
;   4. The talker releases DAV, and the listener pulls NDAC.
;
; While ATN is pulled every device is a listener.

    .include "bus_defs.s"
    .include "ieee488_pins.s"

.import bus_waiting
.import bus_start

.export bus_init
.export bus_listen
.export bus_unlisten
.export bus_talk
.export bus_untalk
.export bus_send
.export bus_recv
.export bus_pause

IEEE_CMD_LISTEN     = $20
IEEE_CMD_UNLISTEN   = $3F
IEEE_CMD_TALK       = $40
IEEE_CMD_UNTALK     = $5F

; Counts for ieee_delay, which takes 5 cycles for each and 14 more.
IEEE_DELAY_MS       = 198       ; 1 ms at 1 MHz
IEEE_DELAY_ATN      = 20        ; for every device to see ATN

; How often bus_listen reads NDAC after ATN is released, 14 cycles each.
IEEE_LOOKS          = 100

; ---------------------------------------------------------------------------
.segment CONFIG_CBM_CODE
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; bus_init
; Releases every line.
; Clobbers: A
; ---------------------------------------------------------------------------

bus_init:
    IEEE_INIT
    rts

; ---------------------------------------------------------------------------
; bus_talk
; Makes a device the talker.  bus_recv then receives from it.  A missing device isn't found
; until bus_recv has waited for it.
; Input: A = address, X = secondary address
; Returns: carry clear, or carry set and A = BUS_ERR_
; Clobbers: A, X
; ---------------------------------------------------------------------------

bus_talk:
    jsr bus_start
    bcs bus_no_time
    ora #IEEE_CMD_TALK
    jsr ieee_attention
    bcs ieee_out
    IEEE_NRFD_PULL
    IEEE_NDAC_PULL
    bne ieee_release            ; always taken

; ---------------------------------------------------------------------------
; bus_unlisten, bus_untalk
; End bus_listen and bus_talk.  Every line is released afterwards.
; Returns: carry clear, or carry set and A = BUS_ERR_
; Clobbers: A, X
; ---------------------------------------------------------------------------

bus_untalk:
    lda #IEEE_CMD_UNTALK
    .byte $2C                   ; bit, over the lda
bus_unlisten:
    lda #IEEE_CMD_UNLISTEN
    ldx #0
    jsr ieee_attention
    bcs ieee_out
ieee_release:
    IEEE_ATN_RELEASE
    clc
ieee_out:
    rts
bus_no_time:                    ; nothing has been pulled
    lda #BUS_ERR_TIMEOUT
    rts                         ; carry is set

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
    ora #IEEE_CMD_LISTEN
    jsr ieee_attention
    bcs ieee_out
    IEEE_ATN_RELEASE
    ldx #IEEE_DELAY_ATN         ; the devices that aren't the listener release NDAC
    jsr ieee_delay
    ldx #IEEE_LOOKS
@look:
    lda IEEE_PORT
    lsr a                       ; IEEE_NDAC_IN
    bcc ieee_out                ; only the listener still pulls it
    dex
    bne @look
    ; fall through

.assert IEEE_NDAC_IN = 1, error, "bus_listen shifts NDAC out"

; ---------------------------------------------------------------------------
; ieee_absent, ieee_timeout
; Release every line and return an error.  Reached by a branch or a jump, in place of
; the routine's own rts.
; Returns: carry set, A = BUS_ERR_
; ---------------------------------------------------------------------------

ieee_absent:
    ldx #BUS_ERR_ABSENT
    .byte $2C                   ; bit, over the ldx
ieee_timeout:
    ldx #BUS_ERR_TIMEOUT
    jsr bus_init
    txa
    sec
    rts

; ---------------------------------------------------------------------------
; ieee_attention
; Pulls ATN and sends a command byte to every device, then a secondary address.  Leaves
; ATN pulled.
; Input: A = command byte, X = secondary address, or 0 for none
; Returns: carry clear, or carry set and A = BUS_ERR_
; Clobbers: A, X
; ---------------------------------------------------------------------------

ieee_attention:
    pha
    stx BUS_TMP0
    IEEE_ATN_PULL               ; before NDAC is released, which is otherwise the end of a
    IEEE_NRFD_RELEASE           ; byte from the talker
    IEEE_NDAC_RELEASE
    ldx #IEEE_DELAY_ATN
    jsr ieee_delay
    pla
    clc
    jsr bus_send
    bcs ieee_out
    lda BUS_TMP0
    beq ieee_out                ; carry is clear
    ; fall through, with carry clear

; ---------------------------------------------------------------------------
; bus_send
; Sends a byte to the listener, or to every device while ATN is pulled.  While a
; listener is busy it calls bus_waiting about once a second.
; Input: A = byte, carry set if it is the last
; Returns: carry clear, or carry set and A = BUS_ERR_
; Clobbers: A, X
; ---------------------------------------------------------------------------

bus_send:
    eor #$FF
    sta BUS_BYTE
    lda IEEE_PORT               ; a listener always pulls one of these before DAV
    and #IEEE_NRFD_IN | IEEE_NDAC_IN
    eor #IEEE_NRFD_IN | IEEE_NDAC_IN
    beq ieee_absent
    bcc @not_last
    IEEE_EOI_PULL
@not_last:
    lda BUS_BYTE
    sta IEEE_DATA_OUT

    bit IEEE_PORT               ; most are ready already
    bvs @ready
@wait_ready:
    ldx #0
    stx BUS_TMP3
@busy:                          ; the two loops take about a second
    bit IEEE_PORT
    bvs @ready
    nop
    nop
    dex
    bne @busy
    dec BUS_TMP3
    bne @busy
    jsr ieee_waiting
    bcc @wait_ready
@timeout:
    bcs ieee_timeout            ; always taken
@ready:
    IEEE_DAV_PULL

@wait_read:
    ldx #0
    stx BUS_TMP3
@reading:
    lda #IEEE_NDAC_IN
    bit IEEE_PORT
    bne @read
    nop
    dex
    bne @reading
    dec BUS_TMP3
    bne @reading
    jsr ieee_waiting
    bcc @wait_read
    bcs @timeout                ; always taken
@read:
    IEEE_DAV_RELEASE
    lda #$FF
    sta IEEE_DATA_OUT
    IEEE_EOI_RELEASE
    clc
    rts

.assert IEEE_NRFD_IN = %01000000, error, "bus_send reads NRFD as V"

; ---------------------------------------------------------------------------
; bus_recv
; Receives a byte from the talker.  NRFD and NDAC are pulled at the start and at the end.
; While the talker is busy it calls bus_waiting about once a second.
; Returns: carry clear, A = byte and bit 7 of BUS_END set if it is the last
;          Otherwise carry set and A = BUS_ERR_
; Clobbers: A, X
; ---------------------------------------------------------------------------

bus_recv:
    IEEE_NRFD_RELEASE
    bit IEEE_PORT
    bpl @valid
@wait_valid:
    ldx #0
    stx BUS_TMP3
@busy:                          ; the two loops take about a second
    bit IEEE_PORT
    bpl @valid
    nop
    nop
    dex
    bne @busy
    dec BUS_TMP3
    bne @busy
    jsr ieee_waiting
    bcc @wait_valid
@timeout:
    jmp ieee_timeout
@valid:
    IEEE_NRFD_PULL
    lda IEEE_PIA1_A
    eor #$FF
    asl a                       ; IEEE_EOI_IN to bit 7
    sta BUS_END
    lda IEEE_DATA_IN
    eor #$FF
    sta BUS_BYTE
    IEEE_NDAC_RELEASE

    ldx #0
    stx BUS_TMP3
@release:                       ; too short a wait for bus_waiting
    bit IEEE_PORT
    bmi @done
    dex
    bne @release
    dec BUS_TMP3
    bne @release
    beq @timeout                ; always taken
@done:
    IEEE_NDAC_PULL
    lda BUS_BYTE
    clc
    rts

.assert IEEE_DAV_IN = %10000000, error, "bus_recv reads DAV as N"
.assert IEEE_EOI_IN = %01000000, error, "bus_recv shifts EOI to bit 7"

; ---------------------------------------------------------------------------
; bus_pause
; Leaves the bus alone.
; Input: A = milliseconds, 1 or more
; Clobbers: A, X
; ---------------------------------------------------------------------------

bus_pause:
    ldx #IEEE_DELAY_MS
    jsr ieee_delay
    sec
    sbc #1
    bne bus_pause
    rts

; ---------------------------------------------------------------------------
; ieee_waiting
; Calls bus_waiting and keeps Y.
; Returns: carry from bus_waiting
; Clobbers: A, X
; ---------------------------------------------------------------------------

ieee_waiting:
    tya
    pha
    jsr bus_waiting
    pla
    tay
    rts

; ---------------------------------------------------------------------------
; ieee_delay
; Input: X = count.  Takes 5 cycles for each and 14 more, with the jsr.
; Returns: X = 0
; Clobbers: X
; ---------------------------------------------------------------------------

ieee_delay:
    dex
    bne ieee_delay
    rts
