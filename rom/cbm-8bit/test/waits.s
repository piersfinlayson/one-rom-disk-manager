; waits.s — a module that uses the bus in STOP until its time has run out
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; REQUIRES BASE 1.0
; REQUIRES BUS 1.0

    .include "module.inc"

    .org PAGE * 256
    MODULE $FF00 + NUMBER, 1, 0, 1 << BASE, 0
    TABLE BASE, 0, 1, base, base_end
    MODULE_END 0

base:
    jmp start
    jmp stop
base_end:

start:
    clc
    rts

; Each drive in turn, whatever the one before it returned
stop:
    lda #8
@drive:
    pha
    ldx #$6F
    jsr LISTEN
    bcs @next
    jsr UNLISTEN
@next:
    pla
    clc
    adc #1
    cmp #12
    bne @drive
@wait:
    jsr POLL
    bcc @wait
    clc
    rts
