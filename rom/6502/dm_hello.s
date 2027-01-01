; dm_hello.s — HELLO's response
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Include this in the segment it runs from.  It uses only RAM and RBCP, because a machine that
; runs code in place has it in image 2.

; Offsets in it
HELLO_MACHINE       = 4
LEN_HELLO_RSP       = 20

; ---------------------------------------------------------------------------
; hello_response — builds it, and compares the client's version.
; Returns: A = STATUS
; Clobbers: Y
; ---------------------------------------------------------------------------

hello_response:
    lda dm_buf
    pha
    ldy #15
@name:
    lda plat_machine, y
    sta dm_buf + HELLO_MACHINE, y
    dey
    bpl @name
    lda #DM_MAJOR
    sta dm_buf
    lda #DM_MINOR
    sta dm_buf + 1
    lda #0
    sta dm_buf + 2
    sta dm_buf + 3
    lda #LEN_HELLO_RSP
    sta dm_len
    pla
    cmp #DM_MAJOR
    beq @ok
    lda #ST_BAD_VERSION
    rts
@ok:
    lda #ST_OK
    rts
