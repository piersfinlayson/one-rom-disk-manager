; plat_defs.s — the C64 for the disk manager
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

; Zero page.  Nothing else runs, so the whole page is free.  $02-$7F is the
; display's, $A0-$B5 the protocol's, $C0-$D0 the drive code's and $F0-$FF the RBCP
; library's.  $88-$9F loads image 2.  screen_defs.s has $80.
ZP_BUSY_AT      = $86           ; the tick count when a drive was last in use
