; events.s — loading, removing, IDENTIFY and DRIVE_COMMAND
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
.include "helper.inc"
.import ask, simple, limit_start, limit_check, lines_free, send_message, sealed, is_ours, release, hold_others, index, index_bit, timed_receive, timed_end, vars_end
.import result_error, has, msg, answer, block, drive, track, operation, headers, syncs, differs, tries, no_id, absent_track, its_part, tables_are
.import slow
.export part_start, release_all, part_identify, part_command, sector_error, part_to_dos
.segment "EVENTS"
; part_start: no drive has anything as far as is known.  One can still have our program, from before the machine started, so each gets a reset
part_start:
    lda #0
    sta slow
    jsr longer
    ldx #DRIVES - 1
    lda #0
forget:
    sta has, x
    dex
    bpl forget
    sta no_id
    sta absent_track
.ifndef VIC
    sta part_held
    sta tables_are
.import part_held
.endif
    jsr limit_start             ; A is 0, so it's a second
    lda #3
    sta tries
every:
    lda #EVERY
    sta msg
    lda #JOB_RESET
    sta msg + 2
    jsr sealed
    jsr send_message
    lda Z_RELEASE
    sta PORT_OUT
    dec tries
    bne every
ok:
    clc
    rts
; longer: the drive's bytes take a cycle more in some places on a PAL VIC-20 and an NTSC C64.  Each bit $FE of timed_receive becomes two nops
longer:
.ifdef VIC
    lda $9001                   ; the ROM sets where the picture is, for PAL or NTSC
    cmp #$26
    bne short
.else
    lda $D011                   ; a PAL VIC-II has lines past 263.  From line 256, because after line 311 comes 0
    bmi longer
to_256:
    lda $D011
    bpl to_256
last_lines:
    lda $D012
    cmp #<270
    bcs short
    lda $D011
    bmi last_lines
.endif
    inc slow                    ; for the code to write
    lda #<timed_receive
    sta Z_OUT
    lda #>timed_receive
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
    cmp #<timed_end
    lda Z_OUT + 1
    sbc #>timed_end
    bcc look
short:
    rts

; release_all: our program ends in each drive
release_all:
    lda #30
    jsr limit_start
    ldy #DRIVES - 1
each_release:
    jsr release
    dey
    bpl each_release
    clc
    rts
; to_dos: the DOS of drive is used next.  If our program runs in it, it ends, and this waits until the DOS answers
part_to_dos:
to_dos:
    jsr is_ours
    bcs no_drive
    lda has, y
    bpl no_drive
    jsr release
    jmp dos_ready_e
no_drive:
    rts
    READY dos_ready_e

; part_identify: the ROM has just reset drive, which has its message in the block, for example 73,CBM DOS V2.6 1541,00,00.  A 1540 has V170
part_identify:
    ldy drive
    cpy #FIRST_DRIVE
    bcc not_ours
    cpy #FIRST_DRIVE + DRIVES
    bcs not_ours
    lda #0
    sta has - FIRST_DRIVE, y
    sta no_id
    sta absent_track
    jsr the_block
    ldy #I_CONTROLLED
    lda (Z_SOURCE), y
    bne not_ours
    ldy #I_MODEL + 9            ; "CBM DOS" or "JIFFYDO"
    ldx #6
name:
    lda (Z_SOURCE), y
    cmp cbm, x
    beq name_right
    cmp jiffy, x
    bne not_ours
name_right:
    dey
    dex
    bpl name
    ldy #I_MODEL + I_MODEL_LENGTH
last:                           ; the model is before ,00,00
    dey
    lda (Z_SOURCE), y
    cmp #' '
    beq last
    tya
    sec
    sbc #8
    sta Z_LEFT
    ldx #models_end - models - 3
model:
    ldy Z_LEFT
    lda (Z_SOURCE), y
    cmp models, x
    bne not_model
    iny
    lda (Z_SOURCE), y
    cmp models + 1, x
    bne not_model
    iny
    lda (Z_SOURCE), y
    cmp models + 2, x
    beq a_model
not_model:
    dex
    dex
    dex
    bpl model
not_ours:
    lda #UNSUPPORTED
    sec
    rts
a_model:
    txa
    lsr a                       ; 0, 1, 3, 4
    tax
    lda model_has, x
    ldy drive
    sta has - FIRST_DRIVE, y
    ldy #I_DETECTS
    lda (Z_SOURCE), y
    ora #$08                    ; a change of the disk is detected
    sta (Z_SOURCE), y
    ldy #I_CYLINDERS + 1        ; those that are written without the DOS
    lda #35
    sta (Z_SOURCE), y
    clc
    rts
the_block:
    lda block
    sta Z_SOURCE
    lda block + 1
    sta Z_SOURCE + 1
    rts
cbm:    .byte "CBM DOS"
jiffy:  .byte "JIFFYDO"
models: .byte "541", "170", "570", "571"
models_end:
model_has: .byte SUPPORTED, SUPPORTED, 0, SUPPORTED | NEW_ROM, SUPPORTED | NEW_ROM | IS_1571

; part_command: I0, and M-R of what or-dm reads: the sensor, whether the disk was changed, and the ID.  U0>M1 is noted.  The DOS does any other
C_DRIVE     = 2                 ; in DRIVE_COMMAND's block
C_COMMAND   = 10
C_REPLY     = 6
part_command:
    jsr the_block
    ldy #C_DRIVE
    lda (Z_SOURCE), y
    sta drive
    lda #30
    jsr limit_start
    jsr is_ours
    bcs others
    jsr our_command
    bcc handled
    jsr to_dos
