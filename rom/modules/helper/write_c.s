; write_c.s — the computer's half to write
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
.include "helper.inc"
.import ask, wait_for, answer_in, answer_there, verdict, stored, sent_now, receive_fives, message, index_bit, raw_bytes, bits
.import msg, answer, tail, want, sectors, buffer, slow, place
.import ports, index, high_held, made_with, tables_are, its_part, result_error, headers, syncs, absent_track, absent_drive, absent_syncs, track, drive, count, sector, asked, block, pass, sector_error
.ifdef VIC
.import high_part, low_part
.endif
.import rank, is_right, crc_start, codes, send_w
CHECK_LENGTH = 206              ; the check part with its CRC, 40 fives and 6
Z_BYTE  = S                     ; the CRC is in expected before a block is sent
.ifdef VIC
TABLES_W = RAM + $400           ; SETUP_W is in the two pages before
GAPS_A = $59596
GAPS_B = $9595A
LONGER_A = $96665
LONGER_B = $5A695
.else
TABLES_W = RAM + $1000 - $C00
GAPS_A = $55145
GAPS_B = $51154
LONGER_A = $41514
LONGER_B = $14511
.endif
E_A0 = TABLES_W + $000
E_A1 = TABLES_W + $100
E_B1 = TABLES_W + $200
E_B2 = TABLES_W + $300
E_C2 = TABLES_W + $400
E_C3 = TABLES_W + $500
E_D3 = TABLES_W + $600
E_D4 = TABLES_W + $700
O_0  = TABLES_W + $800
O_1  = TABLES_W + $900
O_2  = TABLES_W + $A00
O_3  = TABLES_W + $B00
.segment "WRITING"
    jmp write_job
    ALL_DONE JOB_WRITE
out:
    rts
; write_job: one job of the drive.  Carry clear if it ended
write_job:
    GIVE P_DRIVE_W, JOB_WRITE, send_w, out
    TABLES P_SETUP_W, make_write, Z_RELEASE, JOB_WRITE, out
    jsr set_gaps
    lda #JOB_WRITE
    jsr message
    lda #DATA_LINE              ; because the computer sends next
    sta msg + 8
    ldx #2
copy:
    lda msg + 5, x
    sta todo, x
    dex
    bpl copy
    jsr ask
    bcs out
    lda sector
    sta Z_SECTOR
blocks:
    jsr next_wanted
    lda Z_SECTOR
    pha
    jsr rank                    ; its place in the buffer, and in expected
    clc
    adc buffer + 1
    jsr encode
    pla
    pha
    jsr send_block
    pla
    bcs stopped
    adc #4
    sta Z_SECTOR
    jsr POLL
    lda todo
    ora todo + 1
    ora todo + 2
    bne blocks
    jsr check_part
    lda #$FF
    jsr send_block
    bcs stopped
    jsr sent_now
    bcs stopped
    lda #CLK_IN
    jsr wait_for
    bcs out_w
    TABLES_IN
    ldy #0
    lda #4
    jsr receive_fives
    lda #0
    ldx #1
    jsr raw_bytes
    lda answer
    bpl an_answer               ; the check didn't run
    ldy #4
    lda #24
    jsr receive_fives
    jsr compare_results
    TABLES_OUT
    jmp answer_in
an_answer:
    jsr answer_there
    bcs stopped
    jmp verdict
stopped:                        ; the drive's answer says why, for example a protected disk
    jmp stored
out_w:
    rts
; encode_groups: A groups of 4 bytes from Z_SOURCE to five X + 1.  Each byte of GCR goes into the CRC too, through carry.  The first is in its third column, as in
; the drive's check
.macro CRC column, before
    eor S + column
    eor S + before
    rol a
    sta S + column
.endmacro
encode_groups:
    sta Z_LAST
    ldy #0
