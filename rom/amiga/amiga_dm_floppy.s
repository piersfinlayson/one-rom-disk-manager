; amiga_dm_floppy.s — the floppy drives, DF0 to DF3, through the CIAs and disk DMA
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; RAM section.  A floppy is read and written a whole track at a time, in the
; Amiga's track format.  Disk DMA moves the MFM and the CPU encodes and decodes
; it.  A request's sectors are all on one track.
;
; A track's number here is its cylinder x 2 + its side.
;
; Interrupts aren't used.  Every wait polls, bounded by the CIA-B time of day
; counter, and a request ends with DRIVE_TIMEOUT once T_DRIVE has passed since
; the request's track began or since its last PROGRESS.
;
; A drive is selected for one request and deselected after it.  A drive
; latches its motor line each time it is selected, so every select sets the
; line to the motor's state.  The motor stays on between requests and
; goes off once FL_OFF_SECS pass without one.  Only COPY_TRACK leaves two
; motors on, so neither drive has to start again for each track.
;
; A track read or written whole stays in FL_TRACK, so a READ inside it, or a
; WRITE of part of it, doesn't read the disk.  A disk change drops it.

; ---------------------------------------------------------------------------
; fl_init — find the floppy drives and look for a disk in each.
;
; DF0 is always fitted and isn't looked for.  DF1 to DF3 are found by the ID
; each drive returns.  A disk in a drive at the start doesn't set the media
; changed flag.
; Clobbers (saved/restored): D0-D1/A2
; ---------------------------------------------------------------------------
fl_init:
        MOVEM.L D0-D1/A2,-(SP)
        MOVE.B  #DSK_IDLE,DM_FL_PRB
        MOVE.B  #FL_NONE,DM_FL_SEL
        CLR.B   DM_FL_MOTORS
        MOVE.B  #FL_NONE,DM_FL_CUNIT
        MOVE.B  #DSK_IDLE,(CIAB_PRB).L
        MOVE.B  #$FF,(CIAB_DDRB).L
        MOVE.L  DM_TICKS,D0
        LSR.L   #1,D0
        MOVE.L  D0,DM_FL_T_HALF
        MOVE.L  DM_TICKS,D0
        MULU    #FL_OFF_SECS,D0
        MOVE.L  D0,DM_FL_T_OFF

        LEA     (DM_FL0).W,A2
        MOVEQ   #0,D1
.fi_unit:
        MOVE.B  D1,FL_UNIT(A2)
        MOVE.B  #FL_CYL_UNKNOWN,FL_CYL(A2)
        TST.B   D1
        BEQ.S   .fi_found
        BSR     fl_drive_id
        CMPI.L  #FL_ID_DD,D0
        BEQ.S   .fi_found
        CMPI.L  #FL_ID_HD,D0
        BNE.S   .fi_next
        ST      FL_HD(A2)
.fi_found:
        MOVE.B  #DRV_FLOPPY,DRV_STATE(A2)
        BSR     fl_look
        SF      FL_CHANGED(A2)
        SF      FL_NOTIFY(A2)
.fi_next:
        LEA     DRV_SIZE(A2),A2
        ADDQ.B  #1,D1
        CMPI.B  #FL_UNITS,D1
        BCS.S   .fi_unit
        BSR     fl_deselect
        MOVEM.L (SP)+,D0-D1/A2
        RTS

; ---------------------------------------------------------------------------
; fl_hello — for a HELLO that succeeds: look for a disk in each floppy drive
; and clear its media changed flag.  A disk changed before the HELLO is then
; not reported as changed to the session the HELLO opens.
; Clobbers (saved/restored): D1/A2
; ---------------------------------------------------------------------------
fl_hello:
        MOVEM.L D1/A2,-(SP)
        LEA     (DM_FL0).W,A2
        MOVEQ   #FL_UNITS-1,D1
.fh_unit:
        CMPI.B  #DRV_FLOPPY,DRV_STATE(A2)
        BNE.S   .fh_next
        BSR     fl_look
        SF      FL_CHANGED(A2)
        SF      FL_NOTIFY(A2)
.fh_next:
        LEA     DRV_SIZE(A2),A2
        DBF     D1,.fh_unit
        MOVEM.L (SP)+,D1/A2
        RTS

; ---------------------------------------------------------------------------
; fl_drive_id — the 32-bit ID of drive D1.B.
;
; Turning the motor on and then off clears the shift register the ID comes
; from.  Each select then clocks one bit of it onto RDY, low for a 1.  With no
; drive RDY stays high and the ID is 0.
;
; Output: D0.L = the ID
; Clobbers (saved/restored): D1-D3
; ---------------------------------------------------------------------------
fl_drive_id:
        MOVEM.L D1-D3,-(SP)
        MOVE.B  DM_FL_PRB,D2            ; nothing selected
        MOVE.B  D2,D3
        ADDQ.B  #DSK_SEL0,D1
        BCLR    D1,D3                   ; the drive selected
        BCLR    #DSK_MOTOR,D2
        BCLR    #DSK_MOTOR,D3
        MOVE.B  D2,(CIAB_PRB).L
        MOVE.B  D3,(CIAB_PRB).L
        MOVE.B  D2,(CIAB_PRB).L
        BSET    #DSK_MOTOR,D2
        BSET    #DSK_MOTOR,D3
        MOVE.B  D2,(CIAB_PRB).L
        MOVE.B  D3,(CIAB_PRB).L
        MOVE.B  D2,(CIAB_PRB).L
        MOVEQ   #0,D0
        MOVEQ   #32-1,D1
.fid_bit:
        MOVE.B  D3,(CIAB_PRB).L
        ADD.L   D0,D0
        BTST    #DSK_RDY,(CIAA_PRA).L
        BNE.S   .fid_high
        ADDQ.L  #1,D0
.fid_high:
        MOVE.B  D2,(CIAB_PRB).L
        DBF     D1,.fid_bit
        MOVEM.L (SP)+,D1-D3
        RTS

; ---------------------------------------------------------------------------
; fl_value — D0.B = CIA-B port B with drive DM_FL_SEL selected, and its motor
; line on if DM_FL_MOTORS has the drive's bit set.
; Clobbers (saved/restored): D1
; ---------------------------------------------------------------------------
fl_value:
        MOVEM.L D1,-(SP)
        MOVE.B  DM_FL_PRB,D0
        MOVE.B  DM_FL_SEL,D1
        BTST    D1,DM_FL_MOTORS
        BEQ.S   .fv_off
        BCLR    #DSK_MOTOR,D0
.fv_off:
        ADDQ.B  #DSK_SEL0,D1
        BCLR    D1,D0
        MOVEM.L (SP)+,D1
        RTS

; ---------------------------------------------------------------------------
; fl_sel_unit — select drive D1.B.  The motor line is set before the select,
; so the drive latches it.
; Clobbers (saved/restored): D0
; ---------------------------------------------------------------------------
fl_sel_unit:
        MOVEM.L D0,-(SP)
        BSR     fl_deselect
        MOVE.B  D1,DM_FL_SEL
        BSR     fl_value
        MOVE.B  D0,-(SP)
        ORI.B   #DSK_SEL_ALL,D0
        MOVE.B  D0,(CIAB_PRB).L
        MOVE.B  (SP)+,(CIAB_PRB).L
        MOVEM.L (SP)+,D0
        RTS

; ---------------------------------------------------------------------------
; fl_select — select the drive whose record is at A2.
; Clobbers (saved/restored): D1
; ---------------------------------------------------------------------------
fl_select:
        MOVEM.L D1,-(SP)
        MOVE.B  FL_UNIT(A2),D1
        BSR     fl_sel_unit
        MOVEM.L (SP)+,D1
        RTS

; ---------------------------------------------------------------------------
; fl_deselect — no drive selected.  The select line rises before the motor
; line, so no drive latches the change.
; Clobbers (saved/restored): D0
; ---------------------------------------------------------------------------
fl_deselect:
        MOVEM.L D0,-(SP)
        CMPI.B  #FL_NONE,DM_FL_SEL
        BEQ.S   .fds_idle
        BSR     fl_value
        ORI.B   #DSK_SEL_ALL,D0
        MOVE.B  D0,(CIAB_PRB).L
        MOVE.B  #FL_NONE,DM_FL_SEL
.fds_idle:
        MOVE.B  DM_FL_PRB,(CIAB_PRB).L
        MOVEM.L (SP)+,D0
        RTS

; ---------------------------------------------------------------------------
; fl_release — deselects the drive a request used, and starts the motor's idle
; time.  request calls it after every request.
; Clobbers (saved/restored): D0
; ---------------------------------------------------------------------------
fl_release:
        CMPI.B  #FL_NONE,DM_FL_SEL
        BEQ.S   .frl_out
        MOVEM.L D0,-(SP)
        BSR     fl_deselect
        BSR     tod_now
        MOVE.L  D0,DM_FL_IDLE
        MOVEM.L (SP)+,D0
.frl_out:
        RTS

; ---------------------------------------------------------------------------
; fl_motor_on — the motor of the drive at A2 on, and that drive selected.
; Any other motor goes off first, except those of the units in DM_FL_KEEP.
; After starting the motor it waits until RDY falls, or half a second.
; Clobbers (saved/restored): D0-D2
; ---------------------------------------------------------------------------
fl_motor_on:
        MOVEM.L D0-D2,-(SP)
        MOVE.B  FL_UNIT(A2),D1
        MOVE.B  DM_FL_KEEP,D0
        BSET    D1,D0
        NOT.B   D0
        BSR     fl_motors_off
        BSET    D1,DM_FL_MOTORS
        BNE.S   .fmo_running
        BSR     fl_sel_unit
        BSR     tod_now
        MOVE.L  D0,D2
.fmo_wait:
        BSR     scr_keys
        BTST    #DSK_RDY,(CIAA_PRA).L
        BEQ.S   .fmo_out
        MOVE.L  D2,D0
        BSR     ticks_since
        CMP.L   DM_FL_T_HALF,D0
        BCS.S   .fmo_wait
        BRA.S   .fmo_out
.fmo_running:
        BSR     fl_sel_unit
.fmo_out:
        MOVEM.L (SP)+,D0-D2
        RTS

; ---------------------------------------------------------------------------
; fl_motors_off — the running motors of a set of units off.  No drive is
; selected after, if any was running.
; Input : D0.B = bit n set for each unit n
; Clobbers (saved/restored): D0-D1
; ---------------------------------------------------------------------------
fl_motors_off:
        MOVEM.L D0-D1,-(SP)
        AND.B   DM_FL_MOTORS,D0
        BEQ.S   .fmf_out
        MOVEQ   #FL_UNITS-1,D1
.fmf_unit:
        BTST    D1,D0
        BEQ.S   .fmf_next
        BCLR    D1,DM_FL_MOTORS
        BSR     fl_sel_unit             ; latches the motor off
.fmf_next:
        DBF     D1,.fmf_unit
        BSR     fl_deselect
.fmf_out:
        MOVEM.L (SP)+,D0-D1
        RTS

; ---------------------------------------------------------------------------
; fl_idle — every motor off once FL_OFF_SECS have passed since a drive was last
; used.  rx_frame calls it while it waits for a request.
; Clobbers (saved/restored): D0
; ---------------------------------------------------------------------------
fl_idle:
        TST.B   DM_FL_MOTORS
        BEQ.S   .fi_out
        MOVEM.L D0,-(SP)
        MOVE.L  DM_FL_IDLE,D0
        BSR     ticks_since
        CMP.L   DM_FL_T_OFF,D0
        BCS.S   .fi_on
        MOVEQ   #-1,D0
        BSR     fl_motors_off
.fi_on:
        MOVEM.L (SP)+,D0
.fi_out:
        RTS

; ---------------------------------------------------------------------------
; fl_step — one step of the heads of the selected drive at A2, and the step
; time.
; Input : D0.B = 0 to step in, 1 to step out
; Clobbers (saved/restored): D0
; ---------------------------------------------------------------------------
fl_step:
        MOVEM.L D0,-(SP)
        BCLR    #DSK_DIREC,DM_FL_PRB
        TST.B   D0
        BEQ.S   .fs_dir
        BSET    #DSK_DIREC,DM_FL_PRB
.fs_dir:
        BSR     fl_value
        MOVE.B  D0,(CIAB_PRB).L
        BCLR    #DSK_STEP,D0
        MOVE.B  D0,(CIAB_PRB).L
        BSET    #DSK_STEP,D0
        MOVE.B  D0,(CIAB_PRB).L
        CMPI.B  #FL_CYL_UNKNOWN,FL_CYL(A2)
        BEQ.S   .fs_wait
        BTST    #DSK_DIREC,D0
        BEQ.S   .fs_in
        TST.B   FL_CYL(A2)
        BEQ.S   .fs_wait
        SUBQ.B  #1,FL_CYL(A2)
        BRA.S   .fs_wait
.fs_in:
        ADDQ.B  #1,FL_CYL(A2)
.fs_wait:
        MOVEQ   #FL_STEP_TICKS,D0
        BSR     tick_wait
        MOVEM.L (SP)+,D0
        RTS

; ---------------------------------------------------------------------------
; fl_look — select the drive at A2 and find whether a disk is in it.
;
; CHNG falls when a disk is removed, and stays low until a step with a disk
; in.  Low means the disk may have changed, so the cached track is dropped and
; the heads are recalibrated before their next use.  After a step, CHNG high
; means a disk is in.  The media changed flag is set when there is one, and when
; there is none but there was one at the last check.  FL_NOTIFY is set with it,
; for MEDIA_CHANGED.  The density of a disk is read the first time it is
; found.
; Clobbers (saved/restored): D0
; ---------------------------------------------------------------------------
fl_look:
        MOVEM.L D0,-(SP)
        BSR     fl_select
        BTST    #DSK_CHANGE,(CIAA_PRA).L
        BNE.S   .fl_in
        MOVE.B  #FL_CYL_UNKNOWN,FL_CYL(A2)
        CLR.B   FL_SECTORS(A2)
        MOVE.B  FL_UNIT(A2),D0
        CMP.B   DM_FL_CUNIT,D0
        BNE.S   .fl_step
        MOVE.B  #FL_NONE,DM_FL_CUNIT
.fl_step:
        MOVEQ   #1,D0
        BSR     fl_step
        BTST    #DSK_CHANGE,(CIAA_PRA).L
        BNE.S   .fl_new
        TST.B   FL_DISK(A2)
        BEQ.S   .fl_none
        ST      FL_CHANGED(A2)          ; the disk was removed
        ST      FL_NOTIFY(A2)
        BSR     map_hide
.fl_none:
        SF      FL_DISK(A2)
        SF      FL_WP(A2)
        BRA.S   .fl_out
.fl_new:
        ST      FL_CHANGED(A2)          ; a disk was inserted
        ST      FL_NOTIFY(A2)
        BSR     map_hide
.fl_in:
        ST      FL_DISK(A2)
        TST.B   FL_SECTORS(A2)
        BNE.S   .fl_known
        BSR     fl_density
.fl_known:
        BTST    #DSK_PROT,(CIAA_PRA).L
        SEQ     FL_WP(A2)
.fl_out:
        MOVEM.L (SP)+,D0
        RTS

