; ieee488_id.s — identifies a Commodore drive on IEEE-488
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Provides dos_id for IEEE-488 drives, in place of the one in dos.s.  Their reset messages
; don't contain the model, a 2031's reset takes 5 seconds, and UI stops a 2040.  So this reads
; two bytes of the drive's DOS and doesn't reset it.
;
; An 8050, an 8250 and an SFD-1001 can have the same DOS.  The number of sides of its disks is
; in the drive's memory.  No difference has been found between an 8250 and an SFD-1001.  A
; D9060 and a D9090 have the same DOS, with the number of heads in memory.
;
; A DOS 1 drive with other bytes is identified by how it replies.
;
; Also provides dos_still and dos_not_still.  When a 2031 or a 4040 can't read a sector it
; drives the head against its stop and tries again.  Bit 7 of a byte in its memory turns that
; off.  An 8050 and an 8250 do the same and have no way to turn it off, so dos_block in dos.s
; reads and writes their sectors without that part of the DOS.  A 2040 does it only for I and
; N.  See dos_one_initialise in dos.s.
;
; dos_read_once, dos_one_format and dos_one_head are for DOS 1.2, in a 2040 or a 3040.

    .include "dos_defs.s"

.import dos_read_memory
.import dos_text
.import dos_text_len
.import dos_status
.import find_dos_one
.import memory_command
.import send_text

.export dos_id
.export dos_drives
.export dos_stop
.exportzp STOP_2031
.exportzp STOP_JOBS
.export dos_still
.export dos_not_still

DOS_BYTES       = $FF40         ; different in each DOS, or EMPTY
DOS_1_2         = $20F0
DOS_BYTES_2     = $FFFE         ; its interrupt vector, for one that has EMPTY there
EMPTY           = $AA
SIDES           = $10AC
ONE_SIDE        = 1
HEADS           = $109D
FOUR_HEADS      = 4

; ---------------------------------------------------------------------------
.bss
; ---------------------------------------------------------------------------

dos_drives:     .res 1          ; 2 for a unit with two drives, or 0
dos_stop:       .res 1          ; the drive's offset in stops, or STOP_NONE

dos_once:       .res 1          ; not 0 for dos_read_sector to try a sector once
dos_at_stop:    .res 1          ; the drive, from 1, that the next I finds with the stop, or 0
dos_1_2_device: .res 1          ; a drive that is_dos_1_2 found, or 0
row:            .res 1          ; dos_id
value:          .res 1
sent:           .res 1          ; set_memory
sent_low:       .res 1
sent_high:      .res 1
length:         .res 1          ; run_code
code:           .res 1

; ---------------------------------------------------------------------------
.segment CONFIG_CBM_DATA
; ---------------------------------------------------------------------------

; The bytes, 2 if the unit has two drives, its offset in stops, and the drive's text less
; TEXT_START.
.macro DRIVE bytes, count, stop, text
    .word bytes
    .byte count, stop, text, 0
    .res DRIVE_SIZE - 5 - .strlen(text)
.endmacro

DRIVE_SIZE      = 14
DRIVE_COUNT     = 2
DRIVE_STOP      = 3
DRIVE_TEXT      = 4

drives:
    DRIVE DOS_1_2, 2, STOP_NONE, "1 2040"         ; DOS 1.2, and the text for any other DOS 1
    DRIVE $C320, 2, STOP_4040, "2 4040"
    DRIVE $20F8, 2, STOP_4040, "2 4040"
    DRIVE $FEB6, 0, STOP_2031, "2.6 2031"
    DRIVE $F2E9, 2, STOP_NONE, "2.5 8050"
    DRIVE $C866, 2, STOP_NONE, "2.7 8250"       ; from OpenCBM
    DRIVE $C611, 2, STOP_JOBS, "2.7 8250"
    DRIVE $CAD5, 0, STOP_NONE, "3.0 D9090"
DRIVES_LENGTH   = * - drives
    DRIVE 0, 2, STOP_JOBS, "2.7 8050"           ; $C611 with one side
    DRIVE 0, 0, STOP_NONE, "3.0 D9060"          ; $CAD5 with four heads
D9090           = DRIVES_LENGTH - DRIVE_SIZE
TWO_SIDES       = D9090 - DRIVE_SIZE
TWINS           = DRIVES_LENGTH - TWO_SIDES
.assert >SIDES = >HEADS, error, "dos_id reads both with one high byte"

; The byte's address, the value that turns it off, and the value after a reset.  The other bits
; are the number of tries, which is the same in both.
STOP_NONE       = $FF
STOP_JOBS       = $FE           ; it can't be turned off, and dos_block avoids it
STOP_STILL      = 2
STOP_RESET      = 3
stops:
STOP_4040       = * - stops
    .word $435C
    .byte $80 | 20, 10
STOP_2031       = * - stops
    .word $006A
    .byte $C0 | 15, 5           ; bit 6 turns off tries between two tracks, which hit the stop too

text_start:     .byte "CBM DOS V"
TEXT_START      = * - text_start

; A 2031 has a 1541's DOS and job queue.
HEAD_2031       = $22           ; the track its head is on, or 0
TRIES_2031      = $6A
FIND_2031       = $45           ; use the stop, but not the half tracks, which hit it too

; ---------------------------------------------------------------------------
.segment CONFIG_CBM_CODE
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; dos_id
; Identifies the drive.
; Input: DOS_DEVICE
; Returns: carry clear, dos_text = its DOS and number, for example "CBM DOS V2 4040",
;          dos_text_len = its length, or 0 for a drive that isn't in the table, and
;          dos_drives
;          Otherwise carry set and A = error
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

dos_id:
    lda #0
    sta dos_1_2_device
    sta dos_at_stop
    ldx #<DOS_BYTES
    jsr read_top
    bcs @out
    cmp #EMPTY
    bne @first
    ldx #<DOS_BYTES_2
    jsr read_top
    bcs @out
    ldx #<(DOS_BYTES_2 + 1)
    bne @second                 ; always taken
@first:
    ldx #<(DOS_BYTES + 1)
@second:
    pha
    jsr read_top
    tay
    pla
    bcs @failed
    sta DOS_TMP                 ; and the second is in Y

    ldx #0
@drive:
    lda drives, x
    cmp DOS_TMP
    bne @next
    tya
    cmp drives + 1, x
    beq @found
@next:
    txa
    clc
    adc #DRIVE_SIZE
    tax
    cpx #DRIVES_LENGTH
    bne @drive
    jsr find_dos_one
    bcs @out
    ldx #STOP_NONE
    stx dos_stop
    lda #0
    sta dos_text_len
    sta dos_drives
    tax                         ; the first drive in the table
    lda DOS_ONE
    bne @text
    clc
    rts
@failed:
    tya
@out:
    rts

    ; These two rows are also an 8050's and a D9060's DOS, which have another byte in memory.
    ; The 8050's and D9060's own rows are TWINS bytes further on.
@found:
    cpx #TWO_SIDES
    bcc @text
    stx row
    lda #ONE_SIDE
    ldy #<SIDES
    cpx #D9090
    bne @twin
    lda #FOUR_HEADS
    ldy #<HEADS
@twin:
    sta value
    tya
    tax
    lda #>SIDES
    jsr read_byte
    bcs @out
    ldx row
    cmp value
    bne @text
    txa
    adc #TWINS - 1              ; carry is set
    tax
@text:
    lda #0                      ; the first row is DOS 1's
    cpx #0
    bne @one
    lda #1
@one:
    sta DOS_ONE
    lda drives + DRIVE_COUNT, x
    sta dos_drives
    lda drives + DRIVE_STOP, x
    sta dos_stop
    ldy #0
@start:
    lda text_start, y
    sta dos_text, y
    iny
    cpy #TEXT_START
    bne @start
