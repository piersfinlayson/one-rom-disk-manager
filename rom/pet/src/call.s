; call.s — calls a routine in image 4 on a PET
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; A PET with 16 KB doesn't have RAM for every routine, so those that a track's requests don't use
; run in place in image 4.  It is in One ROM's other RAM slot, and is served in place of image 1,
; or of a module, while one runs.  They use only RAM and RBCP.

    .include "dm_defs.s"
    .include "dm_module_defs.s"
    .include "plat_defs.s"

.import serve_slot
.import switch
.import command
.import remotes
.import remote_build
.import rbcp_cmd_load_slot
.import rbcp_cmd_slot_poke

.export in_image2
.export mark_image4

; ---------------------------------------------------------------------------
.segment "REQ_CODE"
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; in_image2
; Calls a routine in image 4.  If One ROM doesn't have that image any more, has it load it again.
; Input: A = the routine's offset in remote.s's table, X = its input
; Returns: A = what the routine returned, or ST_BAD_REQUEST if image 4 can't be loaded
; Clobbers: X, Y
; ---------------------------------------------------------------------------

in_image2:
    sta call_routine_at
    stx call_x
try:
    lda IMG_RAM_SLOT
    ldy #MARK_4
    jsr switch
    bcs load
    ldx #3
@byte:
    lda remote_build, x
    cmp CONFIG_IMAGE2_BUILD, x
    bne load
    dex
    bpl @byte
    ldx #0
call_x          = * - 1
    lda #0
call_routine_at = * - 1
    jsr remotes
    pha
    jsr serve_slot
    pla
    rts
load:
    jsr serve_slot
    lda IMG_SLOT
    sta rbcp_arg1
    lda IMG_RAM_SLOT
    sta rbcp_arg0
    lda #<load_slot
    ldx #>load_slot
    jsr command
    bcs failed
    jsr mark_image4
    bcc try
failed:
    lda #ST_BAD_REQUEST
    rts

load_slot:
    lda rbcp_arg0
    ldx rbcp_arg1
    jmp rbcp_cmd_load_slot

; mark_image4 — writes image 1's RAM slot to image 4, for its reset code.  Returns carry clear if it did.
; Clobbers: A, X, Y
mark_image4:
    lda image1_slot
    sta rbcp_arg0
    lda #<SLOT_IMAGE1
    sta rbcp_arg1
    lda #>SLOT_IMAGE1 - CONFIG_ROM_BASE_HI
    sta rbcp_arg2
    lda #0
    sta rbcp_arg3
    lda IMG_RAM_SLOT
    sta rbcp_arg4
    lda #<rbcp_cmd_slot_poke
    ldx #>rbcp_cmd_slot_poke
    jmp command