; ---------------------------------------------------------------------------
; fl_density — the density of the disk in the drive at A2, which is selected,
; and the disk's FL_SHIFT, FL_SECTORS and FL_MASK.
;
; An HD drive returns the HD ID while an HD disk is in it, and the DD ID
; otherwise.  Reading the ID turns the drive's motor off, so the drive is
; selected again after it, and fl_motor_on starts the motor again.
; Clobbers (saved/restored): D0-D2
; ---------------------------------------------------------------------------
fl_density:
        MOVEM.L D0-D2,-(SP)
        MOVE.B  FL_UNIT(A2),D1
        BCLR    D1,DM_FL_MOTORS
        BSR     fl_drive_id
        BSR     fl_select
        MOVEQ   #0,D1                   ; DD
        CMPI.L  #FL_ID_HD,D0
        BNE.S   .fy_set
        ST      FL_HD(A2)
        MOVEQ   #1,D1
.fy_set:
        MOVE.B  D1,FL_SHIFT(A2)
        MOVEQ   #FL_SPT,D0
        LSL.W   D1,D0
        MOVE.B  D0,FL_SECTORS(A2)
        MOVEQ   #1,D2
        LSL.L   D0,D2
        SUBQ.L  #1,D2
        MOVE.L  D2,FL_MASK(A2)
        MOVEM.L (SP)+,D0-D2
        RTS

; ---------------------------------------------------------------------------
; fl_media — whether a request may use the disk in the drive at A2.
; Output: D0.B = ST_OK, ST_NO_MEDIA or ST_MEDIA_CHANGED, which clears the flag
; Clobbers: nothing
; ---------------------------------------------------------------------------
fl_media:
        BSR     fl_look
        MOVEQ   #ST_NO_MEDIA,D0
        TST.B   FL_DISK(A2)
        BEQ.S   .fm_out
        MOVEQ   #ST_OK,D0
        TST.B   FL_CHANGED(A2)
        BEQ.S   .fm_out
        SF      FL_CHANGED(A2)
        MOVEQ   #ST_MEDIA_CHANGED,D0
.fm_out:
        RTS

; ---------------------------------------------------------------------------
; fl_recal — step the heads of the selected drive at A2 out to cylinder 0.
; Output: D0.B = ST_OK, or ST_TRACK_ERROR if TRK0 never falls
; Clobbers (saved/restored): D1
; ---------------------------------------------------------------------------
fl_recal:
        MOVEM.L D1,-(SP)
        MOVEQ   #FL_RECAL_STEPS-1,D1
.fr_look:
        BTST    #DSK_TRACK0,(CIAA_PRA).L
        BEQ.S   .fr_there
        MOVEQ   #1,D0
        BSR     fl_step
        DBF     D1,.fr_look
        MOVEQ   #ST_TRACK_ERROR,D0
        BRA.S   .fr_out
.fr_there:
        CLR.B   FL_CYL(A2)
        MOVEQ   #ST_OK,D0
.fr_out:
        MOVEM.L (SP)+,D1
        RTS

; ---------------------------------------------------------------------------
; fl_seek — the heads of the selected drive at A2 over a track, settled.
; Input : D0.B = the track, cylinder x 2 + head
; Output: D0.B = ST_OK, or ST_TRACK_ERROR if the heads can't be recalibrated
; Clobbers (saved/restored): D1-D3
; ---------------------------------------------------------------------------
fl_seek:
        MOVEM.L D1-D3,-(SP)
        MOVE.B  D0,D3
        MOVE.B  D0,D1
        LSR.B   #1,D1                   ; the cylinder
        MOVEQ   #0,D2                   ; set once the heads move
        CMPI.B  #FL_CYL_UNKNOWN,FL_CYL(A2)
        BNE.S   .fk_cyl
        BSR     fl_recal
        TST.B   D0
        BNE.S   .fk_out
        MOVEQ   #1,D2
.fk_cyl:
        CMP.B   FL_CYL(A2),D1
        BEQ.S   .fk_there
        SHI     D0                      ; in when the cylinder is further in
        ADDQ.B  #1,D0                   ; $FF becomes 0, in, and 0 becomes 1, out
        BSR     fl_step
        MOVEQ   #1,D2
        BRA.S   .fk_cyl
.fk_there:
        TST.B   D2
        BEQ.S   .fk_side
        MOVE.L  #FL_SETTLE_TICKS,D0
        BSR     tick_wait
.fk_side:
        MOVE.B  DM_FL_PRB,D1
        BSET    #DSK_SIDE,D1            ; the lower head, side 0
        BTST    #0,D3
        BEQ.S   .fk_head
        BCLR    #DSK_SIDE,D1
.fk_head:
        CMP.B   DM_FL_PRB,D1
        BEQ.S   .fk_ok
        MOVE.B  D1,DM_FL_PRB
        BSR     fl_value
        MOVE.B  D0,(CIAB_PRB).L
        MOVEQ   #FL_SIDE_TICKS,D0
        BSR     tick_wait
.fk_ok:
        MOVEQ   #ST_OK,D0
.fk_out:
        MOVEM.L (SP)+,D1-D3
        RTS

; ---------------------------------------------------------------------------
; fl_dma — one disk DMA transfer, waited for until DSKBLK or half a second,
; or a second for an HD disk, whose tracks take twice as long.
;
; DSKLEN is written twice to start the transfer, as the hardware requires.
;
; Input : A0 = the buffer in chip RAM, D0.W = words, with DSKLEN_WR to write,
;         A2 = the drive
; Output: D0.B = 0, or 1 if DSKBLK didn't come
; Clobbers (saved/restored): D1-D3
; ---------------------------------------------------------------------------
fl_dma:
        MOVEM.L D1-D3,-(SP)
        MOVE.L  DM_FL_T_HALF,D3
        MOVE.B  FL_SHIFT(A2),D1
        LSL.L   D1,D3
        MOVE.W  #DSKLEN_WR,DSKLEN       ; DMA off
        MOVE.L  A0,DSKPTH
        MOVE.W  #INTF_DSKBLK,INTREQ
        MOVE.W  #DMAF_SET|DMAF_DISK,DMACON
        ORI.W   #DSKLEN_DMA,D0
        MOVE.W  D0,DSKLEN
        MOVE.W  D0,DSKLEN
        BSR     tod_now
        MOVE.L  D0,D2
.fd_wait:
        BSR     scr_keys
        MOVE.W  INTREQR,D1
        BTST    #INTB_DSKBLK,D1
        BNE.S   .fd_done
        MOVE.L  D2,D0
        BSR     ticks_since
        CMP.L   D3,D0
        BCS.S   .fd_wait
        MOVEQ   #1,D1
        BRA.S   .fd_stop
.fd_done:
        MOVEQ   #0,D1
.fd_stop:
        MOVE.W  #DSKLEN_WR,DSKLEN
        MOVE.W  #DMAF_DISK,DMACON
        MOVE.W  #INTF_DSKBLK,INTREQ
        MOVE.L  D1,D0
        MOVEM.L (SP)+,D1-D3
        RTS

; ---------------------------------------------------------------------------
; fl_expired — whether T_DRIVE has passed since the track began, or since the
; request's last PROGRESS.
; Output: Z clear once it has
; Clobbers (saved/restored): D0
; ---------------------------------------------------------------------------
fl_expired:
        MOVEM.L D0,-(SP)
        MOVE.L  DM_FL_T0,D0
        BSR     ticks_since
        CMP.L   DM_T_DRIVE,D0
        SCC     D0
        TST.B   D0
        MOVEM.L (SP)+,D0                ; MOVEM to registers leaves the CCR
        RTS

