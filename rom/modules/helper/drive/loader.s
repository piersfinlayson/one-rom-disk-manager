; loader.s — receives the core.  It's sent as the data of a channel, 256 bytes to $0500.  The computer sends the sum of this drive's own ROM in U7, and the core is five whole pages, $0200 to $07FF without its own
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
BUS = $1800
LENGTH = $0274
LISTEN = $77                    ; the DOS's own LISTEN address
PTR = $57
LAST = $59
VALUE = $5A
PAGES = $5B
SUM = $5C                       ; 2
SPARE = $87                     ; not $5E and $5F, which the DOS sets once and its interrupt uses when the head moves
COLUMN = $88
S = $80                         ; the check's 5 bytes, then S[c-1] and the carry
PREVIOUS = $85
CARRY = $86
CORE = $0200
AREAS = 7
.ifndef START
.error "START is the address of start in core.s"
.endif

    .org $0500
    .repeat 7
    jmp enter
    .endrepeat

enter:                          ; the DOS leaves decimal mode off
    lda LENGTH                  ; U7, the drive's address, its complement and the ROM's sum
    cmp #6
    bne refuse
    lda $0202
    cmp LISTEN
    bne refuse
    eor #$FF
    cmp $0203
    bne refuse
compare:
    ldx #AREAS - 1
    lda #0
    sta SUM
    sta SUM + 1
area:
    lda area_lo, x
    sta PTR
    lda area_hi, x
    sta PTR + 1
    ldy area_length, x
sum:
    dey
    lda (PTR), y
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
    cmp $0204
    bne refuse
    lda SUM + 1
    cmp $0205
    beq core
refuse:
    rts
core:
; A bit for each change of CLK.  Its limit is a count, because the job at $0300 isn't there yet
    sei
    lda #>CORE
    sta PTR + 1
    .assert >CORE = $02, error, "It is also DATA"
    sta BUS                     ; DATA pulled: ready
    ldy #0
    sty PTR
    ldx #6
    lda #$FF                    ; the check's start
begin:
    sta S, x
    dex
    bpl begin
    lda #5
    sta PAGES
    lda #4
    sta COLUMN
seen:                           ; until the computer pulls CLK, 3 ms at most: X is $FF.  Then DATA is the computer's
    dex
    beq failed
    lda BUS
    and #$04
    beq seen
    sta LAST
    sty BUS
byte:
    ldx #8
bit_:
    lda #0
    sta SPARE
wait:
    dec SPARE
    beq failed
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
    sta (PTR), y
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
    ldx PTR + 1                 ; the next page, but not the loader's own
    inx
    cpx #>enter
    bne page
    inx
page:
    stx PTR + 1
    dec PAGES
    bne byte
    ldx #4                      ; the last 6 bytes sent make all of the check 0
    lda CARRY
    and #1
residue:
    ora S, x
    dex
    bpl residue
    tax
    bne failed
    jmp START
failed:                         ; page 2 isn't the DOS's any more
    jmp $EAA0
area_lo:
    .byte $B0, $70, $34, $69, $9C, $49, $A0
area_hi:
    .byte $F2, $F3, $F9, $F9, $F9, $FA, $EA
area_length:
    .byte 73, 12, 53, 21, 172, 82, 3
end:
    .res $0600 - *, 0
