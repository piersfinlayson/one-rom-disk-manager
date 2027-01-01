; amiga_dm_screen.s — the screen
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; RAM section.  Three screens, Home, Drives and About, under a bar with a tab
; for each and the state at the top right, and above a status line and a
; footer.  Left click, Space or cursor right goes to the next screen, cursor
; left to the one before.
;
; scr_redraw draws a screen whole.  What changes after that is kept as a line
; of text the screen holds a copy of, and a line is drawn again only when it
; differs from its copy.  scr_update does that between requests, at most
; REFRESH_DIV times a second.  act_begin does it for the status line and the
; drive lines as a command that reads or writes sectors starts, and map_mark
; for each floppy track.  The spinner beside the drive in use is a sprite the
; copper turns, and spin_place displays or removes it.

; ===========================================================================
; Start-up
; ===========================================================================

; ---------------------------------------------------------------------------
; scr_init — the images into chip RAM for the blitter, the bar's palette into
; the copper list, and the screen's state.
; Clobbers (saved/restored): D0-D3/A0-A2
; ---------------------------------------------------------------------------
scr_init:
        MOVEM.L D0-D3/A0-A2,-(SP)
        LEA     (LogoData).L,A0
        MOVEA.L #CHIP_LOGO,A1
        MOVE.W  #LOGO_BYTES/2-1,D0
.si_logo:
        MOVE.W  (A0)+,(A1)+
        DBF     D0,.si_logo

        ; The mask is a plane wide.  Each of its rows goes in four times, so it
        ; steps through memory as the logo does.
        LEA     (LogoMask).L,A0
        MOVEA.L #CHIP_LOGO_MASK,A1
        MOVE.W  #LOGO_HEIGHT-1,D2
.si_row:
        MOVEQ   #SCREEN_PLANES-1,D3
.si_plane:
        MOVEA.L A0,A2
        MOVE.W  #LOGO_ROW_BYTES/2-1,D0
.si_word:
        MOVE.W  (A2)+,(A1)+
        DBF     D0,.si_word
        DBF     D3,.si_plane
        MOVEA.L A2,A0
        DBF     D2,.si_row

        LEA     (AdmTitleData).L,A0
        MOVEA.L #CHIP_TITLE,A1
        MOVE.W  #ADM_TITLE_BYTES/2-1,D0
.si_title:
        MOVE.W  (A0)+,(A1)+
        DBF     D0,.si_title

        ; The bar's palette goes over the END of the list screen_init copied.
        ; It is copied from its end back, so the copper finds the END until
        ; the rest is in place.
        LEA     (copper_bar_end).L,A0
        MOVEA.L #COP_TAIL+(copper_bar_end-copper_bar),A1
        MOVE.W  #(copper_bar_end-copper_bar)/2-1,D0
.si_cop:
        MOVE.W  -(A0),-(A1)
        DBF     D0,.si_cop

        MOVE.B  #FL_NONE,DM_MAP_UNIT
        ST      DM_ACT_TRACK
        MOVE.W  #$FFFF,DM_RATE
        CLR.B   VAR_LMB_HELD
        CLR.B   VAR_RMB_HELD
        CLR.W   VAR_LMB_UP_CNT
        MOVEM.L (SP)+,D0-D3/A0-A2
        RTS

; ---------------------------------------------------------------------------
; spin_start — the spinner's sprite frames, the copper list that follows the
; main one in each field, the jump to it at the end of the main one, and
; sprite DMA.
;
; Each of the SPIN_TAILS lists waits for SPIN_WAIT_LINE, points sprite 0 at
; its frame and the other sprites at none, and points COP2LC at the next list,
; which the main list jumps to in the next field.
;
; The copper turns the spinner because an interrupt can't.  The 68000 reads an
; interrupt's vector number from the end of the ROM, which is the RBCP command
; page.
; Clobbers (saved/restored): D0-D3/A0-A2
; ---------------------------------------------------------------------------
spin_start:
        MOVEM.L D0-D3/A0-A2,-(SP)
        LEA     spin_frames(PC),A0
        LEA     (SPIN_SPRITES).W,A1
        MOVEQ   #SPIN_FRAMES-1,D1
.ss_frame:
        CLR.L   (A1)+                   ; not displayed until placed
        MOVEQ   #SPIN_H-1,D0
.ss_row:
        MOVE.B  (A0)+,(A1)+             ; colour 1 of the sprite's three
        CLR.B   (A1)+
        CLR.W   (A1)+
        DBF     D0,.ss_row
        CLR.L   (A1)+
        DBF     D1,.ss_frame
        CLR.L   (SPIN_NULL).W

        LEA     (SPIN_LIST).W,A1
        MOVEQ   #0,D2                   ; the list
.ss_list:
        MOVE.L  #(SPIN_WAIT_LINE<<24)|$01FFFE,(A1)+
        MOVEQ   #0,D0
        MOVE.W  D2,D0
        DIVU    #SPIN_FIELDS,D0
        MULU    #SPIN_SPRITE_LEN,D0
        ADD.L   #SPIN_SPRITES,D0        ; this list's frame
        MOVE.W  #COP_SPR0PTH,D1
        BSR     spin_move_ptr
        MOVEQ   #7-1,D3
.ss_null:
        MOVE.L  #SPIN_NULL,D0
        BSR     spin_move_ptr
        DBF     D3,.ss_null
        ADDQ.W  #1,D2
        MOVEQ   #0,D0
        CMPI.W  #SPIN_TAILS,D2
        BCC.S   .ss_next                ; the last goes back to the first
        MOVE.W  D2,D0
.ss_next:
        MULU    #SPIN_TAIL_LEN,D0
        ADD.L   #SPIN_LIST,D0
        MOVE.W  #COP_COP2LCH,D1
        BSR     spin_move_ptr
        MOVE.L  #$FFFFFFFE,(A1)+
        CMPI.W  #SPIN_TAILS,D2
        BCS.S   .ss_list

        MOVE.W  #PEN02_RGB,(COLOR17).L  ; gold
        MOVE.L  #SPIN_LIST,(COP2LCH).L
        ; The main list's END becomes the jump, with a new END after it first.
        MOVEA.L #COP_TAIL+(copper_bar_end-copper_bar)-4,A1
        MOVE.L  #$FFFFFFFE,4(A1)
        MOVE.L  #COP_COPJMP2<<16,(A1)
        ; Sprite DMA goes on once a list has run, which leaves every sprite
        ; pointer set.  A list that writes DMACON makes floppy writes fail in
        ; MAME.
        MOVEQ   #2-1,D1
.ss_field:
        BSR     beam_line
        CMPI.W  #SPIN_WAIT_LINE,D0
        BCC.S   .ss_field               ; until the field above the line
.ss_below:
        BSR     beam_line
        CMPI.W  #SPIN_WAIT_LINE+8,D0
        BCS.S   .ss_below               ; until a list has had time to run
        DBF     D1,.ss_field
        MOVE.W  #DMAF_SET|DMAF_SPRITE,(DMACON).L
        MOVEM.L (SP)+,D0-D3/A0-A2
        RTS

; ---------------------------------------------------------------------------
; spin_move_ptr — the two MOVEs that load a pointer register pair.
; Input : D0.L = the pointer, D1.W = the high word's register, A1 = the list
; Output: A1 past them, D1.W = the next pair's register
; Clobbers: D0
; ---------------------------------------------------------------------------
spin_move_ptr:
        MOVE.W  D1,(A1)+
        SWAP    D0
        MOVE.W  D0,(A1)+
        ADDQ.W  #2,D1
        MOVE.W  D1,(A1)+
        SWAP    D0
        MOVE.W  D0,(A1)+
        ADDQ.W  #2,D1
        RTS

; A line turning: upright, /, level and \.
spin_frames:
        DC.B    $18,$18,$18,$18,$18,$18,$18,$00
        DC.B    $06,$06,$0C,$18,$30,$60,$60,$00
        DC.B    $00,$00,$00,$7E,$7E,$00,$00,$00
        DC.B    $60,$60,$30,$18,$0C,$06,$06,$00

; ---------------------------------------------------------------------------
; spin_place — puts the spinner beside the drive in use while the Drives screen
; is displayed, and removes it otherwise.
; Clobbers (saved/restored): D0-D2/A0
; ---------------------------------------------------------------------------
spin_place:
        MOVEM.L D0-D2/A0,-(SP)
        MOVEQ   #0,D2                   ; SPR0POS and SPR0CTL, 0 = none
        TST.B   DM_ACTIVE
        BEQ.S   .spl_put
        CMPI.B  #SCR_DRIVES,DM_SCREEN
        BNE.S   .spl_put
        MOVEQ   #0,D1
        MOVE.B  DM_ACT_DRIVE,D1
        MULU    #DR_PITCH,D1
        ADDI.W  #SPIN_VSTART0+DR_Y,D1   ; VSTART, under 256
        MOVE.W  D1,D2
        LSL.W   #8,D2
        ORI.W   #(SPIN_HSTART0+SPIN_X)>>1,D2
        SWAP    D2
        ADDQ.W  #SPIN_H,D1              ; VSTOP
        LSL.W   #8,D1
        ORI.W   #(SPIN_HSTART0+SPIN_X)&1,D1
        MOVE.W  D1,D2
.spl_put:
        LEA     (SPIN_SPRITES).W,A0
        MOVEQ   #SPIN_FRAMES-1,D0
.spl_frame:
        MOVE.L  D2,(A0)
        LEA     SPIN_SPRITE_LEN(A0),A0
        DBF     D0,.spl_frame
        MOVEM.L (SP)+,D0-D2/A0
        RTS

; ===========================================================================
; Keeping the screen up to date
; ===========================================================================