; ---------------------------------------------------------------------------
; fl_read_raw — one revolution and a sector of a track into FL_RBUF.  The
; transfer starts at a sync word.
; Input : A2 = the drive, selected with its motor on, D0.B = the track
; Output: D0.B = ST_OK, or ST_TRACK_ERROR if the seek failed or no sync came
; Clobbers (saved/restored): D1/A0
; ---------------------------------------------------------------------------
fl_read_raw:
        MOVEM.L D1/A0,-(SP)
        BSR     fl_seek
        TST.B   D0
        BNE.S   .frr_out
        MOVE.W  #ADK_DISK,ADKCON
        MOVE.W  #ADK_SET|ADK_MFMPREC|ADK_WORDSYNC|ADK_FAST,ADKCON
        MOVE.W  #SYNC_WORD,DSKSYNC
        LEA     (FL_RBUF).L,A0
        MOVE.W  #FL_READ_WORDS,D0
        MOVE.B  FL_SHIFT(A2),D1
        LSL.W   D1,D0
        BSR     fl_dma
        TST.B   D0
        BEQ.S   .frr_out
        MOVEQ   #ST_TRACK_ERROR,D0
.frr_out:
        MOVEM.L (SP)+,D1/A0
        RTS

; ---------------------------------------------------------------------------
; fl_decode — the sectors of a track from the MFM in FL_RBUF.
;
; A sector body starts after one or more sync words.  A sector is accepted
; when its format byte, track and sector number are right and both checksums
; match.  The read has the track's first sectors twice, and a sector already
; accepted is skipped.  A checksum is the exclusive or of the MFM longs, data
; bits only.
;
; Input : D0.B = the track, A1 = where sector n goes, at n x 512, A2 = the
;         drive
; Output: D0.L = bit n set for each sector n decoded
; Clobbers (saved/restored): D1-D7/A0/A3-A5
; ---------------------------------------------------------------------------
fl_decode:
        MOVEM.L D1-D7/A0/A3-A5,-(SP)
        MOVE.L  #MFM_DATA,D7
        MOVEQ   #0,D6                   ; the sectors accepted
        MOVE.W  #FL_FORMAT<<8,D4
        MOVE.B  D0,D4                   ; the format byte and the track
        LEA     (FL_RBUF).L,A0
        MOVE.L  #FL_READ_WORDS*2,D1
        MOVE.B  FL_SHIFT(A2),D2
        LSL.L   D2,D1
        LEA     -MB_LEN(A0),A3
        ADDA.L  D1,A3                   ; the last body start
.fdc_sync:
        CMPA.L  A3,A0
        BHI     .fdc_out
        CMPI.W  #SYNC_WORD,(A0)+
        BNE.S   .fdc_sync
.fdc_more:
        CMPI.W  #SYNC_WORD,(A0)
        BNE.S   .fdc_body
        ADDQ.L  #2,A0
        BRA.S   .fdc_more
.fdc_body:
        CMPA.L  A3,A0
        BHI     .fdc_out
        MOVE.L  MB_INFO(A0),D0
        MOVE.L  MB_INFO+4(A0),D1
        AND.L   D7,D0
        AND.L   D7,D1
        ADD.L   D0,D0
        OR.L    D1,D0                   ; format, track, sector, sectors to the gap
        MOVE.L  D0,D1
        SWAP    D1
        CMP.W   D4,D1
        BNE.S   .fdc_sync
        LSR.W   #8,D0                   ; the sector
        CMP.B   FL_SECTORS(A2),D0
        BCC.S   .fdc_sync
        BTST    D0,D6
        BNE.S   .fdc_next

        LEA     MB_INFO(A0),A4          ; the header and the label, 10 longs
        MOVEQ   #0,D1
        MOVEQ   #10-1,D3
.fdc_hsum:
        MOVE.L  (A4)+,D5
        EOR.L   D5,D1
        DBF     D3,.fdc_hsum
        AND.L   D7,D1
        MOVE.L  (A4)+,D2                ; A4 is at MB_HDR_SUM
        MOVE.L  (A4)+,D3
        AND.L   D7,D2
        AND.L   D7,D3
        ADD.L   D2,D2
        OR.L    D3,D2
        CMP.L   D1,D2
        BNE.S   .fdc_sync

        MOVE.L  (A4)+,D2                ; A4 is at MB_DATA_SUM
        MOVE.L  (A4)+,D3
        AND.L   D7,D2
        AND.L   D7,D3
        ADD.L   D2,D2
        OR.L    D3,D2
        MOVEQ   #0,D1
        MOVE.W  #256-1,D3
.fdc_dsum:
        MOVE.L  (A4)+,D5
        EOR.L   D5,D1
        DBF     D3,.fdc_dsum
        AND.L   D7,D1
        CMP.L   D1,D2
        BNE.S   .fdc_sync

        MOVE.W  D0,D1
        LSL.W   #8,D1
        ADD.W   D1,D1                   ; x SECTOR_SIZE
        LEA     (A1,D1.W),A4
        LEA     MB_DATA(A0),A5
        MOVEQ   #SECTOR_SIZE/4-1,D3
.fdc_data:
        MOVE.L  SECTOR_SIZE(A5),D2      ; the even bits
        MOVE.L  (A5)+,D1                ; the odd bits
        AND.L   D7,D1
        AND.L   D7,D2
        ADD.L   D1,D1
        OR.L    D2,D1
        MOVE.L  D1,(A4)+
        DBF     D3,.fdc_data
        BSET    D0,D6
.fdc_next:
        LEA     MB_LEN(A0),A0
        BRA     .fdc_sync
.fdc_out:
        MOVE.L  D6,D0
        MOVEM.L (SP)+,D1-D7/A0/A3-A5
        RTS

; ---------------------------------------------------------------------------
; fl_read_track — the sectors of a track into the buffer at A1.
;
; The track is read until every sector requested has decoded, up to
; FL_READ_TRIES times, with the heads recalibrated before the try after
; FL_READ_RECAL.  A sector decoded in one try is kept in the next, since its
; checksums matched.
;
; Input : A2 = the drive, selected with its motor on, D0.B = the track,
;         D1.L = bit n set for each sector n to read, A1 = where sector n
;         goes, at n x 512
; Output: D0.B = ST_OK, ST_TRACK_ERROR or ST_DRIVE_TIMEOUT, DM_FL_GOOD = the
;         sectors decoded
; Clobbers (saved/restored): D2-D3
; ---------------------------------------------------------------------------
fl_read_track:
        MOVEM.L D2-D3,-(SP)
        MOVE.B  D0,D2
        MOVEQ   #0,D3
        CLR.L   DM_FL_GOOD
.frt_try:
        BSR     fl_expired
        BNE.S   .frt_late
        CMPI.B  #FL_READ_RECAL,D3
        BNE.S   .frt_read
        MOVE.B  #FL_CYL_UNKNOWN,FL_CYL(A2)
.frt_read:
        TST.B   D3
        BEQ.S   .frt_raw
        ADDQ.W  #1,DM_FL_RETRIES
.frt_raw:
        MOVE.B  D2,D0
        BSR     fl_read_raw
        TST.B   D0
        BNE.S   .frt_again
        MOVE.B  D2,D0
        BSR     fl_decode
        OR.L    D0,DM_FL_GOOD
        MOVE.L  DM_FL_GOOD,D0
        AND.L   D1,D0
        CMP.L   D1,D0
        BEQ.S   .frt_ok
.frt_again:
        ADDQ.B  #1,D3
        CMPI.B  #FL_READ_TRIES,D3
        BCS.S   .frt_try
        MOVEQ   #ST_TRACK_ERROR,D0
        BRA.S   .frt_out
.frt_late:
        MOVEQ   #ST_DRIVE_TIMEOUT,D0
        BRA.S   .frt_out
.frt_ok:
        MOVEQ   #ST_OK,D0
.frt_out:
        MOVEM.L (SP)+,D2-D3
        RTS

