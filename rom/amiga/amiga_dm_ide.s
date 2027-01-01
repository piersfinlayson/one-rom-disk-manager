; amiga_dm_ide.s — the A600's IDE drives through Gayle, by PIO
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; RAM section.  Interrupts aren't used, so every wait polls the Status
; register, bounded by the CIA-B time of day counter.
;
; A drive is addressed by LBA, in 28 bits where the sectors fit and in 48
; where the drive supports it and they don't.  A drive without LBA addressing
; is found but has no drive handle.

; ---------------------------------------------------------------------------
; drv_start — start a drive wait of D0.L ticks.
; Clobbers (saved/restored): D0
; ---------------------------------------------------------------------------
drv_start:
        MOVEM.L D0,-(SP)
        MOVE.L  D0,DM_DRV_LIMIT
        BSR     tod_now
        MOVE.L  D0,DM_DRV_START
        MOVEM.L (SP)+,D0
        RTS

; ---------------------------------------------------------------------------
; drv_expired — whether the drive wait drv_start began has run out.
; Output: Z clear once it has
; Clobbers (saved/restored): D0
; ---------------------------------------------------------------------------
drv_expired:
        MOVEM.L D0,-(SP)
        MOVE.L  DM_DRV_START,D0
        BSR     ticks_since
        CMP.L   DM_DRV_LIMIT,D0
        SCC     D0
        TST.B   D0
        MOVEM.L (SP)+,D0                ; MOVEM to registers leaves the CCR
        RTS

; ---------------------------------------------------------------------------
; tick_wait — wait at least D0.L - 1 whole ticks.  It has its own
; variables, so a drive wait in progress keeps its start and limit.
; Clobbers (saved/restored): D0
; ---------------------------------------------------------------------------
tick_wait:
        MOVEM.L D0,-(SP)
        MOVE.L  D0,DM_TW_LIMIT
        BSR     tod_now
        MOVE.L  D0,DM_TW_START
.tw_wait:
        BSR     scr_keys
        MOVE.L  DM_TW_START,D0
        BSR     ticks_since
        CMP.L   DM_TW_LIMIT,D0
        BCS.S   .tw_wait
        MOVEM.L (SP)+,D0
        RTS

; ---------------------------------------------------------------------------
; ide_wait — wait for BSY to clear, until the drive wait runs out.
;
; BSY set on return means the drive ran out of time.
;
; Output: D0.B = the Status register
; Clobbers: nothing
; ---------------------------------------------------------------------------
ide_wait:
.iw_poll:
        MOVE.B  (IDE_STATUS).L,D0
        BPL.S   .iw_out
        BSR     scr_keys
        BSR     drv_expired
        BEQ.S   .iw_poll
        MOVE.B  (IDE_STATUS).L,D0
.iw_out:
        RTS

; ---------------------------------------------------------------------------
; ide_reset — resets both drives with a software reset.  A command in progress
; is abandoned.
; Clobbers (saved/restored): D0
; ---------------------------------------------------------------------------
ide_reset:
        MOVEM.L D0,-(SP)
        MOVE.B  #ATA_NIEN|ATA_SRST,(IDE_DEVCTL).L
        MOVEQ   #SRST_TICKS,D0
        BSR     tick_wait
        MOVE.B  #ATA_NIEN,(IDE_DEVCTL).L
        MOVEQ   #SRST_AFTER_TICKS,D0
        BSR     tick_wait
        MOVEM.L (SP)+,D0
        RTS

; ---------------------------------------------------------------------------
; ide_init — reset the drives and look for a master and a slave.
; Clobbers (saved/restored): A2
; ---------------------------------------------------------------------------
ide_init:
        MOVEM.L A2,-(SP)
        BSR     ide_reset
        LEA     (DM_DRV0).W,A2
        MOVE.B  #ATA_SEL_MASTER,DRV_SELECT(A2)
        MOVE.L  #ID_MASTER,DRV_ID(A2)
        BSR     ide_probe
        LEA     (DM_DRV1).W,A2
        MOVE.B  #ATA_SEL_SLAVE,DRV_SELECT(A2)
        MOVE.L  #ID_SLAVE,DRV_ID(A2)
        BSR     ide_probe
        MOVEM.L (SP)+,A2
        RTS

