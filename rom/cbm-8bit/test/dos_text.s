; dos_text.s — the drive's message, for a program without dm_status.s
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

    .include "vars.s"
    .include "dos_defs.s"

.export dos_text
VAR_EXPORT dos_text_len
VAR_EXPORT reply_room

; ---------------------------------------------------------------------------
.bss
; ---------------------------------------------------------------------------

dos_text:       .res DOS_TEXT_ROOM
dos_text_len:   .res 1
reply_room:     .res 1          ; the most bytes dos_reply stores, 0 for 256
