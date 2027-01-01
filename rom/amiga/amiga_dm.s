; amiga_dm.s — One ROM Disk Manager for the Amiga
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Purpose
; -------
; A Kickstart image for the Amiga 600 that serves its IDE and floppy drives to
; a client over two RBCP pipes, using the protocol in PROTOCOL.md.  The client
; sends requests to read and write sectors.  The Amiga executes each one and
; sends the response.
;
; It runs from reset instead of AmigaOS.  Switching the Amiga off ends it, as
; does a reboot from suspend mode.
;
; Files
; -----
;   amiga_dm.s         start-up, the main loop and the session
;   amiga_dm_proto.s   frames, CRCs, the pipes, notifications and the commands
;   amiga_dm_ide.s     the IDE drives, by PIO
;   amiga_dm_floppy.s  the floppy drives
;   amiga_dm_suspend.s suspend mode
;   amiga_dm_screen.s  the screen
;   amiga_dm_detect.s  the Amiga's model, CPU, chipset and RAM
;   amiga_dm_data.s    its strings and tables
;   assets/            its fonts and the title image, which tools/ makes
;
; ROM image layout, top-aligned — 256 KB from $FC0000 or 512 KB from $F80000:
;
;   ROM SECTION  — executed directly from ROM
;     ROM header, rom_cold_start, JMP rom_entry
;     amiga_hw.s: a500_hw_init, exc_halt, kbd_init, screen_init
;     rom_entry: HW init, copy the RAM sections, screen up, JMP $28000
;
;   RAM SECTION  — stored in ROM, copied to RAM_CODE_BASE ($28000) at boot
;     ram_entry: the drives, the session, then the main loop
;     rbcp.s: RBCP protocol library
;     amiga-common: shared Amiga routines
;
;   RAM DATA SECTION — stored in ROM, copied to RAM_DATA_BASE ($30000) at
;   boot, and assembled at that address
;     copper_template, fonts, images, strings and tables
;
;   $FFFC00  back-channel region (512 bytes, zeroed)
;   $FFFE00  command page        (512 bytes, zeroed)
;
; The knock and command sequences work by triggering specific ROM address
; reads.  Code fetched from that same ROM puts its own addresses on the bus,
; so everything after rom_entry runs from chip RAM.  After start nothing reads
; the ROM but the RBCP command sequences and the instruction location, so in
; suspend mode the ROM can be rewritten.
;
; RAM-section code reaches the data through LEA (label).L, never PC-relative,
; because the code is assembled at its ROM address and executes from $28000.

; The body's palette.  Pens 0 and 2 to 5 keep the logo's colours.
PEN01_RGB                   EQU $0777       ; labels
PEN06_RGB                   EQU $02A2       ; a track read or written
PEN07_RGB                   EQU $0FD2       ; the track in use
PEN08_RGB                   EQU $0F44       ; errors
PEN09_RGB                   EQU $0999       ; secondary text
PEN10_RGB                   EQU $0FFF
PEN11_RGB                   EQU $05D5       ; connected
PEN12_RGB                   EQU $0FA4       ; developer counts, warnings
PEN13_RGB                   EQU $0333       ; unused tracks, by tens
PEN14_RGB                   EQU $0444       ; rules
PEN15_RGB                   EQU $0555       ; unused tracks, by tens

; Before the ORG, which uses CONFIG_ROM_BASE.  They don't emit code or data.
        INCLUDE "rbcp_config.s"
        INCLUDE "rbcp/rbcp_defs.s"
        INCLUDE "amiga-common/amiga_defs.s"
        INCLUDE "amiga_defs.s"

; The version, displayed on About.  A macro rather than an EQU because it
; expands to text.
APP_VERSION MACRO
        DC.B    "0.1.0"
        ENDM

; APP_COMMIT, the commit in brackets after the version, from the Makefile.
        INCLUDE "commit.s"

