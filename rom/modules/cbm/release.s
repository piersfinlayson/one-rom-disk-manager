; release.s — how our program ends
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
; to_dos: the DOS of drive is used next.  If our program runs in it, it ends, and this waits until the DOS answers
part_to_dos:
to_dos:
    jsr is_ours
    bcs no_drive
    lda has, y
    bpl no_drive
    jsr release
    jmp dos_ready_e
no_drive:
    rts
    READY dos_ready_e

