; unpack.s — unpacks data packed by tools/pack.py
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Include this in the segment it runs from.  The file that includes it defines the zero
; page:
;
;   ZP_FROM, ZP_TO     Two bytes each.  The packed data, and where it goes.
;   ZP_LIMIT           Two bytes.  The address after the last byte unpacked.
;   ZP_BITS, ZP_NUMBER One byte each.
;   ZP_OFFSET, ZP_BACK Two bytes each.
;
; If the packed data can only be read a page at a time, it also defines UNPACK_PAGE and:
;
;   IMG2_LEFT          One byte.  Bytes read from the page, which is 0 at its end.
;   next_page          Points ZP_FROM at the next page and sets IMG2_LEFT.  Keeps A and
;                      carry, and returns Y = 0.

; ---------------------------------------------------------------------------
; unpack
; Input: ZP_FROM -> packed data, ZP_TO -> destination, ZP_LIMIT
; Returns: Y = 0.  Damaged data can end it early.
; Clobbers: A, ZP_FROM, ZP_TO and the rest of the zero page
; ---------------------------------------------------------------------------

unpack:
    lda #$80                    ; no bits, so the first is read from a new byte
    sta ZP_BITS                 ; ZP_BITS has a 1 after its last bit
    ldy #0                      ; and stays 0
    sty ZP_OFFSET               ; the last offset, less 1
    sty ZP_OFFSET + 1

@literals:
    jsr get_number
@literal:
    jsr get_byte
    jsr put_byte
    dec ZP_NUMBER
    bne @literal
    jsr at_end
    bcs unpack_out
    jsr get_bit
    bcs @match
    jsr get_number              ; a repeat
    jmp @copy
@match:
    jsr get_number
    dec ZP_NUMBER
    lda ZP_NUMBER
    lsr a                       ; its bit 0 is bit 7 of the offset
    sta ZP_OFFSET + 1
    jsr get_byte
    ror a                       ; and the byte's is the length's first
    sta ZP_OFFSET
    lda #1
    sta ZP_NUMBER
    jsr rest_of_number
    inc ZP_NUMBER
@copy:
    lda ZP_TO                   ; ZP_OFFSET + 1 bytes back
    clc
    sbc ZP_OFFSET
    sta ZP_BACK
    lda ZP_TO + 1
    sbc ZP_OFFSET + 1
    bcc unpack_out              ; damaged data.  Reading back past address 0 is reading
    sta ZP_BACK + 1             ; the ROM, whose command page sends One ROM commands
@copy_byte:
    lda (ZP_BACK), y
    jsr put_byte
    inc ZP_BACK
    bne @copy_next
    inc ZP_BACK + 1
@copy_next:
    dec ZP_NUMBER
    bne @copy_byte
    jsr at_end
    bcs unpack_out
    jsr get_bit
    bcc @literals
    bcs @match                  ; always taken

; The routines below require Y = 0.

; at_end — carry set once everything is unpacked.  Damaged data can go past the end, by
; less than 256 bytes.  Clobbers A.
at_end:
    lda ZP_TO
    cmp ZP_LIMIT
    lda ZP_TO + 1
    sbc ZP_LIMIT + 1
unpack_out:
    rts

; put_byte — stores A at ZP_TO, which then points at the next byte.
put_byte:
    sta (ZP_TO), y
    inc ZP_TO
    bne unpack_out
    inc ZP_TO + 1
    rts

; get_byte — the next packed byte in A.  Keeps carry.
get_byte:
    lda (ZP_FROM), y
    inc ZP_FROM
.ifdef UNPACK_PAGE
    bne @same_page
    inc ZP_FROM + 1
@same_page:
    inc IMG2_LEFT
    bne unpack_out
    jmp next_page
.else
    bne unpack_out
    inc ZP_FROM + 1
    rts
.endif

; get_bit — the next bit in carry.  Clobbers A.
get_bit:
    asl ZP_BITS
    bne unpack_out
    jsr get_byte                ; carry is set, from the 1 after the last bit
    rol a
    sta ZP_BITS
    rts

; get_number — ZP_NUMBER = the next number.  Clobbers A.
get_number:
    lda #1
    sta ZP_NUMBER
next_bits:
    jsr get_bit
rest_of_number:                 ; once its first bit is in carry
    bcs unpack_out
    jsr get_bit
    rol ZP_NUMBER
    bcc next_bits
    rts                         ; too long for a byte, so the data is damaged