; One section, so the data's ORG below makes a block assembled at its RAM
; address and stored in sequence after the code.
        SECTION adm,CODE
        ORG     CONFIG_ROM_BASE

; ============================================================
; ROM SECTION
; ============================================================

; ---------------------------------------------------------------------------
; Kickstart-compatible ROM header
; At reset the 68K reads the SSP from ROM[$0] and the initial PC from ROM[$4]
; (ROM is mapped at $0 via OVL at power-on).
; ---------------------------------------------------------------------------
ROMStart:
        DC.W    $1114                   ; SSP[31:16] — conventional value
        DC.W    $4EF9                   ; SSP[15:0]  — conventional value
        DC.L    rom_cold_start          ; initial PC

        DCB.B   $D0-(*-ROMStart),$00    ; pad to offset $D0

        RESET                           ; +$D0: soft-reset entry
rom_cold_start:                         ; +$D2: CPU jumps here on power-on
        JMP     rom_entry

        INCLUDE "amiga-common/amiga_hw.s"

; ---------------------------------------------------------------------------
; rom_entry — runs from ROM.  Clears OVL, sets the stack, brings the hardware
; up, copies the RAM section to RAM_CODE_BASE and the data to RAM_DATA_BASE,
; brings the display up and jumps to the RAM section.  screen_init reads the
; copper list from the data, so the copy comes first.
; Input : none, from the reset vector by way of rom_cold_start
; Clobbers: everything
; Does not return.
; ---------------------------------------------------------------------------
rom_entry:
        MOVE.W  #COL_RED,COLOR00
        MOVE.B  #$03,CIAA_DDRA      ; clear OVL — chip RAM now at $0
        MOVE.B  #$02,CIAA_PRA
        MOVEA.L #STACK_TOP,SP       ; OVL hid the RAM there
        BSR     a500_hw_init
        MOVE.W  #COL_YELLOW,COLOR00

        LEA     (ram_section_rom_start).L,A0
        MOVEA.L #RAM_CODE_BASE,A1
        MOVE.W  #(ram_section_rom_end-ram_section_rom_start)/2-1,D0
.re_copy:
        MOVE.W  (A0)+,(A1)+
        DBF     D0,.re_copy
        LEA     (ram_data_rom_start).L,A0
        MOVEA.L #RAM_DATA_BASE,A1
        MOVE.W  #(ram_data_end-ram_data_start)/2-1,D0
.re_data:
        MOVE.W  (A0)+,(A1)+
        DBF     D0,.re_data

        BSR     screen_init
        BSR     kbd_init

        JMP     (RAM_CODE_BASE).L

; ============================================================
; RAM SECTION
; Stored in the ROM image between ram_section_rom_start and
; ram_section_rom_end, copied word-by-word to RAM_CODE_BASE.
;
; ram_entry is at offset 0 so JMP RAM_CODE_BASE enters it directly.
; BSR/BRA within this section are PC-relative and span the same distance in
; ROM and in the copy.  References out of it use absolute long addressing.
; The section starts on a long, so CNOP aligns the copy as it does the ROM.
; ============================================================
        CNOP    0,4
ram_section_rom_start:

; ---------------------------------------------------------------------------
; ram_entry — the drives, then the session with the device, then requests
; from the client until the Amiga is switched off or rebooted.
;
; The drives are found before the device is queried, so the screen displays
; them even if the session then fails.
; Clobbers: everything
; Does not return.
; ---------------------------------------------------------------------------
ram_entry:
        MOVE.L  #BITPLANE_BASE,VAR_DRAW_BASE
        BSR     ram_vectors
        BSR     zero_all
        BSR     clock_pick
        BSR     hw_detect
        BSR     crc_init
        BSR     scr_init
        BSR     spin_start
        MOVE.B  #PHASE_DETECT,DM_PHASE
        BSR     scr_redraw

        BSR     ide_init
        BSR     fl_init
        BSR     handles
        MOVE.B  #PHASE_OPENING,DM_PHASE
        BSR     scr_redraw

        BSR     sess_open               ; goes to dm_fail if it fails
        BSR     find_pipes
        BEQ.S   .re_pipes
        MOVEQ   #ERR_FIRMWARE,D0
        BRA     dm_fail
