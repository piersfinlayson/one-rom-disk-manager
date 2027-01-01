; read_c.s — the computer's half to read
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
.include "helper.inc"
.import ask, wait_for, answer_there, stored, verdict, receive_fives, message, index_bit, raw_bytes, order, bits
.import msg, answer, tail, want, differs, place, buffer, none, flags
.import ports, index, high_held, made_with, tables_are, its_part, result_error, headers, syncs, absent_track, absent_drive, absent_syncs, track, drive, count, sector, asked, block, pass, sector_error
.ifdef VIC
.import high_part, low_part
.endif
.import rank, is_right, crc_start, codes, send_r, operation
.export make_read
.segment "READING"
    jmp read_job
    ALL_DONE JOB_READ
out:
    rts
; read_job: one job of the drive.  Carry clear if it ended
read_job:
    GIVE P_DRIVE_R, JOB_READ, send_r, out
    TABLES P_SETUP_R, make_read, none, JOB_READ, out
    lda #JOB_READ
    jsr message
    lda flags
    and #KNOCKED
    bne not_again
    lda #$80 | JOB_READ         ; the head may go to the stop, once in a job
    sta msg + 2
not_again:
    lda #CLK_LINE
    sta msg + 8
    lda place                   ; of the head, to bits 6 and 7
    clc
    ror a
    ror a
    ror a
    ora msg + 7
    sta msg + 7
    jsr ask
    bcs out
next:
    lda #CLK_IN
    jsr wait_for
    bcs out
    TABLES_IN
    ldy #0
    lda #4
    jsr receive_fives
    ldx RAW
    lda T_BYTE, x
    bpl an_answer               ; a sector has bit 7
    and #$7F
    sta Z_SECTOR
    lda #FIVES
    jsr receive_fives
    jsr check_block
    bne wrong
    ldx RAW_1                   ; of this request
    lda T_BYTE, x
    cmp msg + 1
    bne wrong
    lda operation               ; for a write only the head's place matters
    bne wrong
    lda Z_SECTOR                ; only one that is still wanted has a place
    jsr index_bit
    and want, x
    beq wrong
    jsr decode
    bcs wrong_data
    lda Z_SECTOR
    jsr is_right
wrong:
    TABLES_OUT
    jsr POLL
    jmp next
an_answer:
    jsr answer_there
    bcs lost_answer
    jmp verdict
lost_answer:
    jmp stored
wrong_data:                     ; on the disk, because the block is as it was sent
    cpx #$07                    ; without its first byte the sector has a header and no data
    bne wrong
    lda Z_SECTOR
    jsr index_bit
    ora differs, x
    sta differs, x
    jmp wrong
; its_place: Z_OUT = the place of Z_SECTOR in BUFFER
its_place:
    jsr rank
    clc
    adc buffer + 1
    sta Z_OUT + 1
    lda buffer
    sta Z_OUT
    rts
; zeros: 256 to the place of sector Z_SECTOR
zeros:
    jsr its_place
    ldy #0
    tya
zero:
    sta (Z_OUT), y
    iny
    bne zero
    rts
; check_block: Z set if the CRC of 66 fives is the one after them
check_block:
    jsr crc_start
    ldy #0
    ldx #66
    stx Z_LEFT
    sec
five:
    .repeat 5, C
    ldx RAW + C * FIVES + (C / 3) * ($100 - 3 * FIVES), y
    eor T_BYTE, x
    eor S + C
    rol a
    sta S + C
    .endrepeat
    iny
    dec Z_LEFT
    bne five
    lda #0
    rol a
    sta S + 5
    tya
    ldx #6
    jsr raw_bytes
    ldx #5
compare:
    lda answer, x
    cmp S, x
    bne isnt_same
    dex
    bpl compare
    inx
isnt_same:
    rts
; decode: the block's data to its sector's place.  Carry set if its first byte or its checksum isn't right
decode:
    jsr its_place
    sec
    sbc #1                      ; the first byte of the data block isn't the sector's
    sta Z_OUT
    bcs same_page
    dec Z_OUT + 1
same_page:
    ldy #0
    lda (Z_OUT), y
    pha
    lda Z_OUT
    ldx Z_OUT + 1
    jsr set_out
    ldy #1
    lda #64
    jsr groups
    lda Z_CHECK
    pha
    lda #<tail
    ldx #>tail
    jsr set_out
    lda #1
    jsr groups
    ldy #0
    lda (Z_OUT), y              ; $07 by itself, because $06 and $0F with a wrong checksum fit too
    tax
    pla
    sta Z_TMP
    pla
    sta (Z_OUT), y
    inc Z_OUT + 1               ; the sector's last byte
    lda tail
    sta (Z_OUT), y
    cpx #$07
    bne bad
    eor tail + 1
    eor Z_TMP
    cmp #$07                    ; the checksum has the first byte in it
    beq good
