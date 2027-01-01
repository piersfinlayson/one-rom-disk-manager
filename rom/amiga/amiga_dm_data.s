; amiga_dm_data.s — strings, tables and the bar's copper list
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; RAM data section, reached by absolute long address.

STR     MACRO
        DC.B    \1,0
        EVEN
        ENDM

        EVEN
str_empty:
        DC.B    0
        EVEN

; The tabs, in SCR_ order
tab_names:
        DC.L    str_home,str_drives,str_about
str_home:           STR "Home"
str_drives:         STR "Drives"
str_about:          STR "About"

; The state at the top right, in state_code's order, and its full, mid and
; faint shade in the bar
state_names:
        DC.L    str_not_connected,str_connected,str_error,str_suspended
bar_state_rgb:
        DC.W    $0999,$0777,$0444
        DC.W    $05D5,$04A4,$0262
        DC.W    $0F44,$0C33,$0722
        DC.W    $0FA4,$0B73,$0642
str_not_connected:  STR "Not connected"
str_connected:      STR "Connected"
str_error:          STR "Error"
str_suspended:      STR "Suspended"

; The status line
str_idle:           STR "Idle"
str_reading:        STR "Reading"
str_writing:        STR "Writing"
str_track:          STR " track "
str_side:           STR " side "
str_kbs:            STR " KB/s"
str_detect:         STR "Looking for drives"
str_opening:        STR "Opening the RBCP session"
str_lost:           STR "The device stopped answering"
str_resume_failed:  STR "Resume failed"

; The reasons a session fails to open, at start-up or on resume, in ERR_ order
err_msgs:
        DC.L    msg_not_found,msg_firmware
msg_not_found:      STR "One ROM not found"
msg_firmware:       STR "Incompatible One ROM firmware"

; The rest of a floppy drive's MODEL in the IDENTIFY response, after its name
str_fl_dd:          STR " 3.5in DD"
str_fl_hd:          STR " 3.5in HD"

; Drives
str_not_detected:   STR "Not detected"
str_no_lba:         STR "No LBA - unsupported"
str_no_disk:        STR "No disk"
str_protected:      STR " (write protected)"
str_dd_disk:        STR "DD disk"
str_hd_disk:        STR "HD disk"
str_kb:             STR " KB"
str_mb:             STR " MB"
str_gb:             STR " GB"
str_side0:          STR "Side 0"
str_side1:          STR "Side 1"
str_map:            STR "Floppy disk map:"
str_activity:       STR "Activity since reset:"
str_read:           STR "Read"
str_written:        STR "Written"
str_errors:         STR "Errors"

; ---------------------------------------------------------------------------
; Lines of text that don't change, for draw_texts.  $7F is the copyright
; sign in the body font.
; ---------------------------------------------------------------------------
TXT     MACRO                       ; x, y, band, pen, then the string
        DC.W    \1,\2
        DC.B    \3,\4
        ENDM

txt_footer:
        TXT     TEXT_X,FOOT_Y,TX_FOOT,PEN_DIM
        STR     "Space: Next screen"
        TXT     RIGHT_X,FOOT_Y,TX_FOOT|TX_RIGHT,PEN_DIM
        DC.B    $7F
        STR     " 2026 piers.rocks"
        DC.W    -1

txt_home:
        TXT     HOME_X,96,TX_BODY,PEN_DIM
        STR     "Disk Manager"
        TXT     HOME_X,120,TX_BODY,PEN_GOLD
        STR     "onerom.org/u/dm"
        DC.W    -1

    ifgt PROTO_MAJOR-9
    fail "the protocol version on About is one digit each"
    endc
    ifgt PROTO_MINOR-9
    fail "the protocol version on About is one digit each"
    endc

txt_about:
        TXT     TEXT_X,AB_HEAD1_Y,TX_SECT+0,PEN_TEXT
        STR     "Amiga:"
        TXT     TEXT_X,AB_ROW1_Y,TX_SECT+0,PEN_LABEL
        STR     "Model"
        TXT     TEXT_X,AB_ROW1_Y+AB_PITCH,TX_SECT+0,PEN_LABEL
        STR     "CPU"
        TXT     TEXT_X,AB_ROW1_Y+2*AB_PITCH,TX_SECT+0,PEN_LABEL
        STR     "Chipset"
        TXT     AB_COL2_X,AB_ROW1_Y,TX_SECT+0,PEN_LABEL
        STR     "Chip RAM"
        TXT     AB_COL2_X,AB_ROW1_Y+AB_PITCH,TX_SECT+0,PEN_LABEL
        STR     "Slow RAM"
        TXT     AB_COL2_X,AB_ROW1_Y+2*AB_PITCH,TX_SECT+0,PEN_LABEL
        STR     "Fast RAM"

        TXT     TEXT_X,AB_HEAD2_Y,TX_SECT+4,PEN_TEXT
        STR     "Versions:"
        TXT     TEXT_X,AB_ROW2_Y,TX_SECT+4,PEN_LABEL
        STR     "Disk Manager ROM"
        TXT     AB_VAL_X,AB_ROW2_Y,TX_SECT+4,PEN_TEXT
ab_version:
        APP_VERSION
        APP_COMMIT
ab_version_end:
        DC.B    0
        EVEN
        TXT     TEXT_X,AB_ROW2_Y+AB_PITCH,TX_SECT+4,PEN_LABEL
        STR     "Protocol"
        TXT     AB_VAL_X,AB_ROW2_Y+AB_PITCH,TX_SECT+4,PEN_TEXT
        DC.B    '0'+PROTO_MAJOR,'.','0'+PROTO_MINOR,0
        EVEN
        TXT     TEXT_X,AB_ROW2_Y+2*AB_PITCH,TX_SECT+4,PEN_LABEL
        STR     "One ROM firmware"
        TXT     TEXT_X,AB_ROW2_Y+3*AB_PITCH,TX_SECT+4,PEN_LABEL
        STR     "RBCP"

        TXT     TEXT_X,AB_HEAD3_Y,TX_SECT+8,PEN_TEXT
        STR     "Errors since reset:"
        TXT     TEXT_X,AB_ROW3_Y,TX_SECT+8,PEN_LABEL
        STR     "Bad frames"
        TXT     AB_COL2_X,AB_ROW3_Y,TX_SECT+8,PEN_LABEL
        STR     "RBCP resets"

        TXT     TEXT_X,AB_URL_Y,TX_SECT+12,PEN_GOLD
        STR     "https://onerom.org/u/dm"
        DC.W    -1

; Indexed by hw_detect's results
cpu_names:
        DC.L    str_68000,str_68010,str_68020,str_68030,str_68040,str_68060
str_68000:          STR "68000"
str_68010:          STR "68010"
str_68020:          STR "68020"
str_68030:          STR "68030"
str_68040:          STR "68040"
str_68060:          STR "68060"
model_names:
        DC.L    str_a500,str_a600,str_a1200,str_a3000,str_a4000
str_a500:           STR "A500/A2000"
str_a600:           STR "A600"
str_a1200:          STR "A1200"
str_a3000:          STR "A3000"
str_a4000:          STR "A4000"
chipset_names:
        DC.L    str_ocs,str_ecs,str_aga
str_ocs:            STR "OCS"
str_ecs:            STR "ECS"
str_aga:            STR "AGA"
str_pal:            STR " PAL"
str_ntsc:           STR " NTSC"
str_none:           STR "None"
str_mb_25:          STR ".25MB"
str_mb_5:           STR ".5"
str_mb_75:          STR ".75MB"

; The body font is 8 pixels a character.
    ifgt (ab_version_end-ab_version)*8-(SCREEN_PX-AB_VAL_X)
    fail "the version and commit are too long for the About page"
    endc

        EVEN
pow10:
        DC.L    1000000000,100000000,10000000,1000000,100000
        DC.L    10000,1000,100,10,1

; ---------------------------------------------------------------------------
; The bar's palette.  scr_init copies this over the end of the list
; screen_init made.  Down to BAR_SPLIT pens 6, 7, 8, 10, 11, 12 and 13 hold
; the bar's shades, and from there the body's.  scr_state writes the state's
; three into it.
; ---------------------------------------------------------------------------
COP_TAIL            EQU COPPER_BASE+(copper_template_end-copper_template)-4
COP_BAR_STATE       EQU COP_TAIL+(cop_bar_state-copper_bar)+2

        EVEN
copper_bar:
        DC.W    COP_COLOR00+12,$0C90    ; 6 gold, mid
        DC.W    COP_COLOR00+14,$0760    ; 7 gold, faint
        DC.W    COP_COLOR00+16,$0777    ; 8 grey, mid
        DC.W    COP_COLOR00+20,$0444    ; 10 grey, faint
cop_bar_state:
        DC.W    COP_COLOR00+22,$0999    ; 11 the state, full
        DC.W    COP_COLOR00+24,$0777    ; 12 mid
        DC.W    COP_COLOR00+26,$0444    ; 13 faint
        DC.W    (BAR_SPLIT<<8)|$07,$FFFE
        DC.W    COP_COLOR00+12,PEN06_RGB
        DC.W    COP_COLOR00+14,PEN07_RGB
        DC.W    COP_COLOR00+16,PEN08_RGB
        DC.W    COP_COLOR00+20,PEN10_RGB
        DC.W    COP_COLOR00+22,PEN11_RGB
        DC.W    COP_COLOR00+24,PEN12_RGB
        DC.W    COP_COLOR00+26,PEN13_RGB
        DC.W    $FFFF,$FFFE
copper_bar_end:
