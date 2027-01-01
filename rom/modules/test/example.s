; example.s — a part of Drives that displays how many sectors were read since the module was loaded
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; REQUIRES BASE 1.0
; REQUIRES SCREEN 1.0
; RAM_PAGES 1
; ZERO_PAGE 2
; VARIABLES 1
; ONE_ROM

    .include "module.inc"

block           = ZERO_PAGE             ; two bytes, for as long as a routine runs
sectors         = VARIABLES

ROW             = 12                    ; 0 is the first one under the tabs
COLUMN          = 20

    .org PAGE * 256
    MODULE $FF01, 1, 0, 1 << BASE | 1 << SCREEN, 0
    TABLE BASE, 0, 1, base, base_end
    TABLE SCREEN, PART_OF_DRIVES, 1, part_of_drives, part_end
    MODULE_END 0

base:
    jmp start
    jmp nothing                         ; STOP
base_end:

part_of_drives:
    jmp show
    jmp unsupported                     ; UPDATE and KEY, which the ROM doesn't call
    jmp unsupported
    jmp job
    jmp next_module                     ; IDENTIFIED
part_end:

start:
    lda #0
    sta sectors
nothing:
    clc
    rts

unsupported:
    lda #UNSUPPORTED
    sec
    rts

next_module:                            ; another part of Drives can have the call too
    lda #UNKNOWN_COMMAND
    sec
    rts

job:
    sta block
    stx block + 1
    tya
    pha                                 ; the event
    and #EVENT_AFTER
    beq @out
    ldy #T_OPERATION
    lda (block), y                      ; READ is 0
    bne @out
    ldy #T_COUNT + 3
    lda (block), y                      ; COUNT's low byte
    clc
    adc sectors
    sta sectors
    pla
    pha
    bpl @out                            ; Drives isn't displayed
    jsr draw
@out:
    pla
    jmp next_module

show:
    jsr draw
    jmp next_module

draw:                                   ; two digits, in hexadecimal
    lda #ROW
    ldx #COLUMN
    ldy #TEXT
    jsr AT
    lda sectors
    lsr a
    lsr a
    lsr a
    lsr a
    jsr digit
    lda sectors
    and #$0F
digit:
    cmp #10
    bcc @number
    adc #'A' - '9' - 2                  ; carry is set
@number:
    adc #'0'
    jmp PUT
