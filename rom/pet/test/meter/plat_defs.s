; plat_defs.s — the PET for the RBCP repo's reliability meter
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; stress_defs.s in the RBCP repo's reference/host/6502/stress describes these.  An 80
; column PET displays the meter in its left half.

    .include "rbcp_defs.s"

.define APP_VERSION "0.1.0"

PLAT_VARY       = 0             ; the PET's video doesn't take cycles from the processor

SCREEN_BASE     = $8000
SCREEN_COLS     = 40
SCREEN_ROWS     = 25

ROW_TITLE       = 0
ROW_DEV         = 2
ROW_VER         = 3
ROW_PROTO       = 4
ROW_PIPE        = 5
ROW_BIG         = 7
ROW_RAW         = 9
ROW_RAW_BAD     = ROW_RAW
ROW_RAW_LOST    = ROW_RAW + 1
ROW_HEAD        = 11
ROW_FIRST       = 12
ROW_NOTE        = 20
ROW_REC_SENT    = 21
ROW_REC_GOT     = 22
ROW_KEYS        = 24

COL_NAME        = 1
COL_SENT        = 14
COL_BAD         = 30
COL_BIG         = 9
COL_RAW_SENT_LBL = 1
COL_RAW_SENT    = 6
COL_RAW_BAD_LBL = 20
COL_RAW_BAD     = 24
COL_RAW_LOST_LBL = 19
COL_RAW_LOST    = 24

ZP_PTR_LO   = $D2               ; after dos.s's in ../cable
ZP_PTR_HI   = $D3
ZP_SCR      = $D6
ZP_WIDE     = $D8               ; 0, or 1 for 80 columns
