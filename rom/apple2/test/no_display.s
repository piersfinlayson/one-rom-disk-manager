; no_display.s — in place of the screens, for the tests of the drive code
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Puts the connection's number, dm_link, at the top left of the text screen.

    .include "dm_defs.s"
    .include "plat_defs.s"

.import dm_link

.export display_start
.export display_link
.export display_idle
.export display_activity
.export display_serve
.export display_drive

.segment "ROMCODE"

display_start:
display_link:
    lda dm_link
    ora #'0' | $80
    sta TEXT_PAGE
display_activity:
display_idle:
display_serve:
display_drive:
    rts
