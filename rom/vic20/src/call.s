; call.s — calls a routine in image 2 on a VIC-20
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Code in image 2 runs in place.  When One ROM has image 2 in another slot, image 2 is
; served in place of image 1 while the routine runs, so it can use nothing in image 1.  It
; can use the RAM, and RBCP.  When image 2 is in the BASIC ROM's place, both are there and
; nothing is switched.
;
; This has to be in RAM.  Only code in image 1 calls it, or code in RAM while image 1 is
; served.

    .include "dm_defs.s"
    .include "screen_defs.s"

.import serve_slot
.import switch
.importzp IMG2_SLOT
.importzp IMG2_RAM_SLOT

.export call_image2
.export image2_page

MARK_2          = 'O'           ; image 2's SLOT_MARK.  See ../../6502/dm_module_slot.s
BUILD_2         = $E300 + 8

CALL_TRIES      = 4

; ---------------------------------------------------------------------------
.segment "IMG2CODE"
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; call_image2
; Input: A = the routine's offset in image 2's table, X = its input
; Returns: carry clear and A = what the routine returned in it, or carry set if image 2
;          can't be served.  Image 1 is served again.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

call_image2:
    sta call_routine_at
    stx call_x
    ldx IMG2_SLOT               ; $FF for the BASIC ROM's place
    inx
    beq there
    lda #CALL_TRIES
    sta call_tries
try:
    lda IMG2_RAM_SLOT
    ldy #MARK_2
    jsr switch
    bcs failed
    ldx #3
@byte:
    lda BUILD_2, x
    cmp CONFIG_IMAGE2_BUILD, x
    bne failed
    dex
    bpl @byte
    lda SCREENS_BASE + 3        ; the image for the BASIC ROM's place has another address
    cmp #>SCREENS_BASE
    bcc failed
there:
    ldx call_x
    lda #0
call_routine_at = * - 1
    jsr SCREENS_BASE            ; plat.s sets the page
image2_page     = * - 1
    sta call_x
    ; fall through

; back — image 1 is served again.  Returns carry clear.
back:
    ldx IMG2_SLOT
    inx
    beq @out
    jsr serve_slot
@out:
    lda call_x
    clc
    rts

failed:
    dec call_tries
    bne try
    jsr back
    sec
    rts
