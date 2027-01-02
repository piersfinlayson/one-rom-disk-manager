; command.s — DRIVE_COMMAND
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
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
.ifdef TWO_SIDED
    cmp #'U'
    bne :+
    jmp a_mode
:
.endif
    cmp #'M'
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
    ldx #places_hi - places_lo - 1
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
.ifdef TWO_SIDED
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
.endif
ok_status:
    .byte "00, OK,00,00", 13
status_length = * - ok_status
.ifdef TWO_SIDED
places_lo: .byte $00, $1C, $12, $13     ; $1C00, and in the DOS's zero page whether the disk was changed, and the ID
places_hi: .byte $1C, $00, $00, $00
places_at: .byte 8, 5, 6, 7
.endif
