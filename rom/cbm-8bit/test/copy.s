; copy.s — copies CODE and RODATA to RAM and runs the drive test
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Included at the end of each machine's reset code.  The two segments are next
; to each other in the image and in RAM, so one copy moves both.

    lda #<__CODE_LOAD__
    sta $02
    lda #>__CODE_LOAD__
    sta $03
    lda #<__CODE_RUN__
    sta $04
    lda #>__CODE_RUN__
    sta $05
    ldx #>(__CODE_SIZE__ + __RODATA_SIZE__) + 1     ; whole pages
    ldy #0
@copy:
    lda ($02), y
    sta ($04), y
    iny
    bne @copy
    inc $03
    inc $05
    dex
    bne @copy
    jmp test_run
