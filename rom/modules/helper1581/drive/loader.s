; loader.s — receives the program.  It's sent as the data of a channel, 256 bytes to $0500.  The computer sends the sum of the drive's ROM in U3
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
.include "drive.inc"
LENGTH  = $29                   ; of the DOS's command
COMMAND_AT = $0200
FROM    = PTR
SUM     = LIMIT                 ; 2
COLUMN  = M_ADDRESS
PREVIOUS = S + 5
CARRY   = S + 6
AREAS   = 7

    .org $0500
    .repeat 6                   ; one wrong bit can make U3 another of these
    jmp enter
    .endrepeat

enter:                          ; U3, the drive's address, its complement and the ROM's sum
    lda LENGTH
    cmp #6
    bne refuse
    lda COMMAND_AT + 2
    cmp LISTEN
    bne refuse
    eor #$FF
    cmp COMMAND_AT + 3
    bne refuse
    ldx #AREAS - 1
    lda #0
    sta SUM
    sta SUM + 1
area:
    lda area_lo, x
    sta FROM
    lda area_hi, x
    sta FROM + 1
    ldy area_length, x
sum:
    dey
    lda (FROM), y
    eor SUM
    asl a
    rol SUM + 1
    adc #0
    sta SUM
    tya
    bne sum
    dex
    bpl area
    lda SUM
    cmp COMMAND_AT + 4
    bne refuse
    lda SUM + 1
    cmp COMMAND_AT + 5
    beq program
refuse:
    rts
program:                        ; a bit for each change of CLK.  The computer gets its next pages between two, so the limit is half a second
    sei
    lda #PULL_DATA              ; ready
    sta BUS
    lda #$02
    sta FROM + 1
    sty FROM                    ; Y = 0
    ldx #6
    lda #$FF                    ; the check's start
begin:
    sta S, x
    dex
    bpl begin
    lda #4
    sta COLUMN
seen:                           ; until the computer pulls CLK.  Then DATA is the computer's
    dex
    beq failed
    lda BUS
    and #$04
    beq seen
    sta LAST
    lda #FREE
    sta BUS
byte:
    ldx #8
bit_:
    lda #0
    sta LIMIT + 1
wait:
    dec LIMIT
    bne in_time
    dec LIMIT + 1
    beq failed
in_time:
    lda BUS
    eor LAST
    and #$04
    beq wait
    eor LAST
    sta LAST
    lda BUS
    lsr a
    ror VALUE
    dex
    bne bit_
    lda VALUE
    sta (FROM), y
    ldx COLUMN                  ; S[c] = rol(S[c] eor S[c-1] eor b)
    eor S, x
    eor PREVIOUS
    lsr CARRY
    rol a
    rol CARRY
    sta S, x
    sta PREVIOUS
    dex
    bpl column
    ldx #4
column:
    stx COLUMN
    iny
    bne byte
    ldx FROM + 1                ; pages 2, 3 and 6 to 11
    inx
    cpx #$04
    bne page
    ldx #$06
page:
    stx FROM + 1
    cpx #>CACHE
    bne byte
    lda CARRY                   ; the last 6 bytes make all of the check 0
    and #1
    ldx #4
residue:
    ora S, x
    dex
    bpl residue
    tax
    bne failed
    jmp START
failed:                         ; the DOS's zero page is as it was, but not the lines
    jmp (RESET)
; The ROM that we use: the jobs, the motor and the tick, what runs a job, and the reset
area_lo:
    .byte <$C0BE, <$C5AF, <$C600, <$C900, <$CA00, <$CBAD, <$CD00
area_hi:
    .byte >$C0BE, >$C5AF, >$C600, >$C900, >$CA00, >$CBAD, >$CD00
area_length:
    .byte 230, 74, 215, 228, 224, 88, 0         ; 0 is 256
end:
    .res $0600 - *, 0
