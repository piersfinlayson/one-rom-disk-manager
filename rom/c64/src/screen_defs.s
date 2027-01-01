; screen_defs.s — the C64's screens for the disk manager
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

; The segments the display's code goes in.  The first two work before image 2 has
; been loaded.
.define DISP_CODE_1 "ROMCODE"
.define DISP_DATA_1 "ROMDATA"
.define DISP_CODE_2 "IMG2CODE"
.define DISP_DATA_2 "IMG2DATA"
.define DISP_CODE_RBCP "IMG2CODE"
.define DISP_BSS "BSS"

SCREEN_COLS         = 40
SCREEN_ROWS         = 25

SCR_HOME            = 0
SCR_DRIVES          = 1
SCR_ABOUT           = 2
SCR_COUNT           = 3

STATE_CLOSED        = 0
STATE_OPEN          = 1
STATE_ERROR         = 2
STATE_SUSPENDED     = 3

; ---------------------------------------------------------------------------
; Colours, in the high four bits as the colour matrix has them
; ---------------------------------------------------------------------------

COL_TEXT            = $10       ; white
COL_HEADING         = $10
COL_LINE_2          = $C0       ; grey
COL_LABEL           = $C0
COL_OK              = $D0       ; light green
COL_ERROR           = $A0       ; light red
COL_SUSPENDED       = $80       ; orange
COL_ABSENT          = $B0       ; dark grey
COL_TRACK           = $B0
COL_TRACK_DONE      = $50       ; green
COL_TRACK_NOW       = $C0

; ---------------------------------------------------------------------------
; Where everything goes
; ---------------------------------------------------------------------------

ROW_STATUS          = 21
ROW_FOOT            = 24

ROW_DRIVES          = 3
COL_DRIVE           = 4
DRIVE_TEXT_SIZE     = 30
DRIVES_SHOWN        = 4
VERSION_SIZE        = 8

ROW_MAP             = 8
COL_MAP_DRIVE       = 17
MAP_TRACKS          = 80
MAP_AT_ONCE         = 3         ; tracks
LABEL_ROWS          = 6

ROW_READ            = 17
ROW_VIDEO           = 4
ROW_FIRMWARE        = 12
ROW_BAD_FRAMES      = 16

COL_VALUE           = 20        ; on About
COL_TOTAL           = 20        ; on Drives
COL_TOTAL_MIN       = 20
COL_VALUE_END       = 32

; An entry in map_rows: the first track, its column, its row and its height in rows, then
; how many lines are left out at the top and at the bottom.
MAP_ROW_SIZE        = 5

; Zero page for plat.s and screen.s, of $80 to $87
ZP_PAL              = $80       ; 0 for NTSC.  Set before the variables are cleared

; Zero page for screen.s
SCR_ZP              = $02
SCR_ZP_LENGTH       = 11
scr_ptr             = SCR_ZP + 0
scr_ptr2            = SCR_ZP + 2
scr_src             = SCR_ZP + 4
scr_stream          = SCR_ZP + 6
scr_row             = SCR_ZP + 8
scr_tmp             = SCR_ZP + 9        ; two bytes

; The processor's port.  A screen is drawn with the ROMs switched out, because an indexed
; store reads the address first, and a read of One ROM's command page sends it a byte.
CPU_PORT            = $01
CPU_PORT_ROMS       = %00100111
CPU_PORT_DRAW       = %00100101 ; RAM and I/O
CPU_PORT_CHARS      = %00100001 ; RAM and the character ROM
CPU_PORT_COPY       = %00100011 ; the ROMs and the character ROM

; ---------------------------------------------------------------------------
; Words
; ---------------------------------------------------------------------------

.define TEXT_OPENING "Opening the RBCP session"
.define TEXT_INCOMPATIBLE "Incompatible One ROM firmware"
.define TEXT_LOST "The device stopped answering"

ROW_MODULE          = 3                 ; the first row of a module's screen
ROWS_MODULE         = ROW_STATUS - 1 - ROW_MODULE
CONFIG_SCREEN_PUT   = 1                 ; see ../../6502/dm_module.s
.macro MODULE_COLUMNS
    lda #SCREEN_COLS
.endmacro