encode_group:
    lda (Z_SOURCE), y
    iny
    sta lookup_b1 + 1
    sta lookup_b2 + 1
    eor Z_CHECK
    sta Z_CHECK
    lda (Z_SOURCE), y
    iny
    sta lookup_c2 + 1
    sta lookup_c3 + 1
    eor Z_CHECK
    sta Z_CHECK
    lda (Z_SOURCE), y
    iny
    sta lookup_d3 + 1
    sta lookup_d4 + 1
    eor Z_CHECK
    sta Z_CHECK
lookup_a0:
    lda E_A0
    sta RAW + 1, x
    CRC 2, 1
lookup_a1:
    lda E_A1
lookup_b1:
    ora E_B1
    sta RAW_1 + 1, x
    CRC 3, 2
lookup_b2:
    lda E_B2
lookup_c2:
    ora E_C2
    sta RAW_2 + 1, x
    CRC 4, 3
lookup_c3:
    lda E_C3
lookup_d3:
    ora E_D3
    sta RAW_3 + 1, x
    CRC 0, 4
lookup_d4:
    lda E_D4
    sta RAW_4 + 1, x
    CRC 1, 0
    lda (Z_SOURCE), y
    iny
    sta lookup_a0 + 1
    sta lookup_a1 + 1
    eor Z_CHECK
    sta Z_CHECK
    inx
    dec Z_LAST                  ; keeps carry
    beq encoded
    jmp encode_group
encoded:
    rts
; next_wanted: takes the next sector out of todo, from Z_SECTOR on.  There is one.  Clobbers A, X and Y
next_wanted:
    lda Z_SECTOR
    cmp sectors
    bcc on_track
    sbc sectors
    sta Z_SECTOR
on_track:                       ; A = Z_SECTOR
    jsr index_bit
    and todo, x
    bne found
    inc Z_SECTOR
    bne next_wanted             ; always taken
found:
    eor todo, x
    sta todo, x
    rts
; send_block: the block, with A = its sector first and the request's number.  Carry set if the drive doesn't take it.  Clobbers A, X and Y
send_block:
    pha
    lda #DATA_IN
    jsr wait_for                ; before One ROM is switched out, because it sends PROGRESS
    pla
    bcs sent
    tax
    TABLES_IN
    stx RAW
    lda msg + 1
    sta RAW_1
    lda #0                      ; the drive has no RAM for the last four bytes
    sta RAW_1 + FIVES - 1
    sta RAW_2 + FIVES - 1
    sta RAW_3 + FIVES - 1
    sta RAW_4 + FIVES - 1
    tay
burst:
    lda #10
    sta Z_TMP
    cpy #0
    beq ready
    ldx #30                     ; the drive has to see CLK pulled.  It looks once it has pulled DATA for the last burst
    lda #DATA_IN
is_down:
    bit PORT_IN
    beq ready
    dex
    bne is_down
    sec
    bcs not_taken               ; always taken
ready:
    tya
    clc
    adc #4
    sta Z_END
    jsr timed_send
    bcs not_taken
    cpy #FIVES
    bne burst
    clc
not_taken:
    lda Z_BUSY                  ; keeps carry
    sta PORT_OUT
    TABLES_OUT
sent:
    rts
; timed_send: the fives from Y to Z_END, once the drive has pulled DATA and released it.  CLK is pulled at the end.  Carry set if the drive doesn't.  The drive has a
; sample every 16 us, and each gap is within a cycle of that.  No branch in the loop is taken.  Clobbers A and X
.macro TX_GAP i, used
    .local n, longer
    .if (i) < 10
        n .set 15 + ((GAPS_A >> (2 * (i))) & 3)
        longer .set (LONGER_A >> (2 * (i))) & 3
    .else
        n .set 15 + ((GAPS_B >> (2 * ((i) - 10))) & 3)
        longer .set (LONGER_B >> (2 * ((i) - 10))) & 3
    .endif
    .repeat longer
        bit $FE
    .endrepeat
    PAD n - (used) - 3 * longer
