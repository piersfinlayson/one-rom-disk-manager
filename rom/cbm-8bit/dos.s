; dos.s — Commodore's drive DOS commands
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Provides the routines in dos_defs.s.  Only calls the routines in bus_defs.s,
; so it works on any bus that provides them.
;
; A track and sector are sent to the drive unchecked.  The drive returns error
; 66 for one its disk doesn't have.
;
; Commands and data use one channel each.  A sector buffer in the drive is
; opened on the data channel with the filename "#1", which is buffer 1.  U1 reads
; a sector into it and U2 writes it to a sector.  After a write the drive reads
; the sector back and compares it.

    .include "dos_defs.s"

.import bus_listen
.import bus_unlisten
.import bus_talk
.import bus_untalk
.import bus_send
.import bus_recv
.import bus_pause
.import bus_waiting

.export dos_find
.ifndef CONFIG_CBM_IEEE488
.export fill_listeners
.export listen_command
.endif
.ifdef CONFIG_CBM_IEEE488
.export find_dos_one            ; for dos_id, which is in ieee488_id.s
.export dos_jobs
.export memory_command
.export send_text
.else
.export dos_id, dos_reset
.endif
.export dos_command
.export dos_send_const
.export dos_status
.export dos_open
.export dos_read_sector
.export dos_write_sector
.export dos_send_buffer
.export dos_write_buffer
.if .defined(CONFIG_CBM_IEEE488) .or (.not .defined(CONFIG_CBM_NO_COMPARE))
.export dos_read_memory
.endif
.ifndef CONFIG_CBM_NO_COMPARE
.export dos_compare
.endif
.export dos_reply
.export dos_verify_sector

.import dos_text
VAR_IMPORT dos_text_len
VAR_IMPORT reply_room

DOS_CH_DATA         = 2
DOS_CH_COMMAND      = 15

CHAR_CR             = $0D

; A 1541's job queue, in its zero page.  Each buffer has a byte for its job and
; two for the job's track and sector.
;
; The queue is read by an interrupt, which works out the header's address without
; clearing decimal mode.  After every command, including the ones that ask for the
; result, the DOS is in decimal mode for a few cycles.  An interrupt there finds
; the right header only for buffers 0 and 1.  For the others the head is moved to a
; track that doesn't exist.
SECTOR_BUFFER       = 1
JOB_SLOT            = $00 + SECTOR_BUFFER
JOB_HEADER          = $06 + 2 * SECTOR_BUFFER
JOB_COMPARE         = $A0
JOB_BUMP            = $C0       ; move the head to track 1, against its stop

; The drive starts a compare when the sector is 9 to 11 sectors away, and looks as
; each sector passes.  A command stops it looking for several milliseconds, so it
; is left alone for this long before each time it is asked for the result.  Once a
; compare has started, the drive doesn't answer until it is done.
JOB_PAUSE           = 100       ; milliseconds
JOB_POLLS           = 10        ; about a second

; Results which can mean that the head isn't on the track the drive expects: 2,
; the sector's header wasn't found, and 3, no sync.
JOB_LOST            = 4         ; below this, and not DOS_JOB_OK

; ---------------------------------------------------------------------------
.bss
; ---------------------------------------------------------------------------

.ifdef CONFIG_CBM_IEEE488
dos_jobs:       .res 1          ; not 0 for dos_block to use jobs
.endif

.ifdef CONFIG_CBM_IEEE488
; The status of an I, while dos_one_initialise finds whether the head is lost.
kept_text:      .res DOS_TEXT_SIZE
kept_len:       .res 1
.endif

; ---------------------------------------------------------------------------
VAR_DRIVES
; ---------------------------------------------------------------------------

polls:          .res 1
; The address of the drive that is being sent a command, until all of it has been sent, or 0.
half_sent:      .res 1

; ---------------------------------------------------------------------------
.segment CONFIG_CBM_DATA
; ---------------------------------------------------------------------------

.ifndef CONFIG_CBM_IEEE488
cmd_vectors:    .byte "U0"
cmd_id:         .byte "UI"
cmd_reset:      .byte "UJ"
CMD_U_LEN       = 2
.endif
cmd_start:      .byte "B-P:", '0' + DOS_CH_DATA, " 0"
cmd_start_len   = * - cmd_start
name_buffer:    .byte "#", '0' + SECTOR_BUFFER
name_buffer_len = * - name_buffer

