; test.s — a drive's module for the tests of the loader.  It has a part for reading, one for writing and one for
; formatting, and leaves each TRANSFER to the ROM once the operation's part has run.
;
; REQUIRES BASE 1.0
; REQUIRES DRIVE 1.0
; RAM_PAGES 2
; ZERO_PAGE 2
; PART1 PAGE 1 JOBS READ
; PART2 PAGE 1 JOBS WRITE
; PART3 PAGE 1 JOBS FORMAT

    .include "module.inc"

block           = ZERO_PAGE             ; two bytes

    .org PAGE * 256
header_at:
    MODULE $FF03, 1, 0, 1 << BASE | 1 << DRIVE, 0
    TABLE BASE, 0, 1, base, base_end
    TABLE DRIVE, 0, 1, drive, drive_end
    MODULE_END 3

base:
    jmp nothing                         ; START
    jmp nothing                         ; STOP
base_end:

drive:
    jmp list
    jmp nothing                         ; IDENTIFY: it controls the drive
    jmp transfer
    jmp unsupported                     ; DRIVE_COMMAND
drive_end:

nothing:
    clc
    rts

list:                                   ; it has no drives of its own
    lda #NO_DRIVE
    sec
    rts

unsupported:
    lda #UNSUPPORTED
    sec
    rts

; transfer — copies the operation's part to its page and runs it
; Takes: A, X = TRANSFER's block
; Returns: carry set and a STATUS in A.  UNSUPPORTED has the ROM do the transfer
; Clobbers: A, X, Y
transfer:
    sta block
    stx block + 1
    ldy #T_OPERATION
    lda (block), y
    cmp #COMPARE
    beq unsupported
    cmp #WRITE_SAME
    bne @part
    lda #WRITE
@part:
    cmp #FORMAT
    bne @copy
    lda #2
@copy:
    tay                                 ; the part
    pha
    lda #<header_at
    ldx #>header_at
    jsr PART
    bcc @run
    tay
    pla
    tya
    sec
    rts
@run:
    jsr part_at
    sta block
    pla
    cmp block
    beq unsupported
    lda #DRIVE_ERROR
    sec
    rts

part_at         = (PAGE + 1) * 256

.segment "PART1"
    .org (PAGE + 1) * 256
    lda #0
    rts

.segment "PART2"
    .org (PAGE + 1) * 256
    lda #1
    rts

.segment "PART3"
    .org (PAGE + 1) * 256
    lda #2
    rts
