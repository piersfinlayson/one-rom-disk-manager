; dm_module_slot.s — has One ROM serve another RAM slot in this image's place
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; A module that runs from its slot is served in place of image 1 while it handles an event, and
; so is a VIC-20's image 2.  SWITCH_SLOT changes what the whole window has, so this has to be
; in RAM.
;
; Each slot has another value at SLOT_MARK: 0 for image 1, MARK_2 for image 2, and the slot's
; own number for a module.

    .include "dm_defs.s"
    .include "dm_module_defs.s"
    .include "plat_defs.s"

.import rbcp_send_cmd
.import rbcp_issue_cmd
.import rbcp_poll_progress
.import rbcp_recover
.import plat_reboot

.export switch
.export serve_slot
.export serve_module
.export recover
.export start_slot
.export restart                 ; for vic20/tools/slotcode.py

SERVE_TRIES     = 4

; ---------------------------------------------------------------------------
MODULE_VARIABLES_2
; ---------------------------------------------------------------------------

start_slot:     .res 1          ; image 1's, which the machine's start-up code sets
.ifdef CONFIG_MODULE_LOADS_IMAGE
.export image1_flash
.export image1_loaded
image1_flash:   .res 1          ; the flash slot that it's from, or $FF
image1_loaded:  .res 1          ; the RAM slot that LOAD_SLOT has put it in for a module, or 0
.endif
serve_tries:    .res 1
before_slot:    .res 1
before_mark:    .res 1

; ---------------------------------------------------------------------------
MODULE_SLOT_CODE                ; which is in RAM
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; serve_module
; Has a module's slot served.
; Input: A = the slot
; Returns: carry clear, and image1_slot and image1_mark are the module's until the caller puts
;          them back.  Otherwise carry set, and what was served before is served
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

serve_module:
    ldx image1_slot
    stx before_slot
    ldx image1_mark
    stx before_mark
    sta image1_slot
    sta image1_mark
    jsr try_slot
    bcc served
    lda before_slot
    sta image1_slot
    lda before_mark
    sta image1_mark
    jsr serve_slot
    sec
    rts

; ---------------------------------------------------------------------------
; serve_slot
; Has slot image1_slot served, which has image1_mark at SLOT_MARK.  If One ROM doesn't have it
; any more, starts the machine again.
; Returns: carry clear
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

serve_slot:
    jsr try_slot
    bcs restart
served:
    jsr rbcp_poll_progress
    lda #0                      ; NOP, because the token here is from before the switch
    sta rbcp_zp_0
    sta rbcp_zp_1
    jsr rbcp_issue_cmd
    bcc @out
    jsr recover                 ; which starts the machine again if this slot isn't served
    clc
@out:
    rts

; restart — starts the machine from image 1's slot.  If that has gone, One ROM has restarted.  It
; then has the image that it starts with in slot 0.
restart:
    lda start_slot
    ldy #0
    jsr switch
    bcc @there
    lda #0
    tay
    jsr switch
    bcs restart                 ; until One ROM is there again
@there:
    jmp plat_reboot

; try_slot — carry clear once image1_slot is served.  Clobbers A, X, Y.
try_slot:
    lda #SERVE_TRIES
    sta serve_tries
@try:
    lda image1_slot
    ldy image1_mark
    jsr switch
    bcc switched
    dec serve_tries
    bne @try
    rts                         ; carry is set

; ---------------------------------------------------------------------------
; switch
; Has a RAM slot served.
; Input: A = the slot, Y = what SLOT_MARK is in it
; Returns: carry clear once it is served.  Otherwise carry set, and One ROM has been reset
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

switch:
    sta rbcp_arg0
    sty call_mark
    lda #RBCP_GRP_MODIFY
    sta rbcp_zp_0
    lda #RBCP_CMD_SWITCH_SLOT
    sta rbcp_zp_1
    lda #1
    jsr rbcp_send_cmd
    ldx #0                      ; 3 ms
@wait:
    lda SLOT_MARK
    cmp call_mark
    clc
    beq switched
    dex
    bne @wait
    jsr rbcp_recover
    sec
switched:
    rts

; ---------------------------------------------------------------------------
.code                           ; it's used before the other image is loaded
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; recover
; rbcp_recover.  If One ROM has restarted, it no longer serves the code that runs in place, so
; the machine is started again.
; Returns, clobbers: as rbcp_recover
; ---------------------------------------------------------------------------

recover:
    jsr rbcp_recover
    php
.ifndef CONFIG_DM_IN_PLACE
    lda image1_mark             ; nothing runs in place unless a module does
    beq @out
.endif
    lda SLOT_MARK
    cmp image1_mark
    beq @out
    jmp restart
@out:
    plp
    rts
