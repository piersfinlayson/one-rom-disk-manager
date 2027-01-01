; plat.s — the PET side of the drive test
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; A program for any PET with 16K of RAM or more, started with SYS from the BASIC line in
; it.  It runs from RAM, as code that uses RBCP has to.

.import test_run

.segment "STARTUP"

    .word basic_line
basic_line:
    .word @end
    .word 10
    .byte $9E, "1040", 0        ; SYS
@end:
    .word 0
    .res 15 - (* - basic_line)
.assert * - basic_line = 1040 - $0401, error, "SYS has another address"

    sei                         ; VIA and PIA interrupts are never used
    cld
    jmp test_run
