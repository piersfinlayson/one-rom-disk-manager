; plat.s — the VIC-20 side of the disk manager
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

    .include "dm_defs.s"
    .include "dm_module_defs.s"
    .include "screen_defs.s"

.import dm_start
.import show_part
.import __SCREENBSS_RUN__
VAR_IMPORT dm_link
.import dm_buf
VAR_IMPORT dm_data
VAR_IMPORT dm_lost
VAR_IMPORT status_payload
VAR_IMPORT status_data
.import start_slot
.import call_image2
.import image2_page
.import command
.import load_slot
.import draw_screen
.import draw_message
.import drv_identify
.import rbcp_cmd_get_ram_slot_info_all
.import rbcp_cmd_slot_poke
.importzp IMG2_SLOT
.importzp IMG2_RAM_SLOT

.export plat_start
.export in_image2
.export req_get_caps
.export req_module_info
.export plat_ticks
.export plat_pipe
.export plat_idle
.export plat_busy
.export plat_suspend
.export plat_reboot
.export plat_link
.export plat_serve
.export plat_drive
.export plat_activity

; For the tests
.exportzp slow_disk
.exportzp expansion

RESET2_SLOT     = $1FF9         ; in image 2.  See reset2.s

VIA2_T1CL       = $9124
VIA2_T1CH       = $9125
VIA2_T1LL       = $9126
VIA2_T2CL       = $9128
VIA2_T2CH       = $9129
VIA2_ACR        = $912B
ACR_VAL         = %01000000     ; timer 1 runs continuously, timer 2 counts
                                ; cycles

; Timer 1's period is this much less than the 65536 cycles timer 2 takes.
TICK_DRIFT      = 32
T1_LATCH        = $10000 - TICK_DRIFT - 2       ; a period is the latch and 2

; ---------------------------------------------------------------------------
.segment "ROMCODE"
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; plat_start — sets up the clock and starts the disk manager.  boot.s jumps to it through the
; first byte of SLOTCODE.
; Input: A = the page after the last of the RAM that follows this code
; ---------------------------------------------------------------------------

plat_start:
    pha
    ldx #0
    txa
@low:                           ; the variables below the stack
    sta __SCREENBSS_RUN__, x
    inx
    bpl @low
    ldx #0
    stx slow_disk
    stx screens_ready
    lda #KEY_COLUMN
    sta VIA2_PRB
    dex
    stx VIA2_DDRB
    pla
    ldx #ACR_VAL
    stx VIA2_ACR
    ldx #<T1_LATCH
    stx VIA2_T1LL
    ldx #>T1_LATCH
    stx VIA2_T1CH               ; starts it
    ldx #$FF
    stx VIA2_T2CL
    stx VIA2_T2CH               ; starts it
    ldx #>dm_buf
    cmp #>EXPANSION_END
    bcc @no_expansion
    ldx #>CONFIG_DM_DATA
@no_expansion:
    stx dm_data
    ldx #<dm_buf                ; the low bytes of both buffers are the same
    stx status_payload
    stx status_data
    jmp dm_start

EXPANSION_END   = $4000         ; the least it can be, for 8K
.assert <dm_buf = <CONFIG_DM_DATA, lderror, "The buffers have the same low byte"

; ---------------------------------------------------------------------------
.code
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; plat_ticks
; A count of timer 1's timeouts.
;
; Nothing counts them, because interrupts are masked and the program is often
; busy for longer than a period.  Timer 2 doesn't reload, so it goes round every
; 65536 cycles.  Timer 1 goes round TICK_DRIFT cycles sooner, so the difference
; between the two grows by TICK_DRIFT each time.  The count is the difference
; divided by TICK_DRIFT, and is 11 bits.
;
; The bytes of each timer are read with the high byte first and last.  If it
; changes, all of it is read again, so both are read the same number of cycles
; apart every time.
; Returns: A = low byte, X = high byte
; ---------------------------------------------------------------------------

plat_ticks:
    sty ZP_TICKS_Y
@read:
    ldx VIA2_T2CH
    lda VIA2_T2CL
    cpx VIA2_T2CH
    bne @read
    sta ZP_TIMERS
    ldy VIA2_T1CH
    lda VIA2_T1CL
    cpy VIA2_T1CH
    bne @read
    sta ZP_TIMERS + 1

    lda ZP_TIMERS               ; timer 2 less timer 1, and half a tick so that
    sec                         ; the count doesn't depend on a cycle either way
    sbc ZP_TIMERS + 1
    sta ZP_TIMERS
    sty ZP_TIMERS + 1
    txa
    sbc ZP_TIMERS + 1
    tax
    lda ZP_TIMERS
    clc
    adc #TICK_DRIFT / 2
    bcc @no_carry
    inx
@no_carry:
    stx ZP_TIMERS
    ldy #5
@divide:
    lsr ZP_TIMERS
    ror a
    dey
    bne @divide
    ldx ZP_TIMERS
    ldy ZP_TICKS_Y
    ; fall through

; The VIC-I doesn't take cycles from the processor, so an RBCP command can be
; sent at any time and the screen stays on.  boot.s disables RESTORE, so suspend mode
; needs nothing.
plat_suspend:
plat_pipe:
plat_busy:
plat_out:
    rts

.assert TICK_DRIFT = 32, error, "plat_ticks divides by 32"