; ---------------------------------------------------------------------------
; ide_probe — whether there is an ATA disk at the record's DRV_SELECT, and if
; so its IDENTIFY DEVICE data and features.
;
; With no drive at all the bus reads $FF.  A drive may hold BSY for up to
; T_DETECT after a reset, and while it does it ignores writes and every
; register reads as Status, so nothing else is tried until BSY clears.  With a
; master and no slave the master answers for the slave with a Status of 0, and
; DRDY clear rules it out.  The register test then rules out a bus that reads
; neither $FF nor 0.  A drive that fails IDENTIFY DEVICE isn't an ATA disk.
; An ATAPI drive aborts it.
;
; CAPACITY is the 48-bit one where the drive has 48-bit commands.  Its top
; word is 0 on any drive, and the rest is treated as 48 bits because the
; commands reach no further.
;
; Input : A2 = the drive's record, with DRV_SELECT and DRV_ID set
; Clobbers (saved/restored): D0-D3/A0-A1
; ---------------------------------------------------------------------------
ide_probe:
        MOVEM.L D0-D3/A0-A1,-(SP)
        MOVE.B  #DRV_NONE,DRV_STATE(A2)
        MOVE.B  DRV_SELECT(A2),(IDE_SELECT).L
        MOVE.B  (IDE_STATUS).L,D0
        CMPI.B  #$FF,D0
        BEQ     .ip_out

        MOVE.L  DM_T_DETECT,D0
        BSR     drv_start
        BSR     ide_wait
        TST.B   D0
        BMI     .ip_out
        BTST    #ATA_DRDY,D0
        BEQ     .ip_out

        MOVE.B  #$55,(IDE_NSECT).L
        MOVE.B  #$AA,(IDE_LBA0).L
        MOVE.B  #$AA,(IDE_NSECT).L
        MOVE.B  #$55,(IDE_LBA0).L
        CMPI.B  #$AA,(IDE_NSECT).L
        BNE     .ip_out
        CMPI.B  #$55,(IDE_LBA0).L
        BNE     .ip_out

        MOVE.L  DM_T_DRIVE,D0
        BSR     drv_start
        MOVE.B  #ATA_IDENTIFY,(IDE_COMMAND).L
        TST.B   (IDE_STATUS).L          ; Status is valid 400 ns after a command
        BSR     ide_wait
        TST.B   D0
        BMI     .ip_out
        BTST    #ATA_ERR,D0
        BNE     .ip_out
        BTST    #ATA_DRQ,D0
        BEQ     .ip_out
        MOVEA.L DRV_ID(A2),A0
        BSR     ide_in_sector

        MOVEA.L DRV_ID(A2),A1
        MOVE.B  #DRV_NO_LBA,DRV_STATE(A2)
        MOVE.W  ID_CAPS*2(A1),D0
        ROR.W   #8,D0
        BTST    #ID_CAPS_LBA,D0
        BEQ     .ip_out
        MOVE.B  #DRV_SERVED,DRV_STATE(A2)

        MOVE.W  (ID_LBA28+1)*2(A1),D1
        ROR.W   #8,D1
        SWAP    D1
        MOVE.W  ID_LBA28*2(A1),D1
        ROR.W   #8,D1
        MOVEQ   #0,D3                   ; CAPACITY bits 32 to 63

        CLR.B   DRV_LBA48(A2)
        CLR.B   DRV_FLUSH(A2)
        MOVE.W  ID_CMDSET2*2(A1),D0
        ROR.W   #8,D0
        MOVE.W  D0,D2
        ANDI.W  #ID_CMDSET2_CHECK,D2
        CMPI.W  #ID_CMDSET2_VALID,D2
        BNE.S   .ip_cap
        BTST    #ID_CMDSET2_FLUSH,D0
        BEQ.S   .ip_flush_ext
        MOVE.B  #ATA_FLUSH,DRV_FLUSH(A2)
        BRA.S   .ip_lba48
.ip_flush_ext:
        BTST    #ID_CMDSET2_FLUSHX,D0
        BEQ.S   .ip_lba48
        MOVE.B  #ATA_FLUSH_EXT,DRV_FLUSH(A2)
