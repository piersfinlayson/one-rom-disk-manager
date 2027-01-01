; plat.s — the Apple II side of the disk manager
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; An Apple II has no clock.  A tick is TICK_PARTS ms.  An RBCP command is counted as 1 ms, and the
; drive code adds the time it waits.

    .include "dm_defs.s"
    .include "drv_defs.s"
    .include "plat_defs.s"

.import plat_tick
.import display_activity
.import display_idle
.import display_serve
.import display_drive
.import drv_detect
.import drv_activity
.import disk_idle
.import motor_on
.import part_load
.import early_link
.import plat_link
.import display_link
.import dm_link
.import set_link
.import req_suspend
.import stop_all
.import api_start

.export plat_ticks
.export plat_count
.export plat_machine
.export plat_idle
.export plat_drive = display_drive
.export plat_activity = display_activity
.export plat_suspend
.export plat_reboot
.export plat_serve
.export suspend_request

.assert TICK_PARTS = CONFIG_DM_TICK_MS, error, "A part of a tick is 1 ms"

; ---------------------------------------------------------------------------
.segment "S2_CODE"
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; plat_count
; Adds 5 ms to the clock.
; Clobbers: A
; ---------------------------------------------------------------------------

plat_count:
    lda ZP_CLOCK_PART
    and #TICK_PARTS - 1
    clc
    adc #5
    cmp #TICK_PARTS
    sta ZP_CLOCK_PART           ; only its low bits are used
    bcc plat_suspend
    jmp plat_tick

; Suspend mode doesn't require anything here.  Only a card can raise an NMI on a II.
plat_suspend:
    rts

; ---------------------------------------------------------------------------
; plat_ticks
; Returns: A = low byte, X = high byte
; ---------------------------------------------------------------------------

plat_ticks:
    lda ZP_CLOCK
    ldx ZP_CLOCK + 1
    rts

; ---------------------------------------------------------------------------
; plat_idle — no request is being handled.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

plat_idle:
    lda motor_on
    beq @display
    jsr disk_idle
@display:
    lda plat_link + 2           ; suspend_request can have replaced the display's code
    cmp #>no_display
    beq no_display
    jmp display_idle
no_display:
    rts

; ---------------------------------------------------------------------------
; suspend_request — SUSPEND.  With less than 48 KB of RAM the code for it goes over the display's, which
; displays that it is suspended first.
; Returns: A = STATUS
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

suspend_request:
    jsr stop_all                ; suspend mode's variables go over the jump table
    lda ZP_RAM
    beq @there
    lda #LINK_SUSPENDED
    jsr set_link
    lda #<no_display
    ldy #>no_display
    ldx #PART_SUSPEND
    jsr @load
@there:
    jsr req_suspend
    tay
    beq @out
    pha                         ; SUSPEND failed
    ldx ZP_RAM
    cpx #RAM_16
    beq @small
    jsr api_start
    ldx ZP_RAM
    beq @failed
@small:
    lda #<display_link
    ldy #>display_link
    ldx #PART_SMALL
    jsr @load
    lda #LINK_OPEN
    jsr set_link
@failed:
    pla
@out:
    rts
; Puts A/Y in plat_link and loads the part X.  Displays LINK_NO_IMAGE2 and stops if that fails.
@load:
    sta plat_link + 1
    sty plat_link + 2
    txa
    jsr part_load
    bcc @out
    lda #<early_link
    sta plat_link + 1
    lda #>early_link
    sta plat_link + 2
    lda #LINK_NO_IMAGE2
    jsr set_link
@stop:
    jmp @stop

; ---------------------------------------------------------------------------
; plat_serve — called before the first request.  Finds the drives.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

plat_serve:
    lda #ACT_DETECTING
    sta drv_activity
    jsr display_activity
    jsr drv_detect
    lda #ACT_IDLE
    sta drv_activity
    jmp display_serve

; ---------------------------------------------------------------------------
; plat_reboot — starts the machine as its power-on does.  Apple's ROM starts from cold when
; the check byte isn't the one it stores.
; ---------------------------------------------------------------------------

plat_reboot:
    lda SOFT_RESET + 1
    sta SOFT_RESET_CHECK        ; it would be exclusive-ored with $A5
    jmp ($FFFC)

; ---------------------------------------------------------------------------
.segment "S2_DATA"
; ---------------------------------------------------------------------------

plat_machine:
    .byte "Apple II        "
