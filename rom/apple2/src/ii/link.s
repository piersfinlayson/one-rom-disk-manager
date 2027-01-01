; link.s — opens the RBCP session and loads the other images
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; As dm_run and pipe_open in ../../../6502, for a machine whose other images have to be loaded
; before anything else can be done.  serve.s checks One ROM's version and finds the pipes.
;
; The same images are for a II with 48, 32 or 16 KB of RAM.  Code is at the same addresses in all of
; them, and the variables and dm_buf aren't.  ../../apple2/dm_ram.cfg describes the RAM.

    .include "dm_defs.s"
    .include "a2_config.s"
    .include "plat_defs.s"

.import rbcp_reset
.import rbcp_cmd_enter_cmd_resp
.import images_load
.import early_link
.import serve_first

.export dm_run
.export open_session
.export retry_wait
.export set_link
.export plat_pipe
.export plat_tick
.export plat_link
.export dm_link

; Passes of 5 cycles in a wait of about 1 ms
WAIT_1_MS       = 200

; ---------------------------------------------------------------------------
.segment "LOWBSS"
; ---------------------------------------------------------------------------

; Image 1's code uses only variables that don't move.
dm_link:        .res 1

; ---------------------------------------------------------------------------
.segment "S1_CODE"
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; dm_run
; Opens the RBCP session, loads the other images and jumps to serve_first.  Tries again until a
; device answers.  Stops if an image is missing.
; ---------------------------------------------------------------------------

dm_run:
    lda #LINK_OPENING
@open:
    jsr set_link
    jsr open_session
    bcs @failed
    jsr images_load
    bcs @failed
    jmp serve_first
@failed:
    jsr set_link
    cmp #LINK_NO_IMAGE2
@stop:
    beq @stop
    jsr retry_wait
    lda dm_link                 ; keeps the error displayed
    jmp @open

; ---------------------------------------------------------------------------
; open_session
; Returns: carry clear, or carry set and A = LINK_NO_DEVICE
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

open_session:
    jsr plat_pipe
    jsr rbcp_reset
    jsr rbcp_cmd_enter_cmd_resp
    lda #LINK_NO_DEVICE
    rts

; ---------------------------------------------------------------------------
; retry_wait — waits for about T_RETRY.  Clobbers A, X, Y.
; ---------------------------------------------------------------------------

retry_wait:
    ldx #T_RETRY * CONFIG_DM_TICK_MS / 256 + 1
    ldy #0
@wait:
    lda #WAIT_1_MS
    sec
@pause:
    sbc #1
    bne @pause
    dey
    bne @wait
    dex
    bne @wait
    rts

; ---------------------------------------------------------------------------
; set_link
; Input: A = the new dm_link
; Returns: A = dm_link
; Clobbers: X, Y
; ---------------------------------------------------------------------------

set_link:
    sta dm_link
    jsr plat_link
    lda dm_link
    rts

; plat_link — early_link, until serve_first has put display_link here.
plat_link:
    jmp early_link

; ---------------------------------------------------------------------------
; plat_pipe
; Counts an RBCP command for the clock.  See plat.s.  An Apple's video doesn't take cycles from the
; processor, so a command can be sent at any time.
; Clobbers: A
; ---------------------------------------------------------------------------

plat_pipe:
    inc ZP_CLOCK_PART
    lda ZP_CLOCK_PART
    and #TICK_PARTS - 1
    bne tick_out
plat_tick:
    inc ZP_CLOCK
    bne tick_out
    inc ZP_CLOCK + 1
tick_out:
    rts
