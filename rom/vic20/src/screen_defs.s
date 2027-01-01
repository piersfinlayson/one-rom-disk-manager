; screen_defs.s — the VIC-20's screens for the disk manager
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; The screens are in two images.  home.s and plat.s are in image 1, and draw what
; doesn't change on each, and what is displayed while the other can't be used.  screens.s, screen.s and
; ../../cbm-8bit/dm_display.s are in image 2.  They run in place there, because a
; VIC-20 without a RAM expansion has no RAM for them.

    .include "plat_defs.s"

; dm_display.s is all in image 2.
SCR_LATE            = 1

.define DISP_CODE_1 "SCREENS"
.define DISP_DATA_1 "SCREENDATA"
.define DISP_CODE_2 "SCREENS"
.define DISP_DATA_2 "SCREENDATA"
.define DISP_CODE_RBCP "SCREENS"
.define DISP_BSS "SCREENBSS"

SCREEN_CELLS        = SCREEN_COLS * SCREEN_ROWS

SCR_HOME            = 0
SCR_DRIVES          = 1
SCR_ABOUT           = 2
SCR_COUNT           = 3

; The offsets in image 2's table, which is in screens.s
SCREENS_READY       = 0
SCREENS_LINK        = 2
SCREENS_ACTIVITY    = 4
SCREENS_DRIVE       = 6
SCREENS_ALL         = 8
SCREENS_IDLE        = 10
REMOTE_write            = 12
REMOTE_list             = 14
REMOTE_check            = 16
REMOTE_copy             = 18
REMOTE_part             = 20
REMOTE_own              = 22
REMOTE_versions         = 24
REMOTE_caps             = 26
REMOTE_suspend          = 28
REMOTE_list_entry       = 30
REMOTE_hello            = 32
REMOTE_model            = 34
REMOTE_identify_response = 36
REMOTE_drive_failed     = 38
REMOTE_info             = 40
REMOTE_transfer_start   = 42
REMOTE_own_check        = 44
REMOTE_media_note       = 46
REMOTE_transfer_check   = 48
REMOTE_request_check    = 50
REMOTE_request_done     = 52
REMOTE_command_check    = 54
REMOTE_command_start    = 56
REMOTE_command_end      = 58
REMOTE_progress_send    = 60
REMOTE_request_start    = 62
REMOTE_start_failed     = 64
REMOTE_transfer_results = 66
REMOTE_run_start        = 68
REMOTE_writing          = 70

; The characters
STATE_CLOSED        = $20
STATE_OPEN          = $E1               ; the right half of a cell

; ---------------------------------------------------------------------------
; Colours
; ---------------------------------------------------------------------------

COL_RED             = 2
COL_GREEN           = 5
COL_BLUE            = 6
COL_YELLOW          = 7

COL_HEADING         = COL_YELLOW
COL_LINE_2          = COL_TEXT
COL_OK              = COL_GREEN
COL_ERROR           = COL_RED
COL_ABSENT          = COL_BLUE
COL_TRACK           = COL_BLUE
COL_TRACK_DONE      = COL_GREEN
COL_TRACK_NOW       = COL_TEXT

; ---------------------------------------------------------------------------
; Where everything goes.  tools/screens.py has what doesn't change.
; ---------------------------------------------------------------------------

ROW_STATE           = 0
COL_STATE           = 21
ROW_STATUS          = 19
ROW_FOOT            = 22

ROW_DRIVES          = 2
COL_DRIVE           = 3
DRIVE_TEXT_SIZE     = SCREEN_COLS - COL_DRIVE
DRIVES_SHOWN        = 4

ROW_MAP             = 7
COL_MAP_DRIVE       = 17
MAP_TRACKS          = 80
MAP_AT_ONCE         = 80        ; tracks
LABEL_ROWS          = 5

ROW_READ            = 15
ROW_VIDEO           = 3
ROW_FIRMWARE        = 10
ROW_BAD_FRAMES      = 14
VERSION_SIZE        = 8

COL_VALUE           = 17        ; on About
COL_TOTAL           = 16        ; on Drives
COL_TOTAL_MIN       = 15        ; of 1023 KB
COL_VALUE_END       = SCREEN_COLS

; An entry in map_rows: the first track, its row, and its offset in blocks.  The first
; track's column is COL_MAP.
MAP_ROW_SIZE        = 3
COL_MAP             = 3

; ---------------------------------------------------------------------------
; Zero page
; ---------------------------------------------------------------------------

SCR_ZP              = $02
scr_ptr             = SCR_ZP + 0        ; the cell to draw, on the screen
scr_ptr2            = SCR_ZP + 2        ; and in the colour RAM
scr_tmp             = SCR_ZP + 4
scr_row             = SCR_ZP + 5
screen_due          = SCR_ZP + 6        ; the screen image 1 has to draw, SCR_ and 1, or 0
screens_ready       = SCR_ZP + 7        ; set once image 2 can be used
expansion           = SCR_ZP + 8        ; the RAM expansion's size in KB, or 0
slow_disk           = SCR_ZP + 9        ; set if the drive helper can't be used
screens_now         = SCR_ZP + 10       ; the tick count when the screens were last drawn, low byte
SCR_ZP_LENGTH       = 11

; ../../cbm-8bit/dm_display.s's, which image 1 uses too
SCR_COLOUR_AT       = SCR_ZP + SCR_ZP_LENGTH
ACT_ON_AT           = $21
PART_DUE_AT         = $2B
SCR_WHICH_AT        = SCR_COLOUR_AT + 1
KEY_PRESSED_AT      = $1D

; ../../6502/unpack.s's, which are where dm_image2.s has them
ZP_FROM             = CONFIG_IMAGE2_ZP_BASE + 0
ZP_TO               = CONFIG_IMAGE2_ZP_BASE + 2
ZP_LIMIT            = CONFIG_IMAGE2_ZP_BASE + 4
IMG2_AT_PAGE        = CONFIG_IMAGE2_ZP_BASE + 13        ; 0 to read memory

; ---------------------------------------------------------------------------
; The keyboard, on VIA2
; ---------------------------------------------------------------------------

VIA2_PRB            = $9120
VIA2_DDRB           = $9122
VIA2_PRA            = $912F             ; without the handshake
KEY_COLUMN          = %11101111         ; Space's column and row
KEY_ROW             = %00000001
RETURN_COLUMN       = %11111101
RETURN_ROW          = %10000000

; ---------------------------------------------------------------------------
; Words
; ---------------------------------------------------------------------------

.define TEXT_LEAST_RAM "Use an 8K or larger"

; SCREEN_TEXT — a string in screen codes, where lower case is 1 to 26 and the rest here is
; ASCII.
.macro SCREEN_TEXT text
    .repeat .strlen(text), i
    .if .strat(text, i) >= 'a'
    .byte .strat(text, i) - $60
    .else
    .byte .strat(text, i)
    .endif
    .endrepeat
.endmacro

REST_AT             = $60               ; where Drives is in the first page of image 2's screens
ROW_MODULE          = 2                 ; the first row of a module's screen
ROWS_MODULE         = ROW_STATUS - 1 - ROW_MODULE
.macro MODULE_COLUMNS
    lda #SCREEN_COLS
.endmacro
