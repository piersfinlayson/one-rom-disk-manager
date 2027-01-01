; dos_1541.s — a 1541's head, its memory, and the checksum of a sector
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
;   head_find       Sees that the drive knows where its head is.
;   memory_set      Writes a byte of the drive's zero page, and reads it back.
;   memory_read     Reads bytes of the drive's memory.
;   same_sum        Compares data with the checksum that the drive's DOS has for it.
;
; These are for a drive with a 1541's DOS, but for memory_read, which is for any.

    .include "dm_defs.s"
    .include "dm_module_defs.s"
    .include "dos_defs.s"

.import dos_send_const
.import bus_recv
.import bus_talk
.import bus_untalk
.import dm_hdr
.import dm_progress
.import is_1541
.import drive_reset_now
.import command_text
.import command_bytes
.import drv_flags
.importzp DRV_TWO_SIDED
.importzp DRV_KNOCKED

.export head_find
.export memory_byte
.export memory_set
.export memory_read
.export same_sum

SUM_BYTES           = 35        ; from HLP_HEADER to HLP_SUM, and all that command_bytes has room for
COMMAND_MOST        = 41        ; bytes in a command.  Its last 35 are command_bytes, which it is
                                ; read back to

; In the drive's zero page
HLP_JOB_TRACK       = $06       ; its first job's
HLP_HEAD            = $22       ; the track its head is on, or 0
HLP_HEADER          = $18       ; the last header read: its track, then its sector
HLP_STEPS           = $4A       ; the half steps that its head has left
HLP_PORT            = $1C00     ; the stepper's phase in bits 0 and 1
HLP_SUM             = $3A       ; the checksum of the last sector's data
HLP_SUM_FAST        = $53       ; and in a 1571 at 2 MHz

; ---------------------------------------------------------------------------
VAR_DRIVES
; ---------------------------------------------------------------------------

passes:         .res 1          ; run_job

; ---------------------------------------------------------------------------
.bss
; ---------------------------------------------------------------------------

set_value:      .res 1          ; memory_set

; ---------------------------------------------------------------------------
.segment DM_ENTRY_CODE_2
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; head_find
; Sees that DOS_DEVICE knows which track its head is on.  It doesn't if it has read nothing
; since it was switched on.  Then this has it read any header where the head is, at each speed,
; and only if there is none moves the head to track 1, against its stop.
;
; In UPDATE the bus stops after a second.  A job that isn't finished then goes on by itself, and the
; next call waits for it.  The track of the drive's last job says which speeds were tried.
; Returns: as dos_command
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

head_find:
    jsr known
    beq @search
@found:
    jmp found                   ; it does, or carry is set
@search:
    jsr job_wait                ; for one that an earlier call started
@ended:
    bcs job_out
    jsr known
    bne @found
    ldx #HLP_JOB_TRACK
    jsr memory_byte
    bcs job_out
    ldx #0
@tried:
    cmp speed_tracks, x
    beq @next
    inx
    cpx #SPEEDS
    bne @tried                  ; a reset sets it to 0, which isn't there, so then the first is next
@next:
    dex
    bmi @stop
    ldy #$FF                    ; the job's sector, which no disk has.  $B0 is one wrong bit
    lda speed_tracks, x         ; from the job that writes, and that then finds no sector.
    jsr set_first_job           ; Its track sets the speed it reads at
    bcs job_out
    lda #$B0                    ; seek
    jsr run_job
    jmp @ended
@stop:
    ldx DOS_DEVICE              ; once in a job.  After that, losing the head ends the job
    lda drv_flags, x
    and #DRV_KNOCKED
    bne head_lost
    lda drv_flags, x
    ora #DRV_KNOCKED
    sta drv_flags, x
    lda #$C0
    jsr run_job                 ; it has to know now, unless a job went to a wrong address
    bcs job_out
    jsr known
    bne job_out
    beq reset_failed            ; always taken
known:                          ; Z clear if it does, or after a bus error
    ldx #HLP_HEAD
    jsr memory_byte
    bcs head_lost
job_out:
    rts

; A track of each speed, the last one first.  A drive that was reset can have its head on any track
speed_tracks:
    .byte 31, 25, 1, 18
SPEEDS              = * - speed_tracks

; run_job — runs job A for the drive's first buffer, and waits until it has ended.  Returns
; carry set and A = BUS_ERR_ after a bus error, or if it doesn't end.  Clobbers X, Y.
run_job:
    ldx #0
    jsr set_byte
    bcs job_out
job_wait:                       ; the same without starting one
    lda #0
    sta passes
@wait:
    ldx #0                      ; bit 7 of the job is set until it is done
    jsr read_two
    bcs job_out
    asl a
    bcc job_out
    jsr dm_progress
    dec passes                  ; about 10 seconds
    bne @wait
reset_failed:
    jsr drive_reset_now
head_lost:
    lda #BUS_ERR_TIMEOUT
    sec
    rts

; ---------------------------------------------------------------------------
; same_sum
; Returns: carry clear if the 256 bytes at DOS_BUF_PTR have the checksum that a 1541's DOS has
;          for the sector it last read or wrote, or the drive isn't one.  A 1571 that has read
;          at 2 MHz has it at HLP_SUM_FAST, and something else at HLP_SUM
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

same_sum:
    jsr is_1541
    bcc job_out
    lda #HLP_HEADER             ; the header of the sector, as well as the checksum
    ldx #0
    ldy #SUM_BYTES
    jsr memory_read
    bcs job_out
    ldx #1