bad:
    sec
    rts
good:
    clc
    rts
; set_out: sets where groups stores, A/X, and starts a checksum.  Keeps Y
set_out:
    sta out_0 + 1
    stx out_0 + 2
    clc
    adc #1
    sta out_1 + 1
    bcc page_1
    inx
page_1:
    stx out_1 + 2
    clc
    adc #1
    sta out_2 + 1
    bcc page_2
    inx
page_2:
    stx out_2 + 2
    clc
    adc #1
    sta out_3 + 1
    bcc page_3
    inx
page_3:
    stx out_3 + 2
    lda #0
    sta Z_CHECK
    sta Z_INDEX
    rts
; groups: decodes A groups of 5 bytes, from index Y.  Y moves past them
.macro CHECKED
    eor Z_CHECK
    sta Z_CHECK
.endmacro
groups:
    sta Z_BURSTS
next_group:
    ldx RAW, y
    lda T_A, x
    sta Z_TMP
    lda T_B, x
    ldx RAW_1, y
    ora T_C, x
    sta * + 4
    lda NIBBLES
    ora Z_TMP
    ldx Z_INDEX
out_0:
    sta $FFFF, x
    CHECKED
    ldx RAW_1, y
    lda T_D, x
    sta Z_TMP
    lda T_E, x
    ldx RAW_2, y
    ora T_F, x
    sta * + 4
    lda NIBBLES
    ora Z_TMP
    ldx Z_INDEX
out_1:
    sta $FFFF, x
    CHECKED
    ldx RAW_2, y
    lda T_G, x
    ldx RAW_3, y
    ora T_H, x
    sta * + 4
    lda NIBBLES
    ora T_I, x
    ldx Z_INDEX
out_2:
    sta $FFFF, x
    CHECKED
    ldx RAW_3, y
    lda T_J, x
    ldx RAW_4, y
    ora T_K, x
    sta * + 4
    lda NIBBLES
    ora T_L, x
    ldx Z_INDEX
out_3:
    sta $FFFF, x
    CHECKED
    inx
    inx
    inx
    inx
    stx Z_INDEX
    iny
    dec Z_BURSTS
    beq groups_out
    jmp next_group
groups_out:
    rts

.segment "SETUP_R"
; make_read: the tables to read.  none has what four samples of released lines are
make_read:
    TABLES_IN
    ldx #63                     ; a code that isn't used is 0, and the checksum finds it
    lda #0
no_code:
    sta NIBBLES, x              ; and NIBBLES_HI
    dex
    bpl no_code
    ldx #15
nibble:
    ldy codes, x
    txa
    sta NIBBLES, y
    asl a
    asl a
    asl a
    asl a
    sta NIBBLES_HI, y
    dex
    bpl nibble
    lda #0
    sta Z_TMP                   ; the byte
a_byte:
    lda Z_TMP
    sta Z_LAST
    lda none                    ; a line that is pulled is a 1 from the drive
    ldy #7
a_bit:
    asl Z_LAST
    bcc clear
    eor order, y
clear:
    dey
    bpl a_bit
    tax                         ; X = its samples
    lda Z_TMP
    sta T_BYTE, x
    lsr a
    sta Z_LAST                  ; >> 1
    lsr a
    sta Z_INDEX                 ; >> 2
    lsr a
    tay
    lda NIBBLES_HI, y           ; bits 7-3
    sta T_A, x
    tya
    lsr a
    sta T_F, x                  ; >> 4
    lsr a
    sta T_K, x                  ; >> 5
    lsr a
    sta T_C, x                  ; >> 6
    lsr a
    sta T_H, x                  ; >> 7
    lda Z_LAST
    and #$1F
    tay
    lda NIBBLES_HI, y           ; bits 5-1
    sta T_D, x
    lda Z_INDEX
    and #$1F
    tay
    lda NIBBLES, y              ; bits 6-2
    sta T_I, x
    lda Z_TMP
    and #$1F
    tay
    lda NIBBLES, y              ; bits 4-0
    sta T_L, x
    lda Z_TMP
    and #7
    asl a
    asl a
    sta T_B, x                  ; bits 2-0, << 2
    lda Z_TMP
    and #1
    asl a
    asl a
    asl a
    asl a
    sta T_E, x                  ; bit 0, << 4
    lda Z_TMP
    and #15
    asl a
    ora #NIBBLES_HI - NIBBLES
    sta T_G, x                  ; bits 3-0, << 1
    lda Z_TMP
    and #3
    asl a
    asl a
    asl a
    ora #NIBBLES_HI - NIBBLES
    sta T_J, x                  ; bits 1-0, << 3
    inc Z_TMP
    beq done
    jmp a_byte
done:
    TABLES_OUT
    rts
