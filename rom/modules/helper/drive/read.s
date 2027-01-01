; read.s — the drive's part to read
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
.include "drive.inc"
.import job_done, to_track, sync, crc, idle_timer, send, next_header, taken, where
.segment "PART_R"
    lda #0
    sta SOUGHT
    jsr place                   ; a request that stopped can have left the head between two tracks
on_it:
    jsr to_track
    lda WANT + 2                ; bits 6 and 7 are the place: where it last read, half a track in, half a track out, and on the track
    asl a
    rol a
    rol a
    and #3
    tax
    lda WANT + 2
    and #$1F
    sta WANT + 2
    lda GOOD
    cpx #0
    beq its_place
    lda places - 1, x
its_place:
    tay
    beq on_track
    lda M_HEAD                  ; the head stays between track 1, where the stop is, and the last track of a side
    and #$7F
    cpy #1
    beq further_in
    cmp #1
    beq finished
    bne on_track                ; always taken
further_in:
    cmp #35
    beq finished
on_track:
    tya
    jsr place
again:
    lda #TURNS_3                ; from the last sector that was right
    sta TRIES
    lda #$FF
    sta TURN
    jsr next_header
    bcs finished
    jsr sync
    bcs finished
    ldy #<(BUF + 5)
data:
    bvc data
    clv
    lda DISK
    sta >(BUF + 5) * $100, y
    iny
    bne data
rest:
    bvc rest
    clv
    lda DISK
    sta >(BUF + 5) * $100 + $100, y
    iny
    cpy #<(BUF + 330)
    bne rest
    jsr taken                   ; the computer finds out if it's a data block, and has it read again
    php
    lda OFF
    sta GOOD
    lda LEFT                    ; the sector, with bit 7 that an answer never has, and the request's number
    ora #$80
    sta BUF
    lda NUMBER
    sta BUF + 1
    lda #<BUF
    ldx #>BUF
    ldy #66
    jsr crc
    lda #<BUF
    ldx #>BUF
    ldy #BLOCK
    jsr send
    plp
    bne again
finished:
    lda #0                      ; the head back on the track.  A = 0 after it: no block, because the first byte is what the computer looks at
    jsr place
    lda A_HEADERS
    ora A_HEADERS + 1
    ora A_HEADERS + 2
    bne ended                   ; also once the head has been at the stop
    lda SOUGHT                  ; twice in a request
    lsr a
    bne ended
    lda M_MASK + 2              ; and only in the first place of the head
    and #$C0
    bne ended
    jsr where
    bne ended
    jmp on_it
ended:
    jmp job_done
places:
    .byte 1, $FF, 0
; place: the head to A, 0, 1 or $FF, half a track at a time.  Keeps A
place:
    cmp OFF
    beq there
    sta WHERE
    sec
    sbc OFF
    asl a
    lda #1
    bcc in_
    lda #$FF
in_:
    sta HALF
    clc
    adc OFF
    sta OFF
    jsr idle_timer
stepping:                       ; the DOS steps in one tick and clears it in the next
    lda HALF
    bne stepping
    lda WHERE
    jmp place
there:
    rts
end_r:
.assert end_r - $0551 <= 230, lderror, "With its CRC it would go into CORE_G"