.re_pipes:
        CLR.B   DM_PHASE
        BSR     scr_refresh
        ; fall through

; ---------------------------------------------------------------------------
; serve — receives a request, executes it and sends its response, repeatedly.
;
; rx_frame answers the frames it rejects itself, so only an intact frame
; reaches request.  The screen is brought up to date between requests, when
; the client isn't waiting for a response.
; Clobbers: everything
; Does not return.
; ---------------------------------------------------------------------------
serve:
        BSR     rx_frame
        BSR     request
        BSR     rx_consume
        BSR     scr_update
        BRA.S   serve

; ---------------------------------------------------------------------------
; handles — each drive record's index, and a drive handle for each drive
; served, from 0 in index order.  An IDE drive without LBA has none.
; Clobbers (saved/restored): D0-D1/A0-A1
; ---------------------------------------------------------------------------
handles:
        MOVEM.L D0-D1/A0-A1,-(SP)
        LEA     (DM_DRV0).W,A0
        LEA     (DM_HANDLES).W,A1
        MOVEQ   #0,D0                   ; the index
        MOVEQ   #0,D1                   ; the next handle
.hn_drive:
        MOVE.B  D0,DRV_INDEX(A0)
        CMPI.B  #DRV_SERVED,DRV_STATE(A0)
        BEQ.S   .hn_served
        CMPI.B  #DRV_FLOPPY,DRV_STATE(A0)
        BNE.S   .hn_next
.hn_served:
        MOVE.B  D1,DRV_HANDLE(A0)
        MOVE.W  A0,(A1)+
        ADDQ.B  #1,D1
.hn_next:
        LEA     DRV_SIZE(A0),A0
        ADDQ.B  #1,D0
        CMPI.B  #IX_COUNT,D0
        BCS.S   .hn_drive
        MOVE.B  D1,DM_NHANDLES
        MOVEM.L (SP)+,D0-D1/A0-A1
        RTS

; ---------------------------------------------------------------------------
; ram_vectors — points every exception vector, $8 to $3FF, at ram_halt so an
; exception doesn't read the ROM.
; Clobbers (saved/restored): D0/A0-A1
; ---------------------------------------------------------------------------
ram_vectors:
        MOVEM.L D0/A0-A1,-(SP)
        LEA     ram_halt(PC),A0         ; its address in the copy
        MOVEA.W #$0008,A1
        MOVE.W  #(256-2)-1,D0
.rv_loop:
        MOVE.L  A0,(A1)+
        DBF     D0,.rv_loop
        MOVEM.L (SP)+,D0/A0-A1
        RTS

; ---------------------------------------------------------------------------
; ram_halt — every exception's handler.  Turns the screen purple and stops.
; Clobbers: SR
; Does not return.
; ---------------------------------------------------------------------------
ram_halt:
        MOVE.W  #COL_PURPLE,COLOR00
.rh_spin:
        STOP    #$2700
        BRA.S   .rh_spin

; ---------------------------------------------------------------------------
; clock_pick — sets DM_TICKS to the time of day counter's ticks in a second,
; which differ between PAL and NTSC, and each timeout in ticks.
; Clobbers (saved/restored): D0-D1
; ---------------------------------------------------------------------------
clock_pick:
        MOVEM.L D0-D1,-(SP)
        MOVE.L  #TOD_HZ_NTSC,D0
        TST.B   VAR_IS_PAL
        BEQ.S   .cp_set
        MOVE.L  #TOD_HZ_PAL,D0
