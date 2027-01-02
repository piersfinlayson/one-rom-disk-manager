; dm_display.s — the disk manager's screens on a Commodore machine
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Three screens, Home, Drives and About, as the Amiga's Disk Manager ROM has.  Space
; selects the next one.  The tabs and the state are above every screen, and two status
; lines are below it.
;
; This file selects what is displayed.  The machine's screen.s draws it, and its
; screen_defs.s has the positions and the machine's text.
;
; A part of the screen that changes has a bit in dirty.  display_idle draws one part each
; time it is called, so a request that arrives waits for one line of text at most.  When a
; request starts, only the line that displays it and its track are drawn, before the drive
; is used.  Nothing is drawn while a drive is in use.
;
; The machine's screen.s provides:
;
;   scr_init        Sets up the display.
;   scr_begin       Starts drawing the screen in scr_which.
;   scr_step        Draws some more of it.  Returns carry set once it is finished.
;   scr_at          Moves to row A, column X.  Keeps Y.
;   scr_put         Draws the ASCII character in A, in scr_colour, and moves past it.
;                   Keeps X and Y.
;   scr_state       Draws the state in A, a STATE_.
;   scr_machine     Draws the values on About that don't change.
;   scr_block       Draws a track of the map.  A = colour, X = the row's offset in the
;                   machine's map_rows, Y = column.
;   scr_label       Clears a row of the map's place and draws the numbers on it for
;                   map_class.  A = the row, from 0 to LABEL_ROWS - 1.
;   scr_space       Returns A = the key that is pressed, KEY_SPACE_CODE or KEY_RETURN_CODE, or 0.
;
; screen_defs.s also has SCR_ZP and SCR_ZP_LENGTH, the zero page screen.s uses, which is
; before this file's.
;
; On a machine that defines SCR_LATE, all of this is in image 2 and nothing calls it
; before that can be used.  This
; uses nothing outside image 2 but variables, because image 1 can be switched out.  Image 1
; draws Home, and the states in which image 2 can't be used.

    .include "dm_defs.s"
    .include "dm_module_defs.s"
    .include "drv_defs.s"
.ifndef CONFIG_APPLE2
    .include "dos_defs.s"
.endif
    .include "screen_defs.s"

VAR_IMPORT dm_link
.import dm_now
.import dm_since
.ifndef SCR_LATE
VAR_IMPORT dm_lost
.import read_versions
.endif
VAR_IMPORT dm_failed
VAR_IMPORT dm_bad_frames
VAR_IMPORT dm_resets
.import dm_hdr
VAR_IMPORT dm_len
.import dm_buf
.import act_text

VAR_IMPORT drv_activity
VAR_IMPORT drv_failed
.ifdef CONFIG_APPLE2
.import drv_list
.import drv_kinds
.import drv_count
.import kinds_lo
.import kinds_hi
.import range_kind
.import range_track
.import to_drive
.else
.import drv_flags
.import dos_text
VAR_IMPORT dos_text_len
.endif

.import firmware
.import rbcp_version
.ifdef SCR_LATE
.import drive_texts
.import drive_lengths
.endif

.ifndef SCR_LATE
.import scr_init
.endif
.ifndef SCR_LATE
.import scr_begin
.import scr_step
.endif
.import scr_at
.import scr_put
.import scr_state
.import scr_space
.import scr_machine

.ifndef SCR_LATE
.export display_start
.endif
.export display_link
.export display_activity
.export display_idle
.export display_drive
.ifdef SCR_LATE
.export display_ready
.export display_all
.else
.export display_serve
.endif
.export display_key

.exportzp scr_which
.ifdef SCR_LATE                 ; image 1 uses these too
.assert scr_which = SCR_WHICH_AT .and key_pressed = KEY_PRESSED_AT .and scr_colour = SCR_COLOUR_AT, error, "screen_defs.s has them"
.else
.exportzp key_pressed
.import screen_place
.exportzp drawing
.endif
.exportzp scr_colour
.ifdef SCR_LATE
.exportzp d_save
.endif

.ifdef CONFIG_CBM_IEEE488
.import image_fault
.endif

; For the tests.
.exportzp dirty
.exportzp act_now
.exportzp ACT_AT
.exportzp act_on
.ifdef SCR_LATE
.exportzp spare_zp
.exportzp SPARE_ZP_LENGTH
.else
.import show_part
.endif
.export put_string
.export put_number
.export put_decimal

; ---------------------------------------------------------------------------
; Zero page
; ---------------------------------------------------------------------------

DISP_ZP         = SCR_ZP + SCR_ZP_LENGTH

MAP_BYTES       = (MAP_TRACKS + 3) / 4
MAP_LABELS      = $F0             ; above every track

