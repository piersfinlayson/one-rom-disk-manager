; find_own.s — the drives that modules add, for find.  Include this in the segment it runs from
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

; find_own — as find, from handle api_y on, which is $80 or more.
.ifdef CONFIG_DM_SLOTS          ; ii/modules.s calls it
api_find_own:
.else
find_own:
.endif
@modules:
    jsr empty_entry
    lda #DRIVE_LIST
    jsr call_own
    bcs @not_this
    ldy #2                      ; its handle has to be one that this module can have
    lda (api_a), y
    cmp api_y
    bcc @not_this
    eor api_y
    and #<~(OWN_HANDLES - 1)
    clc
    beq @out
@not_this:
    lda api_y                   ; the next module's first
    ora #OWN_HANDLES - 1
    sta api_y
    inc api_y
    bmi @modules
    lda #ST_NO_DRIVE
    sec
@out:
    rts