; plat_idle — draws what has changed on the screen.  In suspend mode neither image can be
; used.  Clobbers A, X, Y.
plat_idle:
    lda dm_link
    cmp #LINK_SUSPENDED
    beq plat_out
    jmp idle

; ---------------------------------------------------------------------------
.segment "ROMCODE"
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; idle
; Calls image 2 once a tick, and whenever Space is pressed.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

idle:
    lda screens_ready
    beq @out
    bmi @load
    jsr plat_ticks
    cmp screens_now
    sta screens_now
    bne @draw
    lda VIA2_PRA
    and #KEY_ROW
    bne @out
@draw:
    lda #SCREENS_IDLE
    jsr screens
    lda PART_DUE_AT
    beq @shown
    lda #0
    sta PART_DUE_AT
    jsr show_part
@shown:
    lda screen_due
    beq @drawn
    jsr draw_screen
    jmp @draw
@drawn:
@out:
    rts
@load:                          ; One ROM has restarted, so it doesn't have image 2
    jsr load_image2
    bcs @out
    lda #1
    sta screens_ready
    lda #SCREENS_ALL
    jmp screens

.segment "SLOTCODE"

; screens — calls the screens' routine at A in image 2's table.  Input: X, for the routine
; Clobbers: A, X, Y
screens:
    jsr call_image2
    bcc @out
    lda #$FF
    sta screens_ready           ; idle loads it again
@out:
    rts

; plat_drive — X = a drive, and its ID is in dos_text.  Clobbers A, X, Y.
plat_drive:
    lda #SCREENS_DRIVE
    jmp screens

; in_image2 — calls the routine at A in image 2's table, for a request.  If One ROM doesn't have
; image 2 any more, has it load it again.  Returns A = what the routine returned, or
; ST_BAD_REQUEST if One ROM has stopped answering.  Clobbers X, Y.
in_image2:
    pha
    jsr call_image2
    bcs @load
    tax
    pla
    txa
    rts
@load:
    jsr load_image2
    pla
    bcc in_image2
    lda #ST_BAD_REQUEST
    rts

; load_image2 — has One ROM load image 2 again.  Returns carry clear if it did.
load_image2:
    lda IMG2_SLOT
    sta rbcp_arg1
    lda IMG2_RAM_SLOT
    sta rbcp_arg0
    lda #<load_slot
    ldx #>load_slot
    jsr command
    bcs not_loaded
    ; fall through

; mark_image2 — writes image 1's RAM slot to image 2, for reset2.s.  Returns as above.
mark_image2:
    lda image1_slot
    sta rbcp_arg0
    lda #<RESET2_SLOT
    sta rbcp_arg1
    lda #>RESET2_SLOT
    sta rbcp_arg2
    lda #0
    sta rbcp_arg3
    lda IMG2_RAM_SLOT
    sta rbcp_arg4
    lda #<rbcp_cmd_slot_poke
    ldx #>rbcp_cmd_slot_poke
    jmp command
not_loaded:
    rts

; ---------------------------------------------------------------------------
; plat_link, plat_activity
; Clobber: A, X, Y
; ---------------------------------------------------------------------------

plat_link:
    lda dm_link
    cmp #LINK_SUSPENDED
    beq message
    lda dm_lost
    bne message
    lda screens_ready
    beq message
    lda #SCREENS_LINK
    bne screens                 ; always taken

plat_activity:
    lda screens_ready
    beq message
    lda #SCREENS_ACTIVITY
    bne screens                 ; always taken
message:
    lda image1_mark             ; a module's slot doesn't have draw_message
    bne @out
    jmp draw_message
@out:
    rts

; ---------------------------------------------------------------------------
.segment "ROMCODE"
; ---------------------------------------------------------------------------

req_get_caps:
    lda #REMOTE_caps
    .byte $2C                   ; bit, which skips the next instruction
req_module_info:
    lda #REMOTE_info
    jmp in_image2

; ---------------------------------------------------------------------------
; plat_serve — called once, before the first request, with image 2 found.  Finds
; out what is on About and Drives.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

plat_serve:
    lda #<rbcp_cmd_get_ram_slot_info_all
    ldx #>rbcp_cmd_get_ram_slot_info_all
    jsr command
    lda RBCP_DATA_ADDR + 1      ; the one that is served
    sta image1_slot
    sta start_slot
    lda #0
    sta image1_mark
    lda #>SCREENS_BASE
    ldx IMG2_SLOT
    inx
    beq @basic
    sta image2_page
    jsr mark_image2
    jmp @versions
@basic:
    lda SCREENS_BASE - $2000 + 3        ; the image for a slot has another address
    cmp #>SCREENS_BASE
    bcs @stop
    lda #>(SCREENS_BASE - $2000)
    sta image2_page
@versions:
    lda #REMOTE_versions
    jsr call_image2
    bcs @stop
    lda #SCREENS_READY
    jsr call_image2
    bcs @stop
    lda #1
    sta screens_ready
    jmp drv_identify
@stop:
    lda #LINK_NO_IMAGE2
    sta dm_link
    jsr draw_message
    jmp *

; ---------------------------------------------------------------------------
.segment "IMG2CODE"
; ---------------------------------------------------------------------------

; plat_reboot — starts the machine as its reset does.
plat_reboot:
    jmp ($FFFC)
