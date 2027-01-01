; screens.s — the start of the VIC-20's screens in image 2
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; plat.s calls these through call_image2, and ../../6502/dm_module.s through in_image2.  The
; SCREENS_ and REMOTE_ constants in screen_defs.s are their offsets.

    .include "dm_defs.s"
    .include "screen_defs.s"

.import display_ready
.import display_link
.import display_activity
.import display_idle
.import display_drive
.import display_all
.import nothing
.import reset2
.import module_write
.import module_list
.import module_check
.import module_copy
.import module_part
.import module_own
.import module_start_failed
.import read_versions
.import req_get_caps
.import remote_suspend
.import list_entry
.import identify_response
.import drive_failed
.import transfer_start
.import progress_send
.import own_check
.import media_note
.import transfer_check
.import request_check
.import request_done
.import command_check
.import command_start
.import command_end
.import transfer_results
.import run_start
.import module_writing
.import request_start
.import req_module_info
.import hello_response
.import find_model
.importzp dirty

; ---------------------------------------------------------------------------
.segment "SCREENTABLE"
; ---------------------------------------------------------------------------

.export screens_table          ; for the tests
screens_table:                  ; calls the routine that has its address at A in the table.  Keeps X
    tay
    lda @routines + 1, y
    pha
    lda @routines, y
    pha
    rts
@routines:
    .word display_ready - 1
    .word display_link - 1
    .word display_activity - 1
    .word display_drive - 1
    .word display_all - 1
    .word screens_idle - 1
    .word module_write - 1
    .word module_list - 1
    .word module_check - 1
    .word module_copy - 1
    .word module_part - 1
    .word module_own - 1
    .word read_versions - 1
    .word req_get_caps - 1
    .word remote_suspend - 1
    .word list_entry - 1
    .word hello_response - 1
    .word find_model - 1
    .word identify_response - 1
    .word drive_failed - 1
    .word req_module_info - 1
    .word transfer_start - 1
    .word own_check - 1
    .word media_note - 1
    .word transfer_check - 1
    .word request_check - 1
    .word request_done - 1
    .word command_check - 1
    .word command_start - 1
    .word command_end - 1
    .word progress_send - 1
    .word request_start - 1
    .word module_start_failed - 1
    .word transfer_results - 1
    .word run_start - 1
    .word module_writing - 1

; ---------------------------------------------------------------------------
; screens_idle
; Draws everything that has changed, or stops for image 1 to draw Home and call it again.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

screens_idle:
    jsr display_idle
    lda screen_due
    bne @out
    lda dirty
    ora dirty + 1
    bne screens_idle
@out:
    rts

; ---------------------------------------------------------------------------
.segment "VECTORS2"
; ---------------------------------------------------------------------------

; Used only while this is served in image 1's place.
    .byte 'O'                   ; $FFF8  SLOT_MARK.  See ../../6502/dm_module_slot.s
    .byte 0                     ; $FFF9  image 1's RAM slot.  See reset2.s
    .word nothing               ; $FFFA-$FFFB  NMI
    .word reset2                ; $FFFC-$FFFD  RESET
    .word nothing               ; $FFFE-$FFFF  IRQ/BRK