.ip_lba48:
        BTST    #ID_CMDSET2_LBA48,D0
        BEQ.S   .ip_cap
        MOVE.B  #1,DRV_LBA48(A2)
        MOVE.W  (ID_LBA48+1)*2(A1),D1
        ROR.W   #8,D1
        SWAP    D1
        MOVE.W  ID_LBA48*2(A1),D1
        ROR.W   #8,D1
        MOVE.W  (ID_LBA48+2)*2(A1),D3
        ROR.W   #8,D3
.ip_cap:
        MOVE.L  D3,DRV_CAP_HI(A2)
        MOVE.L  D1,DRV_CAP(A2)
.ip_out:
        MOVEM.L (SP)+,D0-D3/A0-A1
        RTS

; ---------------------------------------------------------------------------
; ide_in_sector — 256 words from the data register.
; Input : A0 = where they go
; Output: A0 past them
; Clobbers (saved/restored): D0/A1
; ---------------------------------------------------------------------------
ide_in_sector:
        MOVEM.L D0/A1,-(SP)
        LEA     (IDE_DATA).L,A1
        MOVEQ   #SECTOR_SIZE/32-1,D0
.is_16:
        REPT    16
        MOVE.W  (A1),(A0)+
        ENDR
        DBF     D0,.is_16
        MOVEM.L (SP)+,D0/A1
        RTS

; ---------------------------------------------------------------------------
; ide_out_sector — 256 words to the data register.
; Input : A0 = the words
; Output: A0 past them
; Clobbers (saved/restored): D0/A1
; ---------------------------------------------------------------------------
ide_out_sector:
        MOVEM.L D0/A1,-(SP)
        LEA     (IDE_DATA).L,A1
        MOVEQ   #SECTOR_SIZE/32-1,D0
.os_16:
        REPT    16
        MOVE.W  (A0)+,(A1)
        ENDR
        DBF     D0,.os_16
        MOVEM.L (SP)+,D0/A1
        RTS

; ---------------------------------------------------------------------------
; ide_timeout — a drive still busy when T_DRIVE ran out.  Its command is
; abandoned by resetting the drives.
; Input : D0.B = the Status register
; Output: D0.B = ST_DRIVE_TIMEOUT
; Clobbers: nothing
; ---------------------------------------------------------------------------
ide_timeout:
        MOVE.B  D0,DM_ATA_STATUS
        CLR.B   DM_ATA_ERROR
        MOVE.L  DM_CMD_T0,D0
        BSR     note_elapsed
        BSR     ide_reset
        MOVEQ   #ST_DRIVE_TIMEOUT,D0
        RTS

; ---------------------------------------------------------------------------
; ide_error — a drive that reported a failure or stopped following the
; protocol.  The Error register is read only where ERR is set.
; Input : D0.B = the Status register
; Output: D0.B = ST_DRIVE_ERROR
; Clobbers: nothing
; ---------------------------------------------------------------------------
ide_error:
        MOVE.B  D0,DM_ATA_STATUS
        CLR.B   DM_ATA_ERROR
        MOVE.L  D0,-(SP)
        MOVE.L  DM_CMD_T0,D0
        BSR     note_elapsed
        MOVE.L  (SP)+,D0
        BTST    #ATA_ERR,D0
        BEQ.S   .ie_out
        MOVE.B  (IDE_ERROR).L,DM_ATA_ERROR
.ie_out:
        MOVEQ   #ST_DRIVE_ERROR,D0
        RTS

; ---------------------------------------------------------------------------
; ide_ready — wait for the selected drive to be ready for a command.
; Output: D0.B = ST_OK, or a failure from ide_timeout or ide_error
; Clobbers: nothing
; ---------------------------------------------------------------------------
ide_ready:
        BSR     ide_wait
        TST.B   D0
        BMI.S   ide_timeout
        BTST    #ATA_DRDY,D0
        BEQ.S   ide_error
        MOVEQ   #ST_OK,D0
        RTS