; ---------------------------------------------------------------------------
; scr_keys — checks the keyboard and the mouse once, and draws the next or
; previous screen when its key is pressed.  It does nothing during start-up.
;
; The keyboard resends a code that isn't acknowledged within 143 ms and sends
; no other until it is, so every wait and long loop calls this.
; Clobbers (saved/restored): D0
; ---------------------------------------------------------------------------
scr_keys:
        MOVEM.L D0,-(SP)
        TST.B   DM_PHASE
        BNE.S   .sk_out
        BSR     amiga_getkey
        CMPI.B  #KEY_LMB,D0
        BEQ.S   .sk_next
        CMPI.B  #' ',D0
        BEQ.S   .sk_next
        CMPI.B  #KEY_RIGHT,D0
        BEQ.S   .sk_next
        CMPI.B  #KEY_LEFT,D0
        BNE.S   .sk_out
        SUBQ.B  #1,DM_SCREEN
        BPL.S   .sk_draw
        MOVE.B  #SCR_COUNT-1,DM_SCREEN
        BRA.S   .sk_draw
.sk_next:
        ADDQ.B  #1,DM_SCREEN
        CMPI.B  #SCR_COUNT,DM_SCREEN
        BCS.S   .sk_draw
        CLR.B   DM_SCREEN
.sk_draw:
        BSR     scr_redraw
.sk_out:
        MOVEM.L (SP)+,D0
        RTS

; ---------------------------------------------------------------------------
; scr_idle — while rx_frame waits for a request.  The status line goes back
; to Idle once QUIET_SECS pass without a READ or WRITE.
; Clobbers (saved/restored): D0
; ---------------------------------------------------------------------------
scr_idle:
        MOVEM.L D0,-(SP)
        TST.B   DM_ACTIVE
        BEQ.S   .sid_update
        MOVE.L  DM_ACT_AT,D0
        BSR     ticks_since
        CMP.L   DM_T_QUIET,D0
        BCS.S   .sid_update
        CLR.B   DM_ACTIVE
        BSR     scr_keys
        BSR     scr_refresh
        BRA.S   .sid_out
.sid_update:
        BSR     scr_update
.sid_out:
        MOVEM.L (SP)+,D0
        RTS

; ---------------------------------------------------------------------------
; scr_update — the keys, and the screen brought up to date when it was last
; brought up to date more than 1/REFRESH_DIV of a second ago.
; Clobbers (saved/restored): D0
; ---------------------------------------------------------------------------
scr_update:
        MOVEM.L D0,-(SP)
        BSR     scr_keys
        MOVE.L  DM_SCR_AT,D0
        BSR     ticks_since
        CMP.L   DM_T_REFRESH,D0
        BCS.S   .su_out
        BSR     scr_refresh
.su_out:
        MOVEM.L (SP)+,D0
        RTS

; ---------------------------------------------------------------------------
; scr_refresh — every part of the screen that can change, drawn where it has.
; Clobbers (saved/restored): D0
; ---------------------------------------------------------------------------
scr_refresh:
        MOVEM.L D0,-(SP)
        BSR     rate_take
        BSR     scr_state
        BSR     scr_status
        BSR     spin_place
        CMPI.B  #SCR_DRIVES,DM_SCREEN
        BNE.S   .sr_about
        BSR     scr_lines
        BSR     scr_map
        BSR     scr_totals
        BRA.S   .sr_done
.sr_about:
        CMPI.B  #SCR_ABOUT,DM_SCREEN
        BNE.S   .sr_done
        BSR     scr_about
.sr_done:
        BSR     tod_now
        MOVE.L  D0,DM_SCR_AT
        MOVEM.L (SP)+,D0
        RTS

; ---------------------------------------------------------------------------
; act_begin — a command that reads or writes sectors is about to run.  A
; VERIFY_TEST_PATTERN is displayed as a read, and a WRITE_TEST_PATTERN and a
; FORMAT_TRACK as a write.  For a floppy drive the track map is made ready.
; Input : D0.B = OP_READ or OP_WRITE, A2 = the drive's record
; Clobbers: nothing
; ---------------------------------------------------------------------------
act_begin:
        CMPI.B  #DRV_FLOPPY,DRV_STATE(A2)
        BNE.S   act_drive
        BSR     map_begin
        ; fall through

; ---------------------------------------------------------------------------
; act_drive — the status line and the spinner to the drive about to be used.
; The rate is measured from now if none was running.
; Input : D0.B = OP_READ or OP_WRITE, A2 = the drive's record
; Clobbers (saved/restored): D0
; ---------------------------------------------------------------------------
act_drive:
        MOVEM.L D0,-(SP)
        MOVE.B  D0,DM_ACT_OP
        MOVE.B  DRV_INDEX(A2),DM_ACT_DRIVE
        ST      DM_ACT_TRACK
        TST.B   DM_ACTIVE
        BNE.S   .ab_on
        MOVE.B  #1,DM_ACTIVE
        BSR     tod_now
        MOVE.L  D0,DM_RATE_T0
        MOVE.L  DM_SECT_READ,D0
        ADD.L   DM_SECT_WRITTEN,D0
        MOVE.L  D0,DM_RATE_BASE
        MOVE.W  #$FFFF,DM_RATE
.ab_on:
        BSR     scr_state
        BSR     scr_status
        CMPI.B  #SCR_DRIVES,DM_SCREEN
        BNE.S   .ab_out
        BSR     scr_lines
        BSR     spin_place
.ab_out:
        MOVEM.L (SP)+,D0
        RTS

; ---------------------------------------------------------------------------
; act_done — the command act_begin began has finished.
; Clobbers (saved/restored): D0
; ---------------------------------------------------------------------------
act_done:
        MOVEM.L D0,-(SP)
        BSR     tod_now
        MOVE.L  D0,DM_ACT_AT
        MOVEM.L (SP)+,D0
        RTS

; ---------------------------------------------------------------------------
; rate_take — DM_RATE, the sectors read and written since the rate was last
; measured, as tenths of a KB a second.  Measured when a second or more has
; passed.
;
; Tenths of a KB a second are sectors x 1280 / 256ths of a second.
; Clobbers (saved/restored): D0-D2
; ---------------------------------------------------------------------------
rate_take:
        TST.B   DM_ACTIVE
        BEQ.S   .rt_out
        MOVEM.L D0-D2,-(SP)
        MOVE.L  DM_RATE_T0,D0
        BSR     ticks_since
        CMP.L   DM_TICKS,D0
        BCS.S   .rt_done
        LSL.L   #8,D0
        DIVU    DM_TICKS+2,D0           ; 256ths of a second
        BVC.S   .rt_256
        MOVEQ   #0,D0
.rt_256:
        MOVE.W  D0,D2
        MOVE.L  DM_SECT_READ,D1
        ADD.L   DM_SECT_WRITTEN,D1
        MOVE.L  D1,D0
        SUB.L   DM_RATE_BASE,D1
        MOVE.L  D0,DM_RATE_BASE
        MOVE.W  #$FFFF,DM_RATE
        TST.W   D2
        BEQ.S   .rt_new                 ; over 256 seconds: no rate
        LSL.L   #8,D1
        MOVE.L  D1,D0
        LSL.L   #2,D1
        ADD.L   D0,D1                   ; x 1280
        DIVU    D2,D1
        BVS.S   .rt_new
        MOVE.W  D1,DM_RATE
.rt_new:
        BSR     tod_now
        MOVE.L  D0,DM_RATE_T0
.rt_done:
        MOVEM.L (SP)+,D0-D2
.rt_out:
        RTS

; ===========================================================================
; Drawing a whole screen
; ===========================================================================

; ---------------------------------------------------------------------------
; scr_redraw — the screen in DM_SCREEN, drawn whole.
; Clobbers (saved/restored): D0-D7/A0-A2
; ---------------------------------------------------------------------------
scr_redraw:
        MOVEM.L D0-D7/A0-A2,-(SP)
        BSR     spin_place              ; before the screen it was on goes
        BSR     screen_clear
        BSR     draw_tabs

        MOVEQ   #0,D1
        MOVE.W  #SCREEN_PX,D3
        MOVEQ   #1,D4
        MOVEQ   #PEN_RULE,D5
        MOVEQ   #RULE_TOP_Y,D2
        BSR     fill_rect
        MOVE.W  #RULE_STATUS_Y,D2
        BSR     y_foot
        BSR     fill_rect
        MOVE.W  #RULE_FOOT_Y,D2
        BSR     y_foot
        BSR     fill_rect
        LEA     (txt_footer).L,A0
        BSR     draw_texts

        MOVE.B  DM_SCREEN,D0
        BNE.S   .rd_drives
        MOVEA.L #CHIP_LOGO,A0
        MOVEA.L #CHIP_LOGO_MASK,A2
        MOVE.W  #LOGO_WIDTH_W,D0
        MOVE.W  #LOGO_HEIGHT,D1
        MOVEQ   #LOGO_X,D6
        MOVEQ   #LOGO_Y,D2
        BSR     y_body
        MOVE.W  D2,D7
        BSR     draw_object
        MOVEA.L #CHIP_TITLE,A0
        MOVE.W  #ADM_TITLE_WIDTH_W,D0
        MOVE.W  #ADM_TITLE_HEIGHT,D1
        MOVE.W  #HOME_X-HOME_TITLE_BLANK,D6
        MOVEQ   #HOME_TITLE_Y,D2
        BSR     y_body
        MOVE.W  D2,D7
        BSR     draw_object_solid
        BSR     blit_wait
        LEA     (txt_home).L,A0
        BSR     draw_texts
        BRA.S   .rd_dynamic

.rd_drives:
        CMPI.B  #SCR_DRIVES,D0
        BNE.S   .rd_about
        MOVEQ   #0,D1                   ; the rest of it changes
        MOVE.W  #RULE_STATUS_Y-TOT_RULE_UP,D2
        BSR     y_foot
        MOVE.W  #SCREEN_PX,D3
        MOVEQ   #1,D4
        MOVEQ   #PEN_RULE,D5
        BSR     fill_rect
        MOVE.W  #RULE_STATUS_Y-MAP_RULE_UP,D2
        BSR     y_foot
        BSR     fill_rect
        BRA.S   .rd_dynamic