.cp_set:
        MOVE.L  D0,DM_TICKS
        MOVE.L  D0,D1
        MULU    #T_DRIVE_SECS,D1
        MOVE.L  D1,DM_T_DRIVE
        MOVE.L  D0,D1
        MULU    #T_IDLE_SECS,D1
        MOVE.L  D1,DM_T_IDLE
        MOVE.L  D0,D1
        MULU    #T_STALL_SECS,D1
        MOVE.L  D1,DM_T_STALL
        MOVE.L  D0,D1
        MULU    #T_DETECT_SECS,D1
        MOVE.L  D1,DM_T_DETECT
        MOVE.L  D0,D1
        MULU    #T_SESSION_SECS,D1
        MOVE.L  D1,DM_T_SESSION
        MOVE.L  D0,D1
        MULU    #PROGRESS_SECS,D1
        MOVE.L  D1,DM_T_PROGRESS
        MOVE.L  D0,D1
        MULU    #MEDIA_SECS,D1
        MOVE.L  D1,DM_T_MEDIA
        MOVE.L  D0,D1
        MULU    #QUIET_SECS,D1
        MOVE.L  D1,DM_T_QUIET
        DIVU    #REFRESH_DIV,D0
        ANDI.L  #$FFFF,D0
        MOVE.L  D0,DM_T_REFRESH
        MOVEM.L (SP)+,D0-D1
        RTS

; ---------------------------------------------------------------------------
; ticks_since — D0.L = the ticks from D0.L to now.  The counter is 24 bits and
; wraps, so the difference is computed in 24 bits.
; Clobbers (saved/restored): D1
; ---------------------------------------------------------------------------
ticks_since:
        MOVEM.L D1,-(SP)
        MOVE.L  D0,D1
        BSR     tod_now
        SUB.L   D1,D0
        ANDI.L  #TOD_MASK,D0
        MOVEM.L (SP)+,D1
        RTS

; ---------------------------------------------------------------------------
; note_elapsed — DM_ATA_ELAPSED = the milliseconds from tick D0.L to now, or
; $FFFF when that is more.  ticks x 1000 fits in 32 bits up to $FFFFF ticks,
; which is past $FFFF ms on either clock.
; Clobbers (saved/restored): D0-D1
; ---------------------------------------------------------------------------
note_elapsed:
        MOVEM.L D0-D1,-(SP)
        BSR     ticks_since
        CMPI.L  #$FFFFF,D0
        BHI.S   .ne_max
        MOVE.L  D0,D1
        LSL.L   #3,D1                   ; x 8
        LSL.L   #8,D0
        LSL.L   #2,D0                   ; x 1024
        SUB.L   D1,D0
        ADD.L   D1,D1
        SUB.L   D1,D0                   ; x 1000
        DIVU    DM_TICKS+2,D0
        BVS.S   .ne_max
        MOVE.W  D0,DM_ATA_ELAPSED
        BRA.S   .ne_out
.ne_max:
        MOVE.W  #$FFFF,DM_ATA_ELAPSED
.ne_out:
        MOVEM.L (SP)+,D0-D1
        RTS

; ---------------------------------------------------------------------------
; zero_all — clears the application's variables.
; Clobbers (saved/restored): D0/A0
; ---------------------------------------------------------------------------
zero_all:
        MOVEM.L D0/A0,-(SP)
        LEA     (DM_VARS).W,A0
        MOVE.W  #(DM_END+3-DM_VARS)/4-1,D0
.za_loop:
        CLR.L   (A0)+
        DBF     D0,.za_loop
        MOVEM.L (SP)+,D0/A0
        RTS

; ===========================================================================
; The session with the device
; ===========================================================================

; ---------------------------------------------------------------------------
; sess_open — knock, a copy of the back-channel region, command-response
; mode, the version check and the device's identity strings.
;
; A session that fails to open goes to dm_fail, which does not return.
; Clobbers: D0
; ---------------------------------------------------------------------------
sess_open:
        BSR     rbcp_reset
        BSR     bch_save
        BSR     rbcp_cmd_enter_cmd_resp
        TST.B   D0
        BEQ.S   .so_entered
        CMPI.B  #RBCP_ERR_TOKEN,RBCP_ERROR_CODE
        BNE.S   .so_failed
        MOVEQ   #ERR_NOT_FOUND,D0       ; the token didn't change
        BRA     dm_fail