; ---------------------------------------------------------------------------
; ide_command — select the drive and send it a read or a write.
;
; The 48-bit form is used only where the last sector is past what 28 bits
; reach.  lba_range keeps a drive without 48-bit commands within 28 bits.  A
; 48-bit command writes each register twice, the high-order byte first.
;
; Input : A2 = the drive's record, D1.L = LBA bits 0 to 31, DM_LBA_HI = LBA
;         bits 32 to 47, D2.L = COUNT, D3.B = ATA_READ or ATA_WRITE
; Output: D0.B = ST_OK with the command sent, or a failure
; Clobbers (saved/restored): D3-D4
; ---------------------------------------------------------------------------
ide_command:
        MOVEM.L D3-D4,-(SP)
        MOVE.B  DRV_SELECT(A2),D0
        MOVE.L  D1,D4
        ADD.L   D2,D4
        BCS.S   .ic_48
        TST.W   DM_LBA_HI
        BNE.S   .ic_48
        SUBQ.L  #1,D4                   ; the last sector
        CMPI.L  #LBA28_LAST,D4
        BLS.S   .ic_28
.ic_48:
        ADDQ.B  #ATA_EXT,D3
        BRA.S   .ic_select
.ic_28:
        MOVE.L  D1,D4
        SWAP    D4
        LSR.W   #8,D4
        ANDI.B  #$0F,D4                 ; LBA bits 24 to 27
        OR.B    D4,D0
.ic_select:
        MOVE.B  D3,DM_ATA_CMD
        MOVE.B  D0,(IDE_SELECT).L
        BSR     ide_ready
        TST.B   D0
        BNE.S   .ic_out

        BTST    #2,D3                   ; ATA_EXT
        BEQ.S   .ic_regs
        MOVE.W  D2,D4
        LSR.W   #8,D4
        MOVE.B  D4,(IDE_NSECT).L
        MOVE.L  D1,D4
        ROL.L   #8,D4
        MOVE.B  D4,(IDE_LBA0).L         ; bits 24 to 31
        MOVE.W  DM_LBA_HI,D4
        MOVE.B  D4,(IDE_LBA1).L         ; bits 32 to 39
        LSR.W   #8,D4
        MOVE.B  D4,(IDE_LBA2).L         ; bits 40 to 47
.ic_regs:
        MOVE.B  D2,(IDE_NSECT).L
        MOVE.B  D1,(IDE_LBA0).L
        MOVE.L  D1,D4
        LSR.L   #8,D4
        MOVE.B  D4,(IDE_LBA1).L
        MOVE.L  D1,D4
        SWAP    D4
        MOVE.B  D4,(IDE_LBA2).L
        MOVE.B  D3,(IDE_COMMAND).L
        TST.B   (IDE_STATUS).L          ; Status is valid 400 ns after a command
        MOVEQ   #ST_OK,D0
.ic_out:
        MOVEM.L (SP)+,D3-D4
        RTS

; ---------------------------------------------------------------------------
; ide_read — COUNT sectors from the drive.
;
; The drive raises DRQ for each sector in turn.  DM_ATA_DONE counts the
; sectors read before any failure, and DM_PROG_DONE every sector read.
;
; Input : A2 = the drive's record, D1.L = LBA bits 0 to 31, DM_LBA_HI = LBA
;         bits 32 to 47, D2.L = COUNT, 1 to MAX_SECTORS, A0 = the buffer
; Output: D0.B = ST_OK, ST_DRIVE_ERROR or ST_DRIVE_TIMEOUT, with DM_ATA_*
;         recording a failure
; Clobbers (saved/restored): D3/A0
; ---------------------------------------------------------------------------
ide_read:
        MOVEM.L D3/A0,-(SP)
        CLR.W   DM_ATA_DONE
        MOVE.L  DM_T_DRIVE,D0
        BSR     drv_start
        MOVEQ   #ATA_READ,D3
        BSR     ide_command
        TST.B   D0
        BNE.S   .ir_out
        MOVE.W  D2,D3
        SUBQ.W  #1,D3