scr_colour      = DISP_ZP
scr_which       = scr_colour + 1 ; SCR_
d_save          = scr_which + 1
d_string        = d_save + 2
d_number        = d_string + 2
d_digits        = d_number + 3
d_count         = d_digits + 1
d_tmp           = d_count + 1
dirty           = d_tmp + 2     ; a bit for each PART_
.ifdef SCR_LATE
key_held        = dirty + 2
.else
drawing         = dirty + 2     ; set while screen.s draws a whole screen
ready           = drawing + 1   ; set once display_ready has been called
line_length     = ready + 1     ; for each status line
key_held        = line_length + 2
.endif
key_pressed     = key_held + 1
KEY_AT          = key_pressed + 1 ; the last look that found it pressed
act_now         = KEY_AT + 2    ; the request in progress, ACT_
act_on          = act_now + 1   ; set until T_QUIET after a request on sectors
act_op          = act_on + 1    ; ACT_
act_drive       = act_op + 1
act_track       = act_drive + 1
ACT_AT          = act_track + 1 ; when it finished
drv_next        = ACT_AT + 2            ; the next drive's line to draw
seen_failed     = drv_next + 1  ; what the screen displays, low bytes
seen_bad        = seen_failed + 1
seen_resets     = seen_bad + 1
.ifdef CONFIG_CBM_IEEE488
act_unit        = seen_resets + 1       ; the drive's number within its unit
display_zp_end  = act_unit + 1
.elseif .defined(SCR_LATE)
part_due        = seen_resets + 1       ; set until image 1 has called show_part
key_seen        = part_due + 1          ; KEY_LOOK's
display_zp_end  = key_seen + 1
spare_zp        = display_zp_end
SPARE_ZP_LENGTH = CONFIG_MODULE_CALL_ZP - spare_zp
.assert part_due = PART_DUE_AT .and act_on = ACT_ON_AT, error, "screen_defs.s has them"
.else
key_seen        = seen_resets + 1       ; KEY_LOOK's
display_zp_end  = key_seen + 1
.endif

.if .defined(CONFIG_APPLE2)
.assert display_zp_end <= CONFIG_A2_ZP_2, error, "The display uses the drive code's zero page"
.else
.assert display_zp_end <= CONFIG_MODULE_ZP, error, "The display uses the zero page for modules"
.endif

; ---------------------------------------------------------------------------
; The parts of a screen that change, in the order they are drawn
; ---------------------------------------------------------------------------

PART_STATE      = 0
PART_LINE_1     = 1
PART_LINE_2     = 2
PART_ERRORS     = 3
PART_MAP        = 4
PART_DRIVES     = 5
PART_MACHINE    = 6
PART_FIRMWARE   = 7
PART_RBCP       = 8
PART_BAD_FRAMES = 9
PART_RESETS     = 10
PARTS           = 11

DIRTY_LINES     = 1 << PART_LINE_1 | 1 << PART_LINE_2

; States of a track in map_bits
MAP_NONE        = 0
MAP_DONE        = 1
MAP_CURRENT     = 2
MAP_FAILED      = 3

T_QUIET         = DM_TICKS 2000         ; as the Amiga's QUIET_SECS
T_KEY           = 2                     ; ticks Space is up for before it counts again

.ifndef CONFIG_APPLE2
FIRST_SHOWN     = DOS_DEVICE_FIRST
.endif

; ---------------------------------------------------------------------------
.segment DISP_BSS
; ---------------------------------------------------------------------------

; With SCR_LATE these are in image 1's variables.
.if .not (.defined(SCR_LATE) .or .defined(CONFIG_APPLE2))
drive_texts:    .res DRIVES_SHOWN * DRIVE_TEXT_SIZE
drive_lengths:  .res DRIVES_SHOWN       ; 0 for a drive whose text isn't known
.endif

; ---------------------------------------------------------------------------
.segment DISP_CODE_1
; ---------------------------------------------------------------------------

.ifdef SCR_LATE

display_activity = activity
display_idle    = idle
display_key     = look_at_key

; display_link — the connection has changed.  Image 1 draws it if One ROM has
; stopped answering or this is suspend mode.  Clobbers A.
display_link:
    lda #1 << PART_STATE | DIRTY_LINES
    ; fall through

; mark — marks the parts in A, of the first eight.  Keeps X, Y.
mark:
    ora dirty
    sta dirty
    rts

.else

; This part works before image 2 has been loaded.

; ---------------------------------------------------------------------------
; display_activity, display_idle, display_key
; The routines activity, idle and look_at_key, once they have been loaded.  Until then only
; the first does anything.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

display_activity:
    lda ready
    beq draw_early
    jmp activity
display_idle:
    lda ready
    beq not_ready
    jmp idle
display_key:
    lda ready
    beq not_ready
    jmp look_at_key
not_ready:
    rts

; ---------------------------------------------------------------------------
; display_link
; The connection has changed.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

display_link:
    lda ready
    beq draw_early
    lda dm_lost                 ; nothing calls display_idle until One ROM answers
    bne draw_early
    lda dm_link
    cmp #LINK_SUSPENDED
    beq draw_early              ; the VIC-20's code is in the image, which can be replaced
    lda #1 << PART_STATE | DIRTY_LINES
    ; fall through

; mark — marks the parts in A, of the first eight.  Keeps X, Y.
mark:
    ora dirty
    sta dirty
    rts

; ---------------------------------------------------------------------------
; display_start
; Draws Home, all of it.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