.rd_about:
        MOVEQ   #0,D1
        MOVE.W  #SCREEN_PX,D3
        MOVEQ   #1,D4
        MOVEQ   #PEN_RULE,D5
        MOVEQ   #AB_RULE1_Y,D2
        MOVEQ   #1*4,D0                 ; a rule ends its section, so it moves
        BSR     y_sect_top              ; by the whole height of those above
        BSR     fill_rect
        MOVEQ   #AB_RULE2_Y,D2
        MOVEQ   #2*4,D0
        BSR     y_sect_top
        BSR     fill_rect
        MOVE.W  #AB_RULE3_Y,D2
        MOVEQ   #3*4,D0
        BSR     y_sect_top
        BSR     fill_rect
        LEA     (txt_about).L,A0
        BSR     draw_texts
        BSR     scr_amiga

.rd_dynamic:
        MOVE.B  #1,DM_FORCE
        MOVE.B  #1,DM_MAP_DIRTY
        BSR     scr_refresh
        CLR.B   DM_FORCE
        MOVEM.L (SP)+,D0-D7/A0-A2
        RTS

; ---------------------------------------------------------------------------
; draw_tabs — a tab for each screen, the current one gold and underlined.
; Clobbers (saved/restored): D0-D7/A0
; ---------------------------------------------------------------------------
draw_tabs:
        MOVEM.L D0-D7/A0,-(SP)
        MOVEQ   #TEXT_X,D1
        MOVEQ   #0,D7
.dt_tab:
        LEA     (tab_names).L,A0
        MOVE.W  D7,D0
        LSL.W   #2,D0
        MOVEA.L (A0,D0.W),A0
        MOVEQ   #TAB_Y,D2
        MOVEQ   #AA_GREY,D5
        CMP.B   DM_SCREEN,D7
        BNE.S   .dt_draw
        MOVEQ   #AA_GOLD,D5
.dt_draw:
        MOVE.W  D1,D6
        BSR     aa_print
        CMP.B   DM_SCREEN,D7
        BNE.S   .dt_next
        MOVE.W  D1,-(SP)
        MOVE.W  D1,D3
        SUB.W   D6,D3
        MOVE.W  D6,D1
        MOVEQ   #TAB_Y+TAB_UL_DY,D2
        MOVEQ   #TAB_UL_H,D4
        MOVEQ   #PEN_GOLD,D5
        BSR     fill_rect
        MOVE.W  (SP)+,D1
.dt_next:
        ADDI.W  #TAB_GAP,D1
        ADDQ.W  #1,D7
        CMPI.W  #SCR_COUNT,D7
        BCS.S   .dt_tab
        MOVEM.L (SP)+,D0-D7/A0
        RTS

; ---------------------------------------------------------------------------
; draw_texts — a list of lines of body text.  Each is x.W, y.W, a TX_ band
; byte, a pen byte, then the string, on an even address.  An x of -1 ends
; the list.
; Input : A0 = the list
; Clobbers (saved/restored): D0-D3/A0-A1
; ---------------------------------------------------------------------------
draw_texts:
        MOVEM.L D0-D3/A0-A1,-(SP)
        LEA     (font_body).L,A1
.dx_line:
        MOVE.W  (A0)+,D1
        BMI.S   .dx_out
        MOVE.W  (A0)+,D2
        MOVE.B  (A0)+,D0
        MOVEQ   #0,D3
        MOVE.B  (A0)+,D3
        BTST    #TXB_BODY,D0
        BEQ.S   .dx_foot
        BSR     y_body
.dx_foot:
        BTST    #TXB_FOOT,D0
        BEQ.S   .dx_sect
        BSR     y_foot
.dx_sect:
        BTST    #TXB_SECT,D0
        BEQ.S   .dx_align
        BSR     y_sect
.dx_align:
        BTST    #TXB_RIGHT,D0
        BEQ.S   .dx_print
        BSR     prop_width
        SUB.W   D0,D1
.dx_print:
        BSR     prop_print
.dx_skip:
        TST.B   (A0)+
        BNE.S   .dx_skip
        MOVE.L  A0,D0
        ADDQ.L  #1,D0
        ANDI.W  #$FFFE,D0
        MOVEA.L D0,A0
        BRA.S   .dx_line
.dx_out:
        MOVEM.L (SP)+,D0-D3/A0-A1
        RTS

; ===========================================================================
; The parts that change
; ===========================================================================

; ---------------------------------------------------------------------------
; scr_state — the state at the top right, the dot before it, and its three
; shades in the copper list.
; Clobbers (saved/restored): D0-D6/A0-A1
; ---------------------------------------------------------------------------
scr_state:
        MOVEM.L D0-D6/A0-A1,-(SP)
        BSR     state_code
        MOVE.W  D0,D6
        BSR     rec_clear
        MOVE.B  D6,(A1)
        LEA     (DM_SH_STATE).W,A1
        MOVEQ   #2,D0
        BSR     rec_take
        BEQ     .ss_out

        MOVE.W  #STATE_CLEAR_X,D1
        MOVEQ   #TAB_Y,D2
        MOVE.W  #SCREEN_PX-STATE_CLEAR_X,D3
        MOVEQ   #TAB_H,D4
        MOVEQ   #PEN_BG,D5
        BSR     fill_rect

        MOVE.W  D6,D0
        LSL.W   #2,D0
        LEA     (state_names).L,A0
        MOVEA.L (A0,D0.W),A0
        MOVEA.L (font_bar).L,A1         ; the three levels' widths are the same
        BSR     prop_width
        MOVE.W  #RIGHT_X,D1
        SUB.W   D0,D1
        MOVE.W  D1,D3
        MOVEQ   #TAB_Y,D2
        MOVEQ   #AA_STATE,D5
        BSR     aa_print

        MOVE.W  D3,D1
        SUBI.W  #DOT_DX,D1
        MOVEQ   #TAB_Y+DOT_DY,D2
        BSR     draw_dot

        MOVE.W  D6,D0
        MULU    #6,D0
        LEA     (bar_state_rgb).L,A0
        ADDA.W  D0,A0
        MOVEA.L #COP_BAR_STATE,A1
        MOVE.W  (A0)+,(A1)
        MOVE.W  (A0)+,4(A1)
        MOVE.W  (A0)+,8(A1)
.ss_out:
        MOVEM.L (SP)+,D0-D6/A0-A1
        RTS

; ---------------------------------------------------------------------------
; state_code — D0.W = 0 not connected, 1 connected, 2 error, 3 suspended.
; Clobbers: D0
; ---------------------------------------------------------------------------
state_code:
        MOVEQ   #2,D0
        TST.B   DM_ERR
        BNE.S   .sc_out
        TST.B   DM_LOST
        BNE.S   .sc_out
        MOVEQ   #3,D0
        TST.B   DM_SUSP
        BNE.S   .sc_out
        MOVEQ   #1,D0
        TST.B   DM_SESSION
        BNE.S   .sc_out
        MOVEQ   #0,D0
.sc_out:
        RTS

; ---------------------------------------------------------------------------
; draw_dot — the dot before the state, a square with its corners cut, in the
; state's full shade.
; Input : D1.W = x, D2.W = y
; Clobbers (saved/restored): D1-D5
; ---------------------------------------------------------------------------
draw_dot:
        MOVEM.L D1-D5,-(SP)
        MOVEQ   #PEN_OK,D5
        ADDQ.W  #1,D2
        MOVEQ   #DOT_SIZE,D3
        MOVEQ   #DOT_SIZE-2,D4
        BSR     fill_rect
        SUBQ.W  #1,D2
        ADDQ.W  #1,D1
        MOVEQ   #DOT_SIZE-2,D3
        MOVEQ   #DOT_SIZE,D4
        BSR     fill_rect
        MOVEM.L (SP)+,D1-D5
        RTS

; ---------------------------------------------------------------------------
; scr_status — the two lines of the status line.
;
; An error, the device not answering and start-up come first.  Then suspend
; mode, with the reason a resume failed, not connected, a READ or WRITE with
; its rate, or idle.
; Clobbers (saved/restored): D0-D4/A0-A2
; ---------------------------------------------------------------------------
scr_status:
        MOVEM.L D0-D4/A0-A2,-(SP)
        LEA     (str_empty).L,A2        ; the second line
        MOVEQ   #PEN_DIM,D4
        MOVEQ   #PEN_ERR,D3
        MOVEQ   #0,D0
        MOVE.B  DM_ERR,D0
        BEQ.S   .st_lost
        SUBQ.W  #1,D0
        LSL.W   #2,D0
        LEA     (err_msgs).L,A0
        MOVEA.L (A0,D0.W),A0
        BRA     .st_text
.st_lost:
        LEA     (str_lost).L,A0
        TST.B   DM_LOST
        BNE     .st_text
        TST.B   DM_SUSP
        BEQ.S   .st_phase
        MOVEQ   #0,D0
        MOVE.B  DM_SUSP_ERR,D0
        BEQ.S   .st_susp
        SUBQ.W  #1,D0
        LSL.W   #2,D0
        LEA     (err_msgs).L,A2
        MOVEA.L (A2,D0.W),A2
        LEA     (str_resume_failed).L,A0
        BRA     .st_text
.st_susp:
        MOVEQ   #PEN_DEV,D3
        LEA     (str_suspended).L,A0
        BRA     .st_text
.st_phase:
        MOVEQ   #PEN_TEXT,D3
        LEA     (str_detect).L,A0
        CMPI.B  #PHASE_DETECT,DM_PHASE
        BEQ     .st_text
        LEA     (str_opening).L,A0
        CMPI.B  #PHASE_OPENING,DM_PHASE
        BEQ     .st_text
        LEA     (str_not_connected).L,A0
        TST.B   DM_SESSION
        BEQ     .st_text
        TST.B   DM_ACTIVE
        BNE.S   .st_busy
        MOVEQ   #PEN_OK,D3
        LEA     (str_connected).L,A0
        LEA     (str_idle).L,A2
.st_text:
        BSR     rec_clear
        MOVE.B  D3,(A1)+
        BSR     str_cat
        BRA.S   .st_line1
.st_busy:
        BSR     act_text
        SUBA.L  A2,A2                   ; the second line is the rate