.so_failed:
        MOVEQ   #ERR_FIRMWARE,D0
        BRA     dm_fail
.so_entered:
        BSR     rbcp_check_protocol_version
        TST.B   D0
        BEQ.S   .so_ver_ok
        MOVEQ   #ERR_FIRMWARE,D0
        BRA     dm_fail
.so_ver_ok:
        BRA     read_identity

; ---------------------------------------------------------------------------
; recover — the device stopped answering.  Reset it and enter command-response
; mode again until it answers.
;
; RBCP_RESET flushes a partly received command.  Bytes lost from the pipes
; meanwhile are part of a frame the client retransmits.
;
; In suspend mode One ROM can be rebooted or programmed, so the pipes aren't
; read again until a resume from the instruction location.
; Clobbers (saved/restored): D0
; ---------------------------------------------------------------------------
recover:
        TST.B   DM_SUSP
        BEQ.S   .rc_serving
        CLR.B   DM_SUSP_PIPES
        CLR.L   DM_RX_LEN
        RTS
.rc_serving:
        MOVEM.L D0,-(SP)
        MOVE.B  #1,DM_LOST
        BSR     scr_refresh
.rc_try:
        BSR     scr_keys
        ADDQ.L  #1,DM_RESETS
        BSR     rbcp_reset
        BSR     choose_live
        BSR     rbcp_cmd_enter_cmd_resp
        TST.B   D0
        BNE.S   .rc_try
        CLR.B   DM_LOST
        BSR     scr_refresh
        MOVEM.L (SP)+,D0
        RTS

; ---------------------------------------------------------------------------
; choose_live — chooses the complete and status-OK values from the progress and
; response locations.  recover can't use BCH_COPY, which has the image's bytes,
; because the region now has the Disk Manager ROM's last responses.
; Clobbers (saved/restored): D0-D1
; ---------------------------------------------------------------------------
choose_live:
        MOVEM.L D0-D1,-(SP)
        MOVE.B  (RBCP_PROGRESS_ADDR).L,D0
        MOVE.B  (RBCP_RESPONSE_ADDR).L,D1
        BSR     rbcp_choose_values
        MOVEM.L (SP)+,D0-D1
        RTS

; ---------------------------------------------------------------------------
; dm_fail — the session didn't open.  The state is Error and the status line
; displays why.  The screens still change, and nothing else happens until the
; Amiga is switched off.
; Input : D0.B = ERR_ number
; Does not return.
; ---------------------------------------------------------------------------
dm_fail:
        ADDQ.B  #1,D0
        MOVE.B  D0,DM_ERR
        CLR.B   DM_PHASE
        BSR     scr_refresh
.df_wait:
        BSR     scr_keys
        BRA.S   .df_wait

; ---------------------------------------------------------------------------
; read_identity — device type, device version and protocol version into the
; buffers the screen is drawn from.  A command that fails leaves its buffer
; empty.  The protocol version is x.y.z.
; Clobbers (saved/restored): D0-D1/A0-A1
; ---------------------------------------------------------------------------
read_identity:
        MOVEM.L D0-D1/A0-A1,-(SP)
        BSR     rbcp_cmd_get_device_type
        TST.B   D0
        BNE.S   .ri_ver
        LEA     (DM_DEV_TYPE).W,A1
        BSR     copy_name
.ri_ver:
        BSR     rbcp_cmd_get_device_version
        TST.B   D0
        BNE.S   .ri_proto
        LEA     (DM_DEV_VER).W,A1
        BSR     copy_name
.ri_proto:
        BSR     rbcp_cmd_get_proto_version
        TST.B   D0
        BNE.S   .ri_out
        MOVEQ   #4,D0
        MOVEQ   #0,D1
        BSR     rbcp_read_data
        LEA     (CONFIG_RBCP_DATA_BUF).W,A0
        LEA     (DM_PROTO).W,A1
        MOVEQ   #2,D1                   ; major, minor, patch
.ri_digit:
        MOVE.B  (A0)+,D0
        ADDI.B  #'0',D0
        MOVE.B  D0,(A1)+
        TST.B   D1
        BEQ.S   .ri_last
        MOVE.B  #'.',(A1)+
.ri_last:
        DBF     D1,.ri_digit
        CLR.B   (A1)
.ri_out:
        MOVEM.L (SP)+,D0-D1/A0-A1
        RTS

; ---------------------------------------------------------------------------
; copy_name — A1 = a 25 byte buffer.  The reply's string, cut to 24 characters
; and terminated.  Call it after a command succeeds and before the next one.
; Clobbers (saved/restored): D0-D1/A0
; ---------------------------------------------------------------------------
copy_name:
        MOVEM.L D0-D1/A0,-(SP)
        MOVEQ   #24,D0
        MOVEQ   #0,D1
        BSR     rbcp_read_data
        LEA     (CONFIG_RBCP_DATA_BUF).W,A0
        MOVEQ   #24-1,D1
.cn_ch:
        MOVE.B  (A0)+,(A1)+
        BEQ.S   .cn_done
        DBF     D1,.cn_ch
        CLR.B   (A1)
.cn_done:
        MOVEM.L (SP)+,D0-D1/A0
        RTS

; ---------------------------------------------------------------------------
; find_pipes — the lowest-numbered pipe that supports OUT and the lowest that
; supports IN.  They may be the same pipe.
;
; Each command is sent up to OPEN_TRIES times, so the session still opens if
; one fails.
; Output: D0.B = 0 found, 1 not, with Z set to match
; Clobbers (saved/restored): D1-D4
; ---------------------------------------------------------------------------
find_pipes:
        MOVEM.L D1-D4,-(SP)
        CLR.B   DM_HAVE_OUT
        CLR.B   DM_HAVE_IN
        MOVEQ   #OPEN_TRIES,D3
.fp_cap:
        BSR     rbcp_cmd_get_pipe_cap
        TST.B   D0
        BEQ.S   .fp_count
        SUBQ.B  #1,D3
        BNE.S   .fp_cap
        BRA.S   .fp_none
.fp_count:
        MOVEQ   #1,D0
        MOVEQ   #0,D1
        BSR     rbcp_read_data
        MOVEQ   #0,D2
        MOVE.B  (CONFIG_RBCP_DATA_BUF+RBCP_PIPE_CAP_COUNT).W,D2
        BEQ.S   .fp_none
        MOVEQ   #0,D4                   ; the pipe being queried
.fp_try:
        MOVEQ   #OPEN_TRIES,D3
.fp_info:
        MOVE.B  D4,D0
        BSR     rbcp_cmd_get_pipe_info
        TST.B   D0
        BEQ.S   .fp_flags
        SUBQ.B  #1,D3
        BNE.S   .fp_info
        BRA.S   .fp_next
.fp_flags:
        MOVEQ   #2,D0
        MOVEQ   #0,D1
        BSR     rbcp_read_data
        MOVE.B  (CONFIG_RBCP_DATA_BUF+RBCP_PIPE_INFO_FLAGS).W,D1
        MOVE.B  D1,D0
        ANDI.B  #RBCP_PIPE_FLAG_OUT,D0
        BEQ.S   .fp_in
        TST.B   DM_HAVE_OUT
        BNE.S   .fp_in
        MOVE.B  D4,DM_PIPE_OUT
        MOVE.B  #1,DM_HAVE_OUT
.fp_in:
        ANDI.B  #RBCP_PIPE_FLAG_IN,D1
        BEQ.S   .fp_next
        TST.B   DM_HAVE_IN
        BNE.S   .fp_next
        MOVE.B  D4,DM_PIPE_IN
        MOVE.B  #1,DM_HAVE_IN