display_start:
    ldx #0
    txa
@clear:
    sta DISP_ZP, x
    inx
    cpx #display_zp_end - DISP_ZP
    bne @clear
    jsr scr_init
    jsr scr_begin
@step:
    jsr scr_step
    bcc @step
    ; fall through

; ---------------------------------------------------------------------------
; draw_early
; Draws the state and the status lines for a connection that isn't open.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

draw_early:
    jsr fixed_index
    lda fixed_states, x
    jsr scr_state
    lda #<str_nothing
    ldy #>str_nothing
    ldx #1
    jsr draw_line
    jsr fixed_index
    ; fall through

; draw_fixed — draws the status line for the index X in the tables fixed_.
draw_fixed:
.ifdef CONFIG_CBM_IEEE488
    cpx #LINK_NO_IMAGE2
    beq draw_fault
.endif
    lda fixed_colours, x
    sta scr_colour
    lda fixed_lo, x
    ldy fixed_hi, x
    ldx #0
    ; fall through

.endif

; ---------------------------------------------------------------------------
; draw_line
; Draws a status line of one string.
; Input: A/Y = string, X = line, 0 or 1, scr_colour
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

draw_line:
    jsr begin_line
    jsr put_string
.ifdef SCR_LATE
    jmp end_line
.endif
    ; fall through

; ---------------------------------------------------------------------------
; end_line
; Clears what is left of the line's last text, or the rest of the line with SCR_LATE.
; Input: d_count = the characters drawn, d_tmp = line
; Clobbers: A, X
; ---------------------------------------------------------------------------

.ifdef SCR_LATE
end_line            = end_value ; which ends at the same column
.assert COL_VALUE_END = SCREEN_COLS, error, "end_line uses end_value"
.else
end_line:
    ldx d_tmp
    lda line_length, x
    pha
    lda d_count
    sta line_length, x
    pla
    sec
    sbc d_count
    bcc @out
    beq @out
    tax
@space:
    lda #' '
    jsr scr_put
    dex
    bne @space
@out:
    rts
.endif

.ifdef CONFIG_CBM_IEEE488
; draw_fault — draws the status line for the image in image_fault, which wasn't loaded.
draw_fault:
    ldx image_fault
    bmi @version
    lda ordinals_lo - '2', x
    ldy ordinals_hi - '2', x
    ldx #0
    jsr draw_line_start
    lda #<str_not_loaded
    ldy #>str_not_loaded
    bne @end                    ; always taken
@version:
    lda #<str_image
    ldy #>str_image
    ldx #0
    jsr draw_line_start
    lda image_fault
    and #$7F
    jsr put_char
    lda #<str_version
    ldy #>str_version
@end:
    sta d_string
    sty d_string + 1
    jsr put_string
    jmp end_line

draw_line_start:
    jsr begin_line
    jmp put_string
.endif

; begin_line — moves to status line X and points d_string to A/Y.  Clobbers A, X.
begin_line:
    sta d_string
    sty d_string + 1
    stx d_tmp
    lda #0
    sta d_count
    txa
    clc
    adc #ROW_STATUS
    ldx #0
    jmp scr_at

; ---------------------------------------------------------------------------
; put_text, put_string
; Draws a string and adds its length to d_count.
; Input: put_text, A/Y = string.  put_string, d_string -> string.  It ends in 0
; Clobbers: A, Y
; ---------------------------------------------------------------------------

put_text:
    sta d_string
    sty d_string + 1
put_string:
    ldy #0
@char:
    lda (d_string), y
    beq @out
    jsr put_char
    iny
    bne @char                   ; always taken
@out:
    rts

; put_char — draws the character in A and counts it.  put_space — a space.  Keep X and Y.
put_space:
    lda #' '
put_char:
    inc d_count
    jmp scr_put

.ifndef SCR_LATE

; ---------------------------------------------------------------------------
; fixed_index
; Returns: X = the index in the tables fixed_ of what the connection displays
; Clobbers: A
; ---------------------------------------------------------------------------

fixed_index:
    ldx #FIXED_LOST
    lda dm_lost
    bne @out
    ldx dm_link
    lda ready                   ; before the session opens, looking for drives
    bne @out
    lda drv_activity
    cmp #ACT_DETECTING
    bne @out
    ldx #FIXED_DETECTING
@out:
    rts

.endif

; ---------------------------------------------------------------------------
.segment DISP_CODE_2
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; display_serve, display_ready
; Image 2 has been loaded.  With SCR_LATE, the caller has called read_versions, and the zero
; page has been cleared.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

.ifndef SCR_LATE
display_serve:
    jsr read_versions
    ; fall through
.endif

display_ready:
.ifndef SCR_LATE
    inc ready
.endif
    ; fall through

; mark_all — marks every part.  Clobbers A.
display_all:
mark_all:
    lda #$FF
    sta dirty
    lda #>((1 << PARTS) - 1)
    sta dirty + 1
    lda #0
    sta drv_next
    rts

.ifdef CONFIG_APPLE2
; ---------------------------------------------------------------------------
; display_drive
; A drive's kind has changed.
; Clobbers: A
; ---------------------------------------------------------------------------