.ir_sector:
        BSR     ide_wait
        TST.B   D0
        BMI.S   .ir_timeout
        BTST    #ATA_ERR,D0
        BNE.S   .ir_error
        BTST    #ATA_DF,D0
        BNE.S   .ir_error
        BTST    #ATA_DRQ,D0
        BEQ.S   .ir_error
        BSR     ide_in_sector
        ADDQ.W  #1,DM_ATA_DONE
        ADDQ.L  #1,DM_PROG_DONE
        BSR     prog_tick
        DBF     D3,.ir_sector
        BSR     ide_wait
        TST.B   D0
        BMI.S   .ir_timeout
        MOVE.B  D0,D3
        ANDI.B  #ATA_FAULT_MASK,D3
        BNE.S   .ir_error
        MOVEQ   #ST_OK,D0
        BRA.S   .ir_out
.ir_error:
        BSR     ide_error
        BRA.S   .ir_out
.ir_timeout:
        BSR     ide_timeout
.ir_out:
        MOVEM.L (SP)+,D3/A0
        RTS

; ---------------------------------------------------------------------------
; ide_write — COUNT sectors to the drive.  The write is complete when BSY
; clears after the last sector with ERR and DF clear.  DM_PROG_DONE counts
; every sector sent.
;
; The drive reports a sector's failure after it has been sent, so DM_ATA_DONE
; leaves out the last sector sent before a failure.
;
; Input : A2 = the drive's record, D1.L = LBA bits 0 to 31, DM_LBA_HI = LBA
;         bits 32 to 47, D2.L = COUNT, 1 to MAX_SECTORS, A0 = the sectors
; Output: D0.B = ST_OK, ST_DRIVE_ERROR or ST_DRIVE_TIMEOUT, with DM_ATA_*
;         recording a failure
; Clobbers (saved/restored): D3/A0
; ---------------------------------------------------------------------------
ide_write:
        MOVEM.L D3/A0,-(SP)
        CLR.W   DM_ATA_DONE
        MOVE.L  DM_T_DRIVE,D0
        BSR     drv_start
        MOVEQ   #ATA_WRITE,D3
        BSR     ide_command
        TST.B   D0
        BNE.S   .iw_out
        MOVE.W  D2,D3
        SUBQ.W  #1,D3
.iw_sector:
        BSR     ide_wait
        TST.B   D0
        BMI.S   .iw_timeout
        BTST    #ATA_ERR,D0
        BNE.S   .iw_error
        BTST    #ATA_DF,D0
        BNE.S   .iw_error
        BTST    #ATA_DRQ,D0
        BEQ.S   .iw_error
        BSR     ide_out_sector
        ADDQ.W  #1,DM_ATA_DONE
        ADDQ.L  #1,DM_PROG_DONE
        BSR     prog_tick
        DBF     D3,.iw_sector
        BSR     ide_wait
        TST.B   D0
        BMI.S   .iw_timeout
        MOVE.B  D0,D3
        ANDI.B  #ATA_FAULT_MASK,D3
        BNE.S   .iw_error
        MOVEQ   #ST_OK,D0
        BRA.S   .iw_out
.iw_error:
        BSR     ide_error
        BRA.S   .iw_failed
.iw_timeout:
        BSR     ide_timeout
.iw_failed:
        TST.W   DM_ATA_DONE
        BEQ.S   .iw_out
        SUBQ.W  #1,DM_ATA_DONE
.iw_out:
        MOVEM.L (SP)+,D3/A0
        RTS

; ---------------------------------------------------------------------------
; ide_one_sector — whether a read or write failed for one sector, and not for
; the drive or the whole command.
; Input : D0.B = the failure, with DM_ATA_* recording it
; Output: Z set if it was for one sector
; Clobbers (saved/restored): D0
; ---------------------------------------------------------------------------
ide_one_sector:
        MOVEM.L D0,-(SP)
        CMPI.B  #ST_DRIVE_ERROR,D0
        BNE.S   .ios_out
        MOVE.B  DM_ATA_STATUS,D0
        ANDI.B  #ATA_FAULT_MASK,D0
        CMPI.B  #1<<ATA_ERR,D0
        BNE.S   .ios_out
        CMPI.B  #1<<ATA_ABRT,DM_ATA_ERROR
        SEQ     D0                      ; ABRT alone is for the command
        TST.B   D0
.ios_out:
        MOVEM.L (SP)+,D0                ; MOVEM to registers leaves the CCR
        RTS

