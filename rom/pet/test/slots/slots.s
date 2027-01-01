; slots.s — tests One ROM's own RAM from a PET: SLOT_POKE and SWITCH_SLOT
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Displays these lines, and sends them to the PC over the first pipe:
;
;   RAM SLOTS 64
;   POKES 12300, WRONG 0, SENT AGAIN 0
;   SWITCHES 100000, FAILED 0
;
; It writes random bytes to POKE_SLOTS slots that aren't served, a byte in each SLOT_POKE, then
; reads all of them back with SLOT_PEEK.  Then it goes between two slots with SWITCH_SLOT.  A
; byte at MARK is different in the two.  It sends a no-op after each switch, as the first command
; to the slot that is served then.
;
; The first few wrong bytes have a line each.  It starts as ../meter does, whose boot.s and plat.s
; these are.

    .include "stress_defs.s"

.import start_line, put_text, put, put_hex, put_number, send_line, find_pipe
.import row
.import plat_init, plat_cls
.import num_val
.import rbcp_recover
.import rbcp_issue_cmd, rbcp_send_cmd, rbcp_poll_progress
.import rbcp_cmd_get_ram_slot_info_all
.import rbcp_cmd_slot_peek

.export stress_run              ; where plat.s starts
.export texts

RAM_COUNT       = 0             ; in GET_RAM_SLOT_INFO_ALL's response
RAM_ACTIVE      = 1

POKE_SLOTS      = 5             ; and 2,460 bytes in each
POKE_FROM       = $0300
PEEK_BYTES      = 41
PEEKS           = 60            ; for a slot
POKES           = POKE_SLOTS * PEEK_BYTES * PEEKS
.assert POKE_FROM + PEEK_BYTES * PEEKS <= MARK_AT, error, "The bytes go over MARK"

MARK_AT         = $0D00
MARK            = CONFIG_ROM_BASE_HI * $100 + MARK_AT
PROGRESS_AT     = CONFIG_RBCP_BCH_START + 4

SWITCH_LINES    = 10            ; and SWITCHES_EACH switches before each
SWITCHES_EACH   = 10000

TRIES           = 4
WRONG_LINES     = 5
ROW_SLOTS       = 2
ROW_POKES       = 3
ROW_SWITCHES    = 4
ROW_WRONG       = 6

; ---------------------------------------------------------------------------
.bss
; ---------------------------------------------------------------------------

count:          .res 1          ; RAM slots
home:           .res 1          ; the slot served at the start
slot:           .res 1
away:           .res 1          ; the other slot, for the switches
mark:           .res 1          ; at MARK in home
round:          .res 1
peeks:          .res 1
index:          .res 1
address:        .res 2          ; in the slot
value:          .res 1
got:            .res 1
random:         .res 2
again:          .res 2          ; SLOT_POKEs that were sent again
wrong:          .res 2          ; bytes, then switches that failed
lines_left:     .res 1
tries:          .res 1
expected:       .res 1
switches:       .res 2          ; left before the next line
lines_done:     .res 1

; ---------------------------------------------------------------------------
.code
; ---------------------------------------------------------------------------

stress_run:
    jsr plat_init
    jsr plat_cls
    lda #0
    sta row
    sta again
    sta again + 1
    sta wrong
    sta wrong + 1
    lda #WRONG_LINES
    sta lines_left
    jsr find_pipe
    ldx #title - texts
    jsr start_line
    jsr send_line

    lda #ROW_SLOTS
    sta row
    jsr rbcp_cmd_get_ram_slot_info_all
    bcs to_error
    lda RBCP_DATA_ADDR + RAM_ACTIVE
    sta home
    lda RBCP_DATA_ADDR + RAM_COUNT
    sta count
    ldx #slots_text - texts
    jsr start_line
    lda count
    ldx #0
    jsr put_word
    jsr send_line
    lda count
    cmp #2
    bcc to_error                ; there is no other slot to test
    lda #ROW_POKES
    sta row

    jsr first_slot              ; the pokes take about 5 seconds
@poke_slot:
    jsr poke_slot
    bcs to_error
    jsr next_slot
    bne @poke_slot
    jsr first_slot
@check_slot:
    jsr check_slot
    bcs to_error
    jsr next_slot
    bne @check_slot

    ldx #pokes_text - texts
    jsr start_line
    lda #<POKES
    ldx #>POKES
    jsr put_word
    ldx #wrong_text - texts
    jsr put_text
    jsr put_wrong
    ldx #again_text - texts
    jsr put_text
    lda again
    ldx again + 1
    jsr put_word
    jsr send_line
    jmp switch_test