display_drive:
    lda #0
    sta drv_next
    lda #1 << PART_DRIVES
    jmp mark

.else
; ---------------------------------------------------------------------------
; display_drive
; Keeps a drive's own text for Drives.
; Input: X = the drive, dos_text = its message after a reset
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

display_drive:
    txa
    sec
    sbc #FIRST_SHOWN
    cmp #DRIVES_SHOWN
    bcs @out
    sta d_tmp
    tax
    lda text_offsets, x
    tax
    ldy #0
.ifdef CONFIG_CBM_IEEE488
    sty d_count                 ; dos_id's text has only what is displayed, or nothing
    lda dos_text_len
    beq @end
    bne @copy                   ; always taken
.endif
@comma:                         ; the text is after the message's number
    lda dos_text, y
    iny
    cpy dos_text_len
    bcs @out
    cmp #','
    bne @comma
    lda dos_text + 3, y         ; a 1581's starts with COPYRIGHT
    cmp #'Y'
    bne @copy
    tya
    clc
    adc #10
    tay
@copy:
    lda #0
    sta d_count
@char:
    lda dos_text, y
    cmp #','
    beq @end
    sta drive_texts, x
    inx
    iny
    inc d_count
    lda d_count
    cmp #DRIVE_TEXT_SIZE
    beq @end
    cpy dos_text_len
    bcc @char
@end:
    ldx d_tmp
    lda d_count
    sta drive_lengths, x
    lda #0
    sta drv_next
    lda #1 << PART_DRIVES
    jmp mark
@out:
    rts
.endif

set_now         = dm_now
since           = dm_since

; ===========================================================================
; Requests
; ===========================================================================

; ---------------------------------------------------------------------------
; activity
; A request on a drive starts, with drv_activity set to what it does, or has finished,
; with drv_activity ACT_IDLE.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

activity:
    ldx drv_activity
    beq @finished
    stx act_now
    cpx #ACT_COMMAND
    bcs @line
    stx act_op
    jsr act_begin
@line:
    jsr draw_line_1
    lda act_on
    bne @out
    lda #1 << PART_LINE_2
    jmp mark
@finished:
    lda act_now
    beq @out
    stx act_now                 ; X is ACT_IDLE
    cmp #ACT_COMMAND
    bcs @not_sectors
    jmp act_end
@not_sectors:
    lda #0
    sta drv_next
    lda #DIRTY_LINES | 1 << PART_DRIVES
    jmp mark
@out:
    rts

.assert ACT_IDLE = 0, error, "activity uses 0 for ACT_IDLE"

; ---------------------------------------------------------------------------
; act_begin
; A TRANSFER starts.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

act_begin:
.ifdef CONFIG_APPLE2
    ldx range_drive
    stx act_drive
    ldy range_track
.else
    ldx DOS_DEVICE
    stx act_drive
    ldy DOS_TRACK
.endif
    sty act_track
.ifdef CONFIG_CBM_IEEE488
    lda DOS_DRIVE
    sta act_unit
.endif

    lda act_on                  ; 1 during the first TRANSFER of a job, and 2 after that.  See job in dm_module.s
    bne @later
    inc act_on
    jmp draw_line_2             ; empties it for the module that displays the rate
@later:
    lda #2
    sta act_on
    rts

; ---------------------------------------------------------------------------
; act_end
; The request that act_begin started has finished.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

act_end:
    ldy #ACT_AT
    jmp set_now

; ===========================================================================
; Waiting for a request
; ===========================================================================

; ---------------------------------------------------------------------------
; look_at_key
; Checks Space, and records that it was pressed.  KEY_LOOK has recorded it while a request ran.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

.ifdef CONFIG_KEY_SEEN
.assert key_seen = CONFIG_KEY_SEEN, error, "cbm_config.s has it"

KEY_WAS_UP      = 1             ; in key_held: at the last look that found a press
KEY_WAS_DOWN    = 2             ; the same press can go on into the next request

look_at_key:
    jsr scr_space
    ldy key_seen
    ldx #0
    stx key_seen
    cmp #0
    beq @up
    ldx key_held
    bne @down
    sta key_pressed
@down:
    lda #KEY_WAS_DOWN
@held:
    sta key_held
    ldy #KEY_AT
    jmp set_now
@up:
    lda key_held
    beq @seen
    tya
    pha
    ldy #KEY_AT
    jsr since
    cpx #0
    bne @released
    cmp #T_KEY
@released:
    pla
    bcc @out                    ; cpx set it, and cmp clears it
    tay
    lda key_held
    ldx #0
    stx key_held
    cmp #KEY_WAS_DOWN
    beq @out
@seen:
    tya
    and #CONFIG_KEY_ROW
    beq @out
    lda #KEY_SPACE_CODE
    sta key_pressed
    lda #KEY_WAS_UP
    bne @held                   ; always taken
@out:
    rts
.else
look_at_key:
    jsr scr_space
    beq @up
    ldx key_held
    bne @time
    inc key_held
    sta key_pressed
@time:
    ldy #KEY_AT
    jmp set_now
@up:
    lda key_held
    beq @out
    ldy #KEY_AT
    jsr since
    cpx #0
    bne @released
    cmp #T_KEY
    bcc @out
@released:
    lda #0
    sta key_held
@out:
    rts
.endif

; ---------------------------------------------------------------------------
; idle
; No request is being handled.  Draws one part of the screen that has changed.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

idle:
    jsr look_at_key
    lda key_pressed
    cmp #KEY_SPACE_CODE
    bne @same_screen
    lda #0
    sta key_pressed
    ldx scr_which
    inx
.ifndef SCR_LATE                ; where image 1 looks for a module's screen
    cpx #SCR_COUNT
    bcc @screen
    jsr screen_place
    ldx scr_which
    inx
    bcc @screen                 ; a module has it
    ldx #SCR_HOME
@screen:
.endif
.ifdef SCR_LATE
    txa                         ; a module's screen is empty
    sec
    sbc #SCR_COUNT
    bcc @there
    ldy #MODULES - 1
@module:
    cmp module_screens, y
    bcc @empty
    sbc module_screens, y
    dey
    bpl @module
    ldx #SCR_HOME               ; there isn't one
@there:
.endif
    stx scr_which
.ifdef SCR_LATE
    inx                         ; image 1 draws what doesn't change
    stx screen_due
    jmp mark_all
@empty:
    stx scr_which
    jsr scr_empty
    lda #KEY_SHOW
    sta key_pressed
    jmp mark_all
.import module_screens
.import scr_empty
@same_screen:
.else
    jsr scr_begin
    lda #1
    sta drawing
@same_screen:
    lda drawing
    beq @parts
    jsr scr_step
    bcc @out
    lda #0
    sta drawing
    ldx scr_which
    cpx #SCR_COUNT
    bcc @own
    lda #KEY_SHOW
    sta key_pressed
@own:
    lda #0
.ifdef SCR_CLEARS_LINES
    sta line_length
    sta line_length + 1
.endif
    jmp mark_all
.endif

@parts:
    lda act_on
    beq @counters
    ldy #ACT_AT
    jsr since
    cpx #>T_QUIET
    bne @quiet
    cmp #<T_QUIET
    bcc @counters
@quiet:
    lda #0
    sta act_on
    lda #DIRTY_LINES
    jsr mark
@counters:
    lda dm_failed
    cmp seen_failed
    beq @bad
    lda #1 << PART_ERRORS
    jsr mark
@bad:
    lda dm_bad_frames
    cmp seen_bad
    beq @resets
    lda #1 << (PART_BAD_FRAMES - 8)
    jsr mark_more
@resets:
    lda dm_resets
    cmp seen_resets
    beq @draw
    lda #1 << (PART_RESETS - 8)
    jsr mark_more

@draw:
    ldx #0
@part:
    lsr dirty + 1
    ror dirty
    bcs @found
    inx
    cpx #PARTS
    bne @part
@out:
    rts
@found:                         ; the rest go back where they were
    stx d_tmp
    ldy d_tmp
    clc
@back:
    rol dirty
    rol dirty + 1
    dey
    bpl @back
    cpx #PART_ERRORS
    bcc @every
    lda #SCR_DRIVES             ; or SCR_ABOUT, the one after it
    cpx #PART_MACHINE
    adc #0
    cmp scr_which
    bne @draw
@every:
    txa
    asl a
    tax
    lda part_table + 1, x
    pha
    lda part_table, x
    pha
    rts                         ; to the routine that draws it

.assert SCR_ABOUT = SCR_DRIVES + 1, error, "idle works out a part's screen"

; mark_more — marks the parts in A, of those after the first eight.
mark_more:
    ora dirty + 1
    sta dirty + 1
    rts

; ---------------------------------------------------------------------------
; The parts
; ---------------------------------------------------------------------------

; draw_state — the state, and the key, which every screen has too.
draw_state:
.ifdef SCR_LATE
    lda dm_link
    cmp #LINK_OPEN
    lda #STATE_CLOSED
    bcc @draw                   ; image 1 draws the states after LINK_OPEN
    lda #STATE_OPEN
@draw:
.else
    jsr fixed_index
    lda fixed_states, x
.endif
    jsr scr_state
    lda #COL_LINE_2
    sta scr_colour
    lda #ROW_FOOT
    ldx #0
    jsr scr_at
    lda #<str_space
    ldy #>str_space
    jmp put_text

; draw_line_1 — the connection, the request in progress, or the last one until no drive
; has been in use for T_QUIET.
draw_line_1:
    jsr open_and_working
    bne @not_open
    ldx act_now
    cpx #ACT_COMMAND
    bcs @other
    lda act_on
    beq @open
    txa                         ; act_now, which is 0 once the request has finished
    bne @activity
    lda act_op                  ; a module's text can be gone then
    cmp #ACT_SECTORS
    beq @open
@activity:
    ldx act_op
    jsr begin_activity
.ifndef CONFIG_APPLE2
    bit act_drive               ; a module's own drive has no number
    bmi @end