.ifdef CONFIG_CBM_IEEE488
; U1 for DOS 2.7, an 8050's or an 8250's, as an M-E.  When a sector can't be read or written,
; U1 and U2 try the tracks beside it, then drive the head against its stop and try again.  This
; calls the same routines, and leaves that out.  It is followed by the rest of U1, which the
; drive looks for from the first colon.  It can't have a comma, a question mark or an asterisk.
jobs:
    .byte "M-E"
    .word $4305
    .byte $20, $80, $D4                 ; jsr, for the numbers in the command
    .byte $20, $00, $D6                 ; jsr, which has them in $12 to $14, and the buffer in $AB
    .byte $AD, <JOBS_80, >JOBS_80       ; lda, the job
JOBS_JOB        = * - jobs - 2
    .byte $05, $12, $48                 ; ora, pha
    .byte $A5, $AB, $20, $1B, $FF       ; lda, jsr, for the sector's header
    .byte $A6, $AB, $68                 ; ldx, pla
    .byte $20, $F5, $DB                 ; jsr, which checks the track and sector and starts the job
    .byte $20, $88, $DD                 ; jsr, which tries it 10 times
    .byte $C9, 2, $90, 3                ; cmp #, bcc
    .byte $4C, $15, $FF                 ; jmp, for an error
JOBS_END        = * - jobs
    .byte $20, $51, $D5                 ; jsr
    .byte $4C, $71, $D5                 ; jmp, to the end of U1
JOBS_LENGTH     = * - jobs
JOBS_DONE       = $C7FD                 ; the end of U2
; Bytes of the drive's ROM that are $80, to read, and $90, to write.  The two are one bit apart,
; so if they were in the command one wrong bit could make a read a write.  None of the 16
; addresses that are one bit from these has the other, or a job that moves the head.
JOBS_80         = $C750
JOBS_90         = $DE9A

DOS_ROM         = $FF40         ; ROM in every drive, so reading it does nothing else

NO_CHANNEL      = 70            ; the error for a channel that is in use, or isn't open
NO_HEADER       = 20            ; and for a disk with no sector header, or no sync mark
NO_SYNC         = 21

; DOS 1 loses a command if ATN is pulled just as it starts it, and then sends its old status.
COMMAND_PAUSE   = 2             ; milliseconds
.endif

; ---------------------------------------------------------------------------
.segment CONFIG_CBM_CODE
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; dos_find
; Finds the first drive at an address or above, and sets DOS_DEVICE to it.  To
; find every drive, call it again with the address after the last one found.
; Input: A = address to start at, DOS_DEVICE_FIRST or above
; Returns: carry clear and A = the drive's address
;          Otherwise carry set and A = BUS_ERR_ABSENT if there are no more,
;          or BUS_ERR_TIMEOUT if a drive stopped answering
; Clobbers: A, X
; ---------------------------------------------------------------------------

dos_find:
    sta DOS_DEVICE
@next:
    lda DOS_DEVICE
    cmp #DOS_DEVICE_LAST + 1
    bcs @none
    ldx #BUS_SA_DATA | DOS_CH_COMMAND
    jsr bus_listen
    bcc @found
    cmp #BUS_ERR_ABSENT
    bne @out                    ; carry is still set
    inc DOS_DEVICE
    bne @next                   ; always taken
@found:
    jsr bus_unlisten
    bcs @out
    lda DOS_DEVICE
@out:
    rts
@none:
    lda #BUS_ERR_ABSENT         ; carry is still set
    rts

; ---------------------------------------------------------------------------
; dos_id, dos_reset
; Reset the drive and read the status it starts with, which identifies the drive and its
; DOS.  dos_id closes the sector buffer, and a 1541 keeps the speed set by UI- or UI+.
; dos_reset is for a drive whose own memory can be wrong.  It is the reset at power on,
; which clears all of that and takes a 1541 about a second.  It first sets the pointer the
; drive finds these commands with.  dos_id doesn't, because half of the wrong bits in that
; command's 0 make the drive jump through its page zero.
; A 1581 loses sectors written in the last half second.
; Input: DOS_DEVICE
; Returns: carry clear, dos_text = ID text and dos_text_len = its length
;          Otherwise carry set and A = error
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