.endmacro
timed_send:
    ldx RAW, y
    stx Z_BYTE
    lda Z_RELEASE
    sta PORT_OUT
    lda O_0, x
    tax
    lda #DATA_IN                ; on a VIC-20 this is the bit of CLK in PORT_OUT, so A can't be the byte
is_pulled:
    bit PORT_IN
    beq now
    dec Z_TMP
    bne is_pulled
    sec
    rts
now:
    .repeat 12                  ; 6 cycles each
    bit PORT_IN
    bne is_ready
    .endrepeat
    sec
    rts
is_ready:
    stx PORT_OUT
    ldx Z_BYTE                  ; as long as the jmp
send_five:
    .repeat 5, B
    .if B = 0
        TX_GAP 0, 11
    .else
        TX_GAP 4 * B, 8
    .endif
    lda O_1, x
    sta PORT_OUT
    TX_GAP 4 * B + 1, 8
    lda O_2, x
    sta PORT_OUT
    .if B < 4
        TX_GAP 4 * B + 2, 8
        lda O_3, x
        sta PORT_OUT
        TX_GAP 4 * B + 3, 12
        ldx RAW + (B + 1) * FIVES + ((B + 1) / 3) * ($100 - 3 * FIVES), y
        lda O_0, x
        sta PORT_OUT
    .else
        TX_GAP 18, 13
        iny
        cpy Z_END
        lda O_3, x
        sta PORT_OUT
    .endif
    .endrepeat
    TX_GAP 19, 14
    bcs all_sent
    ldx RAW, y
    lda O_0, x
    sta PORT_OUT
    jmp send_five
all_sent:
    PAD 12                      ; the drive has the last sample
timed_send_end:
    lda Z_BUSY
    sta PORT_OUT
    clc
    rts
; set_gaps: once for each time this part is loaded.  On a PAL VIC-20 and an NTSC C64 each bit $FE of timed_send becomes two nops.  Clobbers A and Y
set_gaps:
    lda slow
    beq gaps_right
    lda gaps_set
    bne gaps_right
    inc gaps_set
    lda #<timed_send
    sta Z_OUT
    lda #>timed_send
    sta Z_OUT + 1
look:
    ldy #1
    lda (Z_OUT), y
    cmp #$FE
    bne another
    dey
    lda (Z_OUT), y
    cmp #$24
    bne another
    lda #$EA
    sta (Z_OUT), y
    iny
    sta (Z_OUT), y
another:
    inc Z_OUT
    bne same_page
    inc Z_OUT + 1
same_page:
    lda Z_OUT
    cmp #<timed_send_end
    lda Z_OUT + 1
    sbc #>timed_send_end
    bcc look
gaps_right:
    rts
gaps_set: .byte 0
; pair: bit 7 of A to CLK and bit 5 to DATA.  Clobbers Y.
pair:
    tay
    lda Z_RELEASE
    cpy #$80
    bcc m_released
    ora #CLK_OUT
m_released:
    sta Z_TMP
    tya
    and #%00100000
    beq m_out
    lda #DATA_OUT
m_out:
    ora Z_TMP
    rts
; todo: the sectors that this job hasn't sent.  expected: the CRC of each sector of the request
.ifdef VIC
todo    = RAM + 3 * FIVES       ; up to RAW_3, for 9 sectors
expected = todo + 3
.else
todo:   .res 3
expected: .res 5 * 21
.endif

.segment "SETUP_W"
make_write:
    TABLES_IN
    ldx #0