; ---------------------------------------------------------------------------
; fl_encode — FL_TRACK as an Amiga track in FL_WBUF.
;
; The data bits go in first, then a pass adds the clock bits: a clock bit is
; 1 where the data bits either side of it are both 0.  The sync words break that
; rule, so they go in last.
;
; Input : D0.B = the track, A2 = the drive
; Clobbers (saved/restored): D0-D7/A0-A1/A4
; ---------------------------------------------------------------------------
fl_encode:
        MOVEM.L D0-D7/A0-A1/A4,-(SP)
        MOVE.L  #MFM_DATA,D7
        MOVE.B  D0,D5
        MOVEQ   #0,D2
        MOVE.B  FL_SHIFT(A2),D2
        LEA     (FL_WBUF).L,A0
        LEA     (FL_TRACK).L,A1
        MOVE.W  #FL_GAP/4,D3
        LSL.W   D2,D3
        SUBQ.W  #1,D3
.fe_gap:
        CLR.L   (A0)+
        DBF     D3,.fe_gap

        MOVEQ   #0,D6                   ; the sector
.fe_sector:
        CLR.L   (A0)+                   ; two bytes of 0
        MOVE.L  #SYNC_LONG&MFM_DATA,(A0)+
        MOVEQ   #0,D0                   ; $FF, track, sector, sectors to the gap
        MOVE.B  #FL_FORMAT,D0
        LSL.W   #8,D0
        MOVE.B  D5,D0
        SWAP    D0
        MOVE.B  D6,D0
        LSL.W   #8,D0
        MOVE.B  FL_SECTORS(A2),D0
        SUB.B   D6,D0
        MOVE.L  D0,D1
        LSR.L   #1,D1
        AND.L   D7,D1
        AND.L   D7,D0
        MOVE.L  D1,(A0)+
        MOVE.L  D0,(A0)+
        EOR.L   D1,D0                   ; the header checksum, the label being 0
        MOVEQ   #8-1,D3
.fe_label:
        CLR.L   (A0)+
        DBF     D3,.fe_label
        CLR.L   (A0)+                   ; a checksum has no odd bits
        MOVE.L  D0,(A0)+
        MOVEA.L A0,A4                   ; where the data checksum goes
        ADDQ.L  #8,A0
        MOVEQ   #0,D4
        MOVEQ   #SECTOR_SIZE/4-1,D3
.fe_data:
        MOVE.L  (A1)+,D0
        MOVE.L  D0,D1
        LSR.L   #1,D1
        AND.L   D7,D1
        AND.L   D7,D0
        MOVE.L  D1,(A0)
        MOVE.L  D0,SECTOR_SIZE(A0)
        ADDQ.L  #4,A0
        EOR.L   D1,D4
        EOR.L   D0,D4
        DBF     D3,.fe_data
        LEA     SECTOR_SIZE(A0),A0
        CLR.L   (A4)+
        MOVE.L  D4,(A4)
        ADDQ.B  #1,D6
        CMP.B   FL_SECTORS(A2),D6
        BCS     .fe_sector
        CLR.L   (A0)

        MOVE.L  #FL_GAP,D0
        LSL.L   D2,D0
        LEA     (FL_WBUF+MS_SYNC).L,A1
        ADDA.L  D0,A1                   ; the first sector's sync words
        MOVE.L  #FL_TRACK_MFM,D3
        LSL.L   D2,D3
        LSR.L   #2,D3                   ; the longs and the long of 0, less 1

        ; The clock bits.  ROXR brings in the last data bit of the long before.
        LEA     (FL_WBUF).L,A0
        MOVE.L  #MFM_CLOCK,D6
        MOVE    #0,CCR                  ; X = 0, the bit before the track
.fe_clock:
        MOVE.L  (A0),D0
        MOVE.L  D0,D2
        ROXR.L  #1,D2                   ; the data bit before each clock bit
        MOVE.L  D0,D1
        ADD.L   D1,D1                   ; the data bit after it
        OR.L    D2,D1
        NOT.L   D1
        AND.L   D6,D1
        OR.L    D1,D0
        MOVE.L  D0,(A0)+
        LSR.W   #1,D0                   ; X = the last data bit
        DBF     D3,.fe_clock

        MOVEQ   #0,D3
        MOVE.B  FL_SECTORS(A2),D3
        SUBQ.W  #1,D3
.fe_sync:
        MOVE.L  #SYNC_LONG,(A1)
        LEA     MFM_SECTOR(A1),A1
        DBF     D3,.fe_sync
        MOVEM.L (SP)+,D0-D7/A0-A1/A4
        RTS

; ---------------------------------------------------------------------------
; fl_put_track — FL_WBUF written to a track once, with precompensation from
; FL_PRECOMP_CYL, and the pause after it.
; Input : A2 = the drive, selected with its motor on, D0.B = the track
; Output: D0.B = 0 once written, 1 if DSKBLK didn't come, or ST_TRACK_ERROR
;         if the seek fails
; Clobbers (saved/restored): D1-D2/A0
; ---------------------------------------------------------------------------
fl_put_track:
        MOVEM.L D1-D2/A0,-(SP)
        MOVE.B  D0,D2
        BSR     fl_seek
        TST.B   D0
        BNE.S   .fpt_out
        MOVE.W  #ADK_DISK,ADKCON
        MOVE.W  #ADK_SET|ADK_MFMPREC|ADK_FAST,D0
        CMPI.B  #FL_PRECOMP_CYL*2,D2
        BCS.S   .fpt_adk
        ORI.W   #ADK_PRECOMP_140,D0
.fpt_adk:
        MOVE.W  D0,ADKCON
        LEA     (FL_WBUF).L,A0
        MOVE.W  #FL_TRACK_MFM/2,D0
        MOVE.B  FL_SHIFT(A2),D1
        LSL.W   D1,D0
        ADDI.W  #DSKLEN_WR|2,D0         ; and the long of 0
        BSR     fl_dma
        MOVE.B  D0,D1
        MOVEQ   #FL_WRITE_TICKS,D0
        BSR     tick_wait
        MOVE.B  D1,D0
.fpt_out:
        MOVEM.L (SP)+,D1-D2/A0
        RTS

; ---------------------------------------------------------------------------
; fl_write_track — FL_TRACK written to a track and verified.
;
; The track is written whole, from FL_WBUF, then read into FL_VERIFY as a
; READ reads it, with the same retries, and compared.  If any sector differs or
; fails to decode, the track is written again, up to FL_WRITE_TRIES times.
;
; Input : A2 = the drive, selected with its motor on, D0.B = the track
; Output: D0.B = ST_OK, ST_TRACK_ERROR or ST_DRIVE_TIMEOUT
; Clobbers (saved/restored): D1-D3/A0-A1
; ---------------------------------------------------------------------------
fl_write_track:
        MOVEM.L D1-D3/A0-A1,-(SP)
        MOVE.B  D0,D2
        BSR     fl_encode
        MOVEQ   #0,D3
.fwt_try:
        BSR     fl_expired
        BNE     .fwt_late
        TST.B   D3
        BEQ.S   .fwt_put
        ADDQ.W  #1,DM_FL_RETRIES
.fwt_put:
        MOVE.B  D2,D0
        BSR     fl_put_track
        CMPI.B  #ST_TRACK_ERROR,D0
        BEQ.S   .fwt_out
        TST.B   D0
        BNE.S   .fwt_again

        MOVE.B  D2,D0
        MOVE.L  FL_MASK(A2),D1
        LEA     (FL_VERIFY).L,A1
        BSR     fl_read_track
        CMPI.B  #ST_DRIVE_TIMEOUT,D0
        BEQ.S   .fwt_out
        TST.B   D0
        BNE.S   .fwt_again
        LEA     (FL_TRACK).L,A0
        MOVEQ   #0,D1
        MOVE.B  FL_SECTORS(A2),D1
        LSL.W   #7,D1                   ; x SECTOR_SIZE / 4
        SUBQ.W  #1,D1
