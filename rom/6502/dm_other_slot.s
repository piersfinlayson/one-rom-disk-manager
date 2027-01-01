; dm_other_slot.s — has One ROM serve image 1 after a reset while it serves another slot
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; One ROM goes on serving a module's slot, or a VIC-20's image 2, after a reset.  So the last page of
; those has this, and the machine starts it.  Nothing in RAM can be relied on.
;
; Include this in that page, after dm_module_defs.s, where interrupts are masked and the stack is
; set up.  Before it, define STUB, RAM that this can use, and START_IMAGE1, an instruction that
; starts image 1.

PAUSE           = $FE           ; in sequence
END             = $FF
SLOT            = $FD

other_slot:
    ldx #stub_length - 1
@copy:
    lda stub, x
    sta STUB, x
    dex
    bpl @copy
    ldy SLOT_IMAGE1
    jmp STUB

stub:
    .org STUB
@again:
    ldx #0
@next:
    lda sequence, x
    inx
    stx count
    tax
    cpx #END
    beq @wait
    cpx #PAUSE
    beq @pause
    cpx #SLOT
    bne @send
    lda CMD_PAGE_AT, y          ; Y is image 1's slot
    jmp @sent
@send:
    lda CMD_PAGE_AT, x
@sent:
    ldx count
    bne @next                   ; always taken
@pause:
    ldx #40                     ; 50 ms
@long:
    dec count + 1
    bne @long
    dex
    bne @long
    beq @sent                   ; always taken
@wait:
    lda SLOT_MARK               ; image 1's is 0
    beq @there
    dec count + 1
    bne @wait
    beq @again                  ; always taken
@there:
    START_IMAGE1

; RBCP's reset sequence, then a knock and SWITCH_AND_EXIT.
sequence:
    .byte $AA, $AA, $AA, $AA, $AA, $AA, $AA, $AA, $AA, $AA, PAUSE
    .byte $AA, $AA, PAUSE
    .byte "!RBCP!", $AA, $AA, PAUSE
    .byte "!RBCP!", $00, $04, SLOT, PAUSE, END
count:                          ; two bytes
stub_length     = * - STUB
    .reloc
