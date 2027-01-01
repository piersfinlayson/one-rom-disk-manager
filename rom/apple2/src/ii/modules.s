; modules.s — connects the code for modules to the rest of the disk manager on a II or II+
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; The code for modules is a part of its own, because a II with 16 KB of RAM doesn't have room for it.  The
; other code calls it through the vectors here.  Until api_start changes them, each returns carry
; set, as when no module does it.

    .include "dm_defs.s"
    .include "dm_module_defs.s"

.import module_requests
.import api_ask_drives
.import api_call_own
.import api_screen_place
.import api_screen_update
.import api_run_command
.import api_stop_all
.import api_job
.import api_show_part
.import api_part_drive
.import api_find_own
.import api_set_bits
.import api_variables
.import api_variables_end

.export ask_drives
.export call_own
.export screen_place
.export screen_update
.export run_command
.export stop_all
.export job
.export show_part
.export part_drive
.export find_own
.export set_bits
.export api_start

; ---------------------------------------------------------------------------
.segment "S2_CODE"
; ---------------------------------------------------------------------------

vectors:
ask_drives:     jmp no_modules
call_own:       jmp no_modules
screen_place:   jmp no_modules
screen_update:  jmp no_modules
stop_all:       jmp no_modules
job:            jmp no_modules
show_part:      jmp no_modules
part_drive:     jmp no_modules
set_bits:       jmp no_modules
find_own:       jmp no_drive
run_command:
    lda #ST_UNKNOWN_COMMAND
    rts
VECTORS_LENGTH  = * - vectors

no_drive:
    lda #ST_NO_DRIVE
    .byte $2C                   ; BIT, over the next instruction
no_modules:
    lda #ST_UNSUPPORTED
    sec
    rts

; ---------------------------------------------------------------------------
.segment "AP_CODE"
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; api_start — called once, before the first request, if this part has been loaded.
; Clobbers: A, X
; ---------------------------------------------------------------------------

api_start:
    ldx #VECTORS_LENGTH - 1
@vector:
    lda jumps, x
    sta vectors, x
    dex
    bpl @vector
    ldx #<(api_variables_end - api_variables)
    lda #0
@clear:
    sta api_variables - 1, x
    dex
    bne @clear
    lda #REQ_MODULE_WRITE       ; the three requests are at the end of the table
    sta module_requests
    rts

jumps:
    jmp api_ask_drives
    jmp api_call_own
    jmp api_screen_place
    jmp api_screen_update
    jmp api_stop_all
    jmp api_job
    jmp api_show_part
    jmp api_part_drive
    jmp api_set_bits
    jmp api_find_own
    jmp api_run_command
.assert * - jumps = VECTORS_LENGTH, error, "Each vector has a jump"