.fwt_cmp:
        CMPM.L  (A0)+,(A1)+
        DBNE    D1,.fwt_cmp
        BEQ.S   .fwt_ok
.fwt_again:
        ADDQ.B  #1,D3
        CMPI.B  #FL_WRITE_TRIES,D3
        BCS     .fwt_try
        MOVEQ   #ST_TRACK_ERROR,D0
        BRA.S   .fwt_out
.fwt_late:
        MOVEQ   #ST_DRIVE_TIMEOUT,D0
        BRA.S   .fwt_out
.fwt_ok:
        MOVEQ   #ST_OK,D0
.fwt_out:
        MOVEM.L (SP)+,D1-D3/A0-A1
        RTS

; ---------------------------------------------------------------------------
; fl_range — whether a TRACK address and COUNT sectors from it are on the disk
; in the drive.  A track has the sectors of the Amiga's track format at the
; disk's density.
; Input : A0 = the ADDRESS, A2 = the drive, with a disk in it, D2.L = COUNT, 1
;         to MAX_COUNT
; Output: D0.B = ST_OK or ST_OUT_OF_RANGE, D1.L = the address as fl_start reads
;         it, the track in its high word and the first sector in its low word
; Clobbers (saved/restored): D3-D4
; ---------------------------------------------------------------------------
fl_range:
        MOVEM.L D3-D4,-(SP)
        MOVEQ   #ST_OUT_OF_RANGE,D0
        CMPI.W  #FL_CYLS,AD_TRACK(A0)
        BCC.S   .fra_out
        CMPI.B  #FL_HEADS,AD_SIDE(A0)
        BCC.S   .fra_out
        TST.B   AD_DRIVE_NUMBER(A0)
        BNE.S   .fra_out
        MOVEQ   #0,D3
        MOVE.W  AD_SECTOR(A0),D3
        ADD.L   D2,D3
        MOVEQ   #0,D4
        MOVE.B  FL_SECTORS(A2),D4
        CMP.L   D4,D3
        BHI.S   .fra_out
        MOVE.W  AD_TRACK(A0),D1
        ADD.W   D1,D1
        ADD.B   AD_SIDE(A0),D1
        SWAP    D1
        MOVE.W  AD_SECTOR(A0),D1
        MOVEQ   #ST_OK,D0
.fra_out:
        MOVEM.L (SP)+,D3-D4
        RTS

; ---------------------------------------------------------------------------
; fl_start — starts a request's track: the motor on, T_DRIVE counted from here
; and the track marked in the map.
; Input : A2 = the drive, D1.L = the address from fl_range, D2.L = COUNT
; Output: D3.L = the track, D4.L = the first sector, D6.L = COUNT, D7.L = a bit
;         for each of the sectors
; Clobbers (saved/restored): D0
; ---------------------------------------------------------------------------
fl_start:
        MOVE.L  D0,-(SP)
        BSR     tod_now
        MOVE.L  D0,DM_FL_T0
        BSR     fl_motor_on
        MOVE.L  D1,D3
        CLR.W   D3
        SWAP    D3
        MOVEQ   #0,D4
        MOVE.W  D1,D4
        MOVE.L  D2,D6
        MOVEQ   #1,D7
        LSL.L   D6,D7
        SUBQ.L  #1,D7
        LSL.L   D4,D7
        MOVEQ   #MAP_CUR,D0
        BSR     map_mark
        MOVE.L  (SP)+,D0
        RTS

; ---------------------------------------------------------------------------
; fl_failed — the track marked in the map and DM_ATA_ELAPSED for a command
; that failed.
; Input : D3.B = the track, A2 = the drive
; Clobbers (saved/restored): D0
; ---------------------------------------------------------------------------
fl_failed:
        MOVE.L  D0,-(SP)
        MOVEQ   #MAP_ERR,D0
        BSR     map_mark
        MOVE.L  DM_CMD_T0,D0
        BSR     note_elapsed
        MOVE.L  (SP)+,D0
        RTS

; ---------------------------------------------------------------------------
; fl_at — where a sector is in FL_TRACK.
; Input : D4.W = the sector
; Output: A1 = its first byte
; Clobbers (saved/restored): D0
; ---------------------------------------------------------------------------
fl_at:
        MOVE.L  D0,-(SP)
        LEA     (FL_TRACK).L,A1
        MOVE.W  D4,D0
        LSL.W   #8,D0
        ADD.W   D0,D0                   ; x SECTOR_SIZE
        ADDA.W  D0,A1
        MOVE.L  (SP)+,D0
        RTS

; ---------------------------------------------------------------------------
; fl_cached — whether FL_TRACK holds track D3.B of the drive at A2.
; Output: Z set if it does
; Clobbers (saved/restored): D0
; ---------------------------------------------------------------------------
fl_cached:
        MOVEM.L D0,-(SP)
        MOVE.B  FL_UNIT(A2),D0
        CMP.B   DM_FL_CUNIT,D0
        BNE.S   .fc_out
        CMP.B   DM_FL_CTRACK,D3
.fc_out:
        MOVEM.L (SP)+,D0
        RTS

; ---------------------------------------------------------------------------
; fl_keep — FL_TRACK holds track D3.B of the drive at A2.
; Clobbers: nothing
; ---------------------------------------------------------------------------
fl_keep:
        MOVE.B  FL_UNIT(A2),DM_FL_CUNIT
        MOVE.B  D3,DM_FL_CTRACK
        RTS

; ---------------------------------------------------------------------------
; fl_get — sectors of a track into FL_TRACK, unless it holds the track.  Only
; a track decoded whole is kept there for later requests.
; Input : A2 = the drive, D3.B = the track, D1.L = bit n set for each sector n
; Output: D0.B = ST_OK, ST_TRACK_ERROR or ST_DRIVE_TIMEOUT, DM_FL_GOOD = the
;         sectors of the track FL_TRACK holds
; Clobbers (saved/restored): A1
; ---------------------------------------------------------------------------
fl_get:
        MOVE.L  A1,-(SP)
        MOVE.L  FL_MASK(A2),DM_FL_GOOD
        BSR     fl_cached
        BEQ.S   .fg_ok
        MOVE.B  #FL_NONE,DM_FL_CUNIT
        MOVE.B  D3,D0
        LEA     (FL_TRACK).L,A1
        BSR     fl_read_track
        TST.B   D0
        BNE.S   .fg_out
        MOVE.L  DM_FL_GOOD,D0
        CMP.L   FL_MASK(A2),D0
        BNE.S   .fg_ok
        BSR     fl_keep
.fg_ok:
        MOVEQ   #ST_OK,D0
.fg_out:
        MOVEA.L (SP)+,A1
        RTS

; ---------------------------------------------------------------------------
; fl_rest — the sectors of a track that a request doesn't write, into
; FL_TRACK, because a track is written whole.  FL_TRACK is no longer kept for
; later requests, since the caller changes it.
; Input : A2 = the drive, D3.B = the track, D7.L = a bit for each sector the
;         request writes
; Output: D0.B = ST_OK, ST_TRACK_ERROR or ST_DRIVE_TIMEOUT
; Clobbers (saved/restored): D1
; ---------------------------------------------------------------------------
fl_rest:
        MOVE.L  D1,-(SP)
        MOVEQ   #ST_OK,D0
        MOVE.L  FL_MASK(A2),D1
        EOR.L   D7,D1
        BEQ.S   .fre_drop
        BSR     fl_get
.fre_drop:
        MOVE.B  #FL_NONE,DM_FL_CUNIT
        MOVE.L  (SP)+,D1
        RTS