.st_line1:
        MOVEQ   #TEXT_X,D1
        MOVE.W  #STATUS1_Y,D2
        BSR     y_foot
        MOVE.W  #RIGHT_X-TEXT_X,D3
        LEA     (DM_SH_L1).W,A1
        BSR     field_at

        BSR     rec_clear
        MOVE.B  D4,(A1)+
        MOVE.L  A2,D0
        BEQ.S   .st_rate
        MOVEA.L A2,A0
        BSR     str_cat
        BRA.S   .st_line2
.st_rate:
        BSR     rate_text
.st_line2:
        MOVE.W  #STATUS2_Y,D2
        BSR     y_foot
        LEA     (DM_SH_L2).W,A1
        BSR     field_at
        MOVEM.L (SP)+,D0-D4/A0-A2
        RTS

; ---------------------------------------------------------------------------
; act_text — DM_REC = the READ or WRITE in progress: Reading or Writing, the
; drive, and for a floppy drive the track and side.
; Clobbers (saved/restored): D0/A0-A1
; ---------------------------------------------------------------------------
act_text:
        MOVEM.L D0/A0-A1,-(SP)
        BSR     rec_clear
        MOVE.B  #PEN_TEXT,(A1)+
        LEA     (str_reading).L,A0
        CMPI.B  #OP_READ,DM_ACT_OP
        BEQ.S   .at_op
        LEA     (str_writing).L,A0
.at_op:
        BSR     str_cat
        MOVE.B  #' ',(A1)+
        MOVE.B  DM_ACT_DRIVE,D0
        BSR     drv_name
        MOVEQ   #0,D0
        MOVE.B  DM_ACT_TRACK,D0
        CMPI.B  #$FF,D0
        BEQ.S   .at_out
        LEA     (str_track).L,A0
        BSR     str_cat
        MOVE.L  D0,-(SP)
        LSR.L   #1,D0                   ; the cylinder
        BSR     dec_cat
        LEA     (str_side).L,A0
        BSR     str_cat
        MOVE.L  (SP)+,D0
        ANDI.L  #1,D0
        BSR     dec_cat
.at_out:
        MOVEM.L (SP)+,D0/A0-A1
        RTS

; ---------------------------------------------------------------------------
; rate_text — DM_RATE onto A1 as 5.6 KB/s, or nothing until there is one.
; Output: A1 at the 0 after it
; Clobbers (saved/restored): D0/A0
; ---------------------------------------------------------------------------
rate_text:
        MOVEM.L D0/A0,-(SP)
        MOVEQ   #0,D0
        MOVE.W  DM_RATE,D0
        CMPI.W  #$FFFF,D0
        BEQ.S   .rx_out
        DIVU    #10,D0
        MOVE.L  D0,-(SP)
        ANDI.L  #$FFFF,D0
        BSR     dec_cat
        MOVE.B  #'.',(A1)+
        MOVE.L  (SP)+,D0
        SWAP    D0
        ANDI.L  #$FFFF,D0
        BSR     dec_cat
        LEA     (str_kbs).L,A0
        BSR     str_cat
.rx_out:
        MOVEM.L (SP)+,D0/A0
        RTS

; ---------------------------------------------------------------------------
; scr_lines — a line for each drive, in index order: its name, description and
; size.  Nothing is drawn while the drives are being looked for.
; Clobbers (saved/restored): D0/D7/A1
; ---------------------------------------------------------------------------
scr_lines:
        MOVEM.L D0/D7/A1,-(SP)
        CMPI.B  #PHASE_DETECT,DM_PHASE
        BEQ.S   .sl_out
        MOVEQ   #0,D7
.sl_line:
        BSR     line_rec
        LEA     (DM_SH_LINES).W,A1
        MOVE.W  D7,D0
        MULU    #LINE_LEN,D0
        ADDA.W  D0,A1
        MOVEQ   #LINE_LEN,D0
        BSR     rec_take
        BEQ.S   .sl_next
        BSR     line_draw
.sl_next:
        ADDQ.W  #1,D7
        CMPI.W  #IX_COUNT,D7
        BCS.S   .sl_line
.sl_out:
        MOVEM.L (SP)+,D0/D7/A1
        RTS

; ---------------------------------------------------------------------------
; line_rec — DM_REC = the line of drive index D7.W, laid out by the LR_ offsets.
; Clobbers (saved/restored): D0-D1/A0-A2
; ---------------------------------------------------------------------------
line_rec:
        MOVEM.L D0-D1/A0-A2,-(SP)
        BSR     rec_clear
        MOVE.W  D7,D1
        MOVE.L  A1,-(SP)
        LEA     LR_NAME(A1),A1
        MOVE.B  D1,D0
        BSR     drv_name
        MOVEA.L (SP)+,A1
        LEA     (DM_DRV0).W,A2
        MOVE.W  D1,D0
        MULU    #DRV_SIZE,D0
        ADDA.W  D0,A2
        CMPI.B  #IX_HD1,D1
        BHI.S   .lr_floppy

        MOVE.B  DRV_STATE(A2),D0
        CMPI.B  #DRV_SERVED,D0
        BEQ.S   .lr_model
        MOVE.B  #PEN_LABEL,LR_PEN(A1)
        LEA     (str_not_detected).L,A0
        CMPI.B  #DRV_NONE,D0
        BEQ.S   .lr_desc
        MOVE.B  #PEN_DEV,LR_PEN(A1)
        LEA     (str_no_lba).L,A0
        BRA.S   .lr_desc
.lr_model:
        MOVE.B  #PEN_TEXT,LR_PEN(A1)
        BSR     model_text
        LEA     (DM_TMP).W,A0
        BRA.S   .lr_sized

.lr_floppy:
        MOVE.B  #PEN_LABEL,LR_PEN(A1)
        LEA     (str_not_detected).L,A0
        CMPI.B  #DRV_FLOPPY,DRV_STATE(A2)
        BNE.S   .lr_desc
        LEA     (str_no_disk).L,A0
        TST.B   FL_DISK(A2)
        BEQ.S   .lr_desc
        MOVE.B  #PEN_TEXT,LR_PEN(A1)
        LEA     (str_dd_disk).L,A0
        MOVEQ   #0,D0
        MOVE.B  FL_SECTORS(A2),D0
        MULU    #FL_CYLS*FL_HEADS,D0
        TST.B   FL_SHIFT(A2)
        BEQ.S   .lr_floppy_size
        LEA     (str_hd_disk).L,A0
.lr_floppy_size:
        MOVE.L  A1,-(SP)
        LEA     LR_SIZE(A1),A1
        BRA.S   .lr_size
.lr_sized:
        MOVE.L  A1,-(SP)
        LEA     LR_SIZE(A1),A1
        MOVE.L  DRV_CAP(A2),D0
        TST.L   DRV_CAP_HI(A2)
        BEQ.S   .lr_size
        MOVEQ   #-1,D0                  ; past what size_cat counts
.lr_size:
        BSR     size_cat
        MOVEA.L (SP)+,A1
.lr_desc:
        LEA     LR_DESC(A1),A1
        BSR     str_cat
        CMPI.B  #IX_HD1,D1
        BLS.S   .lr_out
        TST.B   FL_DISK(A2)
        BEQ.S   .lr_out
        TST.B   FL_WP(A2)
        BEQ.S   .lr_out
        LEA     (str_protected).L,A0
        BSR     str_cat
.lr_out:
        MOVEM.L (SP)+,D0-D1/A0-A2
        RTS

; ---------------------------------------------------------------------------
; model_text — DM_TMP = the drive's model, from its IDENTIFY DEVICE data, in
; reading order, cut to DR_DESC_MAX characters and without trailing spaces.
; Input : A2 = the drive's record
; Clobbers (saved/restored): D1/A0-A1
; ---------------------------------------------------------------------------
model_text:
        MOVEM.L D1/A0-A1,-(SP)
        MOVEA.L DRV_ID(A2),A1
        LEA     ID_MODEL*2(A1),A1
        LEA     (DM_TMP).W,A0
        MOVEQ   #20-1,D1
        BSR     id_string
        LEA     (DM_TMP+DR_DESC_MAX).W,A0
        CLR.B   (A0)
.mt_trim:
        CMPA.W  #DM_TMP,A0
        BEQ.S   .mt_out
        CMPI.B  #' ',-(A0)
        BNE.S   .mt_out
        CLR.B   (A0)
        BRA.S   .mt_trim
.mt_out:
        MOVEM.L (SP)+,D1/A0-A1
        RTS

; ---------------------------------------------------------------------------
; line_draw — drive line D7.W from DM_REC.
; Clobbers (saved/restored): D0-D7/A0-A1
; ---------------------------------------------------------------------------
line_draw:
        MOVEM.L D0-D7/A0-A1,-(SP)
        MOVE.W  D7,D2
        MULU    #DR_PITCH,D2
        ADDI.W  #DR_Y,D2
        MOVE.W  D2,D6

        MOVEQ   #DR_LINE_X,D1
        SUBQ.W  #1,D2
        MOVE.W  #DR_LINE_W,D3
        MOVEQ   #TEXT_H+2,D4
        MOVEQ   #PEN_BG,D5
        BSR     fill_rect

        LEA     (font_body).L,A1
        MOVE.W  D6,D2
        LEA     (DM_REC+LR_NAME).W,A0
        MOVEQ   #DR_ID_X,D1
        MOVEQ   #PEN_GOLD,D3
        BSR     prop_print
        LEA     (DM_REC+LR_DESC).W,A0
        MOVEQ   #DR_DESC_X,D1
        MOVEQ   #0,D3
        MOVE.B  (DM_REC+LR_PEN).W,D3
        BSR     prop_print
        LEA     (DM_REC+LR_SIZE).W,A0
        BSR     prop_width
        MOVE.W  #RIGHT_X,D1
        SUB.W   D0,D1
        MOVEQ   #PEN_DIM,D3
        BSR     prop_print
        MOVEM.L (SP)+,D0-D7/A0-A1
        RTS

; ---------------------------------------------------------------------------
; map_top — D0.W = the y of the track map's first row.
; Clobbers: D0
; ---------------------------------------------------------------------------
map_top:
        MOVEM.L D2,-(SP)
        MOVE.W  #RULE_STATUS_Y-MAP_SIDE0_UP,D2
        BSR     y_foot
        MOVE.W  D2,D0
        MOVEM.L (SP)+,D2
        RTS

; ---------------------------------------------------------------------------
; scr_map — the track map's section drawn whole, when it is due to be: the
; heading, and with a drive to display its name, the sides and every track.
; Clobbers (saved/restored): D0-D5/A0-A1
; ---------------------------------------------------------------------------
scr_map:
        TST.B   DM_FORCE
        BNE.S   .sm_draw
        TST.B   DM_MAP_DIRTY
        BEQ     .sm_out
.sm_draw:
        MOVEM.L D0-D5/A0-A1,-(SP)
        CLR.B   DM_MAP_DIRTY
        MOVE.W  #RULE_STATUS_Y-MAP_HEAD_UP,D2
        BSR     y_foot
        MOVEQ   #0,D1
        MOVE.W  #SCREEN_PX,D3
        MOVEQ   #MAP_AREA_H,D4
        MOVEQ   #PEN_BG,D5
        BSR     fill_rect

        LEA     (font_body).L,A1
        LEA     (str_map).L,A0
        MOVEQ   #PEN_TEXT,D3
        MOVEQ   #TEXT_X,D1
        BSR     prop_print
        CMPI.B  #FL_NONE,DM_MAP_UNIT
        BEQ     .sm_done
        ADDI.W  #8,D1                   ; a space
        MOVE.W  D1,D4
        BSR     rec_clear
        MOVE.B  DM_MAP_UNIT,D0
        ADDQ.B  #IX_DF0,D0
        BSR     drv_name
        LEA     (font_body).L,A1
        LEA     (DM_REC).W,A0
        MOVE.W  D4,D1
        BSR     prop_print
        ADDI.W  #MAP_HEAD_UP-MAP_SIDE0_UP,D2
        MOVEQ   #PEN_LABEL,D3
        LEA     (str_side0).L,A0
        MOVEQ   #TEXT_X,D1
        BSR     prop_print
        ADDI.W  #MAP_SIDE_DY,D2
        LEA     (str_side1).L,A0
        MOVEQ   #TEXT_X,D1
        BSR     prop_print

        LEA     (DM_FL_MAP).W,A0
        MOVEQ   #0,D1
.sm_cell:
        MOVE.B  (A0,D1.W),D0
        BSR     map_cell
        ADDQ.W  #1,D1
        CMPI.W  #MAP_LEN,D1
        BCS.S   .sm_cell
.sm_done:
        MOVEM.L (SP)+,D0-D5/A0-A1
.sm_out:
        RTS

; ---------------------------------------------------------------------------
; map_cell — one track's cell.  Unused tracks are shaded by tens of
; cylinders, so the cylinders can be counted.
; Input : D0.B = MAP_ state, D1.W = the track's index, side 0's cylinders
;         then side 1's
; Clobbers (saved/restored): D0-D5
; ---------------------------------------------------------------------------
map_cell:
        MOVEM.L D0-D5,-(SP)
        MOVEQ   #0,D2
        MOVE.W  D1,D2
        DIVU    #FL_CYLS,D2             ; the side, and the cylinder above it
        MOVEQ   #PEN_DONE,D5
        CMPI.B  #MAP_DONE,D0
        BEQ.S   .mc_at
        MOVEQ   #PEN_CUR,D5
        CMPI.B  #MAP_CUR,D0
        BEQ.S   .mc_at
        MOVEQ   #PEN_ERR,D5
        CMPI.B  #MAP_ERR,D0
        BEQ.S   .mc_at
        MOVE.L  D2,D3
        CLR.W   D3
        SWAP    D3
        DIVU    #10,D3
        MOVEQ   #PEN_EMPTY0,D5
        BTST    #0,D3
        BEQ.S   .mc_at
        MOVEQ   #PEN_EMPTY1,D5
.mc_at:
        MOVE.L  D2,D1
        SWAP    D1
        MULU    #MAP_PITCH,D1
        ADDI.W  #MAP_X,D1
        MULU    #MAP_SIDE_DY,D2
        BSR     map_top
        ADD.W   D0,D2
        MOVEQ   #MAP_CELL_W,D3
        MOVEQ   #MAP_CELL_H,D4
        BSR     fill_rect
        MOVEM.L (SP)+,D0-D5
        RTS

; ---------------------------------------------------------------------------
; map_begin — the track map for a READ or WRITE of a floppy drive.  It starts
; empty when the drive or the operation differs from what it displays, or no
; drive has been in use for QUIET_SECS.  Called before DM_ACTIVE is set.
; Input : D0.B = OP_READ or OP_WRITE, A2 = the drive's record
; Clobbers (saved/restored): D1/A0
; ---------------------------------------------------------------------------
map_begin:
        MOVEM.L D1/A0,-(SP)
        MOVE.B  FL_UNIT(A2),D1
        TST.B   DM_ACTIVE
        BEQ.S   .mb_new
        CMP.B   DM_MAP_UNIT,D1
        BNE.S   .mb_new
        CMP.B   DM_MAP_OP,D0
        BEQ.S   .mb_out
.mb_new:
        MOVE.B  D1,DM_MAP_UNIT
        MOVE.B  D0,DM_MAP_OP
        MOVE.B  #1,DM_MAP_DIRTY
        LEA     (DM_FL_MAP).W,A0
        MOVEQ   #MAP_LEN/4-1,D1
.mb_long:
        CLR.L   (A0)+
        DBF     D1,.mb_long
.mb_out:
        MOVEM.L (SP)+,D1/A0
        RTS

; ---------------------------------------------------------------------------
; map_mark — a floppy track's state recorded in the map, and its cell drawn
; when the Drives screen is displayed.  MAP_CUR also sets the track the status
; line displays.
; Input : D0.B = MAP_ state, D3.B = the track, A2 = the drive's record
; Clobbers (saved/restored): D0-D2/A0
; ---------------------------------------------------------------------------
map_mark:
        MOVEM.L D0-D2/A0,-(SP)
        CMPI.B  #MAP_CUR,D0
        BNE.S   .mm_map
        MOVE.B  D3,DM_ACT_TRACK
        BSR     scr_status
.mm_map:
        MOVE.B  FL_UNIT(A2),D1
        CMP.B   DM_MAP_UNIT,D1
        BNE.S   .mm_out                 ; the disk was removed
        MOVEQ   #0,D2
        MOVE.B  D3,D2
        LSR.W   #1,D2                   ; the cylinder
        BTST    #0,D3
        BEQ.S   .mm_side0
        ADDI.W  #FL_CYLS,D2
.mm_side0:
        LEA     (DM_FL_MAP).W,A0
        MOVE.B  D0,(A0,D2.W)
        CMPI.B  #SCR_DRIVES,DM_SCREEN
        BNE.S   .mm_out
        TST.B   DM_MAP_DIRTY
        BEQ.S   .mm_cell
        BSR     scr_map
        BRA.S   .mm_out
.mm_cell:
        MOVE.W  D2,D1
        BSR     map_cell
.mm_out:
        MOVEM.L (SP)+,D0-D2/A0
        RTS

; ---------------------------------------------------------------------------
; map_hide — removes the track map from the screen when it is of the floppy
; drive at A2.  Called when that drive's disk is removed or inserted.
; Clobbers (saved/restored): D0
; ---------------------------------------------------------------------------
map_hide:
        MOVEM.L D0,-(SP)
        MOVE.B  FL_UNIT(A2),D0
        CMP.B   DM_MAP_UNIT,D0
        BNE.S   .mh_out
        MOVE.B  #FL_NONE,DM_MAP_UNIT
        MOVE.B  #1,DM_MAP_DIRTY
.mh_out:
        MOVEM.L (SP)+,D0
        RTS

; ---------------------------------------------------------------------------
; scr_totals — sectors read and written, as sizes, and the requests that
; failed, red when there are any, for all drives since the last reset.
; Clobbers (saved/restored): D0-D5/A0-A1
; ---------------------------------------------------------------------------
scr_totals:
        MOVEM.L D0-D5/A0-A1,-(SP)
        BSR     rec_clear
        LEA     TR_READ(A1),A1
        MOVE.L  DM_SECT_READ,D0
        BSR     size_cat
        LEA     (DM_REC+TR_WRITTEN).W,A1
        MOVE.L  DM_SECT_WRITTEN,D0
        BSR     size_cat
        LEA     (DM_REC+TR_ERRORS).W,A1
        MOVE.L  DM_FAILED,D0
        ADD.L   DM_DRIVE_ERRORS,D0
        BSR     dec_cat
        MOVE.B  #PEN_TEXT,(DM_REC+TR_PEN).W
        TST.L   D0
        BEQ.S   .tt_take
        MOVE.B  #PEN_ERR,(DM_REC+TR_PEN).W
.tt_take:
        LEA     (DM_SH_TOT).W,A1
        MOVEQ   #TOT_LEN,D0
        BSR     rec_take
        BEQ     .tt_out

        MOVE.W  #RULE_STATUS_Y-TOT_HEAD_UP,D2
        BSR     y_foot
        LEA     (font_body).L,A1
        MOVEQ   #PEN_TEXT,D3
        LEA     (str_activity).L,A0
        MOVEQ   #TEXT_X,D1
        BSR     prop_print
        ADDI.W  #TOT_HEAD_UP-TOT_UP,D2
        TST.B   DM_FORCE
        BEQ.S   .tt_labels
        MOVEQ   #0,D1
        MOVE.W  #SCREEN_PX,D3
        MOVEQ   #TEXT_H,D4
        MOVEQ   #PEN_BG,D5
        BSR     fill_rect