.endif
    jsr put_space
    lda act_drive
.ifdef CONFIG_CBM_IEEE488
    ldx act_unit
    jsr put_unit
.else
    jsr put_drive
.endif
.ifdef CONFIG_APPLE2
    ldx act_track
    inx
    beq @end                    ; a hard disk's isn't displayed
.endif
    lda #<str_track
    ldy #>str_track
    jsr put_text
    lda act_track
    jsr put_decimal
@end:
    jmp end_line
@other:
    jsr begin_activity
    jmp @end
.ifdef SCR_LATE
@open:
    ldx #COL_OK
    lda #<str_connected
    ldy #>str_connected
    bne @draw                   ; always taken
@not_open:
    ldx #COL_TEXT
    lda #<str_not_connected
    ldy #>str_not_connected
@draw:
    stx scr_colour
    ldx #0
    jmp draw_line
.else
@open:
@not_open:
    jsr fixed_index
    jmp draw_fixed
.endif

; begin_activity — starts the first line with the words for ACT_ X.
begin_activity:
    lda #COL_TEXT
    sta scr_colour
    lda act_text                ; a module's
    ldy act_text + 1
    cpx #ACT_SECTORS
    beq @text
    cpx #ACT_TEXT
    beq @text
    lda activity_lo - 1, x
    ldy activity_hi - 1, x
@text:
    ldx #0
    jsr begin_line
    jmp put_string

; open_and_working — Z set if a session is open and One ROM is answering.  Clobbers A.
open_and_working:
.ifndef SCR_LATE                ; which isn't called while One ROM isn't answering
    lda dm_lost
    bne @out
.endif
    lda dm_link
    cmp #LINK_OPEN
@out:
    rts

; draw_line_2 — Idle.  It's empty during a job, and then the module that has JOB draws the rate on it.
draw_line_2:
    lda #COL_LINE_2
    sta scr_colour
    jsr open_and_working
    bne @nothing
    lda act_now
    cmp #ACT_COMMAND
    bcs @nothing
    lda act_on
    bne @rate
    lda #<str_idle
    ldy #>str_idle
    bne @line                   ; always taken
.ifndef SCR_LATE
@rate:
    jsr @nothing
    MODULE_COLUMNS              ; Idle clears all of what the module draws
    sta line_length + 1
    rts
.else
@rate:
.endif
@nothing:
    lda #<str_nothing
    ldy #>str_nothing
@line:
    ldx #1
    jmp draw_line

draw_errors:
    lda dm_failed
    sta seen_failed
    sta d_number
    ldx dm_failed + 1
    stx d_number + 1
    ldy #COL_TEXT
    ora d_number + 1
    beq @none
    ldy #COL_ERROR
@none:
    sty scr_colour
    lda #ROW_READ + 2
    ldx #COL_TOTAL
    jsr begin_at
    jmp put_count

draw_bad_frames:
    lda dm_bad_frames
    sta seen_bad
    ldx dm_bad_frames + 1
    ldy #ROW_BAD_FRAMES
    bne draw_count              ; always taken
draw_resets:
    lda dm_resets
    sta seen_resets
    ldx dm_resets + 1
    ldy #ROW_BAD_FRAMES + 1
    ; fall through

; draw_count — draws the number A/X on row Y of About.
draw_count:
    sta d_number
    stx d_number + 1
    tya
    jsr begin_text_value
put_count:
    jsr put_number
    jmp end_value

; ---------------------------------------------------------------------------
; begin_text_value, begin_at, end_value
; A value starts at its column: COL_VALUE on About, in COL_TEXT, and X for begin_at.  end_value clears the rest of
; its place.
; Input: A = row
; Clobbers: A, X
; ---------------------------------------------------------------------------

begin_text_value:
    ldx #COL_TEXT
    stx scr_colour
    ldx #COL_VALUE
begin_at:
    stx d_count
    jmp scr_at

end_value:
    lda #COL_VALUE_END
    ; fall through

; pad_to — draws spaces up to the count A in d_count.  Clobbers A, d_digits.
pad_to:
    sta d_digits
@space:
    lda d_count
    cmp d_digits
    bcs @out
    jsr put_space
    jmp @space
@out:
    rts

; draw_drives — the next drive's line.
draw_drives:
    ldy drv_next
    cpy #DRIVES_SHOWN
.ifdef CONFIG_CBM_IEEE488
    bcc @line
    rts
@line:
.else
    bcs @out
.endif
    tya
    clc
    adc #ROW_DRIVES
.ifdef CONFIG_APPLE2
    ldx #0
    jsr scr_at
    lda #0
    sta d_count
    ldy drv_next
    cpy drv_count
    bcs @clear
    lda drv_list, y
    jsr put_drive
    jsr put_space
    jsr put_space
    ldx drv_next
    ldy drv_kinds, x
    lda kinds_lo, y
    sta d_string
    lda kinds_hi, y
    sta d_string + 1
    jsr put_string