; ---------------------------------------------------------------------------
; fl_commit — FL_TRACK written to a track and verified, and the track marked in
; the map.  A track written stays in FL_TRACK.
; Input : A2 = the drive, D3.B = the track
; Output: D0.B = ST_OK, ST_TRACK_ERROR or ST_DRIVE_TIMEOUT
; Clobbers: nothing
; ---------------------------------------------------------------------------
fl_commit:
        MOVE.B  D3,D0
        BSR     fl_write_track
        TST.B   D0
        BNE     fl_failed
        MOVEQ   #MAP_DONE,D0
        BSR     map_mark
        BSR     fl_keep
        MOVEQ   #ST_OK,D0
        RTS

; ---------------------------------------------------------------------------
; fl_read — COUNT sectors of a track into A0.
;
; A READ succeeds when every sector it requests decodes, whether or not the
; rest of the track does.
;
; Input : A2 = the drive, D1.L = the address from fl_range, D2.L = COUNT, A0 =
;         where they go
; Output: D0.B = ST_OK, ST_TRACK_ERROR or ST_DRIVE_TIMEOUT.  A failure leaves
;         DM_ATA_DONE the sectors read before the first one that failed.
; Clobbers (saved/restored): D1-D7/A0-A1
; ---------------------------------------------------------------------------
fl_read:
        MOVEM.L D1-D7/A0-A1,-(SP)
        BSR     fl_start
        MOVE.L  D7,D1
        BSR     fl_get
        TST.B   D0
        BNE.S   .flr_failed
        BSR     fl_at
        MOVE.W  D6,D0
        LSL.W   #7,D0                   ; x SECTOR_SIZE / 4
        SUBQ.W  #1,D0
.flr_long:
        MOVE.L  (A1)+,(A0)+
        DBF     D0,.flr_long
        MOVEQ   #MAP_DONE,D0
        BSR     map_mark
        MOVEQ   #ST_OK,D0
        BRA.S   .flr_out

.flr_failed:
        MOVE.L  DM_FL_GOOD,D7           ; the good sectors from the first requested
        MOVEQ   #0,D5
.flr_done:
        BTST    D4,D7
        BEQ.S   .flr_set
        ADDQ.W  #1,D5
        ADDQ.W  #1,D4
        SUBQ.W  #1,D6
        BNE.S   .flr_done
.flr_set:
        MOVE.W  D5,DM_ATA_DONE
        BSR     fl_failed
.flr_out:
        MOVEM.L (SP)+,D1-D7/A0-A1
        RTS

; ---------------------------------------------------------------------------
; fl_read_most — COUNT sectors of a track into A0 for COPY_TRACK.  A sector
; that can't be read is zeros.
; Input : A2 = the drive, D1.L = the address from fl_range, D2.L = COUNT, A0 =
;         where they go
; Output: D0.B = ST_OK or ST_DRIVE_TIMEOUT, D1.L = bit n set when sector n of
;         the COUNT couldn't be read
; Clobbers (saved/restored): D2-D7/A0-A1
; ---------------------------------------------------------------------------
fl_read_most:
        MOVEM.L D2-D7/A0-A1,-(SP)
        BSR     fl_start
        MOVE.L  D7,D1
        BSR     fl_get
        CMPI.B  #ST_DRIVE_TIMEOUT,D0
        BEQ.S   .frm_late
        MOVE.L  DM_FL_GOOD,D1
        NOT.L   D1
        AND.L   D7,D1
        LSR.L   D4,D1
        MOVE.L  D1,D5
        BSR     fl_at
        SUBQ.W  #1,D6
.frm_sector:
        MOVEQ   #SECTOR_SIZE/4-1,D0
        LSR.L   #1,D5
        BCS.S   .frm_zero
.frm_long:
        MOVE.L  (A1)+,(A0)+
        DBF     D0,.frm_long
        BRA.S   .frm_next
.frm_zero:
        CLR.L   (A0)+
        DBF     D0,.frm_zero
        LEA     SECTOR_SIZE(A1),A1
.frm_next:
        DBF     D6,.frm_sector
        MOVEQ   #ST_OK,D0
        BRA.S   .frm_out
.frm_late:
        BSR     fl_failed
.frm_out:
        MOVEM.L (SP)+,D2-D7/A0-A1
        RTS

; ---------------------------------------------------------------------------
; fl_write — COUNT sectors from A0 to a track.
;
; A track is written whole.  Where the request covers part of it, the other
; sectors are read first, and if any of them fails to decode nothing is
; written.
;
; Input : A2 = the drive, D1.L = the address from fl_range, D2.L = COUNT, A0 =
;         the sectors
; Output: D0.B = ST_OK, ST_TRACK_ERROR or ST_DRIVE_TIMEOUT
; Clobbers (saved/restored): D1-D7/A0-A1
; ---------------------------------------------------------------------------
fl_write:
        MOVEM.L D1-D7/A0-A1,-(SP)
        BSR     fl_start
        BSR     fl_rest
        TST.B   D0
        BNE.S   .flw_failed
        BSR     fl_at
        MOVE.W  D6,D0
        LSL.W   #7,D0                   ; x SECTOR_SIZE / 4
        SUBQ.W  #1,D0
.flw_long:
        MOVE.L  (A0)+,(A1)+
        DBF     D0,.flw_long
        BSR     fl_commit
        BRA.S   .flw_out
.flw_failed:
        BSR     fl_failed
.flw_out:
        MOVEM.L (SP)+,D1-D7/A0-A1
        RTS

; ---------------------------------------------------------------------------
; fl_format — a track of sectors of zeros, written whole and verified.
; Input : A2 = the drive, D1.L = the address from fl_range, D2.L = COUNT, every
;         sector of the track
; Output: D0.B = ST_OK, ST_TRACK_ERROR or ST_DRIVE_TIMEOUT
; Clobbers (saved/restored): D1-D7/A1
; ---------------------------------------------------------------------------
fl_format:
        MOVEM.L D1-D7/A1,-(SP)
        BSR     fl_start
        MOVE.B  #FL_NONE,DM_FL_CUNIT
        LEA     (FL_TRACK).L,A1
        LSL.W   #7,D6                   ; x SECTOR_SIZE / 4
        SUBQ.W  #1,D6
.flf_long:
        CLR.L   (A1)+
        DBF     D6,.flf_long
        BSR     fl_commit
        MOVEM.L (SP)+,D1-D7/A1
        RTS

; ---------------------------------------------------------------------------
; fl_identify — the IDENTIFY response for the floppy drive at A2.
;
; MODEL identifies the drive, and SERIAL and FIRMWARE are spaces.
;
; Output: D0.B = ST_OK, or ST_MEDIA_CHANGED, which clears the flag
; Clobbers (saved/restored): D1/A0-A1
; ---------------------------------------------------------------------------
fl_identify:
        MOVEM.L D1/A0-A1,-(SP)
        BSR     fl_look
        TST.B   FL_CHANGED(A2)
        BEQ.S   .fid_build
        SF      FL_CHANGED(A2)
        MOVEQ   #ST_MEDIA_CHANGED,D0
        BRA     .fid_out
.fid_build:
        LEA     (TX_BUF).L,A0
        CLR.L   (A0)
        CLR.L   4(A0)
        CLR.L   8(A0)
        CLR.L   12(A0)
        CLR.L   16(A0)
        MOVE.B  #TYPE_FLOPPY,IR_TYPE(A0)
        MOVEQ   #IR_FLAG_REMOVABLE,D1
        TST.B   FL_DISK(A2)
        BEQ.S   .fid_flags
        ORI.B   #IR_FLAG_PRESENT,D1
        MOVE.B  #DENSITY_DD,IR_DENSITY(A0)
        TST.B   FL_SHIFT(A2)
        BEQ.S   .fid_wp
        MOVE.B  #DENSITY_HD,IR_DENSITY(A0)
