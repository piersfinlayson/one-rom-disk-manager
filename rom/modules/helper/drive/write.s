; write.s — the drive's part to write.  It goes where CORE_G is too, so it can't move the head but with the DOS's seek.  A write that finds no header, or the head
; between two tracks, is followed by a read, whose part puts CORE_G back
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
.include "drive.inc"
.import to_track, sync, crc, bursts, bit_of, taken, writable, reading, turns, answer
.segment "PART_W"
    jsr to_track
    lda #0
    sta TRIES                   ; bit 7 is set once a search has ended
next_block:
    jsr receive
    lda BUF + 1                 ; the request's number, by itself
    cmp NUMBER
    bne next_block              ; damaged: its sector stays wanted
    lda BUF
    bmi the_check               ; the last block is the check part, for sector $FF
    cmp M_SECTORS               ; TABLE and WANT end there
    bcs next_block
    sta LEFT
    jsr bit_of                  ; never to a sector that the request doesn't have.  The check finds one that went to another of its sectors
    beq next_block
    jsr writable
    jsr taken
    jsr write
    jmp next_block
the_check:
    lda #<CHECK_AT
    ldx #>CHECK_AT
    ldy #CHECK_FIVES
    jsr crc
    beq run_check
    lda #S_TIME                 ; the computer does the job again
    jmp answer
run_check:
    lda #$08                    ; CLK pulled: now the drive sends
    sta BUS
    lda #TURNS_3                ; what the check starts with, because it has no room for it
    sta TRIES
    lda #$FF
    sta TURN
    ldx #WANT + 2 - S           ; S is what the check's CRC starts with, and next_header returns every sector's header
ones:
    sta S, x
    dex
    bpl ones
    ldx #110
clear:
    sta RESULTS - 6, x
    dex
    bne clear
    jmp CHECK_AT
none:
    lda #$80
    sta TRIES
out:
    rts
; write: the block, after the header of sector LEFT, right in all of its 8 bytes in this pass.  Nothing is written if there is none in three turns.  No other
; sector of the track is looked for after that, and the check finds which have a header
write:
    lda TRIES
    bmi out
    lda #TURNS_3
    sta TRIES
    lda #$FF
    sta TURN
    lda LEFT
    asl a
    asl a
    adc LEFT
    sta CNT
header:
    jsr turns
    bmi out
    jsr sync
    bcs none
    ldx CNT
    ldy #5
first:
    bvc first
    clv
    lda DISK
    cmp TABLE, x
    bne header
    inx
    dey
    bne first
second:
    bvc second
    clv
    lda DISK
    cmp COMMON, y
    bne header
    iny
    cpy #3
    bne second
    ldx #9                      ; as the DOS: the header's last 2 bytes and most of the gap
gap:
    bvc gap
    clv
    dex
    bne gap
    ldx #$FF
    stx DISKDIR
    lda #$CE                    ; write
    sta PCR
    stx DISK
    ldx #5
    clv
mark:
    bvc mark
    clv
    dex
    bne mark
    ldy #<(BUF + 5)
put:
    lda >(BUF + 5) * $100, y
w1:
    bvc w1
    clv
    sta DISK
    iny
    bne put
put_rest:
    lda >(BUF + 5) * $100 + $100, y
w2:
    bvc w2
    clv
    sta DISK
    iny
    cpy #<(BUF + 330)
    bne put_rest
w3:                             ; as the DOS: the last byte, which has no data, is cut short
    bvc w3
    jmp reading
; receive: a block to BUF.  The timer ends each wait.  Its last four bytes are past the end of RAM
receive:
    lda #<(BUF - 1)
    ldx #>(BUF - 1)
    ldy #BLOCK
    jsr bursts
rx_burst:
    lda #$FF
    sta TIMER
    lda #20
    sta CNT
    lda #$04
rx_ready:                       ; the computer releases CLK
    bit BUS
    bne rx_ready
    ldy #0                      ; PTR is one less, because iny is early
    lda #$02                    ; DATA is pulled already, but for the first burst
    sta BUS
    ldx #3                      ; the computer can take 20 cycles to be waiting
hold:
    dex
    bne hold
    lda #0
    sta BUS                     ; DATA released
    .repeat 5                   ; the first sample is 17 cycles later
    nop
    .endrepeat
    bit PAD
    lda BUS                     ; 4  bits 7 and 5
    nop
    nop
    nop
    nop
rx_byte:
    asl a                       ; 2
    nop                         ; 2
    ora BUS                     ; 4  bits 6 and 4
    and #$0F                    ; 2
    asl a
    asl a
    asl a
    asl a
    tax                         ; 2
    lda BUS                     ; 4  bits 3 and 1
    asl a                       ; 2
    stx TMP                     ; 3
    iny                         ; 2
    nop
    bit PAD                     ; 3
    ora BUS                     ; 4  bits 2 and 0
    and #$0F                    ; 2
    ora a:TMP                   ; 4
    sta (PTR), y                ; 6
    lda BUS                     ; 4
    dec CNT                     ; 5
    bne rx_byte                 ; 3
    lda #$02
    sta BUS
rx_end:                         ; the computer pulls CLK until it has seen DATA
    lda BUS
    and #$04
    beq rx_end
    lda PTR
    clc
    adc #20
    sta PTR
    bcc rx_same
    inc PTR + 1
rx_same:
    dec BURSTS
    bne rx_burst
    rts
end_w:
.assert end_w - $0551 <= 350, lderror, "With its CRC it would go past BUF + 5"
