; dm_models.s — the drives that have a 1541's DOS
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Include this in the segment it runs from.  It uses only RAM and RBCP, because a machine that
; runs code in place has it in image 2.

; ---------------------------------------------------------------------------
; find_model
; Returns: A = MODEL_1541 or MODEL_1571 if a drive with the ID in dos_text has a 1541's DOS,
;          and otherwise 0
; Clobbers: X, Y, DM_TMP
; ---------------------------------------------------------------------------

; The ID is, for example, 73,CBM DOS V2.6 1541,00,00
ID_DOS              = 3         ; where the DOS's name starts
ID_AFTER_MODEL      = 6         ; the characters after the model, which is 4

; These are DRV_1541 and DRV_TWO_SIDED in dm_drives.s.
MODEL_1541          = $01
MODEL_1571          = $05

find_model:
    ldy #ID_DOS + 7
    lda #8
    ldx #doses_end - doses - 1
    jsr one_of
    bcc @none
    lda dos_text_len
    sbc #ID_AFTER_MODEL + 1     ; carry is set
    bcc @none
    tay
    lda #4
    ldx #models_end - doses - 1
    jsr one_of
    bcc @none
    lda #MODEL_1541
    cpx #model_1571 - doses - 1
    bne @out
    lda #MODEL_1571
@out:
    rts
@none:
    lda #0
    rts

; one_of — carry set if the A characters that end at Y in dos_text are an entry in doses,
; of the one that ends at X and those before it.  Clobbers A, X, Y, DM_TMP.
one_of:
    sta DM_TMP
    sty DM_TMP + 1
@entry:
    ldy DM_TMP + 1
    lda DM_TMP
    sta DM_TMP + 2
@char:
    lda dos_text, y
    cmp doses, x
    bne @next
    dex
    dey
    dec DM_TMP + 2
    bne @char
    sec
    rts
@next:                          ; past the rest of this one
    dex
    dec DM_TMP + 2
    bne @next
    txa
    bpl @entry
    clc
    rts

doses:
    .byte "V17015411570"        ; the models.  A 1540's is V170
model_1571:
    .byte "1571"
models_end:
    .byte "CBM DOS JIFFYDOS"
doses_end:
