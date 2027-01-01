; amiga_dm_suspend.s — suspend mode: SUSPEND, RESUME, REBOOT and the
; instruction location
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; RAM section.  PROTOCOL.md's Suspend mode section is the specification.
;
; In suspend mode the Disk Manager ROM runs from chip RAM and reads nothing from
; the ROM but the instruction location and the RBCP command sequences, so the
; ROM can be rewritten under it.  The RAM data section is copied to chip RAM at
; start for this.  No command is sent to a drive.  The pipes are read while One
; ROM stays in command-response mode, and the instruction location is polled
; throughout.
;
; Byte o of the ROM is at CPU address CONFIG_ROM_BASE + (o xor 1), because the
; ROM is a word wide and the 68000 holds the high byte of a word first.

; ---------------------------------------------------------------------------
; cmd_suspend — check a SUSPEND request and keep its payload in SUSP_BUF.
; Suspend mode starts once the response is sent.
; execute has failed a LEN under 20.
;
; The byte fields are checked in order.  Each starts where the one before it
; ends by its LENGTH.  A field, or its BYTES, that runs past LEN is
; BAD_REQUEST.  Fields of different lengths are too, so the fields are at
; PROTOCOL.md's offsets.
;
; The back-channel region and the command page run from RBCP_BCH_START to the
; end of the ROM.  An instruction location that ends after RBCP_BCH_START is
; in one of them or past the end of the ROM.
; Output: D0.B = STATUS
; Clobbers (saved/restored): D1-D5/A0-A2
; ---------------------------------------------------------------------------
cmd_suspend:
        MOVEM.L D1-D5/A0-A2,-(SP)
        LEA     (RX_BUF+HDR_LEN).L,A0
        MOVEQ   #0,D5
        MOVE.W  (RX_BUF+F_LEN).L,D5
        MOVEQ   #ST_BAD_REQUEST,D0
        MOVEQ   #SP_RESUME,D3           ; where the field starts
        BSR     sp_field
        BCS     .cs_out
        LEA     (A0,D3.L),A1            ; REBOOT_VALUE
        BSR     sp_field
        BCS     .cs_out
        LEA     (A0,D3.L),A2            ; RESTORE
        BSR     sp_field
        BCS     .cs_out
        MOVEQ   #0,D1
        MOVE.W  SP_RESUME+BF_LENGTH(A0),D1

        CMPI.B  #CMD_RESP_RESTORE,SP_CMD_RESP(A0)
        BHI     .cs_out
        CMPI.B  #$AA,SP_RAM_SLOT(A0)    ; RBCP's reset value, never a slot
        BEQ     .cs_out
        TST.W   D1
        BEQ     .cs_out
        CMP.W   BF_LENGTH(A1),D1
        BNE     .cs_out
        MOVE.W  BF_LENGTH(A2),D4
        BEQ.S   .cs_offset
        CMP.W   D4,D1
        BNE     .cs_out
.cs_offset:
        MOVE.L  SP_OFFSET(A0),D3
        CMPI.L  #RBCP_BCH_START,D3
        BHI     .cs_out
        ADD.L   D1,D3
        CMPI.L  #RBCP_BCH_START,D3
        BHI     .cs_out
        MOVEM.L A0-A1,-(SP)
        LEA     SP_RESUME+BF_BYTES(A0),A0
        LEA     BF_BYTES(A1),A1
        MOVE.W  D1,D3
        SUBQ.W  #1,D3
.cs_same:
        CMPM.B  (A0)+,(A1)+
        DBNE    D3,.cs_same
        MOVEM.L (SP)+,A0-A1             ; MOVEM to registers leaves the CCR
        BEQ     .cs_out                 ; RESUME_VALUE equal to REBOOT_VALUE

        MOVE.L  SP_OFFSET(A0),DM_SP_OFFSET
        MOVE.W  D1,DM_SP_LEN
        MOVE.L  A1,-(SP)
        LEA     SP_RESUME+BF_BYTES(A0),A1
        BSR     loc_match
        MOVEA.L (SP)+,A1
        BEQ     .cs_out
        MOVE.L  A1,-(SP)
        LEA     BF_BYTES(A1),A1
        BSR     loc_match
        MOVEA.L (SP)+,A1
        BEQ     .cs_out

        MOVE.B  SP_CMD_RESP(A0),DM_SP_CMD_RESP
        MOVE.B  SP_RAM_SLOT(A0),DM_SP_SLOT
        MOVE.W  D4,DM_SP_RESTORE_LEN
        SUBA.L  A0,A1
        ADDA.L  #SUSP_BUF+BF_BYTES,A1
        MOVE.L  A1,DM_SP_REBOOT
        SUBA.L  A0,A2
        ADDA.L  #SUSP_BUF+BF_BYTES,A2
        MOVE.L  A2,DM_SP_RESTORE
        MOVEA.L #SUSP_BUF,A1
        LSR.L   #2,D5
        SUBQ.W  #1,D5
.cs_copy:
        MOVE.L  (A0)+,(A1)+
        DBF     D5,.cs_copy
        MOVE.B  #AFTER_SUSPEND,DM_AFTER
        MOVEQ   #ST_OK,D0
.cs_out:
        MOVEM.L (SP)+,D1-D5/A0-A2
        RTS

; ---------------------------------------------------------------------------
; sp_field — one byte field of a SUSPEND request.
; Input : A0 = the payload, D3.L = the field's offset, D5.L = LEN
; Output: C set if the field or its BYTES runs past LEN, D3.L = the offset
;         after it
; Clobbers (saved/restored): D4
; ---------------------------------------------------------------------------
sp_field:
        MOVE.L  D4,-(SP)
        MOVE.L  D3,D4
        ADDQ.L  #BF_BYTES,D4
        CMP.L   D4,D5
        BCS.S   .sf_out                 ; the LENGTH word is past LEN
        MOVEQ   #0,D4
        MOVE.W  BF_LENGTH(A0,D3.L),D4
        ADDQ.L  #3,D4
        ANDI.W  #$FFFC,D4               ; the BYTES, padded
        ADDQ.L  #BF_BYTES,D4
        ADD.L   D4,D3
        CMP.L   D3,D5                   ; C set where LEN is under the end
.sf_out:
        MOVEM.L (SP)+,D4                ; MOVEM to registers leaves the CCR
        RTS

; ---------------------------------------------------------------------------
; cmd_resume — RESUME, the resume instruction.  hdr_status has failed it
; outside suspend mode.
; Output: D0.B = STATUS
; Clobbers: nothing
; ---------------------------------------------------------------------------
cmd_resume:
        MOVE.B  #AFTER_RESUME,DM_AFTER
        MOVEQ   #ST_OK,D0
        RTS

; ---------------------------------------------------------------------------
; cmd_reboot — REBOOT, the reboot instruction.  hdr_status has failed it
; outside suspend mode.
; Output: D0.B = STATUS
; Clobbers: nothing
; ---------------------------------------------------------------------------
cmd_reboot:
        MOVE.B  #AFTER_REBOOT,DM_AFTER
        MOVEQ   #ST_OK,D0
        RTS

; ---------------------------------------------------------------------------
; after — completes SUSPEND, RESUME or REBOOT once its response is sent.
; REBOOT doesn't return.
; Clobbers (saved/restored): D0
; ---------------------------------------------------------------------------
after:
        MOVEM.L D0,-(SP)
        MOVE.B  DM_AFTER,D0
        CLR.B   DM_AFTER
        CMPI.B  #AFTER_SUSPEND,D0
        BNE.S   .af_resume
        BSR     susp_enter
        BRA.S   .af_out
.af_resume:
        CMPI.B  #AFTER_RESUME,D0
        BNE.S   .af_reboot
        MOVEQ   #0,D0
        BSR     restore_write
        BSR     susp_leave
        BRA.S   .af_out
.af_reboot:
        CMPI.B  #AFTER_REBOOT,D0
        BNE.S   .af_out
        BSR     reboot_now
.af_out:
        MOVEM.L (SP)+,D0
        RTS

; ---------------------------------------------------------------------------
; susp_enter — suspend mode, after an OK response to SUSPEND.  The session
; closes, the floppy motors stop, and command-response mode is left or kept
; as CMD_RESP sets.
;
; Suspend mode continues if an RBCP command here fails.  A resume from the
; instruction location starts with the RBCP reset sequence.
; Clobbers (saved/restored): D0
; ---------------------------------------------------------------------------
susp_enter:
        MOVEM.L D0,-(SP)
        CLR.B   DM_SESSION
        MOVEQ   #-1,D0
        BSR     fl_motors_off
        BSR     fl_deselect
        MOVE.B  #1,DM_SUSP
        CLR.B   DM_SUSP_ERR
        MOVE.B  #INSTR_NONE,DM_SUSP_SEEN
        MOVE.B  #1,DM_SUSP_PIPES
        MOVE.B  DM_SP_CMD_RESP,D0
        BEQ.S   .sn_shown               ; CMD_RESP_STAY
        CLR.B   DM_SUSP_PIPES
        CLR.L   DM_RX_LEN
        CMPI.B  #CMD_RESP_LEAVE,D0
        BNE.S   .sn_restore
        BSR     rbcp_cmd_exit_cmd_resp_ack
        BRA.S   .sn_shown
.sn_restore:
        BSR     bch_restore
.sn_shown:
        BSR     scr_refresh
        MOVEM.L (SP)+,D0
        RTS

; ---------------------------------------------------------------------------
; susp_leave — out of suspend mode.  The client opens a session with
; HELLO.
; Clobbers: nothing
; ---------------------------------------------------------------------------
susp_leave:
        CLR.B   DM_SUSP
        CLR.B   DM_SUSP_ERR
        CLR.B   DM_SUSP_PIPES
        BRA     scr_refresh             ; tail call

; ---------------------------------------------------------------------------
; susp_poll — reads the instruction location while rx_frame waits in suspend
; mode.  An instruction is executed once, when it first appears there.  A resume
; that failed is tried again only after the location has held something else.
; Clobbers (saved/restored): D0/A1
; ---------------------------------------------------------------------------
susp_poll:
        TST.B   DM_SUSP
        BEQ.S   .sp_out
        MOVEM.L D0/A1,-(SP)
        MOVEQ   #INSTR_RESUME,D0
        LEA     (SUSP_RESUME).L,A1
        BSR     loc_match
        BEQ.S   .sp_seen
        MOVEQ   #INSTR_REBOOT,D0
        MOVEA.L DM_SP_REBOOT,A1
        BSR     loc_match
        BEQ.S   .sp_seen
        MOVEQ   #INSTR_NONE,D0
.sp_seen:
        CMP.B   DM_SUSP_SEEN,D0
        BEQ.S   .sp_done
        MOVE.B  D0,DM_SUSP_SEEN
        CMPI.B  #INSTR_RESUME,D0
        BNE.S   .sp_reboot
        BSR     resume_loc
        BRA.S   .sp_done
.sp_reboot:
        CMPI.B  #INSTR_REBOOT,D0
        BNE.S   .sp_done
        BSR     reboot_now
.sp_done:
        MOVEM.L (SP)+,D0/A1
.sp_out:
        RTS

; ---------------------------------------------------------------------------
; loc_match — whether the instruction location holds the bytes at A1.
; Input : A1 = the bytes, DM_SP_OFFSET and DM_SP_LEN set
; Output: Z set if it does
; Clobbers (saved/restored): D0-D2/A0-A1
; ---------------------------------------------------------------------------
loc_match:
        MOVEM.L D0-D2/A0-A1,-(SP)
        MOVE.L  DM_SP_OFFSET,D1
        MOVE.W  DM_SP_LEN,D2
        SUBQ.W  #1,D2
.lm_byte:
        MOVE.L  D1,D0
        EORI.W  #1,D0
        ADDI.L  #CONFIG_ROM_BASE,D0
        MOVEA.L D0,A0
        ADDQ.L  #1,D1                   ; before the compare, whose Z is the result
        MOVE.B  (A0),D0
        CMP.B   (A1)+,D0
        BNE.S   .lm_out
        DBF     D2,.lm_byte             ; DBF leaves the CCR, Z set
.lm_out:
        MOVEM.L (SP)+,D0-D2/A0-A1       ; MOVEM to registers leaves the CCR
        RTS

; ---------------------------------------------------------------------------
; resume_loc — the resume instruction from the instruction location: the RBCP
; reset sequence, RESTORE, then command-response mode and the pipes again.
; If that fails the status line displays why and suspend mode continues, so
; the reboot instruction still works.
; Clobbers (saved/restored): D0
; ---------------------------------------------------------------------------
resume_loc:
        MOVEM.L D0,-(SP)
        BSR     rbcp_reset
        MOVEQ   #1,D0
        BSR     restore_write
        BSR     bch_save
        BSR     rbcp_cmd_enter_cmd_resp
        TST.B   D0
        BEQ.S   .rl_entered
        CMPI.B  #RBCP_ERR_TOKEN,RBCP_ERROR_CODE
        BNE.S   .rl_firmware
        MOVEQ   #ERR_NOT_FOUND,D0       ; the token didn't change
        BRA.S   .rl_failed
.rl_entered:
        BSR     rbcp_check_protocol_version
        TST.B   D0
        BNE.S   .rl_firmware
        BSR     find_pipes
        BEQ.S   .rl_resumed
.rl_firmware:
        MOVEQ   #ERR_FIRMWARE,D0
.rl_failed:
        ADDQ.B  #1,D0
        MOVE.B  D0,DM_SUSP_ERR
        CLR.B   DM_SUSP_PIPES
        BSR     scr_refresh
        BRA.S   .rl_out
.rl_resumed:
        CLR.L   DM_RX_LEN
        BSR     susp_leave
.rl_out:
        MOVEM.L (SP)+,D0
        RTS

; ---------------------------------------------------------------------------
; reboot_now — the reboot instruction: the RBCP reset sequence, RESTORE, then
; the Amiga started from the served image.
; Clobbers: everything
; Does not return.
; ---------------------------------------------------------------------------
reboot_now:
        BSR     rbcp_reset
        MOVEQ   #1,D0
        BSR     restore_write
        ; fall through

; ---------------------------------------------------------------------------
; amiga_reboot — the Kickstart cold reboot, without the reset line.
;
; RESET resets the chips, and the CIA's OVL then maps the ROM over chip RAM at
; 0, so the CPU no longer reads this code.  The JMP after RESET is already in
; the prefetch, and the two are in one long so a 68020 or later has fetched
; both.
; The served image is of the Disk Manager ROM's own ROM type, so it is at
; CONFIG_ROM_BASE.
; Clobbers: everything
; Does not return.
; ---------------------------------------------------------------------------
amiga_reboot:
        ORI.W   #$0700,SR
        MOVE.W  #$7FFF,INTENA
        MOVE.W  #$7FFF,INTREQ
        MOVE.W  #$7FFF,DMACON
        MOVEA.L (CONFIG_ROM_BASE+4).L,A0    ; the initial PC
        MOVEA.L (CONFIG_ROM_BASE).L,SP      ; the initial SSP
        CNOP    0,4
        RESET
        JMP     (A0)

; ---------------------------------------------------------------------------
; restore_write — RESTORE written to the instruction location in RAM_SLOT, a
; SLOT_POKE a byte.  A RESTORE of length 0 writes nothing.
; Input : D0.B = 0 in command-response mode, 1 in command mode
; Clobbers (saved/restored): D0-D3/A1
; ---------------------------------------------------------------------------
restore_write:
        MOVEM.L D0-D3/A1,-(SP)
        MOVE.W  DM_SP_RESTORE_LEN,D2
        BEQ.S   .rw_out
        MOVE.B  D0,D3
        MOVEA.L DM_SP_RESTORE,A1
        MOVE.L  DM_SP_OFFSET,D1
        SUBQ.W  #1,D2