.ifndef CONFIG_CBM_IEEE488
dos_reset:
    lda #0
    jsr send_u                   ; if this fails, so does the next one
    lda #cmd_reset - cmd_vectors
    bne reset_with              ; always taken
dos_id:
    lda #cmd_id - cmd_vectors
reset_with:
    jsr send_u
    bcs dos_out
    jsr dos_status
    bcc dos_out
    cmp #DOS_MSG_ID
    clc
    beq dos_out
    sec
    rts
send_u:
    ldx #>cmd_vectors
    clc
    adc #<cmd_vectors
    bcc @same_page
    inx
@same_page:
    ldy #CMD_U_LEN
    jmp dos_send_const
.endif
dos_out:
    rts

; ---------------------------------------------------------------------------
; dos_send_const
; Sends a command.  Returns before the drive has finished it, so call dos_status for its
; result.
; Input: DOS_DEVICE, A/X -> command, Y = its length, 1 or more
; Returns: carry clear, or carry set and A = BUS_ERR_
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

dos_send_const:
    sta DOS_CMD_PTR
    stx DOS_CMD_PTR + 1
    tya
dos_command:                    ; the same, with A = the length of the command at DOS_CMD_PTR
    tay
    lda #BUS_SA_DATA | DOS_CH_COMMAND
; send_to — sends the Y bytes at DOS_CMD_PTR to the secondary address A.  Returns as above.
send_to:
    tax
    tya
    pha
    txa
    jsr command_listen
    pla
    sta DOS_TMP
    bcs bus_failed
    ldy #0
@byte:
    lda (DOS_CMD_PTR), y
    iny
    cpy DOS_TMP                 ; carry set for the last byte
    jsr bus_send
    bcs dos_out
    cpy DOS_TMP
    bne @byte
    ; fall through

; command_unlisten — bus_unlisten, after all of a command.
command_unlisten:
.ifdef CONFIG_CBM_IEEE488
    jsr unlisten_pause
.else
    jsr bus_unlisten
.endif
    bcs dos_out
    lda #0
    sta half_sent
    rts

; command_listen — dos_listen, for a command or a filename.  A drive that an error stopped
; part way through one keeps what it had, and adds the next one to it.  So after an error
; this first sends that drive more bytes than any takes in a command, which it then refuses
; without looking at them.  Commodore's drives take 58 at most, and an SD2IEC 254.
; Returns as dos_listen, with A = BUS_ERR_ in X too.
command_listen:
    pha
    lda half_sent
    beq @whole
    ldx DOS_DEVICE
    sta DOS_DEVICE
    txa
    pha
    jsr fill_command
    tax
    pla
    sta DOS_DEVICE
    bcc @whole
    cpx #BUS_ERR_ABSENT         ; it was switched off
    beq @whole
    pla
    sec
    bcs bus_failed              ; always taken
@whole:
    lda DOS_DEVICE
    sta half_sent
    pla
    jsr dos_listen
    tax
bus_failed:
    txa
    rts

fill_command:
    jsr listen_command
    bcs status_out
fill_listeners:                 ; for each drive that is a listener
    ldy #0
@byte:
    iny
    cpy #$FF                    ; carry set for the last byte
    lda #'?'
    jsr bus_send
    bcs status_out
    cpy #$FF
    bne @byte
.ifdef CONFIG_CBM_IEEE488
    ; fall through

unlisten_pause:
    jsr bus_unlisten
    bcs status_out
    lda #COMMAND_PAUSE
    jsr bus_pause
    clc
.else
    jmp bus_unlisten            ; the next command replaces the error this leaves
.endif
status_out:
    rts

; dos_listen and dos_talk — A = secondary address.  listen_command — dos_listen for the command channel.
listen_command:
    lda #BUS_SA_DATA | DOS_CH_COMMAND
dos_listen:
    tax
    lda DOS_DEVICE
    jmp bus_listen
talk_status:
    lda #BUS_SA_DATA | DOS_CH_COMMAND
dos_talk:
    tax
    lda DOS_DEVICE
    jmp bus_talk

