; dm_elapsed.s — the time that a request has taken.  Include this in the segment it runs from
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

; ---------------------------------------------------------------------------
; dm_elapsed
; The time since the request began.
; Returns: A = low byte, X = high byte, in milliseconds up to 65535.  A tick is
;          counted as 64 ms, whatever CONFIG_DM_TICK_MS is.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

dm_elapsed:
    ldy #DM_AT_CMD
    jsr dm_since
    stx DM_TMP
    ldy #6
@double:
    asl a
    rol DM_TMP
    bcs @most
    dey
    bne @double
    ldx DM_TMP
    rts
@most:
    lda #$FF
    tax
    rts

