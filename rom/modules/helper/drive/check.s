; check.s — the part that checks the sectors of a request after a write.  It runs in a block, at CHECK_AT.  The CRC of each sector goes to the computer, which has
; the right one.  The sectors are in any order, and it ends after three turns.  The first byte that it sends has bit 7, which an answer never has.
; The first sync mark after a sector's data has to have a right header after it.  If it hasn't, the write can have gone over that header.  It was wrong before if its
; mark is there: on a track that has its sectors in order there are two marks for each sector up to the next right header.  On a fast motor a mark can be too early or too short to be seen after the data
; has been read.  The data is then left out on the next turn, and there is time for the mark.  Until the marks have been counted a sector's CRC is wrong, and the
; sector stays in M_MASK
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
.include "drive.inc"
.import job_done, next_header, next_found, sync, looking, send
FOUND   = LAST                  ; what A_SYNC is if the next header is after the next sync mark
BEFORE  = UNREAD + 3            ; that sector
PLACE   = VALUE                 ; in RESULTS, of the sector whose data was passed last
ITS_BIT = DIFFER                ; and in M_MASK
ITS_BYTE = COUNT
THIS    = CNT                   ; the byte in M_MASK of the sector under the head
UNREAD  = $FA                   ; 3, the sectors whose data hasn't been read
.segment "CHECK"
    ldx #4
start:
    lda M_MASK, x               ; the last two aren't used
    sta UNREAD, x
    dex
    bpl start
    stx FOUND
    lda #$80                    ; no sector comes after it
    sta BEFORE
    bne each                    ; always taken
here:                           ; A = TMP.  From a header's 8th byte to its data's first there are 404 cycles on a motor 3% fast, so the rest of the work is in settle
    and M_MASK, x
    bne wanted
    jsr settle
    dec FOUND                   ; past, so never in its place
    sec
    ror BEFORE
    lda M_MASK
    ora M_MASK + 1
    ora M_MASK + 2
    beq none
each:
    jsr next_header
one:
    bcc here
none:
    lda #<(RESULTS - 5)
    ldx #>(RESULTS - 5)
    ldy #24
    jsr send
    jmp job_done
wanted:
    stx THIS
    jsr sync
hop:
    bcs each
    lda TMP
    and UNREAD, x
    beq only_header
    eor UNREAD, x
    sta UNREAD, x
    lda #$FF
    ldy #65
    ldx #$FD                    ; 323 bytes, so that the last one ends the loop
    sec
    bcs byte                    ; always taken
five:
    ldx #$FB
byte:
    bvc byte                    ; 2
    clv                         ; 2
    eor DISK                    ; 4
    eor <(S - $FB), x           ; 4
    rol a                       ; 2
    sta <(S - $FB), x           ; 4
    inx                         ; 2
    bne byte                    ; 3
    dey                         ; 2
    bne five                    ; 3, so 121 for five bytes, which take 126 or more
    .assert >* = >five, lderror, "the check's loop crosses a page"
    eor #$29                    ; the last two are the same in every sector that was encoded, but a drive can cut them short on the disk
    eor S
    rol a
    sta S
    eor #$4A
    eor S + 1
    rol a
    sta S + 1
    jsr settle
    tay
    ldx #$FB
    dec S                       ; wrong until the marks have been counted
result:
    lda <(S - $FB), x
    sta RESULTS, y
    lda #$FF
    sta <(S - $FB), x
    iny
    inx
    bne result
    beq the_mark                ; always taken
only_header:
    bvc only_header             ; past the data's own mark
    jsr settle
the_mark:
    jsr looking                 ; sync started the limit
    bcs hop
    jsr next_found
    bne one                     ; always taken: each way out of it has Z clear
; settle: the CRC of the sector before is right if the header is in its place.  Then the same for this one, with A = PLACE
settle:
    lda A_SYNC
    sec
    sbc FOUND
    beq its_place
    lsr a                       ; the sectors between the two, from two marks each
    bcs not_there
    sec
    adc BEFORE
    cmp LEFT
    beq its_place
    sbc M_SECTORS               ; past the start of the track they begin at 0 again
    cmp LEFT
    bne not_there
its_place:
    ldx PLACE
    inc RESULTS, x
    ldx ITS_BYTE
    lda ITS_BIT
    eor M_MASK, x
    sta M_MASK, x
not_there:
    ldx A_SYNC
    inx
    stx FOUND
    lda THIS
    sta ITS_BYTE
    lda TMP
    sta ITS_BIT
    lda LEFT
    sta BEFORE
    asl a
    asl a
    adc LEFT
    sta PLACE
    rts
end_k:
.assert end_k - CHECK_AT <= 220, lderror, "The check part is longer than CHECK_FIVES"