; ---------------------------------------------------------------------------
; dos_status
; Waits for the drive to finish its last command and reads its status.
; Input: DOS_DEVICE
; Returns: carry clear if the status isn't an error, A = its number, dos_text =
;          the status and dos_text_len = its length
;          Otherwise carry set and A = error, with dos_text valid if it is
;          the drive's
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

dos_status:
    jsr read_text
    bcs status_out
.ifdef CONFIG_CBM_IEEE488
    lda dos_text_len
    bne @text
    lda #BUS_ERR_TIMEOUT        ; a DOS 1 drive that has no status lost the command
    sec
    rts
@text:
.endif
    lda dos_text                ; two digits
    and #$0F
    sta DOS_TMP
    asl a
    asl a
    adc DOS_TMP
    asl a
    sta DOS_TMP
    lda dos_text + 1
    and #$0F
    adc DOS_TMP
    cmp #DOS_ERR_FIRST          ; carry set if it is an error
    rts

; read_text — reads the command channel into dos_text.  Returns carry clear, or
; carry set and A = BUS_ERR_.  Clobbers A, X, Y.
;
; DOS 1 sends its status again after the carriage return, and bytes of 0 without end when it
; has none.  So on IEEE-488 a carriage return ends the status, and so do 256 bytes past the
; end of dos_text.  dos_text_len is then 0.
read_text:
    jsr talk_status
    bcs status_out
    ldy #0
.ifdef CONFIG_CBM_IEEE488
    sty DOS_TMP
.endif
@byte:
    jsr bus_recv
    bcs status_out
    cmp #CHAR_CR
.ifdef CONFIG_CBM_IEEE488
    beq @end
    cpy #DOS_TEXT_SIZE
    bcs @past
.else
    beq @skip
    cpy #DOS_TEXT_SIZE
    bcs @skip
.endif
    sta dos_text, y
    iny
@skip:
    bit BUS_END
    bpl @byte
@end:
    sty dos_text_len
    jmp bus_untalk
.ifdef CONFIG_CBM_IEEE488
@past:
    inc DOS_TMP
    bne @skip
    ldy #0
    beq @end                    ; always taken
.endif

; ---------------------------------------------------------------------------
; dos_reply
; Waits for the drive to finish its last command and reads its reply, which is
; the status or the bytes a command returns.  The bytes are stored as the drive
; sends them.  At most 256 are stored and the rest are discarded.  After the bytes of a
; command that returns several, for example M-R, the drive sends a carriage return.
; On IEEE-488 the first carriage return ends the reply, and so do 255 bytes past the first
; 256, because a DOS 1 reply has no end.  Only the first byte of its reply to M-R is memory.
; Input: DOS_DEVICE, DOS_BUF_PTR -> 256 bytes
; Returns: carry clear, A = the length's low byte and X = its high byte
;          Otherwise carry set and A = BUS_ERR_
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

dos_reply:
    jsr talk_status
    bcs dos_out1
    ldy #0
    sty DOS_TMP                 ; not 0 once there is no more room
@byte:
    jsr bus_recv
    bcs dos_out1
    ldx DOS_TMP
    bne @skip
    sta (DOS_BUF_PTR), y
    iny
    cpy reply_room
.ifdef CONFIG_CBM_IEEE488
    beq @skip
    cmp #CHAR_CR
    beq @end
    bne @next                   ; always taken
@skip:                          ; Y stays as it is
    inc DOS_TMP
    beq @end
@next:
    bit BUS_END
    bpl @byte
@end:
.else
    bne @skip
    inc DOS_TMP
@skip:
    bit BUS_END
    bpl @byte
.endif
    jsr bus_untalk
    bcs dos_out1
    ldx #0
    tya
    bne dos_out1
    inx                         ; 256
dos_out1:
    rts

; ---------------------------------------------------------------------------
; dos_open
; Opens the drive's sector buffer, which the sector routines use.  Closes it
; first, because the drive doesn't open a buffer that is in use.
;
; On IEEE-488 it uses a buffer that is already open.  Closing one makes a 2040 write its copy of
; the block map to the disk.  It makes a 4040 read the disk, and if it can't, the buffer stays in
; use and can't be opened again.
; Input: DOS_DEVICE
; Returns: carry clear, or carry set and A = error
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