.tt_labels:
        MOVEQ   #PEN_LABEL,D3
        LEA     (str_read).L,A0
        MOVEQ   #TEXT_X,D1
        BSR     prop_print
        LEA     (str_written).L,A0
        MOVEQ   #TOT_LABEL2_X,D1
        BSR     prop_print
        LEA     (str_errors).L,A0
        MOVE.W  #TOT_LABEL3_X,D1
        BSR     prop_print
        ; Each value is drawn over the last one, so the line never blanks.
        MOVEQ   #PEN_TEXT,D3
        MOVEQ   #PEN_BG,D4
        LEA     (DM_REC+TR_READ).W,A0
        MOVEQ   #TOT_VAL1_X,D1
        MOVEQ   #TOT_LABEL2_X,D5
        BSR     prop_opaque
        LEA     (DM_REC+TR_WRITTEN).W,A0
        MOVE.W  #TOT_VAL2_X,D1
        MOVE.W  #TOT_LABEL3_X,D5
        BSR     prop_opaque
        MOVE.B  (DM_REC+TR_PEN).W,D3
        LEA     (DM_REC+TR_ERRORS).W,A0
        MOVE.W  #TOT_VAL3_X,D1
        MOVE.W  #SCREEN_PX,D5
        BSR     prop_opaque
.tt_out:
        MOVEM.L (SP)+,D0-D5/A0-A1
        RTS

; ---------------------------------------------------------------------------
; scr_amiga — the Amiga's values on About, which don't change.
; Clobbers (saved/restored): D0-D3/A0-A1
; ---------------------------------------------------------------------------
scr_amiga:
        MOVEM.L D0-D3/A0-A1,-(SP)

        BSR     rec_clear
        MOVEQ   #0,D0
        MOVE.B  DM_HW_MODEL,D0
        LSL.W   #2,D0
        LEA     (model_names).L,A0
        MOVEA.L (A0,D0.W),A0
        BSR     str_cat
        MOVE.W  #AB_AMIGA_X,D1
        MOVEQ   #AB_ROW1_Y,D2
        BSR     amiga_print

        BSR     rec_clear
        MOVEQ   #0,D0
        MOVE.B  DM_HW_CPU,D0
        LSL.W   #2,D0
        LEA     (cpu_names).L,A0
        MOVEA.L (A0,D0.W),A0
        BSR     str_cat
        MOVEQ   #AB_ROW1_Y+AB_PITCH,D2
        BSR     amiga_print

        BSR     rec_clear
        MOVEQ   #0,D0
        MOVE.B  DM_HW_CHIPSET,D0
        LSL.W   #2,D0
        LEA     (chipset_names).L,A0
        MOVEA.L (A0,D0.W),A0
        BSR     str_cat
        LEA     (str_ntsc).L,A0
        TST.B   VAR_IS_PAL
        BEQ.S   .am_video
        LEA     (str_pal).L,A0
.am_video:
        BSR     str_cat
        MOVEQ   #AB_ROW1_Y+2*AB_PITCH,D2
        BSR     amiga_print

        MOVE.W  #AB_COL2_VAL_X,D1
        BSR     rec_clear
        MOVEQ   #0,D0
        MOVE.W  DM_HW_CHIP,D0
        BSR     ram_cat
        MOVEQ   #AB_ROW1_Y,D2
        BSR     amiga_print
        BSR     rec_clear
        MOVEQ   #0,D0
        MOVE.W  DM_HW_SLOW,D0
        BSR     ram_cat
        MOVEQ   #AB_ROW1_Y+AB_PITCH,D2
        BSR     amiga_print
        BSR     rec_clear
        MOVE.L  DM_HW_FAST,D0
        BSR     ram_cat
        MOVEQ   #AB_ROW1_Y+2*AB_PITCH,D2
        BSR     amiga_print
        MOVEM.L (SP)+,D0-D3/A0-A1
        RTS

; ---------------------------------------------------------------------------
; amiga_print — the string in DM_REC, a value in the Amiga section.
; Input : D1.W = x, D2.W = y on NTSC
; Clobbers (saved/restored): D0-D3/A0-A1
; ---------------------------------------------------------------------------
amiga_print:
        MOVEM.L D0-D3/A0-A1,-(SP)
        MOVEQ   #0,D0                   ; the first section
        BSR     y_sect
        LEA     (DM_REC).W,A0
        LEA     (font_body).L,A1
        MOVEQ   #PEN_TEXT,D3
        BSR     prop_print
        MOVEM.L (SP)+,D0-D3/A0-A1
        RTS

; ---------------------------------------------------------------------------
; ram_cat — a size of RAM onto A1.  Under 1 MB is in KB.  A whole or half
; number of MB has a space before MB.  A quarter has none, so that it fits
; the column.  Any other size is in KB.
; Input : D0.L = KB
; Output: A1 at the 0 after it
; Clobbers (saved/restored): D0-D1/A0
; ---------------------------------------------------------------------------
ram_cat:
        MOVEM.L D0-D1/A0,-(SP)
        TST.L   D0
        BNE.S   .rm_some
        LEA     (str_none).L,A0
        BSR     str_cat
        BRA.S   .rm_out
.rm_some:
        CMPI.L  #1024,D0
        BCS.S   .rm_kb
        MOVE.W  D0,D1
        ANDI.W  #255,D1                 ; not a number of quarters
        BNE.S   .rm_kb
        MOVE.W  D0,D1
        ANDI.W  #1023,D1
        LSR.L   #8,D0
        LSR.L   #2,D0
        BSR     dec_cat
        LEA     (str_mb).L,A0
        TST.W   D1
        BEQ.S   .rm_unit
        LEA     (str_mb_25).L,A0
        CMPI.W  #256,D1
        BEQ.S   .rm_unit
        LEA     (str_mb_75).L,A0
        CMPI.W  #768,D1
        BEQ.S   .rm_unit
        LEA     (str_mb_5).L,A0
        BSR     str_cat
        LEA     (str_mb).L,A0
.rm_unit:
        BSR     str_cat
        BRA.S   .rm_out
.rm_kb:
        BSR     dec_cat
        LEA     (str_kb).L,A0
        BSR     str_cat
.rm_out:
        MOVEM.L (SP)+,D0-D1/A0
        RTS

; ---------------------------------------------------------------------------
; scr_about — the two versions the device reports, and the two error counts.
; Clobbers (saved/restored): D0-D3/A0-A1
; ---------------------------------------------------------------------------
scr_about:
        MOVEM.L D0-D3/A0-A1,-(SP)
        BSR     rec_clear
        MOVE.B  #PEN_TEXT,(A1)+
        LEA     (DM_DEV_VER).W,A0
        CMPI.B  #'v',(A0)               ; About displays versions without a v
        BNE.S   .sa_ver
        MOVE.B  1(A0),D1
        SUBI.B  #'0',D1
        CMPI.B  #9,D1
        BHI.S   .sa_ver
        ADDQ.L  #1,A0
.sa_ver:
        BSR     str_cat
        MOVE.W  #AB_VAL_X,D1
        MOVEQ   #AB_ROW2_Y+2*AB_PITCH,D2
        MOVEQ   #1*4,D0
        BSR     y_sect
        MOVE.W  #SCREEN_PX-AB_VAL_X,D3
        LEA     (DM_SH_FW).W,A1
        BSR     field_at
        BSR     rec_clear
        MOVE.B  #PEN_TEXT,(A1)+
        LEA     (DM_PROTO).W,A0
        BSR     str_cat
        MOVEQ   #AB_ROW2_Y+3*AB_PITCH,D2
        MOVEQ   #1*4,D0
        BSR     y_sect
        LEA     (DM_SH_RBCP).W,A1
        BSR     field_at

        BSR     rec_clear
        MOVE.B  #PEN_TEXT,(A1)+
        MOVE.L  DM_BAD_FRAMES,D0
        BSR     dec_cat
        MOVE.W  #AB_ERR1_X,D1
        MOVEQ   #AB_ROW3_Y,D2
        MOVEQ   #2*4,D0
        BSR     y_sect
        MOVE.W  #AB_COL2_X-AB_ERR1_X,D3
        LEA     (DM_SH_ERRS).W,A1
        BSR     field_at
        BSR     rec_clear
        MOVE.B  #PEN_TEXT,(A1)+
        MOVE.L  DM_RESETS,D0
        BSR     dec_cat
        MOVE.W  #AB_ERR2_X,D1
        MOVEQ   #AB_ROW3_Y,D2
        MOVEQ   #2*4,D0
        BSR     y_sect
        MOVE.W  #SCREEN_PX-AB_ERR2_X,D3
        LEA     (DM_SH_RSTS).W,A1
        BSR     field_at
        MOVEM.L (SP)+,D0-D3/A0-A1
        RTS

; ===========================================================================
; Lines of text and their copies
; ===========================================================================

; ---------------------------------------------------------------------------
; rec_clear — DM_REC to zeros.
; Output: A1 = DM_REC
; Clobbers (saved/restored): D0
; ---------------------------------------------------------------------------
rec_clear:
        MOVEM.L D0,-(SP)
        LEA     (DM_REC).W,A1
        MOVEQ   #64/4-1,D0
.rc_long:
        CLR.L   (A1)+
        DBF     D0,.rc_long
        LEA     (DM_REC).W,A1
        MOVEM.L (SP)+,D0
        RTS

; ---------------------------------------------------------------------------
; rec_take — whether DM_REC differs from the screen's copy at A1, which then
; becomes DM_REC.  With DM_FORCE set it always differs.
; Input : A1 = the copy, D0.W = bytes
; Output: Z clear when it differed
; Clobbers (saved/restored): D0-D1/A0-A1
; ---------------------------------------------------------------------------
rec_take:
        MOVEM.L D0-D1/A0-A1,-(SP)
        LEA     (DM_REC).W,A0
        SUBQ.W  #1,D0
        MOVE.W  D0,D1
        TST.B   DM_FORCE
        BNE.S   .rt_copy
.rt_cmp:
        CMPM.B  (A0)+,(A1)+
        DBNE    D1,.rt_cmp
        BEQ.S   .rt_same
        MOVEM.L (SP),D0-D1/A0-A1
        LEA     (DM_REC).W,A0
        SUBQ.W  #1,D0
.rt_copy:
        MOVE.B  (A0)+,(A1)+
        DBF     D0,.rt_copy
        ANDI.B  #$FB,CCR                ; Z clear