@where:
    lda command_bytes, x
    eor DOS_TRACK, x            ; and DOS_SECTOR
    bne @wrong
    dex
    bpl @where
.assert command_bytes = command_text + COMMAND_MOST - SUM_BYTES, lderror, "A command goes into command_bytes"
.assert DOS_SECTOR = DOS_TRACK + 1, error, "It compares both"
.assert SUM_BYTES = HLP_SUM - HLP_HEADER + 1, error, "It reads both"
    lda command_bytes + HLP_SUM - HLP_HEADER
    jsr @same
    bcc job_out
    jsr is_1541                 ; A = its flags / 2, and carry is set
    and #<(DRV_TWO_SIDED / 2)
    beq job_out
    ldx #HLP_SUM_FAST
    jsr memory_byte
    bcs job_out
@same:
    ldy #0
@byte:
    eor (DOS_BUF_PTR), y
    iny
    bne @byte
@wrong:
    cmp #1                      ; carry set if it isn't 0
    rts

; set_first_job — sets the track of the drive's first job to A and its sector to Y.  Returns
; and clobbers as memory_set, which it runs into.
set_first_job:
    pha
    tya
    ldx #7
    jsr memory_set
    pla
    bcs job_out1
    ldx #6
    ; fall through

; memory_set — writes A to X in DOS_DEVICE's zero page with M-W, and reads it back.  If it
; isn't there, resets the drive.  Returns as dos_command, with carry set after a reset too.
; Clobbers A, X, Y.
memory_set:
    sta set_value
    jsr set_byte
    bcs job_out1
    ldx command_text + 3
    jsr read_two
    bcs job_out1
    cmp set_value
    bne reset_failed
    clc
    rts

; read_two — A = the byte at X in the drive's zero page.  If the one after it is LENGTH_MARK,
; the drive has written too many, and this resets it.  Returns carry set after that, or
; after a bus error.  Clobbers X, Y.
read_two:
    ldy #2
    jsr zero_page
    bcs job_out1
    lda command_bytes + 1
    cmp #LENGTH_MARK
    beq reset_failed
    lda command_bytes
    clc
job_out1:
    rts

; set_byte — writes A to X in zero page with M-W, and leaves both in command_text.  Returns as
; dos_command.
;
; If the length arrives wrong, the drive writes what follows the byte too.  So this sends as
; much as a command can have: a mark for read_two to find, and 0 in every other place but
; one.  When X is $6A that is where the drive has the address it is writing to, which stays
; as it is.
LENGTH_MARK     = $5A           ; no track, job or address in the drive that is next to one

set_byte:
    stx command_text + 3
    pha
    ldx #COMMAND_MOST - 5
    lda #0
@zero:
    sta command_text + 4, x
    dex
    bpl @zero
    inc command_text + 5        ; the length
    pla
    sta command_text + 6
    lda #LENGTH_MARK
    sta command_text + 7
    lda #$6A
    sta command_text + 6 + $6F - $6A
    lda #'W'
    ldy #COMMAND_MOST
    ; fall through

; memory_command — sends the first Y bytes of command_text, which is M-R or M-W.  A = 'R' or 'W'.
; Returns as dos_command.
memory_command:
    sta command_text + 2
    lda #'M'
    sta command_text
    lda #'-'
    sta command_text + 1
    lda #<command_text
    ldx #>command_text
    jmp dos_send_const

; found — sets the phase of the drive's stepper for the track that its head is on, which is 0 on an odd track and 2 on
; an even one.  A reset sets it to 0 wherever the head is, and the first step can then go the wrong way.  Nothing if
; carry is set, or while the head moves.  Returns as head_find.
found:
    bcs @out
    ldx #HLP_STEPS
    jsr memory_byte
    bcs @out
    bne @moves
    lda #<HLP_PORT
    ldx #>HLP_PORT
    ldy #1
    jsr memory_read
    bcs @out
    lda command_bytes
    pha
    ldx #HLP_HEAD
    jsr memory_byte
    pla
    bcs @out
    and #$FC
    lsr command_bytes
    bcs @odd
    ora #$02
@odd:
    sta command_text + 6
    lda #<HLP_PORT
    sta command_text + 3
    lda #>HLP_PORT
    sta command_text + 4
    lda #1
    sta command_text + 5
    lda #'W'
    ldy #7
    jmp memory_command
@moves:
    clc
@out:
    rts

; memory_byte — A = the byte at X in the drive's zero page, with its flags.  Otherwise as
; memory_read.
memory_byte:
    ldy #1
    jsr zero_page
    lda command_bytes
    rts

; ---------------------------------------------------------------------------
; memory_read
; Reads bytes from the drive's memory to command_bytes.  The drive sends a carriage return after
; them.  zero_page reads from its zero page.
; Input: A/X = the address, low byte in A, or for zero_page X.  Y = how many, 1 to SUM_BYTES
; Returns: as dos_command
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

zero_page:
    txa
    ldx #0
memory_read:
    sta command_text + 3
    stx command_text + 4
    sty command_text + 5
    ldy #6
    lda #'R'
    jsr memory_command
    bcs @out
    lda DOS_DEVICE
    ldx #BUS_SA_DATA | 15
    jsr bus_talk
    bcs @out
    ldy #0
@byte:
    jsr bus_recv
    bcs @out
    cpy command_text + 5
    beq @skip
    sta command_bytes, y
    iny
@skip:
    bit BUS_END
    bpl @byte
    jmp bus_untalk
@out:
    rts