; ---------------------------------------------------------------------------
; ide_flush — write the drive's cache to the media.  A drive whose
; IDENTIFY DEVICE data doesn't list a flush command succeeds without one.
; Input : A2 = the drive's record
; Output: D0.B = ST_OK, ST_DRIVE_ERROR or ST_DRIVE_TIMEOUT, with DM_ATA_*
;         recording a failure
; Clobbers (saved/restored): D3
; ---------------------------------------------------------------------------
ide_flush:
        MOVEM.L D3,-(SP)
        CLR.W   DM_ATA_DONE
        MOVEQ   #ST_OK,D0
        MOVE.B  DRV_FLUSH(A2),D3
        BEQ.S   .if_out
        MOVE.B  D3,DM_ATA_CMD
        MOVE.L  DM_T_DRIVE,D0
        BSR     drv_start
        MOVE.B  DRV_SELECT(A2),(IDE_SELECT).L
        BSR     ide_ready
        TST.B   D0
        BNE.S   .if_out
        MOVE.B  D3,(IDE_COMMAND).L
        TST.B   (IDE_STATUS).L          ; Status is valid 400 ns after a command
        BSR     ide_wait
        TST.B   D0
        BMI.S   .if_timeout
        MOVE.B  D0,D3
        ANDI.B  #ATA_FAULT_MASK,D3
        BNE.S   .if_error
        MOVEQ   #ST_OK,D0
        BRA.S   .if_out
.if_error:
        BSR     ide_error
        BRA.S   .if_out
.if_timeout:
        BSR     ide_timeout
.if_out:
        MOVEM.L (SP)+,D3
        RTS

; ---------------------------------------------------------------------------
; ide_chunk — the sectors of a test pattern's next command: the rest of
; COUNT, or MAX_SECTORS if fewer.
; Input : D5.L = the sectors still to do
; Output: D2.L = the sectors for the command
; Clobbers: nothing
; ---------------------------------------------------------------------------
ide_chunk:
        MOVE.L  D5,D2
        CMPI.L  #MAX_SECTORS,D2
        BLS.S   .ik_out
        MOVEQ   #MAX_SECTORS,D2
.ik_out:
        RTS

; ---------------------------------------------------------------------------
; ide_advance — the LBA moved on D2.L sectors, overflowing into DM_LBA_HI.
; Input : D1.L = LBA bits 0 to 31
; Output: D1.L moved on
; Clobbers: nothing
; ---------------------------------------------------------------------------
ide_advance:
        ADD.L   D2,D1
        BCC.S   .ia_out
        ADDQ.W  #1,DM_LBA_HI
.ia_out:
        RTS

; ---------------------------------------------------------------------------
; ide_write_test — the test pattern written to COUNT sectors, MAX_SECTORS at
; a time.
;
; When the drive reports an error for a sector, the writes go on from the
; sector after it.  Any other failure ends it, with DONE 0.
;
; Input : A2 = the drive's record, D1.L = LBA bits 0 to 31, DM_LBA_HI = LBA
;         bits 32 to 47, D2.L = COUNT, the generator at its first sector, A3 =
;         UNWRITTEN, clear
; Output: D0.B = ST_OK, ST_DRIVE_ERROR or ST_DRIVE_TIMEOUT, with DM_ATA_*
;         recording a failure
; Clobbers (saved/restored): D1-D6/A0
; ---------------------------------------------------------------------------
ide_write_test:
        MOVEM.L D1-D6/A0,-(SP)
        MOVE.L  D2,D5                   ; the sectors still to do
        MOVEQ   #0,D6                   ; the bit of the next sector
.iwt_chunk:
        BSR     ide_chunk
        LEA     (PAT_BUF).L,A0
        MOVE.W  D2,D0
        BSR     pat_fill
        MOVE.L  D2,D4                   ; the sectors in PAT_BUF still to do
.iwt_write:
        MOVE.L  D4,D2
        BSR     ide_write
        MOVEQ   #0,D3
        MOVE.W  DM_ATA_DONE,D3          ; sectors written, all of them if OK
        TST.B   D0
        BEQ.S   .iwt_written
        BSR     ide_one_sector
        BNE.S   .iwt_failed