make_byte:
    txa
    jsr pair                    ; bits 7 and 5 to CLK and DATA, 1 pulls
    sta O_0, x
    txa
    asl a
    jsr pair                    ; 6 and 4
    sta O_1, x
    txa
    asl a
    asl a
    asl a
    asl a
    pha
    jsr pair                    ; 3 and 1
    sta O_2, x
    pla
    asl a
    jsr pair                    ; 2 and 0
    sta O_3, x

    txa                         ; the byte's 10 bits
    and #15
    tay
    lda codes, y
    sta Z_TMP
    txa
    lsr a
    lsr a
    lsr a
    lsr a
    tay
    lda codes, y
    lsr a
    lsr a
    lsr a
    sta E_D3, x                 ; bits 9 and 8
    sta Z_LAST
    lda codes, y
    asl a
    asl a
    asl a
    asl a
    asl a
    ora Z_TMP
    sta E_D4, x                 ; bits 7-0
    sta Z_TMP
    lsr Z_LAST
    ror a
    lsr Z_LAST
    ror a
    sta E_A0, x                 ; bits 9-2
    lsr a
    lsr a
    sta E_B1, x                 ; bits 9-4
    lsr a
    lsr a
    sta E_C2, x                 ; bits 9-6
    lda Z_TMP
    asl a
    asl a
    sta E_C3, x                 ; bits 5-0, << 2
    asl a
    asl a
    sta E_B2, x                 ; bits 3-0, << 4
    asl a
    asl a
    sta E_A1, x                 ; bits 1-0, << 6
    inx
    bne make_byte
    TABLES_OUT
    rts

; compare_results: the CRC of each sector of the job.  want has the ones that aren't right after it
compare_results:
    lda sector
    sta Z_SECTOR
    lda count
    sta Z_LEFT
each:
    lda Z_SECTOR
    jsr index_bit
    and msg + 5, x
    beq next_result             ; this job didn't have it
    lda Z_SECTOR                ; its five
    clc
    adc #1
    ldx #5
    jsr raw_bytes
    jsr rank
    asl a
    asl a
    adc Z_INDEX
    tax
    ldy #0
same:
    lda expected, x
    cmp answer, y
    bne next_result
    inx
    iny
    cpy #5
    bne same
    lda Z_SECTOR
    jsr is_right
next_result:
    inc Z_SECTOR
    dec Z_LEFT
    bne each
    rts
; encode: the sector at page A, with its CRC to the expected ones of place Z_INDEX
encode:
    sta Z_SOURCE + 1
    lda buffer
    sta Z_SOURCE
    TABLES_IN
    jsr crc_start
    ldx #0
    stx Z_CHECK
    lda #$07                    ; the data block's first byte
    sta lookup_a0 + 1
    sta lookup_a1 + 1
    lda #64
    sec
    jsr encode_groups
    ; The last group is the sector's last byte, its checksum and two bytes of 0
    lda Z_CHECK
    sta tail
    lda #0
    sta tail + 1
    sta tail + 2
    lda #<tail
    sta Z_SOURCE
    lda #>tail
    sta Z_SOURCE + 1
    lda #1
    jsr encode_groups
    lda Z_INDEX
    asl a
    asl a
    adc Z_INDEX
    tax
    ldy #0
keep:
    lda S, y
    sta expected, x
    inx
    iny
    cpy #5
    bne keep
    TABLES_OUT
    rts
; check_part: its code, to the five arrays.  On a C64 it goes to the RAM under BASIC, and One ROM is out because sta RAW, x reads too
check_part:
    TABLES_IN
    ldx #1
    ldy #0
part:
    lda CHECK_CODE, y
    sta RAW, x
    iny
    lda CHECK_CODE, y
    sta RAW_1, x
    iny
    lda CHECK_CODE, y
    sta RAW_2, x
    iny
    lda CHECK_CODE, y
    sta RAW_3, x
    iny
    lda CHECK_CODE, y
    sta RAW_4, x
    iny
    inx
    cpy #210
    bcc part
    TABLES_OUT
    rts
CHECK_CODE: .incbin "check"
.assert * - CHECK_CODE = CHECK_LENGTH, error, "CHECK_LENGTH is the length of check"