.fid_wp:
        TST.B   FL_WP(A2)
        BEQ.S   .fid_flags
        ORI.B   #IR_FLAG_PROTECTED,D1
.fid_flags:
        MOVE.B  D1,IR_FLAGS(A0)
        MOVE.W  #SECTOR_SIZE,IR_SECTOR_SIZE(A0)
        MOVE.B  #IR_FLAG_PRESENT|IR_FLAG_PROTECTED|IR_DETECTS_CHANGE,IR_DETECTS(A0)

        LEA     IR_MODEL(A0),A1
        MOVEQ   #LEN_IR-IR_MODEL-1,D1
.fid_space:
        MOVE.B  #' ',(A1)+
        DBF     D1,.fid_space
        LEA     IR_MODEL(A0),A1
        MOVE.B  #'D',(A1)+
        MOVE.B  #'F',(A1)+
        MOVE.B  FL_UNIT(A2),D1
        ADDI.B  #'0',D1
        MOVE.B  D1,(A1)+
        LEA     (str_fl_dd).L,A0
        TST.B   FL_HD(A2)
        BEQ.S   .fid_copy
        LEA     (str_fl_hd).L,A0
.fid_copy:
        MOVE.B  (A0)+,D1
        BEQ.S   .fid_done
        MOVE.B  D1,(A1)+
        BRA.S   .fid_copy
.fid_done:
        MOVE.L  #LEN_IR,DM_RSP_LEN
        MOVEQ   #ST_OK,D0
.fid_out:
        MOVEM.L (SP)+,D1/A0-A1
        RTS

; ---------------------------------------------------------------------------
; fl_poll — while rx_frame waits, each floppy drive checked for a media change
; every MEDIA_SECS, and MEDIA_CHANGED sent for each change found since the last
; check.  nt_media sends nothing outside a session.  The motor is left as it
; is, except that fl_density turns it off.
; Clobbers (saved/restored): D0-D1/A2
; ---------------------------------------------------------------------------
fl_poll:
        MOVEM.L D0-D1/A2,-(SP)
        MOVE.L  DM_MEDIA_AT,D0
        BSR     ticks_since
        CMP.L   DM_T_MEDIA,D0
        BCS.S   .fp_done
        BSR     tod_now
        MOVE.L  D0,DM_MEDIA_AT
        LEA     (DM_FL0).W,A2
        MOVEQ   #FL_UNITS-1,D1
.fp_unit:
        CMPI.B  #DRV_FLOPPY,DRV_STATE(A2)
        BNE.S   .fp_next
        BSR     fl_look
        TST.B   FL_NOTIFY(A2)
        BEQ.S   .fp_next
        SF      FL_NOTIFY(A2)
        BSR     nt_media
.fp_next:
        LEA     DRV_SIZE(A2),A2
        DBF     D1,.fp_unit
        BSR     fl_deselect
.fp_done:
        MOVEM.L (SP)+,D0-D1/A2
        RTS

; ---------------------------------------------------------------------------
; fl_write_test — the test pattern written to COUNT sectors of a track, without
; reading it back.
;
; Where the sectors cover part of the track, the rest of it is read first, and
; if any of those sectors fails to decode nothing is written.  The track is
; written up to FL_WRITE_TRIES times until a write completes.  It isn't read
; back, so it isn't kept in FL_TRACK.
;
; Input : A2 = the drive, D1.L = the address from fl_range, D2.L = COUNT, the
;         generator at its first sector
; Output: D0.B = ST_OK, ST_TRACK_ERROR or ST_DRIVE_TIMEOUT
; Clobbers (saved/restored): D1-D7/A0-A1
; ---------------------------------------------------------------------------
fl_write_test:
        MOVEM.L D1-D7/A0-A1,-(SP)
        BSR     fl_start
        BSR     fl_rest
        TST.B   D0
        BNE.S   .fwt_failed
        BSR     fl_at
        MOVEA.L A1,A0
        MOVE.W  D6,D0
        BSR     pat_fill
        MOVE.B  D3,D0
        BSR     fl_encode
        MOVEQ   #0,D5                   ; tries
.fwt_try:
        BSR     fl_expired
        BNE.S   .fwt_late
        TST.B   D5
        BEQ.S   .fwt_write
        ADDQ.W  #1,DM_FL_RETRIES
.fwt_write:
        MOVE.B  D3,D0
        BSR     fl_put_track
        CMPI.B  #ST_TRACK_ERROR,D0
        BEQ.S   .fwt_failed
        TST.B   D0
        BEQ.S   .fwt_put
        ADDQ.B  #1,D5
        CMPI.B  #FL_WRITE_TRIES,D5
        BCS.S   .fwt_try
        MOVEQ   #ST_TRACK_ERROR,D0
        BRA.S   .fwt_failed
.fwt_put:
        MOVEQ   #MAP_DONE,D0
        BSR     map_mark
        ADD.L   D6,DM_SECT_WRITTEN
        MOVEQ   #ST_OK,D0
        BRA.S   .fwt_out
.fwt_late:
        MOVEQ   #ST_DRIVE_TIMEOUT,D0
.fwt_failed:
        BSR     fl_failed
.fwt_out:
        MOVEM.L (SP)+,D1-D7/A0-A1
        RTS

; ---------------------------------------------------------------------------
; fl_verify_test — COUNT sectors of a track read from the disk, as a READ
; reads them, and compared with the test pattern.
;
; The track is read from the disk even when FL_TRACK holds it.  A sector still
; not decoded after the tries is unreadable.
;
; Input : A2 = the drive, D1.L = the address from fl_range, D2.L = COUNT, the
;         generator at its first sector, A3 = UNREADABLE, A4 = DIFFERS, both
;         clear
; Output: D0.B = ST_OK or ST_DRIVE_TIMEOUT
; Clobbers (saved/restored): D1-D7/A0-A1
; ---------------------------------------------------------------------------
fl_verify_test:
        MOVEM.L D1-D7/A0-A1,-(SP)
        BSR     fl_start
        MOVE.B  #FL_NONE,DM_FL_CUNIT
        MOVE.L  D7,D1
        BSR     fl_get
        CMPI.B  #ST_DRIVE_TIMEOUT,D0
        BEQ.S   .fvt_late
        MOVE.L  DM_FL_GOOD,D7           ; bit 31 set when a sector fails
        BSR     fl_at
        MOVEA.L A1,A0
        MOVEQ   #0,D5                   ; the bit of the next sector
        SUBQ.W  #1,D6
.fvt_sector:
        MOVE.L  D5,D0
        BTST    D4,D7
        BEQ.S   .fvt_unreadable
        ADDQ.L  #1,DM_SECT_READ
        BSR     pat_cmp
        BEQ.S   .fvt_next
        EXG     A0,A4
        BSR     bit_set
        EXG     A0,A4
        BSET    #31,D7
        BRA.S   .fvt_next
.fvt_unreadable:
        BSR     pat_skip
        EXG     A0,A3
        BSR     bit_set
        EXG     A0,A3
        BSET    #31,D7
.fvt_next:
        LEA     SECTOR_SIZE(A0),A0
        ADDQ.W  #1,D4
        ADDQ.L  #1,D5
        DBF     D6,.fvt_sector
        MOVEQ   #MAP_DONE,D0
        TST.L   D7
        BPL.S   .fvt_mark
        MOVEQ   #MAP_ERR,D0
.fvt_mark:
        BSR     map_mark
        MOVEQ   #ST_OK,D0
        BRA.S   .fvt_out
.fvt_late:
        BSR     fl_failed
.fvt_out:
        MOVEM.L (SP)+,D1-D7/A0-A1
        RTS
