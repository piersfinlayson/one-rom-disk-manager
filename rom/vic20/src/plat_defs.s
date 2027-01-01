; plat_defs.s — the VIC-20 for the disk manager
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

SCREEN_BASE     = $1000         ; see ../vic20_dm_ram.cfg
COLOUR_RAM      = $9400
SCREEN_COLS     = 22
SCREEN_ROWS     = 23
COL_TEXT        = 1             ; white

; Zero page.  The ROM owns the machine, so the whole page is free.  $02-$4F is the
; screens', $50-$6F for modules, $A0-$B5 the protocol's, $C0-$D1 the drive code's and $F0-$FF the
; RBCP library's.  $88-$9F loads image 2 and modules.
image1_slot     = $80           ; the RAM slot that is served in image 1's place, or is image 1's,
image1_mark     = $81           ; and its SLOT_MARK.  See ../../6502/dm_module_slot.s
call_x          = $82
call_tries      = $83
call_mark       = $84           ; dm_module_slot.s
ZP_TICKS_Y      = $85           ; plat_ticks keeps Y here
ZP_TIMERS       = $86           ; plat_ticks, two bytes
