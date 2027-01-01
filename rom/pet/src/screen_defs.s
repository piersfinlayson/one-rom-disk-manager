; screen_defs.s — the PET's screens for the disk manager
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

; The segments the display's code goes in.  The first two are in image 1, and work before
; the others are loaded.
.define DISP_CODE_1 "ROMCODE"
.define DISP_DATA_1 "ROMDATA"
.define DISP_CODE_2 "SCR_CODE"
.define DISP_DATA_2 "SCR_DATA"
.define DISP_CODE_RBCP "SCR_CODE"
.define DISP_BSS "BSS"

SCREEN_ROWS         = 25

SCR_HOME            = 0
SCR_DRIVES          = 1
SCR_ABOUT           = 2
SCR_COUNT           = 3

STATE_CLOSED        = 0
STATE_OPEN          = 1
STATE_ERROR         = 2
STATE_SUSPENDED     = 3

; A screen clears the status lines as it is drawn.
SCR_CLEARS_LINES    = 1

; ---------------------------------------------------------------------------
; Colours.  A PET has none.  A track's is its state, and the others aren't used.
; ---------------------------------------------------------------------------

COL_TEXT            = 0
COL_HEADING         = 0
COL_LINE_2          = 0
COL_OK              = 0
COL_SUSPENDED       = 0
COL_ABSENT          = 0

COL_TRACK           = 0
COL_TRACK_DONE      = 1
COL_TRACK_NOW       = 2
COL_ERROR           = 3

; ---------------------------------------------------------------------------
; Positions
; ---------------------------------------------------------------------------

ROW_RULE_TOP        = 1
ROW_RULE_STATUS     = 20
ROW_STATUS          = 21
ROW_RULE_FOOT       = 23
ROW_FOOT            = 24

ROW_DRIVES          = 2
COL_DRIVE           = 10
DRIVES_SHOWN        = 4
DRIVE_TEXT_SIZE     = 18
VERSION_SIZE        = 8

ROW_MAP             = 7
ROW_SCALE           = 14
MAP_TRACKS          = 154
MAP_AT_ONCE         = 8         ; tracks
LABEL_ROWS          = ROW_SCALE - ROW_MAP

ROW_READ            = 17
ROW_BASIC           = 3
ROW_FIRMWARE        = 12
ROW_BAD_FRAMES      = 16

COL_VALUE           = 20        ; on About
COL_TOTAL           = 20        ; on Drives
COL_TOTAL_MIN       = 20
COL_VALUE_END       = 32

; The maps, by the drive's model.  A hard disk's tracks are numbered from 0, and
; are one more here.
CLASS_35            = 0
CLASS_77            = 1
CLASS_154           = 2
CLASS_HARD          = 3

; An entry in map_rows: the first track, its column, its row, then its height in rows and
; its characters, a STYLE_.
MAP_ROW_SIZE        = 4
STYLE_BAR           = $00
STYLE_STRIP         = $40       ; for rows of tracks that touch
STYLE_WIDE          = $80       ; two characters for a track

; Zero page for screen.s
SCR_ZP              = $02
SCR_ZP_LENGTH       = 8
scr_ptr             = SCR_ZP + 0
scr_src             = SCR_ZP + 2
scr_stream          = SCR_ZP + 4
scr_row             = SCR_ZP + 6
scr_tmp             = SCR_ZP + 7

; And $80 to $83.  plat_defs.s has RAM_PAGES there too.
scr_cols            = $80       ; 40 or 80
scr_wide            = $81       ; 0 for 40, or MAP_WIDE
scr_case            = $83       ; $40 if the character ROM has capitals where the others have
                                ; lower case, or 0

MAP_WIDE            = 4         ; the maps for 80 columns are after those for 40 in map_first

; ---------------------------------------------------------------------------
; Texts
; ---------------------------------------------------------------------------

.define TEXT_OPENING "Opening the RBCP session"
.define TEXT_INCOMPATIBLE "Incompatible One ROM firmware"
.define TEXT_LOST "The device stopped answering"

ROW_MODULE          = 2                 ; the first row of a module's screen
ROWS_MODULE         = ROW_RULE_STATUS - ROW_MODULE
.macro MODULE_COLUMNS
    lda scr_cols
.endmacro
