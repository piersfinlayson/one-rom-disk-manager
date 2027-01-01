; plat.s — the disk manager's routines for the PET
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

    .include "dm_defs.s"
    .include "plat_defs.s"
    .include "drv_defs.s"

.import bus_init
.import drv_detect
.import drv_identify
.import drv_activity
.import display_link
.import display_activity
.import display_idle
.import display_drive
.import display_serve
.import command
.import rbcp_cmd_get_ram_slot_info_all
.import start_slot

.export plat_ticks
.export plat_pipe
.export plat_idle = display_idle
.export plat_busy
.export plat_suspend
.export plat_reboot
.export plat_link = display_link
.export plat_serve
.export plat_drive = display_drive
.export plat_activity = display_activity

VIA_T1CL        = $E844
VIA_T1CH        = $E845
VIA_T2CL        = $E848
VIA_T2CH        = $E849

SOCKET_BASE     = CONFIG_ROM_BASE_HI * $100

; ---------------------------------------------------------------------------
.segment "REQ_CODE"
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; plat_ticks
; A count of timer 1's timeouts.
;
; Nothing counts them, because interrupts are masked and the program is often
; busy for longer than a period.  Timer 2 doesn't reload, so it wraps every 65536
; cycles.  Timer 1 wraps TICK_DRIFT cycles sooner, so the difference between the two
; grows by TICK_DRIFT each time.  The count is the difference divided by TICK_DRIFT,
; and is 11 bits.
;
; The high byte of each timer is read before and after the low byte.  If it changed they
; are read again, so the time between reading the two timers is always the same.
; Returns: A = low byte, X = high byte
; ---------------------------------------------------------------------------

plat_ticks:
    tya
    pha
@read:
    ldx VIA_T2CH
    lda VIA_T2CL
    cpx VIA_T2CH
    bne @read
    sta ZP_TIMERS
    ldy VIA_T1CH
    lda VIA_T1CL
    cpy VIA_T1CH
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
    sta ZP_TIMERS
    pla
    tay
    lda ZP_TIMERS
    ; fall through

; The PET's video doesn't take cycles from the processor, so an RBCP command can be sent
; at any time.  Nothing raises an NMI, so there is nothing to do for suspend mode.
plat_suspend:
plat_busy:
    rts

.code
plat_pipe:
    rts

.assert TICK_DRIFT = 32, error, "plat_ticks divides by 32"

; ---------------------------------------------------------------------------
.segment "REQ_CODE"
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; plat_serve
; Called once, after every image is loaded and before the first request.  Drives are found here
; because their code is in image 3.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

plat_serve:
    lda #0
    sta image1_mark
    lda #<rbcp_cmd_get_ram_slot_info_all
    ldx #>rbcp_cmd_get_ram_slot_info_all
    jsr command
    lda RBCP_DATA_ADDR + 1      ; the one that is served
    sta image1_slot
    sta start_slot
    jsr bus_init
    lda #ACT_DETECTING
    sta drv_activity
    jsr display_activity
    jsr drv_detect
    lda #ACT_IDLE
    sta drv_activity
    jsr display_serve
    jmp drv_identify            ; which calls plat_drive with each drive's text

plat_machine:
    .byte "PET             "
.export plat_machine
; plat_reboot — starts the image in the socket if it's a disk manager, and otherwise resets the
; PET.  A reset doesn't start an image in $9000 or $A000.
plat_reboot:
    ldx #SIGNATURE_LENGTH - 1
@byte:
    lda SIGNATURE, x
    cmp signature, x
    bne @reset
    dex
    bpl @byte
    jmp SOCKET_BASE
@reset:
    jmp ($FFFC)

; ---------------------------------------------------------------------------
.segment "REQ_DATA"
; ---------------------------------------------------------------------------

signature:                      ; read in suspend mode, so it has to be in RAM
    .byte "ORDM"
SIGNATURE_LENGTH = * - signature