to_error:
    jmp error

; first_slot, next_slot — the slots to write to, from home + 2.  A Disk Manager ROM that runs from
; One ROM's RAM uses the same ones.  Each starts the random bytes again or goes on with them.
; next_slot returns Z set after the last.  Clobber A, X.
first_slot:
    lda #$A5
    sta random
    sta random + 1
    lda #POKE_SLOTS
    sta round
    lda home
    clc
    adc #1
    sta slot
    bne advance                 ; always taken
next_slot:
    dec round
    beq slot_out
advance:
    ldx slot
@next:
    inx
    cpx count
    bcc @there
    ldx #0
@there:
    cpx home
    beq @next
    stx slot
    lda #<POKE_FROM
    sta address
    lda #>POKE_FROM
    sta address + 1
    lda #PEEKS
    sta peeks                   ; not 0
slot_out:
    rts

; poke_slot — writes a slot's bytes.  Returns carry clear, or carry set if one couldn't be sent.
; Clobbers A, X, Y.
poke_slot:
@peek:
    lda #PEEK_BYTES
    sta index
@byte:
    jsr next_random
    sta value
    jsr poke
    bcs slot_out
    inc address
    bne @same_page
    inc address + 1
@same_page:
    dec index
    bne @byte
    dec peeks
    bne @peek
    clc
    rts

; poke — writes value to address in slot, in up to TRIES tries.  Returns carry clear if it worked.
; Clobbers A, X, Y.
poke:
    lda #TRIES
    sta tries
@try:
    lda value
    sta rbcp_arg0
    jsr slot_address
    lda #RBCP_GRP_MODIFY
    sta rbcp_zp_0
    lda #RBCP_CMD_SLOT_POKE
    sta rbcp_zp_1
    lda #5
    jsr rbcp_issue_cmd
    bcc @out
    inc again
    bne @counted
    inc again + 1
@counted:
    dec tries
    bne @try
    sec
@out:
    rts

slot_address:
    lda address
    sta rbcp_arg1
    lda address + 1
    sta rbcp_arg2
    lda #0
    sta rbcp_arg3
    lda slot
    sta rbcp_arg4
    rts

; check_slot — reads a slot's bytes back and compares them.  Returns as poke_slot.
check_slot:
@peek:
    lda #TRIES
    sta tries
@try:
    jsr peek
    bcc @read
    dec tries
    bne @try
    sec
    rts
@read:
    ldy #0
@byte:
    sty index
    jsr next_random
    cmp RBCP_DATA_ADDR, y
    beq @right
    sta value
    lda RBCP_DATA_ADDR, y
    sta got
    inc wrong
    bne @counted
    inc wrong + 1
@counted:
    lda lines_left
    beq @right
    dec lines_left
    jsr report_wrong
    jsr peek                    ; sending the line used the back channel
    bcs @out
@right:
    ldy index
    iny
    cpy #PEEK_BYTES
    bne @byte
    tya
    clc
    adc address
    sta address
    bcc @same_page
    inc address + 1
@same_page:
    dec peeks
    bne @peek
    clc
@out:
    rts

; peek — reads the next PEEK_BYTES of the slot.  Returns as rbcp_cmd_slot_peek.
peek:
    lda #PEEK_BYTES
    sta rbcp_arg0
    jsr slot_address
    jmp rbcp_cmd_slot_peek

report_wrong:
    ldx #wrong_slot - texts
    jsr start_line
    lda slot
    jsr put_hex
    ldx #wrong_at - texts
    jsr put_text
    lda index
    clc
    adc address
    pha
    lda address + 1
    adc #0
    jsr put_hex
    pla
    jsr put_hex
    ldx #was_sent - texts
    jsr put_text
    lda value
    jsr put_hex
    ldx #and_got - texts
    jsr put_text
    lda got
    jsr put_hex
    lda #ROW_WRONG
    sta row
    jsr send_line
    lda #ROW_POKES
    sta row
    rts

; ---------------------------------------------------------------------------
; switch_test
; Goes to the other slot and back.  Before the first switch that slot has another byte at MARK,
; and a progress byte that isn't CONFIG_RBCP_COMPLETE.
; ---------------------------------------------------------------------------