.else
.ifdef CONFIG_CBM_IEEE488
    ldx #0                      ; the names of its drives, for example 8:0 8:1
    stx d_count
    jsr scr_at
    lda drv_next
    clc
    adc #FIRST_SHOWN
    pha
    ldx #0
    jsr put_unit
    pla
    tay
    jsr two_drives
    bcc @names
    lda #' '
    jsr put_char
    tya
    ldx #1
    jsr put_unit
@names:
    lda #' '
    jsr put_char
    lda d_count
    cmp #COL_DRIVE
    bcc @names
    lda drv_next
    clc
    adc #ROW_DRIVES
.endif
    ldx #COL_DRIVE
    jsr scr_at
    lda #0
    sta d_count
    ldy drv_next
    lda drv_flags + FIRST_SHOWN, y
    bpl @absent
    lda #COL_TEXT
    sta scr_colour
    lda drive_lengths, y
    sta d_digits
    beq @clear
    tya
    tax
    lda text_offsets, x
    tax
@char:
    lda drive_texts, x
    jsr put_char
    inx
    dec d_digits
    bne @char
    beq @clear                  ; always taken
@absent:
    lda #0
    sta drive_lengths, y
    lda #COL_ABSENT
    sta scr_colour
    lda #<str_not_detected
    ldy #>str_not_detected
    jsr put_text
.endif
@clear:
    lda #DRIVE_TEXT_SIZE
    jsr pad_to
    inc drv_next
    lda #1 << PART_DRIVES
    jmp mark
@out:
    rts

.ifdef CONFIG_CBM_IEEE488
; put_unit — draws drive A's name, with its number X within the unit if there are two in it.
; Clobbers A, X.  Keeps Y.
put_unit:
    sta d_save
    stx d_save + 1
    tya
    pha
    lda d_save
    jsr put_decimal
    ldy d_save
    jsr two_drives
    bcc @out
    lda #':'
    jsr put_char
    lda d_save + 1
    ora #'0'
    jsr put_char
@out:
    pla
    tay
    rts

; two_drives — returns carry set if the unit Y has two drives.  Its text ends with the
; model, and only those ending in 0 have two, apart from a D9060 and D9090.  Clobbers A, X.
two_drives:
    tya
    sec
    sbc #FIRST_SHOWN
    cmp #DRIVES_SHOWN
    bcs @one
    tax
    lda drv_flags + FIRST_SHOWN, x
    bpl @one
    lda drive_lengths, x
    beq @one
    clc
    adc text_offsets, x
    tax
    lda drive_texts - 4, x
    cmp #'9'
    beq @one
    lda drive_texts - 1, x
    cmp #'0'
    beq @out                    ; carry is set
@one:
    clc
@out:
    rts
.endif

draw_map_part:                  ; a module's
.ifdef SCR_LATE
    inc part_due
    rts
.else
.ifdef CPU_PORT_ROMS            ; a screen is drawn with them switched out
    lda #CPU_PORT_ROMS
    sta CPU_PORT
.endif
    jmp show_part
.endif
draw_firmware:
    lda #<firmware
    sta d_string
    lda #>firmware
    sta d_string + 1
.if COL_TOTAL <> COL_VALUE      ; it starts further left if it doesn't fit
    ldy #COL_TEXT
    sty scr_colour
    ldy #$FF
@length:
    iny
    lda firmware, y
    bne @length
    tya
    eor #$FF
    adc #COL_VALUE_END + 1      ; carry is clear
    cmp #COL_VALUE
    bcc @before
    lda #COL_VALUE
@before:
    tax
    lda #ROW_FIRMWARE
    jsr begin_at
.else
    lda #ROW_FIRMWARE
    jsr begin_text_value
.endif
    jsr put_string
    jmp end_value

draw_rbcp:
    lda rbcp_version
    ora rbcp_version + 1
    ora rbcp_version + 2
    beq @out
    lda #ROW_FIRMWARE + 1
    jsr begin_text_value
    ldx #0
@part:
    stx d_save
    lda rbcp_version, x
    jsr put_decimal
    ldx d_save
    inx
    cpx #3
    beq @end
    lda #'.'
    jsr put_char
    bne @part                   ; always taken
@end:
    jmp end_value
@out:
    rts

; ===========================================================================
; Numbers
; ===========================================================================

.ifdef CONFIG_APPLE2
; put_drive — draws the name of the drive whose handle is A, for example S6D1.  Clobbers A.  Keeps X, Y.
put_drive:
    pha
    lda #'S'
    jsr put_char
    pla
    pha
    lsr a
    lsr a
    lsr a
    lsr a
    ora #'0'
    jsr put_char
    lda #'D'
    jsr put_char
    pla
    and #$0F
    clc
    adc #'1'
    jmp put_char
.endif

; put_decimal — draws A in decimal.  Clobbers A, X, Y.
.ifndef CONFIG_APPLE2
put_drive:
.endif
put_decimal:
    sta d_number
    lda #0
    sta d_number + 1
    ; fall through

; ---------------------------------------------------------------------------
; put_number
; Draws a number in decimal.
; Input: d_number, two bytes
; Clobbers: A, X, Y, d_number
; ---------------------------------------------------------------------------

put_number:
    lda #0
    sta d_digits                ; the digits drawn
    ldx #POWERS - 1
@power:
    ldy #'0'
@subtract:
    lda d_number
    sec
    sbc powers_lo, x
    pha
    lda d_number + 1
    sbc powers_hi, x
    bcc @digit
    sta d_number + 1
    pla
    sta d_number
    iny
    bne @subtract               ; always taken
@digit:
    pla
    txa
    beq @draw                   ; the last digit is always drawn
    tya
    cmp #'0'
    bne @draw
    lda d_digits
    beq @leading
@draw:
    tya
    inc d_digits
    jsr put_char
@leading:
    dex
    bpl @power
    rts

; ---------------------------------------------------------------------------
.segment DISP_DATA_1
; ---------------------------------------------------------------------------

.ifdef SCR_LATE
str_detecting:      .byte "Looking for drives", 0
str_not_connected:  .byte "Not connected"
str_nothing:        .byte 0
.else

; The connection's text, indexed by LINK_, FIXED_DETECTING and FIXED_LOST
FIXED_DETECTING = LINK_NO_IMAGE2 + 1
FIXED_LOST      = LINK_NO_IMAGE2 + 2

.define FIXED str_opening, str_not_found, str_incompatible, str_not_connected, str_connected, str_suspended, str_no_image2, str_detecting, str_lost
fixed_lo:
    .lobytes FIXED
fixed_hi:
    .hibytes FIXED
fixed_colours:
    .byte COL_TEXT, COL_ERROR, COL_ERROR, COL_TEXT, COL_OK, COL_SUSPENDED, COL_ERROR, COL_TEXT, COL_ERROR
fixed_states:
    .byte STATE_CLOSED, STATE_ERROR, STATE_ERROR, STATE_CLOSED, STATE_OPEN, STATE_SUSPENDED, STATE_ERROR, STATE_CLOSED, STATE_ERROR

str_opening:        .byte TEXT_OPENING, 0
str_not_found:      .byte "One ROM not found", 0
str_incompatible:   .byte TEXT_INCOMPATIBLE, 0
.ifndef CONFIG_CBM_IEEE488
str_not_connected:  .byte "Not connected", 0
.endif
.ifdef CONFIG_CBM_IEEE488
str_no_image2:                                  ; see draw_fault
ordinals_lo:
    .lobytes str_second, str_third, str_fourth
ordinals_hi:
    .hibytes str_second, str_third, str_fourth
str_second:         .byte "Second", 0
str_third:          .byte "Third", 0
str_fourth:         .byte "Fourth", 0
str_not_loaded:     .byte " Disk Manager ROM image not found", 0
str_image:          .byte "Disk Manager ", 0
str_version:        .byte "/4: wrong version", 0
.else
str_no_image2:      .byte "Second Disk Manager ROM image not found", 0
.endif
.ifdef CONFIG_CBM_IEEE488        ; these are only displayed once every image is loaded
.segment DISP_DATA_2
str_not_connected:  .byte "Not connected", 0
str_detecting:      .byte "Looking for drives", 0
str_lost:           .byte TEXT_LOST
.segment DISP_DATA_1
.else
str_detecting:      .byte "Looking for drives", 0
str_lost:           .byte TEXT_LOST
.endif
str_nothing:        .byte 0
.endif

; ---------------------------------------------------------------------------
.segment DISP_DATA_2
; ---------------------------------------------------------------------------

.define ACTIVITIES str_reading, str_writing, str_testing, str_copying, 0, str_command, str_detecting
activity_lo:
    .lobytes ACTIVITIES
activity_hi:
    .hibytes ACTIVITIES

str_idle:           .byte "Idle", 0
str_connected:      .byte "Connected", 0
.ifndef SCR_LATE
str_suspended:      .byte "Suspended", 0
.endif
str_reading:        .byte "Reading", 0
str_writing:        .byte "Writing", 0
str_testing = str_nothing_2
str_copying = str_nothing_2
str_nothing_2: .byte 0
str_command:        .byte "Sending a command", 0
str_track:          .byte " track ", 0
str_not_detected:   .byte "Not detected", 0
str_space:          .byte "Space: Next screen", 0
; The parts of a screen: every screen's, then those on Drives, then on About
part_table:
    .word draw_state - 1, draw_line_1 - 1, draw_line_2 - 1
    .word draw_errors - 1, draw_map_part - 1, draw_drives - 1
    .word scr_machine - 1, draw_firmware - 1, draw_rbcp - 1
    .word draw_bad_frames - 1, draw_resets - 1
.assert * - part_table = 2 * PARTS, error, "part_table has an entry for each part"

.ifndef CONFIG_APPLE2
text_offsets:                   ; of each drive's text in drive_texts
    .repeat DRIVES_SHOWN, D
        .byte D * DRIVE_TEXT_SIZE
    .endrepeat
.endif

.define POWER_LIST 1, 10, 100, 1000, 10000
powers_lo:
    .lobytes POWER_LIST
powers_hi:
    .hibytes POWER_LIST
POWERS              = powers_hi - powers_lo
