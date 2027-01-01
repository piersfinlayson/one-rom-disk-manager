; own.s — Apple's own ROM in place of this one, for the 3.5 inch drives of a IIc and a IIc Plus
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Those drives are controlled by code in the machine's own ROM, at slot 5's addresses.  One ROM has it in
; another slot.  own_in serves it from a RAM slot and own_out serves this ROM again.  Everything here runs
; from RAM.
;
; One ROM would take Apple's reads of the command page for commands, so no session is open in between.
; Opening it again writes to the back channel in the copy of Apple's ROM.  That is in BASIC, and the ROM is
; loaded again each time.

    .include "dm_defs.s"
    .include "drv_defs.s"
    .include "plat_defs.s"

.import plat_pipe
.import disk_off
.import rbcp_recover
.import rbcp_cmd_get_flash_slot_count
.import rbcp_cmd_get_ram_slot_info_all
.import rbcp_cmd_load_slot
.import rbcp_cmd_slot_peek
.import rbcp_cmd_switch_and_exit

.export own_drives
.export own_in
.export own_out

OWN_DRIVES_MAX  = 2             ; the block call has a bit for the drive

; What identifies Apple's ROM: every IIc has these two.  A IIc Plus has 5 at OWN_VERSION.
OWN_IDS         = $FB00
OWN_FAMILY      = $FBB3         ; 6
OWN_IIC         = $FBC0         ; 0
OWN_VERSION     = $FBBF
IIC_PLUS        = 5

; Slot 5.  The first two are 3 and 0 if it has 3.5 inch drives.
OWN_CARD        = $C500
OWN_ID_5        = $C505
OWN_ID_7        = $C507
OWN_ENTRY       = $C5FF         ; the block call's low byte.  SmartPort's is 3 more

SP_STATUS       = 0
SP_INIT         = 5

; ---------------------------------------------------------------------------
.bss
; ---------------------------------------------------------------------------

own_missing:    .res 1          ; 0 if One ROM has the ROM of a IIc, and 1 if not.  The first IIc's has no 3.5 inch code
own_flash:      .res 1          ; the flash slot that has Apple's ROM
own_ram:        .res 1          ; the RAM slot it is served from
own_active:     .res 1          ; the RAM slot this ROM is served from
sp_list:        .res 8          ; from SP_STATUS.  The first byte is how many drives there are

; ---------------------------------------------------------------------------
.segment "ROMCODE"
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; own_drives — finds Apple's ROM, and the 3.5 inch drives.
; Returns: carry clear and A = how many there are, up to OWN_DRIVES_MAX.  Carry set and A = 1 if One ROM
;          doesn't have the ROM of any IIc
; Clobbers: X, Y
; ---------------------------------------------------------------------------

own_drives:
    jsr own_find
    bcs @none
    jsr own_in
    bcs @none
    lda #1                      ; INIT has one parameter, the unit.  0 is all of them
    sta sp_params
    lda #SP_INIT
    jsr smartport
    lda #3                      ; STATUS has the unit, the list's address and the code.  Both numbers are 0
    sta sp_params
    lda #SP_STATUS
    sta sp_list
    jsr smartport
    jsr own_out
    lda sp_list
    cmp #OWN_DRIVES_MAX
    bcc @out
    lda #OWN_DRIVES_MAX
@out:
    clc
    rts
@none:
    lda own_missing
    lsr a
    lda own_missing
    rts

; smartport — SmartPort's call A, with sp_params.  Apple's ROM is in place.  Clobbers A, X, Y.
smartport:
    sta @command
    lda OWN_ENTRY
    clc
    adc #3
    sta @call + 1
@call:
    jsr OWN_CARD
@command:
    .byte 0
    .word sp_params
    rts

sp_params:
    .byte 0, 0
    .word sp_list
    .byte 0

; ---------------------------------------------------------------------------
; own_find — looks for Apple's ROM in every flash slot, with a copy of each in a RAM slot.  One ROM doesn't
; load a slot for another kind of ROM.
; Returns: carry clear if there is one with 3.5 inch drives' code.  own_flash, own_ram and own_active
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

own_find:
    lda #1
    sta own_missing
    jsr plat_pipe
    jsr rbcp_cmd_get_ram_slot_info_all
    bcs @out
    lda RBCP_DATA_ADDR          ; how many
    cmp #2
    bcc @none
    ldx #0
    lda RBCP_DATA_ADDR + 1      ; the one that is served
    sta own_active
    bne @ram
    inx
@ram:
    stx own_ram
    jsr plat_pipe
    jsr rbcp_cmd_get_flash_slot_count
    bcs @out
    lda RBCP_DATA_ADDR
    sta own_flash
@slot:
    dec own_flash
    bmi @none
    jsr load
    bcs @slot
    lda #>(OWN_IDS - $C000)
    jsr peek
    bcs @slot
    lda RBCP_DATA_ADDR + <OWN_FAMILY
    cmp #6
    bne @slot
    lda RBCP_DATA_ADDR + <OWN_IIC
    bne @slot
    sta own_missing
    lda #>(OWN_CARD - $C000)
    jsr peek
    bcs @slot
    lda RBCP_DATA_ADDR + <OWN_ID_5
    cmp #3
    bne @slot
    lda RBCP_DATA_ADDR + <OWN_ID_7
    bne @slot
    clc
@out:
    rts
@none:
    sec
    rts

; load — own_ram = a copy of own_flash.  Returns carry clear if it worked.  Clobbers A, X, Y.
load:
    jsr plat_pipe
    lda own_ram
    ldx own_flash
    jmp rbcp_cmd_load_slot

; peek — page A of own_ram to the back channel.  Returns carry clear if it worked.  Clobbers A, X, Y.
peek:
    sta rbcp_arg2
    lda #0
    sta rbcp_arg0               ; 256 bytes
    sta rbcp_arg1
    sta rbcp_arg3
    lda own_ram
    sta rbcp_arg4
    jsr plat_pipe
    jmp rbcp_cmd_slot_peek

; ---------------------------------------------------------------------------
; own_in — serves Apple's ROM, and turns off the 5.25 inch drives' motor, whose controller the 3.5 inch
; drives use too.  Every own_in that returns carry clear has an own_out.
; Returns: carry clear if it is in place
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

own_in:
    jsr disk_off
    jsr load
    bcs @out
    lda own_ram
    jsr rbcp_cmd_switch_and_exit
    lda OWN_ID_5                ; the ROM is 32 KB, and slot 5 is in its first half
    cmp #3
    beq @half
    bit ROM_HALF
@half:
    lda OWN_VERSION
    cmp #IIC_PLUS
    bne @slow
    sta SPEED_ON                ; its code for the drives requires 4 MHz
@slow:
    clc
@out:
    rts

; ---------------------------------------------------------------------------
; own_out — serves this ROM again, in a session.  If One ROM doesn't answer, the next command finds that out.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

own_out:
    lda #$08                    ; 1 MHz.  See boot.s
    sta SPEED
    jsr rbcp_recover
    lda own_active
    jsr rbcp_cmd_switch_and_exit
    jmp rbcp_recover