others:
    jsr hold_others
    lda #UNSUPPORTED
    sec
handled:
    rts
our_command:
    ldy #C_COMMAND
    lda (Z_SOURCE), y
    cmp #'I'
    beq initialise
    cmp #'U'
    bne :+
    jmp a_mode
:   cmp #'M'
    bne the_dos
    iny
    iny
    lda (Z_SOURCE), y
    cmp #'R'
    bne the_dos
    iny
    lda (Z_SOURCE), y
    sta Z_TMP
    iny
    lda (Z_SOURCE), y
    ldx #3
a_place:
    cmp places_hi, x
    bne not_it
    pha
    lda Z_TMP
    cmp places_lo, x
    beq this_place
    pla
not_it:
    dex
    bpl a_place
the_dos:
    sec
    rts
this_place:
    pla
    jsr index
    bpl the_dos
    stx its_part
    lda #0
    sta result_error
    ldx #JOB_STATUS
    jsr simple
    bcc its_byte
    lda result_error            ; a changed disk isn't an error here.  Without an answer the DOS reads the place
    cmp #MEDIA_CHANGED
    bne the_dos
its_byte:
    ldx its_part
    ldy places_at, x
    lda answer, y
    ldy #C_REPLY
    jsr reply_length
    lda #2
    bne its_length              ; always taken
reply_length:                   ; A = the reply's first byte, and a carriage return after it
    pha
    jsr the_block
    pla
    sta (Z_SOURCE), y
    iny
    lda #13
    sta (Z_SOURCE), y
    rts
initialise:                     ; reads the ID on track 18.  What was known of the disk isn't any more, or of a track
    lda #0
    sta absent_track
    jsr index
    bmi our_i0
    and #<~LOADED
    sta has, y
the_dos_:
    sec
    rts
our_i0:
    ldx #JOB_ID
    jsr simple
    bcs the_dos_                ; the DOS has the message for a disk that can't be read
    jsr the_block
    ldy #C_REPLY + status_length - 1
    ldx #status_length - 1
text:
    lda ok_status, x
    sta (Z_SOURCE), y
    dey
    dex
    bpl text
    lda #status_length
its_length:                     ; REPLY_LEN, and two reserved bytes
    ldy #3
    sta (Z_SOURCE), y
    tax
    dey
    lda #0
    sta (Z_SOURCE), y
    ldy #4
    sta (Z_SOURCE), y
    iny
    sta (Z_SOURCE), y
    txa                         ; 0 after the reply, to a multiple of 4
    clc
    adc #C_REPLY
    tay
    lda #0
    sta (Z_SOURCE), y
    iny
    sta (Z_SOURCE), y
    iny
    sta (Z_SOURCE), y
    clc
    rts
a_mode:                         ; U0>M1 or U0>M0.  Any other U isn't noted
    ldy #C_COMMAND + 2
    lda (Z_SOURCE), y
    cmp #'>'
    bne the_dos_
    iny
    iny
    lda (Z_SOURCE), y
    lsr a
    php
    jsr index
    and #<~TWO_SIDED
    plp
    bcc one_side
    ora #TWO_SIDED
one_side:
    sta has, y
    sec
    rts
ok_status:
    .byte "00, OK,00,00", 13
status_length = * - ok_status
places_lo: .byte $00, $1C, $12, $13     ; $1C00, and in the DOS's zero page whether the disk was changed, and the ID
places_hi: .byte $1C, $00, $00, $00
places_at: .byte 8, 5, 6, 7

; sector_error: Z_SECTOR couldn't be read.  Puts the DOS's message for it in TRANSFER's block, and returns A = DRIVE_ERROR and carry set
sector_error:
    ldy #0                      ; 20: it has no header
    lda Z_SECTOR
    jsr index_bit
    sta Z_TMP
    ldy #0
    and headers, x
    bne has_header
    lda headers
    ora headers + 1
    ora headers + 2
    ora syncs
    bne its_number
    iny                         ; 21: the track has no sync mark
    bne its_number              ; always taken
has_header:
    ldy #2                      ; 22: a header without data
    lda Z_TMP
    and differs, x
    beq its_number
    iny                         ; 23: its data have another checksum
its_number:
    ldx #read_length - 1
its_text:
    lda read_text, x
    sta msg, x
    dex
    bpl its_text
    tya
    ora #'0'
    sta msg + 1
    ldx #read_length
    lda track
    jsr two_digits
    lda Z_SECTOR
    jsr two_digits
    stx Z_LEFT
    jsr the_block
    ldy #T_MESSAGE_LENGTH
    lda Z_LEFT
    sta (Z_SOURCE), y
    ldy #T_MESSAGE
    lda #<msg
    sta (Z_SOURCE), y
    iny
    lda #>msg
    sta (Z_SOURCE), y
    lda #DRIVE_ERROR
    sec
    rts
two_digits:                     ; a comma and A, at X
    pha
    lda #','
    sta msg, x
    inx
    pla
    ldy #'0'
ten:
    cmp #10
    bcc under_ten
    sbc #10
    iny
    bne ten                     ; always taken
under_ten:
    ora #'0'
    sta msg + 1, x
    tya
    sta msg, x
    inx
    inx
    rts
read_text: .byte "20,READ ERROR"
read_length = * - read_text
.assert msg + 32 = answer + 16, lderror, "The message goes over both"