.iwt_written:
        ADD.L   D3,DM_SECT_WRITTEN
        ADD.L   D3,D6
        TST.B   D0
        BEQ.S   .iwt_moved
        MOVE.L  D6,D0                   ; the sector that failed
        EXG     A0,A3
        BSR     bit_set
        EXG     A0,A3
        ADDQ.L  #1,D6
        ADDQ.L  #1,D3
.iwt_moved:
        MOVE.L  D6,DM_PROG_DONE         ; a failed sector counts as done
        BSR     prog_tick
        MOVE.L  D3,D2
        BSR     ide_advance
        SUB.L   D3,D5
        SUB.L   D3,D4
        BEQ.S   .iwt_next
        LSL.L   #8,D3
        ADD.L   D3,D3                   ; x SECTOR_SIZE
        ADDA.L  D3,A0
        BRA.S   .iwt_write
.iwt_next:
        TST.L   D5
        BNE.S   .iwt_chunk
        MOVEQ   #ST_OK,D0
        BRA.S   .iwt_out
.iwt_failed:
        CLR.W   DM_ATA_DONE
.iwt_out:
        MOVEM.L (SP)+,D1-D6/A0
        RTS

; ---------------------------------------------------------------------------
; ide_verify_test — COUNT sectors read, MAX_SECTORS at a time, and compared
; with the test pattern.
;
; When the drive reports an error for a sector, the sectors before it are
; compared, the sector it stopped at is unreadable, and the reads go on from the
; sector after it.  An error reported after the last sector of a command leaves
; every sector read.  Any other failure ends it, with DONE 0.  After a timeout
; the drives have been reset and the next sector would wait as long.
;
; Input : A2 = the drive's record, D1.L = LBA bits 0 to 31, DM_LBA_HI = LBA
;         bits 32 to 47, D2.L = COUNT, the generator at its first sector,
;         A3 = UNREADABLE, A4 = DIFFERS, both clear
; Output: D0.B = ST_OK, ST_DRIVE_ERROR or ST_DRIVE_TIMEOUT, with DM_ATA_*
;         recording a failure
; Clobbers (saved/restored): D1-D7/A0
; ---------------------------------------------------------------------------
ide_verify_test:
        MOVEM.L D1-D7/A0,-(SP)
        MOVE.L  D2,D5                   ; the sectors still to do
        MOVEQ   #0,D6                   ; the bit of the next sector
.ivt_chunk:
        BSR     ide_chunk
        LEA     (PAT_BUF).L,A0
        BSR     ide_read
        MOVE.L  D0,D7
        TST.B   D0
        BEQ.S   .ivt_read
        BSR     ide_one_sector
        BNE.S   .ivt_failed
.ivt_read:
        MOVEQ   #0,D3
        MOVE.W  DM_ATA_DONE,D3          ; sectors read, all of them if OK
        ADD.L   D3,DM_SECT_READ
        MOVE.L  D3,D4
        BRA.S   .ivt_next
.ivt_cmp:
        BSR     pat_cmp
        BEQ.S   .ivt_same
        MOVE.L  D6,D0
        EXG     A0,A4
        BSR     bit_set
        EXG     A0,A4
.ivt_same:
        LEA     SECTOR_SIZE(A0),A0
        ADDQ.L  #1,D6
.ivt_next:
        DBF     D4,.ivt_cmp
        TST.B   D7
        BEQ.S   .ivt_moved
        CMP.L   D2,D3
        BEQ.S   .ivt_moved              ; the error came after every sector
        MOVE.L  D6,D0                   ; the sector the drive stopped at
        EXG     A0,A3
        BSR     bit_set
        EXG     A0,A3
        BSR     pat_skip
        ADDQ.L  #1,D6
        ADDQ.L  #1,D3
        ADDQ.L  #1,DM_PROG_DONE
        BSR     prog_tick               ; a failed sector counts as done
.ivt_moved:
        MOVE.L  D3,D2
        BSR     ide_advance
        SUB.L   D3,D5
        BNE.S   .ivt_chunk
        MOVEQ   #ST_OK,D0
        BRA.S   .ivt_out
.ivt_failed:
        CLR.W   DM_ATA_DONE
.ivt_out:
        MOVEM.L (SP)+,D1-D7/A0
        RTS
