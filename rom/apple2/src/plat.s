; plat.s — the Apple IIe side of the disk manager
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; The clock, starting the disk manager, and what suspend mode requires.
;
; All of the disk manager runs from RAM.  boot.s unpacks this image's part of it, and
; dm_image2.s image 2's.

    .include "dm_defs.s"
    .include "drv_defs.s"
    .include "plat_defs.s"

.import start
.export plat_start
.import display_link
.import display_activity
.import display_idle
.import display_serve
.import display_drive
.import disk_idle
.import motor_on
.import drv_detect
.import drv_activity

.export plat_ticks
.export plat_pipe
.export plat_count
.export plat_machine
.export plat_idle
.export plat_drive = display_drive
.export plat_link = display_link
.export plat_activity = display_activity
.export plat_suspend
.export plat_reboot
.export plat_serve

.ifdef CONFIG_A2_IIC
.import about_machine
.export plat_is_iic
.endif

; 5 ms in 256ths of a tick
PART_5_MS       = (5 * 256 + CONFIG_DM_TICK_MS / 2) / CONFIG_DM_TICK_MS

; ---------------------------------------------------------------------------
.code
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; plat_start — boot.s jumps to the first byte of CODE, which is this.
; ---------------------------------------------------------------------------

plat_start:
    lda #0
    sta ZP_CLOCK
    sta ZP_CLOCK + 1
    jmp start

; ---------------------------------------------------------------------------
; plat_pipe
; Reads the video's state for the clock.  A tick is a frame, and is counted as the video is
; blanked, which lasts at least 4.5 ms.  A tick is lost when nothing calls this for all of
; that time, so the drive code uses plat_count too.
;
; The 16KB image is for a IIc too, whose switch for the video is a different one.  It counts an RBCP
; command as 1 ms, as ii/plat.s does.
;
; An Apple's video doesn't take cycles from the processor, so an RBCP command can be sent at any time.
; Clobbers: A
; ---------------------------------------------------------------------------

plat_pipe:
.ifdef CONFIG_A2_COUNTED
    inc ZP_CLOCK_PART
    lda ZP_CLOCK_PART
    and #TICK_PARTS - 1
    bne plat_same
.else
    lda RDVBLBAR
    eor ZP_BLANKED
    bpl plat_same
    eor ZP_BLANKED
    sta ZP_BLANKED
    bmi plat_same               ; it isn't blanked now
.endif
tick:
    inc ZP_CLOCK
    bne plat_same
    inc ZP_CLOCK + 1

; Suspend mode doesn't require anything here.  Only a card can raise an NMI on a IIe.
plat_suspend:
plat_same:
    rts

; ---------------------------------------------------------------------------
; plat_idle — no request is being handled.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

plat_idle:
    lda motor_on                ; 0 until image 2 is loaded
    beq @display
    jsr disk_idle
@display:
    jmp display_idle

; ---------------------------------------------------------------------------
; plat_count
; Adds 5 ms to the clock.
; Clobbers: A
; ---------------------------------------------------------------------------

plat_count:
    lda ZP_CLOCK_PART
.ifdef CONFIG_A2_COUNTED
    and #TICK_PARTS - 1
    clc
    adc #5
    cmp #TICK_PARTS             ; only the low bits are used
.else
    clc
    adc #PART_5_MS
.endif
    sta ZP_CLOCK_PART
    bcs tick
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
.segment "IMG2CODE"
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; plat_serve — called once image 2 is loaded, before the first request.  Finds the drives,
; because the drive code is in image 2.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

plat_serve:
.ifdef CONFIG_A2_IIC
    ; On a IIc $C300 is always this ROM, which has image 2's header there.
    sta SLOT_ROMS
    sta SLOT_3_CARD
    ldx #3
@header:
    lda IMAGE2_HEADER, x
    cmp header, x
    bne @cards
    dex
    bpl @header
    inc plat_is_iic
    lda #'c'
    sta plat_machine + 8
    sta about_machine + 8
@cards:
    sta SLOT_3_INTERNAL
    lda CARDS_OFF
.endif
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
.rodata
; ---------------------------------------------------------------------------

plat_machine:                   ; plat_serve changes it for a IIc
    .byte "Apple IIe       "
.ifdef CONFIG_A2_IIC
header:
    .byte "ORDM"
IMAGE2_HEADER   = $C300

.bss
plat_is_iic:    .res 1
.endif

; ---------------------------------------------------------------------------
.segment "GUARD"
; ---------------------------------------------------------------------------

; Damaged code in image 2 can be unpacked this far past the end of the segments
; IMG2CODE and IMG2DATA.  The variables are after this.
    .res 255
