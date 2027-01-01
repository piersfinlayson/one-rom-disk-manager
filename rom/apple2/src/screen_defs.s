; screen_defs.s — the Apple II's screens for the disk manager
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

    .include "a2_config.s"

SCREEN_COLS         = 40
SCREEN_ROWS         = 24

SCR_HOME            = 0
SCR_DRIVES          = 1
SCR_ABOUT           = 2
SCR_COUNT           = 3

STATE_CLOSED        = 0
STATE_OPEN          = 1
STATE_ERROR         = 2
STATE_SUSPENDED     = 3

; ---------------------------------------------------------------------------
; Everything is white, so a track of the map has a shape and not a colour.  See scr_block.
; ---------------------------------------------------------------------------

COL_TRACK           = 0
COL_TRACK_DONE      = 1
COL_TRACK_NOW       = 2
COL_ERROR           = 3

COL_TEXT            = 0
COL_HEADING         = 0
COL_LINE_2          = 0
COL_OK              = 0
COL_SUSPENDED       = 0

; ---------------------------------------------------------------------------
; Where everything goes
; ---------------------------------------------------------------------------

ROW_STATUS          = 20
ROW_FOOT            = 23

ROW_DRIVES          = 3
DRIVE_TEXT_SIZE     = 30        ; with the drive's name
DRIVES_SHOWN        = 4
VERSION_SIZE        = 8

ROW_MAP             = 8
COL_MAP_DRIVE       = 17
MAP_TRACKS          = 80
MAP_AT_ONCE         = 3         ; tracks
LABEL_ROWS          = 5

ROW_READ            = 16
ROW_PROCESSOR       = 4
ROW_FIRMWARE        = 11
ROW_BAD_FRAMES      = 15

COL_VALUE           = 20        ; on About
COL_TOTAL           = 20        ; on Drives
COL_TOTAL_MIN       = 20
COL_VALUE_END       = 32

; An entry in map_rows: the first track, its column, its first line of the screen's 192, and
; how many lines.  The first track is 1 here.
MAP_ROW_SIZE        = 4

; Zero page for screen.s
SCR_ZP              = $02
SCR_ZP_LENGTH       = 11
scr_ptr             = SCR_ZP + 0
scr_ptr2            = SCR_ZP + 2
scr_src             = SCR_ZP + 4
scr_stream          = SCR_ZP + 6
scr_row             = SCR_ZP + 8
scr_tmp             = SCR_ZP + 9        ; two bytes

; ---------------------------------------------------------------------------
; Words
; ---------------------------------------------------------------------------

.define TEXT_OPENING "Opening the RBCP session"
.define TEXT_INCOMPATIBLE "Incompatible One ROM firmware"
.define TEXT_LOST "The device stopped answering"

ROW_MODULE          = 3                 ; the first row of a module's screen
ROWS_MODULE         = ROW_STATUS - 1 - ROW_MODULE
.macro MODULE_COLUMNS
    lda #SCREEN_COLS
.endmacro
