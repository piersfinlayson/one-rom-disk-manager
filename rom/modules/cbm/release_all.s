; release_all.s — STOP
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
; release_all: our program ends in each drive
release_all:
    lda #30
    jsr limit_start
    ldy #DRIVES - 1
each_release:
    jsr release
    dey
    bpl each_release
    clc
    rts