.rt_same:
        MOVEM.L (SP)+,D0-D1/A0-A1
        RTS

; ---------------------------------------------------------------------------
; field_at — DM_REC as a line of body text, its first byte the pen, drawn
; where it differs from the screen's copy.
; Input : A1 = the copy, D1.W = x, D2.W = y, D3.W = the width available
; Clobbers (saved/restored): D0-D5/A0-A1
; ---------------------------------------------------------------------------
field_at:
        MOVEM.L D0-D5/A0-A1,-(SP)
        MOVEQ   #REC_LEN,D0
        BSR     rec_take
        BEQ.S   .fa_out
        MOVE.W  D1,D5
        ADD.W   D3,D5
        MOVEQ   #PEN_BG,D4
        LEA     (DM_REC+1).W,A0
        MOVEQ   #0,D3
        MOVE.B  (DM_REC).W,D3
        LEA     (font_body).L,A1
        BSR     prop_opaque
.fa_out:
        MOVEM.L (SP)+,D0-D5/A0-A1
        RTS

; ---------------------------------------------------------------------------
; str_cat — the string at A0 onto A1.
; Output: A1 at the 0 copied
; Clobbers: A0
; ---------------------------------------------------------------------------
str_cat:
        MOVE.B  (A0)+,(A1)+
        BNE.S   str_cat
        SUBQ.L  #1,A1
        RTS

; ---------------------------------------------------------------------------
; drv_name — HD0, HD1 or DF0 to DF3 for the drive index in D0.B, onto A1.
; Output: A1 at the 0 after it
; Clobbers (saved/restored): D0
; ---------------------------------------------------------------------------
drv_name:
        MOVEM.L D0,-(SP)
        CMPI.B  #IX_HD1,D0
        BHI.S   .dn_floppy
        MOVE.B  #'H',(A1)+
        MOVE.B  #'D',(A1)+
        BRA.S   .dn_num
.dn_floppy:
        MOVE.B  #'D',(A1)+
        MOVE.B  #'F',(A1)+
        SUBQ.B  #IX_DF0,D0
.dn_num:
        ADDI.B  #'0',D0
        MOVE.B  D0,(A1)+
        CLR.B   (A1)
        MOVEM.L (SP)+,D0
        RTS

; ---------------------------------------------------------------------------
; dec_cat — D0.L in decimal onto A1, without leading zeros.
; Output: A1 at the 0 after it
; Clobbers (saved/restored): D0-D4/A0
; ---------------------------------------------------------------------------
dec_cat:
        MOVEM.L D0-D4/A0,-(SP)
        LEA     (pow10).L,A0
        MOVEQ   #9,D3
        MOVEQ   #0,D4                   ; set at the first digit written
.dc_digit:
        MOVE.L  (A0)+,D1
        MOVEQ   #'0',D2
.dc_sub:
        CMP.L   D1,D0
        BCS.S   .dc_got
        SUB.L   D1,D0
        ADDQ.B  #1,D2
        BRA.S   .dc_sub
.dc_got:
        TST.B   D4
        BNE.S   .dc_put
        CMPI.B  #'0',D2
        BNE.S   .dc_first
        TST.W   D3
        BNE.S   .dc_skip                ; the last digit always goes
.dc_first:
        ST      D4
.dc_put:
        MOVE.B  D2,(A1)+
.dc_skip:
        DBF     D3,.dc_digit
        CLR.B   (A1)
        MOVEM.L (SP)+,D0-D4/A0
        RTS

; ---------------------------------------------------------------------------
; size_cat — D0.L sectors onto A1 as a size: 0, then KB up to 1023, then MB
; and GB with a tenth below 100.  KB, MB and GB are of 2^10, 2^20 and 2^30
; bytes.  Half a KB counts as a whole one, and the rest is rounded down.
; Output: A1 at the 0 after it
; Clobbers (saved/restored): D0-D2/A0
; ---------------------------------------------------------------------------
size_cat:
        MOVEM.L D0-D2/A0,-(SP)
        TST.L   D0
        BNE.S   .zc_some
        BSR     dec_cat
        BRA.S   .zc_out
.zc_some:
        LSR.L   #1,D0
        BCC.S   .zc_kb
        ADDQ.L  #1,D0                   ; half a KB counts as one
.zc_kb:
        CMPI.L  #1024,D0
        BCC.S   .zc_big
        BSR     dec_cat
        LEA     (str_kb).L,A0
        BRA.S   .zc_unit
.zc_big:
        LEA     (str_mb).L,A0
        CMPI.L  #1024*1024,D0
        BCS.S   .zc_frac
        MOVEQ   #10,D1
        LSR.L   D1,D0                   ; MB
        LEA     (str_gb).L,A0
.zc_frac:
        MOVEQ   #10,D2
        MOVE.L  D0,D1
        LSR.L   D2,D0
        BSR     dec_cat
        CMPI.L  #100,D0
        BCC.S   .zc_unit
        MOVE.B  #'.',(A1)+
        ANDI.L  #1023,D1
        MULU    #10,D1
        LSR.L   D2,D1
        MOVE.L  D1,D0
        BSR     dec_cat
.zc_unit:
        BSR     str_cat
.zc_out:
        MOVEM.L (SP)+,D0-D2/A0
        RTS

; ---------------------------------------------------------------------------
; y_body, y_foot — D2.W moved down by the PAL offset of the body, or of the
; status line and footer.
; Clobbers: nothing
; ---------------------------------------------------------------------------
y_body:
        TST.B   VAR_IS_PAL
        BEQ.S   .yb_out
        ADDI.W  #PAL_BODY_PX,D2
.yb_out:
        RTS

y_foot:
        TST.B   VAR_IS_PAL
        BEQ.S   .yf_out
        ADDI.W  #PAL_FOOT_PX,D2
.yf_out:
        RTS

; ---------------------------------------------------------------------------
; y_sect, y_sect_top — D2.W moved down on PAL for About section D0.B / 4.
; y_sect is for the section's text and y_sect_top for the rule above it.
; Clobbers: nothing
; ---------------------------------------------------------------------------
y_sect:
        BSR     y_sect_top
        TST.B   VAR_IS_PAL
        BEQ.S   .ys_out
        ADDQ.W  #AB_PAL_TOP,D2
.ys_out:
        RTS

y_sect_top:
        TST.B   VAR_IS_PAL
        BEQ.S   .yt_out
        MOVEM.L D0,-(SP)
        ANDI.W  #$000C,D0
        LSR.W   #2,D0
        MULU    #AB_PAL_PX,D0
        ADD.W   D0,D2
        MOVEM.L (SP)+,D0
.yt_out:
        RTS

; ===========================================================================
; Drawing primitives
; ===========================================================================

; ---------------------------------------------------------------------------
; fill_rect — a rectangle in one pen.
; Input : D1.W = x, D2.W = y, D3.W = width, D4.W = height, D5.W = pen
; Clobbers (saved/restored): D0-D7/A0-A2
; ---------------------------------------------------------------------------
fill_rect:
        MOVEM.L D0-D7/A0-A2,-(SP)
        TST.W   D3
        BLE     .fr_out
        TST.W   D4
        BLE     .fr_out
        MOVE.W  D1,D0
        ADD.W   D3,D0
        SUBQ.W  #1,D0                   ; the last column
        MOVEQ   #-1,D6
        MOVE.W  D1,D7
        ANDI.W  #15,D7
        LSR.W   D7,D6                   ; the first word's mask
        MOVEQ   #-1,D7
        MOVE.W  D0,D3
        NOT.W   D3
        ANDI.W  #15,D3
        LSL.W   D3,D7                   ; the last word's
        LSR.W   #4,D0
        MOVEQ   #0,D3
        MOVE.W  D1,D3
        LSR.W   #4,D3
        SUB.W   D3,D0                   ; words, less one
        BNE.S   .fr_wide
        AND.W   D7,D6                   ; one word, both edges in it
.fr_wide:
        ADD.W   D3,D3
        MOVEQ   #0,D1
        MOVE.W  D2,D1
        MULU    #SCREEN_ROW_BYTES,D1
        ADD.L   D3,D1
        MOVEA.L VAR_DRAW_BASE,A0
        ADDA.L  D1,A0
        SUBQ.W  #1,D4
.fr_row:
        MOVEA.L A0,A1
        MOVEQ   #0,D1                   ; the plane
.fr_plane:
        MOVEA.L A1,A2
        BTST    D1,D5
        BEQ.S   .fr_clear
        TST.W   D0
        BNE.S   .fs_wide
        OR.W    D6,(A2)
        BRA.S   .fr_next
.fs_wide:
        OR.W    D6,(A2)+
        MOVE.W  D0,D2
        SUBQ.W  #2,D2
        BMI.S   .fs_last
.fs_mid:
        MOVE.W  #$FFFF,(A2)+
        DBF     D2,.fs_mid
.fs_last:
        OR.W    D7,(A2)
        BRA.S   .fr_next
.fr_clear:
        MOVE.W  D6,D3
        NOT.W   D3
        TST.W   D0
        BNE.S   .fc_wide
        AND.W   D3,(A2)
        BRA.S   .fr_next
.fc_wide:
        AND.W   D3,(A2)+
        MOVE.W  D0,D2
        SUBQ.W  #2,D2
        BMI.S   .fc_last
.fc_mid:
        CLR.W   (A2)+
        DBF     D2,.fc_mid
.fc_last:
        MOVE.W  D7,D3
        NOT.W   D3
        AND.W   D3,(A2)
.fr_next:
        LEA     SCREEN_BPL_W(A1),A1
        ADDQ.W  #1,D1
        CMPI.W  #SCREEN_PLANES,D1
        BCS.S   .fr_plane
        LEA     SCREEN_ROW_BYTES(A0),A0
        DBF     D4,.fr_row
.fr_out:
        MOVEM.L (SP)+,D0-D7/A0-A2
        RTS

; ---------------------------------------------------------------------------
; prop_width — D0.W = the width of the string at A0 in the font at A1.
; Clobbers: D0
; ---------------------------------------------------------------------------
prop_width:
        MOVEM.L D1/A0,-(SP)
        MOVEQ   #0,D0
