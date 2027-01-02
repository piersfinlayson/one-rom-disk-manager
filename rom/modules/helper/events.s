; events.s — loading, removing, IDENTIFY and DRIVE_COMMAND
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
.include "helper.inc"
.import ask, simple, simple_ask, drive_y, limit_start, limit, since, limit_check, lines_free, send_message, sealed, is_ours, release, hold_others, index, index_bit, timed_receive, timed_end, vars_end
.import result_error, has, msg, answer, block, drive, track, operation, headers, syncs, differs, tries, no_id, absent_track, its_part, tables_are
.import slow
.export part_start, release_all, part_identify, part_command, sector_error, part_to_dos, end_holds
.ifdef VIC
.export part_stop
.endif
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
.include "../cbm/speed.s"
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

.include "../cbm/release.s"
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
    bne another_name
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
    bmi not_ours                ; always taken
another_name:                   ; a 1581 has COPYRIGHT first, and this is its last character that was compared
    cmp #'G'
    bne not_ours
    ldy drive
    lda #ANOTHERS
    sta has - FIRST_DRIVE, y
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

.include "../cbm/end_holds.s"
.include "../cbm/release_all.s"
.ifdef VIC
part_stop:                      ; its_part is 1 for STOP and 0 for LIST
    lda its_part
    beq end_holds
    jmp release_all
.endif
.include "../cbm/command.s"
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
.include "../cbm/digits.s"
read_text: .byte "20,READ ERROR"
read_length = * - read_text
.assert msg + 32 = answer + 16, lderror, "The message goes over both"