dos_open:
.ifdef CONFIG_CBM_IEEE488
    jsr @open
    bcc dos_out1
    cmp #NO_CHANNEL
    bne @failed
    lda #<cmd_start             ; this works if the channel is a sector buffer
    ldx #>cmd_start
    ldy #cmd_start_len
    jsr dos_send_const
    bcs @checked
    jsr dos_status
    bcs @close
@checked:
    rts
@failed:
    sec
    rts
@close:
.endif
    lda #BUS_SA_CLOSE | DOS_CH_DATA
    jsr dos_listen
    bcc @closed
    cmp #BUS_ERR_ABSENT         ; it can stop listening once it has closed it
    beq @open
    rts                         ; carry is still set
@closed:
    jsr bus_unlisten
    bcs dos_out1
@open:
    lda #<name_buffer
    sta DOS_CMD_PTR
    lda #>name_buffer
    sta DOS_CMD_PTR + 1
    ldy #name_buffer_len
    lda #BUS_SA_OPEN | DOS_CH_DATA
    jsr send_to
    bcs dos_out1
    jmp dos_status

; begin_read — has the drive read the sector, and makes it the talker.  Returns Y = 0, and
; carry set and A = error if it failed.
begin_read:
    lda #'1'
    jsr dos_block
    bcs dos_out1
    lda #BUS_SA_DATA | DOS_CH_DATA
    jsr dos_talk
    ldy #0
    rts

; ---------------------------------------------------------------------------
; dos_read_sector
; Reads a sector.  The sector buffer must be open.
; Input: DOS_DEVICE, DOS_DRIVE, DOS_TRACK, DOS_SECTOR,
;        DOS_BUF_PTR -> 256 bytes
; Returns: carry clear, or carry set and A = error
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

dos_read_sector:
    jsr begin_read
    bcs dos_out1
@byte:
    jsr bus_recv
    bcs dos_out1
    sta (DOS_BUF_PTR), y
    iny
    bne @byte
.ifdef CONFIG_CBM_IEEE488
    jmp bus_untalk

; find_dos_one — sets DOS_ONE.  The reply to M-R from any later DOS has a carriage return
; marked as the last byte, after the memory.  DOS 1 doesn't mark one.  Returns carry clear,
; or carry set and A = error.  Clobbers A, X, Y.
find_dos_one:
    lda #0
    sta DOS_ONE
    ldx #<DOS_ROM
    lda #>DOS_ROM
    sta dos_text + 4
    lda #'R'
    ldy #1
    jsr memory_command
    ldy #2                      ; the byte and what follows it
    jsr read_reply
    bcs @out
    bit BUS_END
    bmi @out                    ; carry is clear
    inc DOS_ONE
@out:
    rts

.else
    jmp bus_untalk
.endif

; ---------------------------------------------------------------------------
; dos_verify_sector
; Reads a sector and compares it with the buffer, which doesn't change.  The
; sector buffer in the drive must be open.
; Input: DOS_DEVICE, DOS_DRIVE, DOS_TRACK, DOS_SECTOR,
;        DOS_BUF_PTR -> 256 bytes
; Returns: carry clear, and A = 0 if they are the same
;          Otherwise carry set and A = error
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

dos_verify_sector:
    jsr begin_read
    bcs dos_out2
    sty DOS_TMP
@byte:
    jsr bus_recv
    bcs dos_out2
    eor (DOS_BUF_PTR), y
    ora DOS_TMP
    sta DOS_TMP
@not_first:
    iny
    bne @byte
    jsr bus_untalk
    bcs dos_out2
    lda DOS_TMP
    rts

; ---------------------------------------------------------------------------
; dos_write_sector
; Writes a sector.  The sector buffer must be open.
; Input: DOS_DEVICE, DOS_DRIVE, DOS_TRACK, DOS_SECTOR,
;        DOS_BUF_PTR -> 256 bytes
; Returns: carry clear, or carry set and A = error
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

dos_write_sector:
    jsr dos_send_buffer
    bcs dos_out2
    ; fall through

; ---------------------------------------------------------------------------
; dos_write_buffer
; Writes the drive's sector buffer to a sector.  The buffer keeps its data, so
; it can be written again.
; Input: DOS_DEVICE, DOS_DRIVE, DOS_TRACK, DOS_SECTOR
; Returns: carry clear, or carry set and A = error
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

dos_write_buffer:
    lda #'2'
    ; fall through

; ---------------------------------------------------------------------------
; dos_block
; Sends U1 or U2 for a sector and reads the status.
; Input: A = '1' or '2'
; Returns: carry clear, or carry set and A = error
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

dos_block:
.ifdef CONFIG_CBM_IEEE488
    jsr block_start
.else
    sta dos_text + 1
    lda #'U'
    sta dos_text
    ldx #3
@channel:
    lda cmd_start + 3, x        ; ":2 0", the channel and the drive
    sta dos_text + 2, x
    dex
    bpl @channel
    ldy #6
.endif
    lda DOS_TRACK
    jsr dos_put_number
    lda DOS_SECTOR
    jsr dos_put_number
    jsr send_text
    bcs dos_out2
    jmp dos_status

dos_out2:
    rts

; dos_put_number — puts a space and A in decimal at dos_text + Y, two digits or more.
; Returns Y after it.  Clobbers A, X.
dos_put_number:
    ldx #' '
    jsr @put
    ldx #'0'
@hundreds:
    cmp #100
    bcc @below_100
    sbc #100
    inx
    bne @hundreds               ; always taken
@below_100:
    cpx #'0'
    beq @tens
    jsr @put
    ldx #'0'
@tens:
    cmp #10
    bcc @ones
    sbc #10
    inx
    bne @tens                   ; always taken
@ones:
    jsr @put
    ora #'0'
    tax
@put:                           ; X.  Keeps A
    pha
    txa
    sta dos_text, y
    iny
    pla
    rts

; ---------------------------------------------------------------------------
; dos_send_buffer
; Sends a sector's data to the drive's sector buffer.  The sector buffer must
; be open.
; Input: DOS_DEVICE, DOS_BUF_PTR -> 256 bytes
; Returns: carry clear, or carry set and A = BUS_ERR_
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

dos_send_buffer:
    lda #<cmd_start             ; the next byte goes to the buffer's start
    ldx #>cmd_start
    ldy #cmd_start_len
    jsr dos_send_const
    bcs dos_out2
@listen:
    lda #BUS_SA_DATA | DOS_CH_DATA
    jsr dos_listen
    bcs @failed
    ldy #0
@byte:
    cpy #$FF                    ; carry set for the last byte
    lda (DOS_BUF_PTR), y
    jsr bus_send
    bcs @failed
    iny
    bne @byte
    jmp bus_unlisten
@failed:                        ; a drive without the buffer open stops listening
    pha                         ; before or during a byte, and its status is error
    jsr dos_status              ; 70
    tax
    pla
    bcc @out
    cpx #BUS_ERR_ABSENT
    bcs @out
    txa
@out:
    sec
    rts

.ifdef CONFIG_CBM_IEEE488

; block_start — the start of the command for a sector, up to the drive's number.  A = '1' to
; read it or '2' to write it.
; Returns Y = its length.  Clobbers A.
block_start:
    ldy dos_jobs
    bne @jobs
    sta dos_text + 1
    lda #'U'
    sta dos_text
    ldy #2
@numbers:
    lda #':'
    sta dos_text, y
    iny
    lda #'0' + DOS_CH_DATA
    sta dos_text, y
    iny
    lda #' '
    sta dos_text, y
    iny
    lda DOS_DRIVE
    ora #'0'
    sta dos_text, y
    iny
    rts
@jobs:
    pha
    ldy #JOBS_LENGTH
@copy:
    lda jobs - 1, y
    sta dos_text - 1, y
    dey
    bne @copy
    ldy #JOBS_LENGTH
    pla
    lsr a                       ; carry clear for U2
    bcs @numbers
    lda #<JOBS_90
    sta dos_text + JOBS_JOB
    lda #>JOBS_90
    sta dos_text + JOBS_JOB + 1
    lda #$4C                    ; jmp
    sta dos_text + JOBS_END
    lda #<JOBS_DONE
    sta dos_text + JOBS_END + 1
    lda #>JOBS_DONE
    sta dos_text + JOBS_END + 2
    bne @numbers                ; always taken