switch_test:
    lda #ROW_SWITCHES
    sta row
    lda #0
    sta wrong
    sta wrong + 1
    sta lines_done
    jsr first_slot
    lda slot
    sta away
    lda MARK
    sta mark
    eor #$FF
    sta value
    lda #<MARK_AT
    ldx #>MARK_AT
    jsr poke_at
    bcs error
    lda #<~CONFIG_RBCP_COMPLETE
    sta value
    lda #<PROGRESS_AT
    ldx #>PROGRESS_AT
    jsr poke_at
    bcs error
@lines:
    lda #<(SWITCHES_EACH / 2)
    sta switches
    lda #>(SWITCHES_EACH / 2)
    sta switches + 1
@switches:
    lda mark
    eor #$FF
    tay
    lda away
    jsr switch
    lda home
    ldy mark
    jsr switch
    lda switches
    bne @low
    dec switches + 1
@low:
    dec switches
    lda switches
    ora switches + 1
    bne @switches
    inc lines_done
    jsr report_switches
    lda lines_done
    cmp #SWITCH_LINES
    bne @lines
@done:
    beq @done                   ; always taken

poke_at:
    sta address
    stx address + 1
    jmp poke

error:                          ; the stage that failed is in stress_defs.s
    lda rbcp_zp_5
    pha
    ldx #failed - texts
    jsr start_line
    pla
    jsr put_hex
    jsr send_line
@stop:
    jmp @stop

; switch — has One ROM serve slot A, and counts it in wrong if that failed.  Y = what is at MARK in
; it.  Clobbers A, X, Y.
switch:
    sta rbcp_arg0
    sty expected
    lda #RBCP_GRP_MODIFY
    sta rbcp_zp_0
    lda #RBCP_CMD_SWITCH_SLOT
    sta rbcp_zp_1
    lda #1
    jsr rbcp_send_cmd
    ldx #0                      ; about 3 ms
@wait:
    lda MARK
    cmp expected
    beq @served
    dex
    bne @wait
    beq @failed                 ; always taken
@served:
    jsr rbcp_poll_progress
    bcs @failed
    lda #RBCP_GRP_CTRL          ; a no-op.  The token is this slot's own
    sta rbcp_zp_0
    lda #RBCP_CMD_NOP
    sta rbcp_zp_1
    lda #0
    jsr rbcp_issue_cmd
    bcc @out
@failed:
    inc wrong
    bne @counted
    inc wrong + 1
@counted:
    jsr rbcp_recover
@out:
    rts

report_switches:
    ldx #switches_text - texts
    jsr start_line
    lda #0
    sta num_val + 3
    ldx lines_done
    tay
@add:                           ; SWITCHES_EACH for each line, in A, Y and num_val + 2
    clc
    adc #<SWITCHES_EACH
    pha
    tya
    adc #>SWITCHES_EACH
    tay
    pla
    bcc @no_carry
    inc num_val + 3
@no_carry:
    dex
    bne @add
    sta num_val
    sty num_val + 1
    lda num_val + 3
    sta num_val + 2
    stx num_val + 3
    jsr put_number
    ldx #failed_text - texts
    jsr put_text
    jsr put_wrong
    jmp send_line

; put_wrong, put_word — wrong, or A and X, in decimal.  Clobber A, X, Y.
put_wrong:
    lda wrong
    ldx wrong + 1
put_word:
    sta num_val
    stx num_val + 1
    lda #0
    sta num_val + 2
    sta num_val + 3
    jmp put_number

; next_random — A = the next random byte.  Keeps X, Y.
next_random:
    lda random
    asl a
    rol random + 1
    bcc @no_carry
    eor #$2D
@no_carry:
    sta random
    eor random + 1
    rts

; ---------------------------------------------------------------------------
.rodata
; ---------------------------------------------------------------------------

texts:
title:          .byte "ONE ROM RAM SLOT TEST", 0
slots_text:     .byte "RAM SLOTS ", 0
pokes_text:     .byte "POKES ", 0
wrong_text:     .byte ", WRONG ", 0
again_text:     .byte ", SENT AGAIN ", 0
switches_text:  .byte "SWITCHES ", 0
failed_text:    .byte ", FAILED ", 0
wrong_slot:     .byte "WRONG BYTE, SLOT ", 0
wrong_at:       .byte " AT ", 0
was_sent:       .byte " SENT ", 0
and_got:        .byte " GOT ", 0
failed:         .byte "ERROR ", 0
.assert * - texts < 256, error, "A text's offset is one byte"