@char:
    lda drives + DRIVE_TEXT, x
    beq @end
    sta dos_text, y
    inx
    iny
    bne @char                   ; always taken
@end:
    sty dos_text_len
    clc
    rts

; ---------------------------------------------------------------------------
; dos_still
; Turns off driving the head against its stop when a sector can't be read, in a drive that has a
; way to.  dos_not_still puts back the value after a reset.
; Input: DOS_DEVICE
; Returns: carry clear, or carry set and A = error.  dos_text = other text
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

dos_not_still:
    lda #STOP_RESET
    .byte $2C                   ; bit, over the lda
dos_still:
    lda #STOP_STILL
    pha
    jsr dos_id
    bcs @failed
    pla
    ldx dos_stop
    cpx #STOP_JOBS
    bcs @nothing
    cpx #STOP_2031
    bne @set
    cmp #STOP_STILL
    bne @set
    jsr find_head_2031          ; its DOS relies on the stop to find a lost head
    bcs @out
    ldx dos_stop
    lda #STOP_STILL
@set:
    clc
    adc dos_stop
    tay
    lda stops, y
    pha
    ldy stops + 1, x
    lda stops, x
    tax
    pla
    jmp set_memory
@nothing:
    clc
@out:
    rts
@failed:
    tax
    pla
    txa
    rts

; read_byte — reads a byte of the drive's memory.  A = address high byte, X = low byte.
; read_top — the same for an address in the last page.
; Return carry clear and A = the byte, or carry set and A = error.  Clobber X, Y.
read_top:
    lda #>DOS_BYTES
.assert >DOS_BYTES = $FF .and >DOS_BYTES_2 = $FF, error, "These are in the last page"
read_byte:
    ldy #1
    jsr dos_read_memory
    bcs @out
    lda dos_text
@out:
    rts

; find_head_2031 — has a 2031 read the disk if it has read nothing since it was switched on.  Its
; DOS then finds the head's track with the stop, so this comes before that is turned off.
; Returns carry clear, or carry set and A = error.  Clobbers X, Y.
find_head_2031:
    ldx #HEAD_2031
    lda #0
    jsr read_byte
    bcs @out
    tax
    bne @known
    lda #FIND_2031
    ldx #TRIES_2031
    ldy #0
    jsr set_memory
    bcs @out
    lda #'I'
    ldx #'0'
    jsr send_two
    bcs @out
    jsr dos_status              ; an error of the disk's doesn't matter here
    bcc @out
    cmp #BUS_ERR_ABSENT
    bcs @out
@known:
    clc
@out:
    rts

; set_memory — writes A to the drive's memory at X, low byte, and Y, high byte, and reads it back.
; A byte that isn't there can be anywhere in the drive's memory, so the error is the one for a
; drive that has to be switched off and on.  A 2031 is also reset, because it could be moving its
; head.  UJ does that through a pointer at $6B, where the byte can be, so U0 sets the pointer
; first.  UJ doesn't reset all of a drive whose controller has its own processor.
; Returns: carry clear, or carry set and A = BUS_ERR_
; Clobbers: A, X, Y
set_memory:
    sta sent
    stx sent_low
    sty sent_high
    sta dos_text + 6
    sty dos_text + 4
    lda #'W'
    ldy #1
    jsr memory_command
    ldy #7
    jsr send_text
    bcs @out
    ldx sent_low
    lda sent_high
    jsr read_byte
    bcs @out
    cmp sent
    clc
    beq @out
    lda dos_stop
    cmp #STOP_2031
    bne @wrong
    lda #'U'
    ldx #'0'
    jsr send_two
    lda #'U'
    ldx #'J'
    jsr send_two
@wrong:
    lda #BUS_ERR_TIMEOUT
    sec
@out:
    rts

; send_two — sends the command that is the characters A and X.  Returns as dos_command.  Clobbers
; A, X, Y.
send_two:
    sta dos_text
    stx dos_text + 1
    ldy #2
    jmp send_text