.fp_next:
        ADDQ.B  #1,D4
        CMP.B   D2,D4
        BCS.S   .fp_try
        TST.B   DM_HAVE_OUT
        BEQ.S   .fp_none
        TST.B   DM_HAVE_IN
        BEQ.S   .fp_none
        MOVEQ   #0,D0
        BRA.S   .fp_out
.fp_none:
        MOVEQ   #1,D0
.fp_out:
        MOVEM.L (SP)+,D1-D4
        TST.B   D0
        RTS

        INCLUDE "amiga_dm_proto.s"
        INCLUDE "amiga_dm_ide.s"
        INCLUDE "amiga_dm_floppy.s"
        INCLUDE "amiga_dm_suspend.s"
        INCLUDE "amiga_dm_screen.s"
        INCLUDE "amiga_dm_detect.s"

; ============================================================
; Shared Amiga routines (run from RAM)
; ============================================================
        INCLUDE "amiga-common/amiga_time.s"
        INCLUDE "amiga-common/amiga_input.s"
        INCLUDE "amiga-common/amiga_blit.s"

; ============================================================
; RBCP library (runs from RAM)
; ============================================================
        INCLUDE "rbcp/rbcp.s"

        INCLUDE "amiga-common/amiga_screen.s"

        EVEN
ram_section_rom_end:

; ============================================================
; RAM DATA SECTION
; Copper template, fonts, images, strings and tables.  Stored here and
; assembled at RAM_DATA_BASE, where rom_entry copies them.
; ============================================================
ram_data_rom_start:
        ORG     RAM_DATA_BASE
ram_data_start:
        INCLUDE "amiga-common/amiga_screen_data.s"
        INCLUDE "amiga-common/amiga_input_data.s"
        INCLUDE "amiga_dm_data.s"

; The One ROM logo is the bootloader's.
        EVEN
        INCLUDE "amiga-boot/assets/logo.s"
        EVEN
        INCLUDE "assets/adm_title.s"
        INCLUDE "assets/font_body.s"
        INCLUDE "assets/font_bar.s"
        EVEN
ram_data_end:

    ifgt RAM_CODE_BASE+(ram_section_rom_end-ram_section_rom_start)-RAM_DATA_BASE
    fail "the RAM code section runs into RAM_DATA_BASE"
    endc
    ifgt ram_data_end-TX_BUF
    fail "the RAM data section runs into TX_BUF"
    endc
    ifgt (ram_data_rom_start-CONFIG_ROM_BASE)+(ram_data_end-ram_data_start)-(CONFIG_RBCP_BCH_ABS-CONFIG_ROM_BASE)
    fail "the image runs into the back-channel region"
    endc
    ifgt CHIP_IMAGES_END-RAM_CODE_BASE
    fail "the images run into the RAM code"
    endc
; The bar's palette goes after the copper list screen_init copies.
    ifgt COP_TAIL+(copper_bar_end-copper_bar)-APP_BASE
    fail "the bar's copper list runs into APP_BASE"
    endc

; Zeros to the back-channel region's place in the image, since the blocks of
; one section are stored in sequence.
        DCB.B   (CONFIG_RBCP_BCH_ABS-CONFIG_ROM_BASE)-((ram_data_rom_start-CONFIG_ROM_BASE)+(*-RAM_DATA_BASE)),$00

; ============================================================
; Back-channel region — zeroed, at the CPU address the config derives
; ============================================================
        ORG     CONFIG_RBCP_BCH_ABS
        DCB.B   RBCP_BCH_CPU_SPAN,$00

; ============================================================
; Command page — zeroed, one page of device bus cycles
; ============================================================
        ORG     CONFIG_RBCP_CMD_PAGE_ABS
        DCB.B   RBCP_CMD_PAGE_SPAN,$00
