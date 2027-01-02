; timing.s — the drive's timed loops, and the order of the bits.  One page for each speed: the loader sends the computer's own
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; A computer's loop takes 66 cycles to receive a byte and 67 to send one.  The times here are those in cycles of 0.5 us.  build.py defines them:
;   SEND_FIRST, SEND_0 to SEND_3    from the computer's edge to the first two bits, and from each two to the next
;   GET_FIRST, GET_0 to GET_3       the same, to the middle of each two bits
.include "drive.inc"
.export send_burst, get_burst, send_order, get_order
.import burst_over, no_burst
; PAD: n cycles, but 1.  It clobbers N, V and Z
.macro PAD n
    .local left
    left .set (n)
    .repeat 3
    .if left = 12 .or left > 13
        jsr back                ; 12
        left .set left - 12
    .endif
    .endrepeat
    .if left .mod 2
        bit $FF
        left .set left - 3
    .endif
    .repeat left / 2
        nop
    .endrepeat
.endmacro
.segment "TIMING"
; These have the same addresses in every page
; The bit of a byte to send that is in each bit of ORDER, and the bit of a byte received that is in each bit of ARRIVED
send_order: .byte S_0, S_1, S_2, S_3, S_4, S_5, S_6, S_7
get_order: .byte G_0, G_1, G_2, G_3, G_4, G_5, G_6, G_7
send_burst:
    jmp send_it
get_burst:
    jmp get_it
; send_burst: the bytes from PTR + START up to COUNT, once the computer releases DATA
send_it:
    lda #1
    jsr edge
    ldy LAST                    ; 3
    PAD SEND_FIRST - 9 - 3 - 21
send_byte:
    lda (PTR), y                ; 5
    tax
    lda ORDER, x                ; 4
    tax
    and #$0F
    ora #FREE
    sta BUS                     ; 4
    txa
    asl a
    and #$0F
    ora #FREE
    PAD SEND_0 - 12
    sta BUS
    txa
    lsr a
    lsr a
    lsr a
    lsr a
    ora #FREE
    PAD SEND_1 - 16
    sta BUS
    asl a
    and #$0F
    ora #FREE
    PAD SEND_2 - 10
    sta BUS
    PAD SEND_3 - 29
    iny
    cpy COUNT
    bne send_byte
    PAD 20
    jmp burst_over
; edge: until line A is released.  The drive sees it after 11 cycles at most, and this returns 9 later.  It gives up after 65 ms.  Clobbers X
edge:
    ldx #0
    ldy #18
look:
    .repeat 4
    bit BUS
    beq back
    .endrepeat
    dex
    bne look
    dey
    bne look
    jmp no_burst
back:
    rts
; get_burst: bytes to PTR + LAST up to COUNT, once the computer releases CLK
get_it:
    lda #4
    jsr edge
    ldy LAST
    PAD GET_FIRST - 9 - 3 - 4
get_byte:
    lda BUS                     ; 4
    asl a
    PAD GET_0 - 6
    ora BUS
    and #$0F
    sta LOW                     ; 3
    PAD GET_1 - 9
    lda BUS
    asl a
    PAD GET_2 - 6
    ora BUS
    asl a
    asl a
    asl a
    asl a
    ora LOW                     ; 3
    tax
    lda ARRIVED, x              ; 4
    sta (PTR), y                ; 6
    PAD GET_3 - 35
    iny
    cpy COUNT                   ; 3
    bne get_byte
    jmp burst_over
    .assert * - send_order <= 234, error, "The loops are longer than a page"
    .res 250 - (* - send_order), 0
    .res 6                      ; build.py makes the check's state 0 after this page