.rw_byte:
        MOVE.B  (A1)+,RBCP_ARG0
        MOVE.L  D1,D0
        MOVE.B  D0,RBCP_ARG1
        LSR.L   #8,D0
        MOVE.B  D0,RBCP_ARG2
        LSR.L   #8,D0
        MOVE.B  D0,RBCP_ARG3
        MOVE.B  DM_SP_SLOT,RBCP_ARG4
        TST.B   D3
        BNE.S   .rw_knock
        BSR     rbcp_cmd_slot_poke
        BRA.S   .rw_next
.rw_knock:
        BSR     rbcp_cmd_slot_poke_knock
.rw_next:
        ADDQ.L  #1,D1
        DBF     D2,.rw_byte
.rw_out:
        MOVEM.L (SP)+,D0-D3/A1
        RTS

; ---------------------------------------------------------------------------
; bch_save — the back-channel region into BCH_COPY, and the complete and
; status-OK values chosen from its progress and response bytes, before
; command-response mode is entered.  Outside that mode a read of the region
; sends the device a command byte, which has no effect without a knock before
; it.
; Clobbers (saved/restored): D0-D1/A0-A1
; ---------------------------------------------------------------------------
bch_save:
        MOVEM.L D0-D1/A0-A1,-(SP)
        LEA     (BCH_COPY).W,A1
        MOVEQ   #0,D0
.bs_byte:
        BSR     rbcp_region_addr
        MOVE.B  (A0),(A1)+
        ADDQ.W  #1,D0
        CMPI.W  #CONFIG_RBCP_BCH_SIZE,D0
        BCS.S   .bs_byte
        MOVE.B  (BCH_COPY+4).W,D0       ; progress
        MOVE.B  (BCH_COPY+5).W,D1       ; response
        BSR     rbcp_choose_values
        MOVEM.L (SP)+,D0-D1/A0-A1
        RTS

; ---------------------------------------------------------------------------
; bch_restore — the back-channel region put back as BCH_COPY holds it, and
; command-response mode left.  Each byte after the response header that
; differs is written with SLOT_POKE to the active RAM slot, whose response
; changes only the header.  EXIT_CMD_RESP_RESTORE then writes the header's 8
; bytes.
;
; When the active RAM slot isn't known, only the header is written.
; Clobbers (saved/restored): D0-D2/A0-A1
; ---------------------------------------------------------------------------
bch_restore:
        MOVEM.L D0-D2/A0-A1,-(SP)
        BSR     rbcp_cmd_get_ram_info_all
        TST.B   D0
        BNE.S   .br_header
        MOVEQ   #RBCP_RAM_ACTIVE+1,D0
        MOVEQ   #0,D1
        BSR     rbcp_read_data
        MOVE.B  (CONFIG_RBCP_DATA_BUF+RBCP_RAM_ACTIVE).W,D2
        MOVEQ   #8,D1                   ; the first byte after the header
.br_byte:
        MOVE.W  D1,D0
        BSR     rbcp_region_addr
        LEA     (BCH_COPY).W,A1
        MOVE.B  (A1,D1.W),D0
        CMP.B   (A0),D0
        BEQ.S   .br_next
        MOVE.B  D0,RBCP_ARG0
        MOVE.L  #RBCP_BCH_START,D0
        ADD.W   D1,D0
        MOVE.B  D0,RBCP_ARG1
        LSR.L   #8,D0
        MOVE.B  D0,RBCP_ARG2
        LSR.L   #8,D0
        MOVE.B  D0,RBCP_ARG3
        MOVE.B  D2,RBCP_ARG4
        BSR     rbcp_cmd_slot_poke
.br_next:
        ADDQ.W  #1,D1
        CMPI.W  #CONFIG_RBCP_BCH_SIZE,D1
        BCS.S   .br_byte
.br_header:
        LEA     (BCH_COPY).W,A0
        LEA     (RBCP_ARG0).W,A1
        MOVEQ   #8-1,D0
.br_copy:
        MOVE.B  (A0)+,(A1)+
        DBF     D0,.br_copy
        MOVEQ   #8,D0
        BSR     rbcp_cmd_exit_cmd_resp_restore
        MOVEM.L (SP)+,D0-D2/A0-A1
        RTS