.endif

; send_text — sends the first Y bytes of dos_text as a command.
send_text:
    lda #<dos_text
    ldx #>dos_text
    jmp dos_send_const

.if .defined(CONFIG_CBM_IEEE488) .or (.not .defined(CONFIG_CBM_NO_COMPARE))

; ---------------------------------------------------------------------------
; dos_read_memory
; Reads bytes from the drive's memory into dos_text.  A byte of $0D is left out.  On IEEE-488
; none is left out, and a DOS 1 drive returns one byte.
; Input: DOS_DEVICE, X = address low byte, A = high byte, Y = how many, 1 to 39
; Returns: carry clear, or carry set and A = BUS_ERR_
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

dos_read_memory:
    sta dos_text + 4
    lda #'R'
    jsr memory_command
.ifdef CONFIG_CBM_IEEE488
read_reply:                     ; sends the command, and reads Y bytes into dos_text
    sty DOS_LEFT
    ldy #6
    jsr send_text
    bcs @out
    lda #BUS_SA_DATA | DOS_CH_COMMAND
    jsr dos_talk
    bcs @out
    ldy #0
@byte:
    jsr bus_recv
    bcs @out
    sta dos_text, y
    iny
    cpy DOS_LEFT
    bne @byte
    jmp bus_untalk
.else
    ldy #6
    jsr send_text
    bcs @out
    jmp read_text
.endif
@out:
    rts

; memory_command — starts M-R or M-W in dos_text.  A = 'R' or 'W', X = address
; low byte, Y = how many bytes.  Clobbers A.
memory_command:
    sta dos_text + 2
    stx dos_text + 3
    sty dos_text + 5
    lda #'M'
    sta dos_text
    lda #'-'
    sta dos_text + 1
    rts

.endif

.ifndef CONFIG_CBM_NO_COMPARE

; ---------------------------------------------------------------------------
; dos_compare
; The drive reads a sector and compares it with its sector buffer, which doesn't
; change.  This uses the drive's job queue and not its DOS, so the drive doesn't
; try again if it fails.  If the drive can't find the sector, its head is moved to
; track 1, so that the next compare counts tracks from there.
;
; It takes about 0.27 s, and dos_verify_sector 0.62 s.
; Input: DOS_DEVICE, DOS_TRACK, DOS_SECTOR, and the sector buffer is open
; Returns: carry clear and A = DOS_JOB_OK, DOS_JOB_DIFFERS or another value for a
;          sector that couldn't be read
;          Otherwise carry set and A = BUS_ERR_
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

dos_compare:
    lda DOS_TRACK
    sta dos_text + 6
    lda DOS_SECTOR
    sta dos_text + 7
    ldx #JOB_HEADER
    ldy #2
    jsr write_memory
    bcs job_out
    lda #JOB_COMPARE
    jsr run_job
    bcs job_out
    cmp #DOS_JOB_OK
    beq job_done
    cmp #JOB_LOST
    bcs job_done
    pha
    lda #JOB_BUMP
    jsr run_job
    pla                         ; a bus error is found by the next command
job_done:
    clc
job_out:
    rts

; run_job — runs job A in the drive's buffer.  Returns carry clear and A = its
; result, or carry set and A = BUS_ERR_.
run_job:
    sta dos_text + 6
    ldx #JOB_SLOT
    ldy #1
    jsr write_memory
    bcs @out
@second:
    lda #JOB_POLLS
    sta polls
@poll:
    lda #JOB_PAUSE
    jsr bus_pause
    ldx #JOB_SLOT
    lda #0
    ldy #1
    jsr dos_read_memory
    bcs @out
    lda dos_text                ; bit 7 is set until the job is done
    bpl @done
    dec polls
    bne @poll
    jsr bus_waiting
    bcc @second
    lda #BUS_ERR_TIMEOUT
@out:
    rts
@done:
    clc
    rts

; write_memory — writes Y bytes from dos_text + 6 to the drive's zero page at X.
write_memory:
    lda #0
    sta dos_text + 4
    lda #'W'
    jsr memory_command
    tya
    clc
    adc #6
    tay
    jmp send_text

.endif