.pw_char:
        MOVEQ   #0,D1
        MOVE.B  (A0)+,D1
        BEQ.S   .pw_out
        BSR     glyph_index
        MOVE.B  4(A1,D1.W),D1
        ADD.W   D1,D0
        BRA.S   .pw_char
.pw_out:
        MOVEM.L (SP)+,D1/A0
        RTS

; ---------------------------------------------------------------------------
; glyph_index — D1.W = a character's glyph in a font, from the character in
; D1.W.  A character the font has none for is drawn as a question mark.
; Clobbers: nothing beyond D1
; ---------------------------------------------------------------------------
glyph_index:
        SUBI.W  #32,D1
        CMPI.W  #96,D1
        BCS.S   .gi_out
        MOVEQ   #'?'-32,D1
.gi_out:
        RTS

; ---------------------------------------------------------------------------
; prop_print — the string at A0 in the font at A1, at any pixel.  Only the
; glyphs' pixels are written, and not the background.  A string reaching the
; right edge stops there.
;
; A font is H.W rows, XOFF.W columns of blank left of each glyph, 96 advance
; bytes, then H longs a glyph with the leftmost pixel in bit 31.  A row is
; written across three words of each plane.
;
; Input : D1.W = x, D2.W = y of the font's top row, D3.W = pen
; Output: D1.W = x past the last glyph
; Clobbers (saved/restored): D0/D2-D7/A0/A2-A3
; ---------------------------------------------------------------------------
prop_print:
        MOVEM.L D0/D2-D7/A0/A2-A3,-(SP)
.pp_char:
        MOVEQ   #0,D0
        MOVE.B  (A0)+,D0
        BEQ     .pp_out
        CMPI.W  #SCREEN_PX,D1
        BCC     .pp_out
        EXG     D0,D1
        BSR     glyph_index
        EXG     D0,D1
        MOVE.W  (A1),D5                 ; rows
        MOVE.W  D0,D6
        MULU    D5,D6
        LSL.L   #2,D6
        LEA     100(A1),A2
        ADDA.L  D6,A2                   ; the glyph's first row
        MOVEQ   #0,D4
        MOVE.B  4(A1,D0.W),D4           ; advance

        ; the word with the glyph's left edge, and the shift into it
        MOVE.W  D1,D6
        SUB.W   2(A1),D6
        MOVE.W  D6,D7
        ANDI.W  #15,D7
        ASR.W   #4,D6
        ADD.W   D6,D6
        MOVEQ   #0,D0
        MOVE.W  D2,D0
        MULU    #SCREEN_ROW_BYTES,D0
        EXT.L   D6
        ADD.L   D6,D0
        MOVEA.L VAR_DRAW_BASE,A3
        ADDA.L  D0,A3
        MOVE.W  D2,-(SP)
        SUBQ.W  #1,D5
.pp_row:
        MOVE.L  (A2)+,D0
        BEQ.S   .pp_next
        MOVE.L  D0,D6
        LSR.L   D7,D0                   ; the first two words
        MOVEQ   #16,D2
        SUB.W   D7,D2
        LSL.L   D2,D6                   ; the third, in the low word
        MOVEM.L D1/D5/A3,-(SP)
        MOVEQ   #0,D5                   ; the plane
.pp_plane:
        BTST    D5,D3
        BEQ.S   .pp_clr
        OR.L    D0,(A3)
        OR.W    D6,4(A3)
        BRA.S   .pp_pl_next
.pp_clr:
        MOVE.L  D0,D1
        NOT.L   D1
        AND.L   D1,(A3)
        MOVE.W  D6,D1
        NOT.W   D1
        AND.W   D1,4(A3)
.pp_pl_next:
        ADDA.W  #SCREEN_BPL_W,A3
        ADDQ.W  #1,D5
        CMPI.W  #SCREEN_PLANES,D5
        BCS.S   .pp_plane
        MOVEM.L (SP)+,D1/D5/A3
.pp_next:
        ADDA.W  #SCREEN_ROW_BYTES,A3
        DBF     D5,.pp_row
        MOVE.W  (SP)+,D2
        ADD.W   D4,D1
        BRA     .pp_char
.pp_out:
        MOVEM.L (SP)+,D0/D2-D7/A0/A2-A3
        RTS

; ---------------------------------------------------------------------------
; prop_opaque — the string at A0 in the body font at A1, each pixel of each
; glyph's cell written once, in the pen or the background, then the
; background on to the right edge.  Text redrawn this way doesn't blank between
; the old and the new.
;
; The body font has no blank columns to the left and its glyphs fit their
; 8-pixel advance, so a row of a cell is within one long of each plane.
;
; Input : A0 = string, A1 = font, D1.W = x, D2.W = y, D3.W = pen,
;         D4.W = background pen, D5.W = right edge
; Output: D1.W = x past the last glyph
; Clobbers (saved/restored): D0/D2-D7/A0/A2-A4/A6
; ---------------------------------------------------------------------------
PO_CELL     EQU -4                      ; the cell's mask, shifted into place
PO_KEEP     EQU -8                      ; the mask's inverse
PO_ADV      EQU -10
PO_EDGE     EQU -12
PO_Y        EQU -14
PO_BG       EQU -16

prop_opaque:
        MOVEM.L D0/D2-D7/A0/A2-A4/A6,-(SP)
        LINK    A6,#PO_BG
        MOVE.W  D5,PO_EDGE(A6)
        MOVE.W  D2,PO_Y(A6)
        MOVE.W  D4,PO_BG(A6)
.po_char:
        MOVEQ   #0,D0
        MOVE.B  (A0)+,D0
        BEQ     .po_tail
        CMP.W   PO_EDGE(A6),D1
        BCC     .po_tail
        EXG     D0,D1
        BSR     glyph_index
        EXG     D0,D1
        MOVE.W  (A1),D4                 ; rows
        MOVE.W  D0,D6
        MULU    D4,D6
        LSL.L   #2,D6
        LEA     100(A1),A2
        ADDA.L  D6,A2                   ; the glyph's first row
        MOVEQ   #0,D6
        MOVE.B  4(A1,D0.W),D6
        MOVE.W  D6,PO_ADV(A6)

        MOVE.W  D1,D7
        ANDI.W  #15,D7                  ; the shift into the long
        MOVEQ   #-1,D2
        LSR.L   D6,D2
        NOT.L   D2                      ; the advance's columns, from bit 31
        LSR.L   D7,D2
        MOVE.L  D2,PO_CELL(A6)
        NOT.L   D2
        MOVE.L  D2,PO_KEEP(A6)

        MOVEQ   #0,D0
        MOVE.W  PO_Y(A6),D0
        MULU    #SCREEN_ROW_BYTES,D0
        MOVE.W  D1,D6
        LSR.W   #4,D6
        ADD.W   D6,D6
        ADD.L   D6,D0
        MOVEA.L VAR_DRAW_BASE,A3
        ADDA.L  D0,A3
        SUBQ.W  #1,D4
.po_row:
        MOVE.L  (A2)+,D0
        LSR.L   D7,D0                   ; the glyph's pixels in place
        MOVEA.L A3,A4
        MOVEQ   #0,D5                   ; the plane
.po_plane:
        MOVEQ   #0,D2
        BTST    D5,D3
        BEQ.S   .po_nofg
        MOVE.L  D0,D2
.po_nofg:
        MOVE.W  PO_BG(A6),D6
        BTST    D5,D6
        BEQ.S   .po_put
        MOVE.L  PO_CELL(A6),D6
        TST.L   D2
        BNE.S   .po_both
        EOR.L   D0,D6                   ; the cell less the glyph
.po_both:
        MOVE.L  D6,D2
.po_put:
        MOVE.L  (A4),D6
        AND.L   PO_KEEP(A6),D6
        OR.L    D2,D6
        MOVE.L  D6,(A4)
        ADDA.W  #SCREEN_BPL_W,A4
        ADDQ.W  #1,D5
        CMPI.W  #SCREEN_PLANES,D5
        BCS.S   .po_plane
        ADDA.W  #SCREEN_ROW_BYTES,A3
        DBF     D4,.po_row
        ADD.W   PO_ADV(A6),D1
        BRA     .po_char
.po_tail:
        MOVE.W  PO_EDGE(A6),D3
        SUB.W   D1,D3
        BLE.S   .po_out
        MOVE.W  PO_Y(A6),D2
        MOVE.W  (A1),D4
        MOVE.W  PO_BG(A6),D5
        BSR     fill_rect
.po_out:
        UNLK    A6
        MOVEM.L (SP)+,D0/D2-D7/A0/A2-A4/A6
        RTS

; ---------------------------------------------------------------------------
; aa_print — the string at A0 in the bar's anti-aliased font: its faint, mid
; and full levels, each in its pen of the set.
; Input : D1.W = x, D2.W = y, D5.W = AA_GOLD, AA_GREY or AA_STATE
; Output: D1.W = x past the last glyph
; Clobbers (saved/restored): D3/D5-D6/A1-A3
; ---------------------------------------------------------------------------
aa_print:
        MOVEM.L D3/D5-D6/A1-A3,-(SP)
        MULU    #3,D5
        LEA     aa_pens(PC),A3
        ADDA.W  D5,A3
        LEA     (font_bar).L,A2
        MOVE.W  D1,D6
        MOVEQ   #3-1,D5
.ap_level:
        MOVEA.L (A2)+,A1
        MOVEQ   #0,D3
        MOVE.B  (A3)+,D3
        MOVE.W  D6,D1
        BSR     prop_print
        DBF     D5,.ap_level
        MOVEM.L (SP)+,D3/D5-D6/A1-A3
        RTS

; The pens of each set, faint, mid and full.  Above BAR_SPLIT the copper sets
; them to the bar's shades.
aa_pens:
        DC.B    7,6,PEN_GOLD            ; AA_GOLD
        DC.B    10,8,PEN_DIM            ; AA_GREY
        DC.B    13,12,PEN_OK            ; AA_STATE
        EVEN
