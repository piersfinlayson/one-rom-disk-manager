; amiga_dm_proto.s — frames, CRCs, the pipes, notifications and the commands
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; RAM section.  PROTOCOL.md is the specification for all of it.
;
; A request is gathered in RX_BUF with its SOF at the start, so its payload is
; long aligned.  Bytes are read from the pipe only as far as the frame being
; gathered requires, so RX_BUF holds bytes past the frame only when a
; rejected frame left them to be searched again.
;
; The response to the last request executed stays in DM_RSP and TX_BUF until
; the next request is executed, so a retransmission is answered by sending it
; again.  A BAD_FRAME response and a notification are built in DM_NTF.

; ===========================================================================
; CRCs
; ===========================================================================

; ---------------------------------------------------------------------------
; crc_init — the CRC-32 table, one long for each byte value.
; Clobbers (saved/restored): D0-D2/A0
; ---------------------------------------------------------------------------
crc_init:
        MOVEM.L D0-D2/A0,-(SP)
        LEA     (CRC_TABLE).W,A0
        MOVEQ   #0,D1
.ci_entry:
        MOVE.L  D1,D0
        MOVEQ   #8-1,D2
.ci_bit:
        LSR.L   #1,D0
        BCC.S   .ci_next
        EORI.L  #$EDB88320,D0           ; 0x04C11DB7 reflected
.ci_next:
        DBF     D2,.ci_bit
        MOVE.L  D0,(A0)+
        ADDQ.W  #1,D1
        CMPI.W  #256,D1
        BCS.S   .ci_entry
        MOVEM.L (SP)+,D0-D2/A0
        RTS

; ---------------------------------------------------------------------------
; CRC_BYTE — one byte at A0 into the CRC-32 in D0.
; Input : A0 = the byte, A1 = CRC_TABLE
; Output: A0 past it
; Clobbers: D2-D3
; ---------------------------------------------------------------------------
CRC_BYTE MACRO
        MOVEQ   #0,D2
        MOVE.B  (A0)+,D2
        EOR.B   D0,D2
        ADD.W   D2,D2
        ADD.W   D2,D2
        LSR.L   #8,D0
        MOVE.L  (A1,D2.W),D3
        EOR.L   D3,D0
        ENDM

; ---------------------------------------------------------------------------
; crc32 — CRC-32/ISO-HDLC of a payload.
; Input : A0 = the bytes, D1.L = how many, a multiple of 4 from 4 to 65532
; Output: D0.L = the CRC
; Clobbers (saved/restored): D1-D4/A0-A1
; ---------------------------------------------------------------------------
crc32:
        MOVEM.L D1-D4/A0-A1,-(SP)
        LEA     (CRC_TABLE).W,A1
        MOVEQ   #-1,D0
        LSR.L   #2,D1                   ; longs still to do
.cr_block:
        BSR     scr_keys
        MOVEQ   #CRC_BLOCK_LONGS-1,D4
        CMPI.W  #CRC_BLOCK_LONGS,D1
        BCC.S   .cr_long
        MOVE.W  D1,D4
        SUBQ.W  #1,D4
.cr_long:
        CRC_BYTE
        CRC_BYTE
        CRC_BYTE
        CRC_BYTE
        DBF     D4,.cr_long
        SUBI.W  #CRC_BLOCK_LONGS,D1
        BHI.S   .cr_block
        NOT.L   D0
        MOVEM.L (SP)+,D1-D4/A0-A1
        RTS

; ---------------------------------------------------------------------------
; crc16_hdr — CRC-16/IBM-3740 of the bytes of a header before HCRC, bitwise.
; Input : A0 = the header
; Output: D0.W = the CRC
; Clobbers (saved/restored): D1-D3/A0
; ---------------------------------------------------------------------------
crc16_hdr:
        MOVEM.L D1-D3/A0,-(SP)
        MOVE.W  #$FFFF,D0
        MOVEQ   #F_HCRC-1,D2
.ch_byte:
        MOVEQ   #0,D1
        MOVE.B  (A0)+,D1
        LSL.W   #8,D1
        EOR.W   D1,D0
        MOVEQ   #8-1,D3
.ch_bit:
        ADD.W   D0,D0
        BCC.S   .ch_next
        EORI.W  #$1021,D0
.ch_next:
        DBF     D3,.ch_bit
        DBF     D2,.ch_byte
        MOVEM.L (SP)+,D1-D3/A0
        RTS

; ===========================================================================
; Receiving
; ===========================================================================

; ---------------------------------------------------------------------------
; rx_more — one PIPE_READ onto the end of RX_BUF.
;
; If the read fails the device has stopped answering, and recover resets it.
; If the read reports discarded bytes, the search for a frame starts again at
; the first byte of this read, so RX_BUF is emptied before they are added.
;
; The copy writes up to seven bytes past the end of what it adds.
;
; After the copy it waits about 100 us.  The device can miss a command that
; comes within a few microseconds of a burst of back-channel reads.
;
; In suspend mode without the pipes nothing is read.
;
; Input : D0.L = bytes to read, at least 1.  At most 256 are read.
; Output: D0.B = RX_NOTHING, RX_GOT or RX_LOST
; Clobbers (saved/restored): D1-D3/A0-A1
; ---------------------------------------------------------------------------
rx_more:
        MOVEM.L D1-D3/A0-A1,-(SP)
        TST.B   DM_SUSP
        BEQ.S   .rm_pipes
        TST.B   DM_SUSP_PIPES
        BNE.S   .rm_pipes
        MOVEQ   #RX_NOTHING,D0          ; suspend mode without the pipes
        BRA     .rm_out
.rm_pipes:
        CMPI.L  #256,D0
        BLS.S   .rm_ask
        MOVE.L  #256,D0
.rm_ask:
        MOVE.L  D0,D2                   ; 0 means 256 in the command
        MOVE.B  DM_PIPE_IN,D1
        BSR     rbcp_cmd_pipe_read
        TST.B   D0
        BEQ.S   .rm_read
        BSR     recover
        MOVEQ   #RX_NOTHING,D0
        BRA.S   .rm_out

.rm_read:
        MOVEQ   #RX_GOT,D3
        MOVE.B  (RX_FLAGS_ABS).L,D1
        BTST    #0,D1                   ; RBCP_PIPE_READ_FLAG_OVERRUN
        BEQ.S   .rm_count
        CLR.L   DM_RX_LEN
        MOVEQ   #RX_LOST,D3
.rm_count:
        BTST    #1,D1                   ; RBCP_PIPE_READ_FLAG_FULL
        BNE.S   .rm_add
        MOVEQ   #0,D2
        MOVE.B  (RX_COUNT_ABS).L,D2
        BNE.S   .rm_add
        CMPI.B  #RX_LOST,D3
        BEQ.S   .rm_at                  ; bytes discarded, none read
        MOVEQ   #RX_NOTHING,D0          ; an empty pipe
        BRA.S   .rm_out
.rm_add:
        LEA     (RX_BUF).L,A1
        ADDA.L  DM_RX_LEN,A1
        ADD.L   D2,DM_RX_LEN
        LEA     (RX_DATA_ABS).L,A0
        MOVE.W  D2,D1
        ADDQ.W  #7,D1
        LSR.W   #3,D1
        SUBQ.W  #1,D1
.rm_copy:
        MOVEP.L 1(A0),D0                ; bytes 0, 2, 4 and 6
        MOVEP.L D0,0(A1)
        MOVEP.L 0(A0),D0                ; bytes 1, 3, 5 and 7
        MOVEP.L D0,1(A1)
        ADDQ.L  #8,A0
        ADDQ.L  #8,A1
        DBF     D1,.rm_copy
        MOVE.W  #RX_PAUSE-1,D1
.rm_pause:
        DBF     D1,.rm_pause
.rm_at:
        BSR     tod_now
        MOVE.L  D0,DM_RX_AT
        MOVE.L  D0,DM_SESS_AT           ; any byte restarts T_SESSION
        MOVE.L  D3,D0
.rm_out:
        MOVEM.L (SP)+,D1-D3/A0-A1
        RTS

; ---------------------------------------------------------------------------
; rx_need — read until RX_BUF holds D0.L bytes.
;
; RX_BUF starts with a SOF whenever this is called, so a frame is part read
; and T_IDLE applies.
;
; Input : D0.L = the bytes RX_BUF must hold
; Output: D0.B = NEED_OK, NEED_IDLE or NEED_LOST
; Clobbers (saved/restored): D1
; ---------------------------------------------------------------------------
rx_need:
        MOVEM.L D1,-(SP)
        MOVE.L  D0,D1
.rn_more:
        BSR     scr_keys
        MOVE.L  D1,D0
        SUB.L   DM_RX_LEN,D0
        BLS.S   .rn_ok
        BSR     rx_more
        CMPI.B  #RX_GOT,D0
        BEQ.S   .rn_more
        CMPI.B  #RX_LOST,D0
        BEQ.S   .rn_lost
        MOVE.L  DM_RX_AT,D0
        BSR     ticks_since
        CMP.L   DM_T_IDLE,D0
        BCS.S   .rn_more
        MOVEQ   #NEED_IDLE,D0
        BRA.S   .rn_out
.rn_lost:
        MOVEQ   #NEED_LOST,D0
        BRA.S   .rn_out
.rn_ok:
        MOVEQ   #NEED_OK,D0
.rn_out:
        MOVEM.L (SP)+,D1
        RTS

; ---------------------------------------------------------------------------
; rx_seek — drop the bytes before the first SOF at or after offset D0.L of
; RX_BUF, so RX_BUF starts with it.  RX_BUF is emptied if there is none.
; Clobbers (saved/restored): D0-D1/A0-A1
; ---------------------------------------------------------------------------
rx_seek:
        MOVEM.L D0-D1/A0-A1,-(SP)
        MOVE.L  DM_RX_LEN,D1
        LEA     (RX_BUF).L,A0
        LEA     (A0,D0.L),A1
.rs_find:
        CMP.L   D1,D0
        BCC.S   .rs_none
        CMPI.B  #SOF,(A1)+
        BEQ.S   .rs_found
        ADDQ.L  #1,D0
        BRA.S   .rs_find
.rs_none:
        CLR.L   DM_RX_LEN
        BRA.S   .rs_out
.rs_found:
        TST.L   D0
        BEQ.S   .rs_out
        SUBQ.L  #1,A1
        SUB.L   D0,D1
        MOVE.L  D1,DM_RX_LEN
.rs_move:
        MOVE.B  (A1)+,(A0)+
        SUBQ.L  #1,D1
        BNE.S   .rs_move
.rs_out:
        MOVEM.L (SP)+,D0-D1/A0-A1
        RTS

; ---------------------------------------------------------------------------
; rx_consume — removes the request at the start of RX_BUF.
; Clobbers (saved/restored): D0-D1/A0-A1
; ---------------------------------------------------------------------------
rx_consume:
        MOVEM.L D0-D1/A0-A1,-(SP)
        MOVE.L  DM_FRAME_LEN,D0
        BSR     rx_seek
        MOVEM.L (SP)+,D0-D1/A0-A1
        RTS

; ---------------------------------------------------------------------------
; rx_skip — discard the D0.L bytes after the header at the start of RX_BUF
; without searching them, and leave what follows in RX_BUF.
;
; It stops early when no byte arrives for T_IDLE, or at a read that reports
; discarded bytes, whose data are then searched.
;
; Input : D0.L = the bytes to discard
; Clobbers (saved/restored): D0-D1
; ---------------------------------------------------------------------------
rx_skip:
        MOVEM.L D0-D1,-(SP)
        ADDI.L  #HDR_LEN,D0
        CMP.L   DM_RX_LEN,D0
        BHI.S   .rk_more
        BSR     rx_seek                 ; all of them have arrived
        BRA.S   .rk_out
.rk_more:
        SUB.L   DM_RX_LEN,D0
        MOVE.L  D0,D1                   ; the bytes still to come
.rk_read:
        BSR     scr_keys
        CLR.L   DM_RX_LEN
        MOVE.L  D1,D0
        BSR     rx_more
        CMPI.B  #RX_LOST,D0
        BEQ.S   .rk_out
        CMPI.B  #RX_GOT,D0
        BNE.S   .rk_idle
        SUB.L   DM_RX_LEN,D1            ; a read never goes past them
        BHI.S   .rk_read
        CLR.L   DM_RX_LEN
        BRA.S   .rk_out
.rk_idle:
        MOVE.L  DM_RX_AT,D0
        BSR     ticks_since
        CMP.L   DM_T_IDLE,D0
        BCS.S   .rk_read
.rk_out:
        MOVEM.L (SP)+,D0-D1
        RTS

; ---------------------------------------------------------------------------
; rx_frame — wait for an intact frame and leave it at the start of RX_BUF,
; with its whole length in DM_FRAME_LEN.
;
; Until a frame's first byte arrives this also handles the session's timeout,
; the media change check, the floppy motor, the instruction location and the
; screen.
;
; A header is rejected when it fails its CRC, its LEN isn't a multiple of 4,
; or T_IDLE passes before it is complete.  Its SOF is dropped and the search
; starts again at the byte after it, so the bytes read since are searched
; again.
;
; A frame with a correct header is rejected when its payload fails its CRC or
; T_IDLE passes before it is complete.  Every byte read for it is dropped and
; the search starts at the byte after it, so a frame inside its payload is
; never executed.  A failed payload CRC is answered with BAD_FRAME.
;
; A header with a LEN larger than RX_BUF can hold is answered by too_long at
; once, and the LEN + 4 bytes after it are discarded unsearched.
; Clobbers (saved/restored): D0-D1/A0
; ---------------------------------------------------------------------------
rx_frame:
        MOVEM.L D0-D1/A0,-(SP)
.rf_hunt:
        MOVEQ   #0,D0
        BSR     rx_seek
        TST.L   DM_RX_LEN
        BNE.S   .rf_sof
        BSR     sess_idle
        BSR     fl_poll
        BSR     fl_idle
        BSR     susp_poll
        BSR     scr_idle
        MOVE.L  #256,D0                 ; as much as one read returns
        BSR     rx_more
        BRA.S   .rf_hunt

.rf_sof:
        MOVEQ   #HDR_LEN,D0
        BSR     rx_need
        CMPI.B  #NEED_LOST,D0
        BEQ.S   .rf_hunt
        TST.B   D0
        BNE     .rf_reject
        LEA     (RX_BUF).L,A0
        MOVE.W  F_LEN(A0),D1
        ANDI.W  #3,D1
        BNE     .rf_reject
        BSR     crc16_hdr
        CMP.W   F_HCRC(A0),D0
        BNE     .rf_reject

        MOVEQ   #0,D1
        MOVE.W  F_LEN(A0),D1
        CMPI.L  #RX_MAX_LEN,D1
        BLS.S   .rf_fits
        BSR     too_long
        MOVE.L  D1,D0
        ADDQ.L  #CRC_LEN,D0
        BSR     rx_skip
        BRA.S   .rf_count
.rf_fits:
        MOVE.L  D1,D0
        BEQ.S   .rf_whole
        ADDQ.L  #CRC_LEN,D0
.rf_whole:
        ADDI.L  #HDR_LEN,D0
        MOVE.L  D0,DM_FRAME_LEN
        BSR     rx_need
        CMPI.B  #NEED_LOST,D0
        BEQ     .rf_hunt
        TST.B   D0
        BNE.S   .rf_discard

        TST.L   D1
        BEQ.S   .rf_good
        LEA     HDR_LEN(A0),A0
        BSR     crc32
        CMP.L   (A0,D1.L),D0
        BEQ.S   .rf_good
        BSR     tx_bad_frame
        BRA.S   .rf_discard

.rf_good:
        MOVEM.L (SP)+,D0-D1/A0
        RTS

.rf_reject:
        MOVEQ   #1,D0
        BRA.S   .rf_drop
.rf_discard:
        MOVE.L  DM_FRAME_LEN,D0
.rf_drop:
        BSR     rx_seek
.rf_count:
        ADDQ.L  #1,DM_BAD_FRAMES
        BRA     .rf_hunt

; ===========================================================================
; Sending
; ===========================================================================

; ---------------------------------------------------------------------------
; pipe_send — sends bytes to the client, four in each PIPE_WRITE.
;
; PIPE_WRITE writes all four bytes or none, so after a failure the same four
; are sent again.  The frame is abandoned when every write has failed for
; T_STALL, and when the device stops answering, because the last write may or
; may not have worked.  Either way the client retransmits the request.
;
; Input : A0 = the bytes, even, D0.L = how many, a multiple of 4
; Output: D0.B = 0 sent, 1 abandoned
; Clobbers (saved/restored): D1-D2/A0
; ---------------------------------------------------------------------------
pipe_send:
        MOVEM.L D1-D2/A0,-(SP)
        MOVE.L  D0,D2
        CLR.B   DM_STALLED
        TST.B   DM_SUSP
        BEQ.S   .ps_chunk
        TST.B   DM_SUSP_PIPES
        BEQ.S   .ps_abandon
.ps_chunk:
        TST.B   D2                      ; every 256 bytes
        BNE.S   .ps_write
        BSR     scr_keys
.ps_write:
        MOVE.L  (A0),RBCP_ARG0
        MOVEQ   #RBCP_PIPE_WRITE_MAX,D0
        MOVE.B  DM_PIPE_OUT,D1
        BSR     rbcp_cmd_pipe_write
        TST.B   D0
        BEQ.S   .ps_taken
        CMPI.B  #RBCP_ERR_RESPONSE,RBCP_ERROR_CODE
        BNE.S   .ps_lost
        TST.B   DM_STALLED
        BNE.S   .ps_stalled
        MOVE.B  #1,DM_STALLED
        BSR     tod_now
        MOVE.L  D0,DM_TX_AT
        BRA.S   .ps_chunk
.ps_stalled:
        BSR     scr_keys
        MOVE.L  DM_TX_AT,D0
        BSR     ticks_since
        CMP.L   DM_T_STALL,D0
        BCS.S   .ps_chunk
        MOVEQ   #1,D0
        BRA.S   .ps_out
.ps_lost:
        BSR     recover
.ps_abandon:
        MOVEQ   #1,D0
        BRA.S   .ps_out
.ps_taken:
        CLR.B   DM_STALLED
        ADDQ.L  #4,A0
        SUBQ.L  #4,D2
        BNE.S   .ps_chunk
        MOVEQ   #0,D0
.ps_out:
        MOVEM.L (SP)+,D1-D2/A0
        RTS

; ---------------------------------------------------------------------------
; hdr_build — a frame header and its HCRC.
; Input : A0 = the header, even, D0.B = STATUS, D1.B = MESSAGE_TYPE,
;         D2.W = SEQ, D3.W = LEN
; Clobbers: nothing
; ---------------------------------------------------------------------------
hdr_build:
        MOVE.L  D0,-(SP)
        MOVE.B  #SOF,F_SOF(A0)
        MOVE.B  D1,F_TYPE(A0)
        MOVE.W  D2,F_SEQ(A0)
        MOVE.B  D0,F_STATUS(A0)
        CLR.B   F_FLAGS(A0)
        MOVE.W  D3,F_LEN(A0)
        CLR.L   F_LEN+2(A0)
        CLR.W   F_LEN+6(A0)
        BSR     crc16_hdr
        MOVE.W  D0,F_HCRC(A0)
        MOVE.L  (SP)+,D0
        RTS

; ---------------------------------------------------------------------------
; tx_response — the response to the request at the start of RX_BUF, which is
; then the kept response.
; Input : D0.B = STATUS, DM_RSP_LEN = the payload length, the payload in TX_BUF
; Clobbers (saved/restored): D0-D3/A0
; ---------------------------------------------------------------------------
tx_response:
        MOVEM.L D0-D3/A0,-(SP)
        MOVE.B  (RX_BUF+F_TYPE).L,D1
        ORI.B   #TYPE_RESPONSE,D1
        MOVE.W  (RX_BUF+F_SEQ).L,D2
        MOVE.L  DM_RSP_LEN,D3
        LEA     (DM_RSP).W,A0
        BSR     hdr_build
        TST.L   D3
        BEQ.S   .tr_keep
        MOVE.L  D3,D1
        LEA     (TX_BUF).L,A0
        BSR     crc32
        MOVE.L  D0,(A0,D1.L)
.tr_keep:
        MOVE.W  D2,DM_KEPT_SEQ
        MOVE.B  #1,DM_KEPT
        MOVEM.L (SP)+,D0-D3/A0
        ; fall through

; ---------------------------------------------------------------------------
; tx_kept — the kept response, sent again.  T_SESSION counts from the end of
; it.
; Clobbers (saved/restored): D0/A0
; ---------------------------------------------------------------------------
tx_kept:
        MOVEM.L D0/A0,-(SP)
        LEA     (DM_RSP).W,A0
        MOVEQ   #HDR_LEN,D0
        BSR     pipe_send
        TST.B   D0
        BNE.S   .tk_out
        MOVE.L  DM_RSP_LEN,D0
        BEQ.S   .tk_out
        LEA     (TX_BUF).L,A0
        ADDQ.L  #CRC_LEN,D0
        BSR     pipe_send
.tk_out:
        BSR     tod_now
        MOVE.L  D0,DM_SESS_AT
        MOVEM.L (SP)+,D0/A0
        RTS

; ---------------------------------------------------------------------------
; tx_bad_frame — a BAD_FRAME response to the frame at the start of RX_BUF,
; which isn't kept.  A frame that isn't a request has no response.
; Clobbers (saved/restored): D0-D3/A0
; ---------------------------------------------------------------------------
tx_bad_frame:
        MOVEM.L D0-D3/A0,-(SP)
        BSR     is_request
        BNE.S   .tb_out
        MOVE.B  (RX_BUF+F_TYPE).L,D1
        ORI.B   #TYPE_RESPONSE,D1
        MOVE.W  (RX_BUF+F_SEQ).L,D2
        MOVEQ   #0,D3
        MOVEQ   #ST_BAD_FRAME,D0
        LEA     (DM_NTF).W,A0
        BSR     hdr_build
        MOVEQ   #HDR_LEN,D0
        BSR     pipe_send
        BSR     tod_now
        MOVE.L  D0,DM_SESS_AT
.tb_out:
        MOVEM.L (SP)+,D0-D3/A0
        RTS

; ---------------------------------------------------------------------------
; tx_notify — the notification whose payload is at DM_NTF + HDR_LEN, with
; the SEQ of the last request received.  Nothing is sent outside a session.
; Input : D3.L = the payload length
; Clobbers (saved/restored): D0-D2/A0
; ---------------------------------------------------------------------------
tx_notify:
        TST.B   DM_SESSION
        BEQ.S   .tn_out
        MOVEM.L D0-D2/A0,-(SP)
        LEA     (DM_NTF+HDR_LEN).W,A0
        MOVE.L  D3,D1
        BSR     crc32
        MOVE.L  D0,(A0,D1.L)
        LEA     (DM_NTF).W,A0
        MOVEQ   #ST_OK,D0
        MOVE.B  #TYPE_NOTIFICATION,D1
        MOVE.W  DM_LAST_SEQ,D2
        BSR     hdr_build
        MOVE.L  D3,D0
        ADDI.L  #HDR_LEN+CRC_LEN,D0
        BSR     pipe_send
        MOVEM.L (SP)+,D0-D2/A0
.tn_out:
        RTS

; ---------------------------------------------------------------------------
; nt_media — MEDIA_CHANGED for a drive.
; Input : A2 = the drive's record
; Clobbers (saved/restored): D3/A0
; ---------------------------------------------------------------------------
nt_media:
        MOVEM.L D3/A0,-(SP)
        LEA     (DM_NTF+HDR_LEN).W,A0
        CLR.L   (A0)
        CLR.L   4(A0)
        MOVE.B  #NTF_MEDIA_CHANGED,NT_TYPE(A0)
        MOVE.B  DRV_HANDLE(A2),NT_DRIVE(A0)
        MOVEQ   #LEN_NT_MEDIA,D3
        BSR     tx_notify
        MOVEM.L (SP)+,D3/A0
        RTS

; ---------------------------------------------------------------------------
; prog_begin — the command about to run sends PROGRESS.
; Input : D0.L = TOTAL
; Clobbers: nothing
; ---------------------------------------------------------------------------
prog_begin:
        MOVE.L  D0,DM_PROG_TOTAL
        CLR.L   DM_PROG_DONE
        MOVE.B  #1,DM_PROG_ON
        RTS

; ---------------------------------------------------------------------------
; prog_tick — PROGRESS for the command running, once PROGRESS_SECS have
; passed since it began or since the last PROGRESS.  The IDE routines call it
; each time they complete a sector, and COPY_TRACK between its two tracks.  It
; is never called during a wait on a drive, so T_DRIVE still ends the wait on a
; drive that stops.  T_DRIVE starts again at each PROGRESS.
; Clobbers (saved/restored): D0/D3/A0
; ---------------------------------------------------------------------------
prog_tick:
        BSR     scr_keys
        TST.B   DM_PROG_ON
        BEQ.S   .pt_out
        MOVEM.L D0/D3/A0,-(SP)
        MOVE.L  DM_PROG_AT,D0
        BSR     ticks_since
        CMP.L   DM_T_PROGRESS,D0
        BCS.S   .pt_done
        LEA     (DM_NTF+HDR_LEN).W,A0
        CLR.L   (A0)
        MOVE.B  #NTF_PROGRESS,NT_TYPE(A0)
        MOVE.L  DM_PROG_DONE,NT_DONE(A0)
        MOVE.L  DM_PROG_TOTAL,NT_TOTAL(A0)
        MOVEQ   #LEN_NT_PROGRESS,D3
        BSR     tx_notify
        BSR     tod_now
        MOVE.L  D0,DM_PROG_AT
        MOVE.L  D0,DM_DRV_START
        MOVE.L  D0,DM_FL_T0
.pt_done:
        MOVEM.L (SP)+,D0/D3/A0
.pt_out:
        RTS

; ===========================================================================
; Requests
; ===========================================================================

; ---------------------------------------------------------------------------
; is_request — whether the frame at the start of RX_BUF is a request.
; Output: Z set if it is
; Clobbers: nothing
; ---------------------------------------------------------------------------
is_request:
        MOVE.L  D0,-(SP)
        MOVE.B  (RX_BUF+F_TYPE).L,D0
        BEQ.S   .ir_no
        CMPI.B  #TYPE_REQUEST_LAST,D0
        BHI.S   .ir_no
        MOVE.L  (SP)+,D0
        ORI.B   #$04,CCR                ; Z set
        RTS
.ir_no:
        MOVE.L  (SP)+,D0
        ANDI.B  #$FB,CCR                ; Z clear
        RTS

; ---------------------------------------------------------------------------
; request — the intact frame at the start of RX_BUF.
;
; A frame that isn't a request is dropped and counted as a bad frame.  A
; request with the kept response's SEQ is a retransmission and is answered
; with the kept response, except HELLO, which is always executed.  Any other
; request is executed and its response becomes the kept one.  Opening or
; closing a session clears the kept response, except when SUSPEND closes it.
; Clobbers (saved/restored): D0-D2
; ---------------------------------------------------------------------------
request:
        MOVEM.L D0-D2,-(SP)
        BSR     is_request
        BNE.S   .rq_drop
        MOVE.B  DM_SESSION,D2
        MOVE.B  (RX_BUF+F_TYPE).L,D1
        MOVE.W  (RX_BUF+F_SEQ).L,DM_LAST_SEQ
        CMPI.B  #CMD_HELLO,D1
        BEQ.S   .rq_execute
        TST.B   DM_KEPT
        BEQ.S   .rq_execute
        MOVE.W  DM_KEPT_SEQ,D0
        CMP.W   (RX_BUF+F_SEQ).L,D0
        BNE.S   .rq_execute
        BSR     tx_kept
        BRA.S   .rq_out
.rq_execute:
        BSR     execute
        BSR     fl_release
        BSR     tx_response
        CMPI.B  #CMD_HELLO,D1
        BNE.S   .rq_closed
        TST.B   D0
        BEQ.S   .rq_unkeep              ; a session opened
        BRA.S   .rq_after
.rq_closed:
        TST.B   D2
        BEQ.S   .rq_after
        TST.B   DM_SESSION
        BNE.S   .rq_after
.rq_unkeep:
        CLR.B   DM_KEPT
.rq_after:
        BSR     after                   ; SUSPEND closes the session after this
        BRA.S   .rq_out
.rq_drop:
        ADDQ.L  #1,DM_BAD_FRAMES
.rq_out:
        MOVEM.L (SP)+,D0-D2
        RTS

; ---------------------------------------------------------------------------
; too_long — the response to a request whose LEN is larger than RX_BUF holds.
; The statuses that come before BAD_REQUEST for LEN depend only on its
; header, and BAD_REQUEST is sent when none applies.  The response is kept.
; Clobbers (saved/restored): D0
; ---------------------------------------------------------------------------
too_long:
        BSR     is_request
        BNE.S   .tl_out
        MOVE.L  D0,-(SP)
        MOVE.W  (RX_BUF+F_SEQ).L,DM_LAST_SEQ
        CLR.L   DM_RSP_LEN
        BSR     hdr_status
        TST.B   D0
        BNE.S   .tl_send
        MOVEQ   #ST_BAD_REQUEST,D0
.tl_send:
        BSR     tx_response
        MOVE.L  (SP)+,D0
.tl_out:
        RTS

; ---------------------------------------------------------------------------
; hdr_status — the first status that depends only on the header of the
; request at the start of RX_BUF, in the order PROTOCOL.md sets: UNKNOWN_COMMAND,
; SUSPENDED, NO_SESSION, then NOT_SUSPENDED.  SUSPENDED has the HELLO
; response payload.
;
; Suspend mode has no session, so in it RESUME and REBOOT pass, and every
; request but HELLO and BYE fails with NO_SESSION.
; Output: D0.B = ST_OK, ST_UNKNOWN_COMMAND, ST_SUSPENDED, ST_NO_SESSION or
;         ST_NOT_SUSPENDED
; Clobbers (saved/restored): D1
; ---------------------------------------------------------------------------
hdr_status:
        MOVE.L  D1,-(SP)
        MOVE.B  (RX_BUF+F_TYPE).L,D1
        BSR     cmd_known
        BNE.S   .hs_out
        TST.B   DM_SUSP
        BEQ.S   .hs_session
        MOVEQ   #ST_SUSPENDED,D0
        CMPI.B  #CMD_HELLO,D1
        BNE.S   .hs_instr
        BSR     hello_payload
        BRA.S   .hs_out
.hs_instr:
        MOVEQ   #ST_OK,D0
        CMPI.B  #CMD_RESUME,D1
        BEQ.S   .hs_out
        CMPI.B  #CMD_REBOOT,D1
        BEQ.S   .hs_out
.hs_session:
        MOVEQ   #ST_OK,D0
        TST.B   DM_SESSION
        BNE.S   .hs_open
        CMPI.B  #CMD_HELLO,D1
        BEQ.S   .hs_out
        CMPI.B  #CMD_BYE,D1
        BEQ.S   .hs_out
        MOVEQ   #ST_NO_SESSION,D0
        BRA.S   .hs_out
.hs_open:
        CMPI.B  #CMD_RESUME,D1
        BEQ.S   .hs_not
        CMPI.B  #CMD_REBOOT,D1
        BNE.S   .hs_out
.hs_not:
        MOVEQ   #ST_NOT_SUSPENDED,D0
.hs_out:
        MOVE.L  (SP)+,D1
        RTS

; ---------------------------------------------------------------------------
; cmd_known — whether cmd_table has a routine for a MESSAGE_TYPE.
; Input : D1.B = the MESSAGE_TYPE, not 0
; Output: Z set if it does, with D0.B = ST_OK, or ST_UNKNOWN_COMMAND if not
; Clobbers (saved/restored): D1/A0
; ---------------------------------------------------------------------------
cmd_known:
        MOVEM.L D1/A0,-(SP)
        MOVEQ   #ST_UNKNOWN_COMMAND,D0
        CMPI.B  #CMD_LAST,D1
        BHI.S   .ck_out
        ANDI.W  #$00FF,D1
        SUBQ.W  #1,D1
        LSL.W   #2,D1
        LEA     cmd_table(PC),A0
        TST.W   (A0,D1.W)
        BEQ.S   .ck_out
        MOVEQ   #ST_OK,D0
.ck_out:
        TST.B   D0
        MOVEM.L (SP)+,D1/A0             ; MOVEM to registers leaves the CCR
        RTS

; ---------------------------------------------------------------------------
; execute — the request at the start of RX_BUF.
;
; The header's statuses come first, then a LEN shorter than the command's
; shortest.  Each command then checks its fields in the order PROTOCOL.md
; sets.  A payload longer than the command reads is accepted.
;
; Output: D0.B = STATUS, DM_RSP_LEN = the payload length, the payload in TX_BUF
; Clobbers (saved/restored): D1-D2/A0
; ---------------------------------------------------------------------------
execute:
        MOVEM.L D1-D2/A0,-(SP)
        ADDQ.L  #1,DM_REQUESTS
        CLR.L   DM_RSP_LEN
        CLR.B   DM_PROG_ON
        CLR.B   DM_AFTER
        CLR.B   DM_ATA_CMD
        CLR.B   DM_ATA_STATUS
        CLR.B   DM_ATA_ERROR
        CLR.B   DM_ATA_FAILED
        CLR.W   DM_ATA_DONE
        CLR.W   DM_ATA_ELAPSED
        CLR.W   DM_FL_RETRIES
        CLR.B   DM_FL_KEEP
        BSR     tod_now
        MOVE.L  D0,DM_CMD_T0
        MOVE.L  D0,DM_PROG_AT
        BSR     hdr_status
        TST.B   D0
        BNE.S   .ex_count
        MOVEQ   #0,D1
        MOVE.B  (RX_BUF+F_TYPE).L,D1
        SUBQ.W  #1,D1
        LSL.W   #2,D1
        LEA     cmd_table(PC),A0
        MOVEQ   #ST_BAD_REQUEST,D0
        MOVE.W  2(A0,D1.W),D2
        CMP.W   (RX_BUF+F_LEN).L,D2
        BHI.S   .ex_count
        MOVE.W  (A0,D1.W),D2
        JSR     0(A0,D2.W)

.ex_count:
        CLR.B   DM_PROG_ON
        TST.B   D0
        BEQ.S   .ex_out
        CMPI.B  #ST_SUSPENDED,D0        ; HELLO's answer in suspend mode
        BEQ.S   .ex_out
        CMPI.B  #ST_DRIVE_FIRST,D0
        BCC.S   .ex_drive
        ADDQ.L  #1,DM_FAILED
        BRA.S   .ex_out
.ex_drive:
        ADDQ.L  #1,DM_DRIVE_ERRORS
.ex_out:
        MOVEM.L (SP)+,D1-D2/A0
        RTS

; Each command's routine, then its shortest request payload, in MESSAGE_TYPE
; order from 1.  The routine's offset is from the table, so the table works
; from the RAM copy.  It is 0 for a command the ROM doesn't support.
CMD_ENTRY MACRO
        DC.W    \1-cmd_table,\2
        ENDM

cmd_table:
        CMD_ENTRY cmd_hello,LEN_HELLO
        CMD_ENTRY cmd_nop,0
        CMD_ENTRY cmd_identify,LEN_IDENTIFY
        CMD_ENTRY cmd_read,LEN_READ
        CMD_ENTRY cmd_write,LEN_WRITE
        CMD_ENTRY cmd_flush,LEN_FLUSH
        CMD_ENTRY cmd_write_test,LEN_TEST
        CMD_ENTRY cmd_verify_test,LEN_TEST
        CMD_ENTRY cmd_bye,LEN_BYE
        CMD_ENTRY cmd_get_caps,0
        CMD_ENTRY cmd_list_drives,LEN_LIST_DRIVES
        CMD_ENTRY cmd_suspend,LEN_SUSPEND
        CMD_ENTRY cmd_resume,0
        CMD_ENTRY cmd_reboot,0
        DC.W    0,0                     ; DRIVE_COMMAND
        CMD_ENTRY cmd_format_track,LEN_FORMAT_TRACK
        CMD_ENTRY cmd_copy_track,LEN_COPY_TRACK
cmd_table_end:

    ifne (cmd_table_end-cmd_table)-CMD_LAST*4
    fail "cmd_table has an entry for each command to CMD_LAST"
    endc

; ===========================================================================
; The session
; ===========================================================================

; ---------------------------------------------------------------------------
; cmd_hello — check the client's major version and open a session,
; closing any open one.  Opening one clears the media changed flag of every
; floppy drive.
;
; A BAD_VERSION response has the same payload as OK and leaves the session
; as it was.
;
; Output: D0.B = STATUS
; Clobbers (saved/restored): A0
; ---------------------------------------------------------------------------
cmd_hello:
        MOVEM.L A0,-(SP)
        BSR     hello_payload
        MOVEQ   #ST_BAD_VERSION,D0
        CMPI.B  #PROTO_MAJOR,(RX_BUF+HDR_LEN).L
        BNE.S   .ch_out
        MOVE.B  #1,DM_SESSION
        BSR     fl_hello
        MOVEQ   #ST_OK,D0
.ch_out:
        MOVEM.L (SP)+,A0
        RTS

; ---------------------------------------------------------------------------
; hello_payload — the HELLO response payload into TX_BUF.
; Clobbers (saved/restored): D0/A0-A1
; ---------------------------------------------------------------------------
hello_payload:
        MOVEM.L D0/A0-A1,-(SP)
        LEA     (TX_BUF).L,A0
        LEA     hello_data(PC),A1
        MOVEQ   #LEN_HELLO_RSP/4-1,D0
.hp_long:
        MOVE.L  (A1)+,(A0)+
        DBF     D0,.hp_long
        MOVE.L  #LEN_HELLO_RSP,DM_RSP_LEN
        MOVEM.L (SP)+,D0/A0-A1
        RTS

; MAJOR, MINOR and MACHINE
hello_data:
        DC.B    PROTO_MAJOR,PROTO_MINOR,0,0
        DC.B    "Amiga           "
hello_data_end:
        EVEN

    ifne (hello_data_end-hello_data)-LEN_HELLO_RSP
    fail "hello_data isn't the length of the HELLO response"
    endc

; ---------------------------------------------------------------------------
; cmd_bye — close the session.  REASON and MESSAGE are accepted and not used.
; It also succeeds without an open session.
; Output: D0.B = STATUS
; Clobbers: nothing
; ---------------------------------------------------------------------------
cmd_bye:
        CLR.B   DM_SESSION
        MOVEQ   #ST_OK,D0
        RTS

; ---------------------------------------------------------------------------
; sess_idle — while rx_frame waits for a request's first byte: closes the
; session once T_SESSION has passed since the last response or the last
; byte received, whichever is later.  The screen then displays Not connected.
; Clobbers (saved/restored): D0
; ---------------------------------------------------------------------------
sess_idle:
        TST.B   DM_SESSION
        BEQ.S   .si_out
        MOVEM.L D0,-(SP)
        MOVE.L  DM_SESS_AT,D0
        BSR     ticks_since
        CMP.L   DM_T_SESSION,D0
        BCS.S   .si_open
        CLR.B   DM_SESSION
        CLR.B   DM_KEPT
        BSR     scr_refresh
.si_open:
        MOVEM.L (SP)+,D0
.si_out:
        RTS

; ---------------------------------------------------------------------------
; cmd_nop
; Output: D0.B = STATUS
; Clobbers: nothing
; ---------------------------------------------------------------------------
cmd_nop:
        MOVEQ   #ST_OK,D0
        RTS

; ---------------------------------------------------------------------------
; cmd_get_caps — the GET_CAPABILITIES response: every command in cmd_table,
; the two notifications, MAX_COUNT and MAX_DATA.
; Output: D0.B = STATUS
; Clobbers (saved/restored): D1/A0
; ---------------------------------------------------------------------------
cmd_get_caps:
        MOVEM.L D1/A0,-(SP)
        LEA     (TX_BUF).L,A0
        MOVEQ   #LEN_CAPS/4-1,D1
.gc_clear:
        CLR.L   (A0)+
        DBF     D1,.gc_clear
        LEA     (TX_BUF).L,A0
        MOVEQ   #1,D1
.gc_cmd:
        BSR     cmd_known
        BNE.S   .gc_next
        BSR     bit_set_w
.gc_next:
        ADDQ.W  #1,D1
        CMPI.W  #CMD_LAST,D1
        BLS.S   .gc_cmd
        LEA     CAP_NOTIFICATIONS(A0),A0
        MOVEQ   #NTF_MEDIA_CHANGED,D1
        BSR     bit_set_w
        MOVEQ   #NTF_PROGRESS,D1
        BSR     bit_set_w
        MOVE.L  #MAX_COUNT,(TX_BUF+CAP_MAX_COUNT).L
        MOVE.L  #MAX_DATA,(TX_BUF+CAP_MAX_DATA).L
        MOVE.L  #LEN_CAPS,DM_RSP_LEN
        MOVEQ   #ST_OK,D0
        MOVEM.L (SP)+,D1/A0
        RTS

; ---------------------------------------------------------------------------
; cmd_list_drives — a LIST_DRIVES entry for each drive handle from FIRST, in
; handle order.
; Output: D0.B = STATUS
; Clobbers (saved/restored): D1-D2/A0-A2
; ---------------------------------------------------------------------------
cmd_list_drives:
        MOVEM.L D1-D2/A0-A2,-(SP)
        LEA     (TX_BUF).L,A0
        MOVEQ   #0,D1                   ; the handle
        MOVE.B  (RX_BUF+HDR_LEN+LQ_FIRST).L,D1
.ld_entry:
        CMP.B   DM_NHANDLES,D1
        BCC.S   .ld_done
        MOVE.W  D1,D0
        ADD.W   D0,D0
        LEA     (DM_HANDLES).W,A1
        MOVEA.W (A1,D0.W),A2

        MOVEA.L A0,A1
        MOVEQ   #LD_ENTRY/4-1,D2
.ld_clear:
        CLR.L   (A1)+
        DBF     D2,.ld_clear
        LEA     LD_NAME(A0),A1
        MOVEQ   #16/4-1,D2
.ld_space:
        MOVE.L  #$20202020,(A1)+
        DBF     D2,.ld_space

        MOVE.W  #LD_ENTRY,LD_LENGTH(A0)
        MOVE.B  D1,LD_DRIVE(A0)
        MOVE.B  #TYPE_ATA,LD_TYPE(A0)
        MOVE.B  #ADDR_LBA,LD_ADDRESSING(A0)
        MOVE.L  #CMDS_ATA,LD_COMMANDS(A0)
        CMPI.B  #DRV_FLOPPY,DRV_STATE(A2)
        BNE.S   .ld_type
        MOVE.B  #TYPE_FLOPPY,LD_TYPE(A0)
        MOVE.B  #ADDR_TRACK,LD_ADDRESSING(A0)
        MOVE.L  #CMDS_FLOPPY,LD_COMMANDS(A0)
.ld_type:
        MOVE.B  #(1<<GEN_RANDOM)|(1<<GEN_RANDOM_SECTOR),LD_GENERATORS(A0)
        LEA     LD_NAME(A0),A0
        BSR     drv_name_a0
        LEA     LD_ENTRY-LD_NAME(A0),A0
        ADDQ.W  #1,D1
        BRA.S   .ld_entry
.ld_done:
        SUBA.L  #TX_BUF,A0
        MOVE.L  A0,DM_RSP_LEN
        MOVEQ   #ST_OK,D0
        MOVEM.L (SP)+,D1-D2/A0-A2
        RTS

; The start of COMMANDS for each kind of drive.  Bit n is bit n mod 8 of byte n
; div 8, so the byte for MESSAGE_TYPEs 0 to 7 is the highest.
CMDS_ATA            EQU ((1<<CMD_IDENTIFY)|(1<<CMD_READ)|(1<<CMD_WRITE)|(1<<CMD_FLUSH)|(1<<CMD_WRITE_TEST))<<24|(1<<(CMD_VERIFY_TEST-8))<<16
CMDS_FLOPPY         EQU CMDS_ATA|((1<<(CMD_FORMAT_TRACK-16))|(1<<(CMD_COPY_TRACK-16)))<<8

; ---------------------------------------------------------------------------
; drv_name_a0 — the drive's NAME at A0, without a terminator.
; Input : A0 = where it goes, A2 = the drive's record
; Clobbers (saved/restored): D0/A0-A1
; ---------------------------------------------------------------------------
drv_name_a0:
        MOVEM.L D0/A0-A1,-(SP)
        LEA     (DM_TMP).W,A1
        MOVE.B  DRV_INDEX(A2),D0
        BSR     drv_name
        LEA     (DM_TMP).W,A1
.dna_ch:
        MOVE.B  (A1)+,D0
        BEQ.S   .dna_out
        MOVE.B  D0,(A0)+
        BRA.S   .dna_ch
.dna_out:
        MOVEM.L (SP)+,D0/A0-A1
        RTS

; ===========================================================================
; The drives
; ===========================================================================

; ---------------------------------------------------------------------------
; find_drive — the record of the drive whose handle is the request's DRIVE.
; Output: D0.B = ST_OK or ST_NO_DRIVE, A2 = the record
; Clobbers: nothing
; ---------------------------------------------------------------------------
find_drive:
        MOVE.B  (RX_BUF+HDR_LEN+RQ_DRIVE).L,D0
        ; fall through

; ---------------------------------------------------------------------------
; find_handle — the record of the drive with a handle.
; Input : D0.B = the handle
; Output: D0.B = ST_OK or ST_NO_DRIVE, A2 = the record
; Clobbers: nothing
; ---------------------------------------------------------------------------
find_handle:
        CMP.B   DM_NHANDLES,D0
        BCC.S   .fd_none
        ANDI.W  #$00FF,D0
        ADD.W   D0,D0
        LEA     (DM_HANDLES).W,A2
        MOVEA.W (A2,D0.W),A2
        MOVEQ   #ST_OK,D0
        RTS
.fd_none:
        MOVEQ   #ST_NO_DRIVE,D0
        RTS

; ---------------------------------------------------------------------------
; media_check — NO_MEDIA or MEDIA_CHANGED, for a floppy drive.  An ATA disk
; always passes.
; Input : A2 = the drive's record
; Output: D0.B = ST_OK, ST_NO_MEDIA or ST_MEDIA_CHANGED
; Clobbers: nothing
; ---------------------------------------------------------------------------
media_check:
        MOVEQ   #ST_OK,D0
        CMPI.B  #DRV_FLOPPY,DRV_STATE(A2)
        BNE.S   .mc_out
        BSR     fl_media
.mc_out:
        RTS

; ---------------------------------------------------------------------------
; protect_check — WRITE_PROTECTED, for a floppy drive.  An ATA disk always
; passes.
; Input : A2 = the drive's record
; Output: D0.B = ST_OK or ST_WRITE_PROTECTED
; Clobbers: nothing
; ---------------------------------------------------------------------------
protect_check:
        MOVEQ   #ST_OK,D0
        CMPI.B  #DRV_FLOPPY,DRV_STATE(A2)
        BNE.S   .pc_out
        TST.B   FL_WP(A2)
        BEQ.S   .pc_out
        MOVEQ   #ST_WRITE_PROTECTED,D0
.pc_out:
        RTS

; ---------------------------------------------------------------------------
; lba_range — whether COUNT sectors from an LBA fit the drive's CAPACITY.
; Input : A0 = the LBA, 8 bytes, A2 = the drive's record, D2.L = COUNT
; Output: D0.B = ST_OK or ST_OUT_OF_RANGE, D1.L = LBA bits 0 to 31,
;         DM_LBA_HI = LBA bits 32 to 47
; Clobbers (saved/restored): D3-D5
; ---------------------------------------------------------------------------
lba_range:
        MOVEM.L D3-D5,-(SP)
        MOVE.L  (A0),D4
        MOVE.L  4(A0),D1
        MOVEQ   #0,D3
        MOVE.L  D1,D5
        ADD.L   D2,D5
        ADDX.L  D3,D4                   ; LBA + COUNT in D4:D5
        BCS.S   .lr_out_of_range
        CMP.L   DRV_CAP_HI(A2),D4
        BHI.S   .lr_out_of_range
        BCS.S   .lr_ok
        CMP.L   DRV_CAP(A2),D5
        BHI.S   .lr_out_of_range
.lr_ok:
        MOVE.W  2(A0),DM_LBA_HI
        MOVEQ   #ST_OK,D0
        BRA.S   .lr_out
.lr_out_of_range:
        MOVEQ   #ST_OUT_OF_RANGE,D0
.lr_out:
        MOVEM.L (SP)+,D3-D5
        RTS

; ---------------------------------------------------------------------------
; sect_range — the request's sector range checked against the command and the
; drive.
; Input : A2 = the drive's record, with a disk in it if it is a floppy drive,
;         D1.L = the largest COUNT the command allows
; Output: D0.B = ST_OK, ST_BAD_REQUEST or ST_OUT_OF_RANGE, D2.L = COUNT, D1.L =
;         LBA bits 0 to 31 with bits 32 to 47 in DM_LBA_HI, or for a floppy
;         drive the address from fl_range
; Clobbers (saved/restored): A0
; ---------------------------------------------------------------------------
sect_range:
        MOVE.L  A0,-(SP)
        MOVEQ   #ST_BAD_REQUEST,D0
        MOVE.L  (RX_BUF+HDR_LEN+RQ_COUNT).L,D2
        BEQ.S   .srg_out
        CMP.L   D1,D2
        BHI.S   .srg_out
        CMPI.W  #SECTOR_SIZE,(RX_BUF+HDR_LEN+RQ_SECTOR_SIZE).L
        BNE.S   .srg_out
        LEA     (RX_BUF+HDR_LEN+RQ_ADDRESS).L,A0
        CMPI.B  #DRV_FLOPPY,DRV_STATE(A2)
        BEQ.S   .srg_floppy
        BSR     lba_range
        BRA.S   .srg_out
.srg_floppy:
        BSR     fl_range
.srg_out:
        MOVEA.L (SP)+,A0
        RTS

; ---------------------------------------------------------------------------
; cmd_identify — the IDENTIFY response for the drive.  An ATA disk's comes
; from the IDENTIFY DEVICE data read when the drive was found.
;
; That data is in the byte order a PC holds it, so each number is swapped.
; Each string has the two characters of every word reversed and is swapped
; back a word at a time.
;
; Output: D0.B = STATUS
; Clobbers (saved/restored): D1/A0-A3
; ---------------------------------------------------------------------------
cmd_identify:
        MOVEM.L D1/A0-A3,-(SP)
        BSR     find_drive
        TST.B   D0
        BNE     .ci_out
        CMPI.B  #DRV_FLOPPY,DRV_STATE(A2)
        BNE.S   .ci_ata
        BSR     fl_identify
        BRA     .ci_out

.ci_ata:
        MOVEA.L DRV_ID(A2),A3
        LEA     (TX_BUF).L,A0
        MOVE.B  #TYPE_ATA,IR_TYPE(A0)
        MOVE.B  #IR_FLAG_PRESENT,IR_FLAGS(A0)
        MOVE.W  #SECTOR_SIZE,IR_SECTOR_SIZE(A0)
        CLR.L   IR_DETECTS(A0)
        MOVE.B  #IR_FLAG_PRESENT,IR_DETECTS(A0)
        MOVE.L  DRV_CAP_HI(A2),IR_CAPACITY(A0)
        MOVE.L  DRV_CAP(A2),IR_CAPACITY+4(A0)
        MOVE.W  ID_CYLINDERS*2(A3),D1
        ROR.W   #8,D1
        MOVE.W  D1,IR_CYLINDERS(A0)
        MOVE.B  ID_HEADS*2(A3),IR_HEADS(A0)     ; the low byte
        MOVE.B  ID_SECTORS*2(A3),IR_SPT(A0)

        LEA     ID_MODEL*2(A3),A1
        LEA     IR_MODEL(A0),A0
        MOVEQ   #20-1,D1
        BSR     id_string
        LEA     (TX_BUF+IR_SERIAL).L,A0
        LEA     ID_SERIAL*2(A3),A1
        MOVEQ   #10-1,D1
        BSR     id_string
        LEA     (TX_BUF+IR_FIRMWARE).L,A0
        LEA     ID_FIRMWARE*2(A3),A1
        MOVEQ   #4-1,D1
        BSR     id_string
        MOVE.L  #LEN_IR,DM_RSP_LEN
        MOVEQ   #ST_OK,D0
.ci_out:
        MOVEM.L (SP)+,D1/A0-A3
        RTS

; ---------------------------------------------------------------------------
; id_string — an IDENTIFY DEVICE string in reading order.
; Input : A1 = its words, A0 = where it goes, D1.W = words less 1
; Output: A0 and A1 past it
; Clobbers: D1
; ---------------------------------------------------------------------------
id_string:
.is_pair:
        MOVE.B  1(A1),(A0)+
        MOVE.B  (A1),(A0)+
        ADDQ.L  #2,A1
        DBF     D1,.is_pair
        RTS

; ---------------------------------------------------------------------------
; cmd_read — the sectors of the request's range into TX_BUF.  They are all read
; before the response is sent, so its STATUS covers every one.
; Output: D0.B = STATUS
; Clobbers (saved/restored): D1-D2/A0/A2
; ---------------------------------------------------------------------------
cmd_read:
        MOVEM.L D1-D2/A0/A2,-(SP)
        BSR     find_drive
        TST.B   D0
        BNE.S   .cr_out
        BSR     media_check
        TST.B   D0
        BNE.S   .cr_out
        MOVEQ   #MAX_SECTORS,D1
        BSR     sect_range
        TST.B   D0
        BNE.S   .cr_out
        MOVEQ   #OP_READ,D0
        BSR     act_begin
        MOVE.L  D2,D0
        BSR     prog_begin
        LEA     (TX_BUF).L,A0
        CMPI.B  #DRV_FLOPPY,DRV_STATE(A2)
        BEQ.S   .cr_floppy
        BSR     ide_read
        BRA.S   .cr_done
.cr_floppy:
        BSR     fl_read
.cr_done:
        BSR     act_done
        TST.B   D0
        BNE.S   .cr_failed
        ADD.L   D2,DM_SECT_READ
        LSL.L   #8,D2
        ADD.L   D2,D2                   ; x SECTOR_SIZE
        MOVE.L  D2,DM_RSP_LEN
        BRA.S   .cr_out
.cr_failed:
        BSR     drive_failed
.cr_out:
        MOVEM.L (SP)+,D1-D2/A0/A2
        RTS

; ---------------------------------------------------------------------------
; cmd_write — the request's sectors to its range.  The request's CRC is checked
; before this runs, so no sector is written from a damaged frame.
;
; A LEN under 16 + COUNT x SECTOR_SIZE is checked before the drive.
; Output: D0.B = STATUS
; Clobbers (saved/restored): D1-D2/A0/A2
; ---------------------------------------------------------------------------
cmd_write:
        MOVEM.L D1-D2/A0/A2,-(SP)
        MOVE.W  (RX_BUF+HDR_LEN+RQ_SECTOR_SIZE).L,D2
        MOVE.W  (RX_BUF+HDR_LEN+RQ_COUNT).L,D1
        MULU    D2,D1                   ; the product's bits from 16 up
        BNE.S   .cw_short
        MOVE.W  (RX_BUF+HDR_LEN+RQ_COUNT+2).L,D1
        MULU    D2,D1
        MOVEQ   #0,D2
        MOVE.W  (RX_BUF+F_LEN).L,D2
        SUBI.W  #RQ_DATA,D2             ; execute has checked LEN is 16 or more
        CMP.L   D1,D2
        BCC.S   .cw_drive
.cw_short:
        MOVEQ   #ST_BAD_REQUEST,D0
        BRA     .cw_out
.cw_drive:
        BSR     find_drive
        TST.B   D0
        BNE.S   .cw_out
        BSR     media_check
        TST.B   D0
        BNE.S   .cw_out
        MOVEQ   #MAX_SECTORS,D1
        BSR     sect_range
        TST.B   D0
        BNE.S   .cw_out
        BSR     protect_check
        TST.B   D0
        BNE.S   .cw_out
        LEA     (RX_BUF+HDR_LEN+RQ_DATA).L,A0
        MOVEQ   #OP_WRITE,D0
        BSR     act_begin
        MOVE.L  D2,D0
        BSR     prog_begin
        CMPI.B  #DRV_FLOPPY,DRV_STATE(A2)
        BEQ.S   .cw_floppy
        BSR     ide_write
        CLR.W   DM_ATA_DONE             ; DONE is 0 for a WRITE to an ATA disk
        BRA.S   .cw_done
.cw_floppy:
        BSR     fl_write
.cw_done:
        BSR     act_done
        TST.B   D0
        BNE.S   .cw_failed
        ADD.L   D2,DM_SECT_WRITTEN
        BRA.S   .cw_out
.cw_failed:
        BSR     drive_failed
.cw_out:
        MOVEM.L (SP)+,D1-D2/A0/A2
        RTS

; ---------------------------------------------------------------------------
; cmd_flush — write the drive's cache to the media.  A floppy drive has
; none, so FLUSH to it only checks the disk.
; Output: D0.B = STATUS
; Clobbers (saved/restored): A2
; ---------------------------------------------------------------------------
cmd_flush:
        MOVEM.L A2,-(SP)
        BSR     find_drive
        TST.B   D0
        BNE.S   .cf_out
        BSR     media_check
        TST.B   D0
        BNE.S   .cf_out
        CMPI.B  #DRV_FLOPPY,DRV_STATE(A2)
        BEQ.S   .cf_out
        BSR     ide_flush
        TST.B   D0
        BEQ.S   .cf_out
        BSR     drive_failed
.cf_out:
        MOVEM.L (SP)+,A2
        RTS

; ---------------------------------------------------------------------------
; test_check — the checks WRITE_TEST_PATTERN and VERIFY_TEST_PATTERN share,
; in the order PROTOCOL.md sets.  execute has failed a LEN under 20.  Every
; drive supports both generators, which have the same PARAMS.
; Output: D0.B = STATUS, A2 = the drive's record, D1.L and D2.L from sect_range
; Clobbers: nothing
; ---------------------------------------------------------------------------
test_check:
        MOVEQ   #0,D1
        MOVE.W  (RX_BUF+HDR_LEN+TP_PARAMS_LEN).L,D1
        ADDI.L  #LEN_TEST,D1
        MOVEQ   #0,D2
        MOVE.W  (RX_BUF+F_LEN).L,D2
        MOVEQ   #ST_BAD_REQUEST,D0
        CMP.L   D1,D2
        BCS.S   .tc_out
        ANDI.W  #3,D1
        BNE.S   .tc_out
        BSR     find_drive
        TST.B   D0
        BNE.S   .tc_out
        CMPI.B  #GEN_RANDOM,(RX_BUF+HDR_LEN+TP_GENERATOR).L
        BEQ.S   .tc_media
        CMPI.B  #GEN_RANDOM_SECTOR,(RX_BUF+HDR_LEN+TP_GENERATOR).L
        BEQ.S   .tc_media
        MOVEQ   #ST_UNSUPPORTED,D0
        BRA.S   .tc_out
.tc_media:
        BSR     media_check
        TST.B   D0
        BNE.S   .tc_out
        MOVEQ   #ST_BAD_REQUEST,D0
        CMPI.W  #RANDOM_PARAMS_LEN,(RX_BUF+HDR_LEN+TP_PARAMS_LEN).L
        BCS.S   .tc_out
        TST.L   (RX_BUF+HDR_LEN+TP_SEED).L
        BEQ.S   .tc_out
        MOVE.L  #MAX_COUNT,D1
        BSR     sect_range
.tc_out:
        RTS

; ---------------------------------------------------------------------------
; rsp_bitmaps — the start of a response with RETRIES and bitmaps in TX_BUF, all
; of it 0, and its length in DM_RSP_LEN.
; Input : D2.L = COUNT, D0.L = the bitmaps, 1 or 2
; Output: A3 = the first bitmap, A4 = after it
; Clobbers: D0
; ---------------------------------------------------------------------------
rsp_bitmaps:
        MOVEM.L D3/A0,-(SP)
        MOVE.L  D2,D3
        ADDI.L  #31,D3
        LSR.L   #5,D3
        LSL.L   #2,D3                   ; B, COUNT bits in whole longs
        LEA     (TX_BUF+RS_BITMAPS).L,A3
        LEA     (A3,D3.L),A4
        MULU    D3,D0
        ADDQ.L  #RS_BITMAPS,D0
        MOVE.L  D0,DM_RSP_LEN
        LSR.L   #2,D0
        SUBQ.W  #1,D0
        LEA     (TX_BUF).L,A0
.rb_clear:
        CLR.L   (A0)+
        DBF     D0,.rb_clear
        MOVEM.L (SP)+,D3/A0
        RTS

; ---------------------------------------------------------------------------
; rsp_retries — RETRIES in the response in TX_BUF.
; Clobbers: nothing
; ---------------------------------------------------------------------------
rsp_retries:
        MOVE.W  DM_FL_RETRIES,(TX_BUF+RS_RETRIES).L
        RTS

; ---------------------------------------------------------------------------
; cmd_write_test — the test pattern written to the request's range, without
; reading it back.  A sector that can't be written is a bit in UNWRITTEN, sent
; with OK.
; Output: D0.B = STATUS
; Clobbers (saved/restored): D1-D2/A2-A4
; ---------------------------------------------------------------------------
cmd_write_test:
        MOVEM.L D1-D2/A2-A4,-(SP)
        BSR     test_check
        TST.B   D0
        BNE.S   .cwt_out
        BSR     protect_check
        TST.B   D0
        BNE.S   .cwt_out
        MOVEQ   #1,D0
        BSR     rsp_bitmaps
        BSR     pat_init
        MOVEQ   #OP_WRITE,D0
        BSR     act_begin
        MOVE.L  D2,D0
        BSR     prog_begin
        CMPI.B  #DRV_FLOPPY,DRV_STATE(A2)
        BEQ.S   .cwt_floppy
        BSR     ide_write_test
        BRA.S   .cwt_done
.cwt_floppy:
        BSR     fl_write_test
.cwt_done:
        BSR     act_done
        TST.B   D0
        BNE.S   .cwt_failed
        BSR     rsp_retries
        BRA.S   .cwt_out
.cwt_failed:
        BSR     drive_failed
.cwt_out:
        MOVEM.L (SP)+,D1-D2/A2-A4
        RTS

; ---------------------------------------------------------------------------
; cmd_verify_test — the request's range read from the drive and compared with the
; test pattern.  A sector that can't be read or differs is a bit in the
; response's bitmaps, sent with OK.
; Output: D0.B = STATUS
; Clobbers (saved/restored): D1-D2/A2-A4
; ---------------------------------------------------------------------------
cmd_verify_test:
        MOVEM.L D1-D2/A2-A4,-(SP)
        BSR     test_check
        TST.B   D0
        BNE.S   .cvt_out
        MOVEQ   #2,D0
        BSR     rsp_bitmaps             ; UNREADABLE and DIFFERS.  RESULT_LEN is 0
        BSR     pat_init
        MOVEQ   #OP_READ,D0
        BSR     act_begin
        MOVE.L  D2,D0
        BSR     prog_begin
        CMPI.B  #DRV_FLOPPY,DRV_STATE(A2)
        BEQ.S   .cvt_floppy
        BSR     ide_verify_test
        BRA.S   .cvt_done
.cvt_floppy:
        BSR     fl_verify_test
.cvt_done:
        BSR     act_done
        TST.B   D0
        BNE.S   .cvt_failed
        BSR     rsp_retries
        BRA.S   .cvt_out
.cvt_failed:
        BSR     drive_failed
.cvt_out:
        MOVEM.L (SP)+,D1-D2/A2-A4
        RTS

; ---------------------------------------------------------------------------
; cmd_format_track — a track of blank sectors.  COUNT and SECTOR must be the
; whole of a track in the Amiga's track format at the disk's density.
; Output: D0.B = STATUS
; Clobbers (saved/restored): D1-D2/A2
; ---------------------------------------------------------------------------
cmd_format_track:
        MOVEM.L D1-D2/A2,-(SP)
        BSR     find_drive
        TST.B   D0
        BNE.S   .cft_out
        MOVEQ   #ST_UNSUPPORTED,D0
        CMPI.B  #DRV_FLOPPY,DRV_STATE(A2)
        BNE.S   .cft_out
        BSR     media_check
        TST.B   D0
        BNE.S   .cft_out
        MOVEQ   #0,D1
        MOVE.B  FL_SECTORS(A2),D1
        MOVEQ   #ST_BAD_REQUEST,D0
        CMP.L   (RX_BUF+HDR_LEN+RQ_COUNT).L,D1
        BNE.S   .cft_out
        TST.W   (RX_BUF+HDR_LEN+RQ_ADDRESS+AD_SECTOR).L
        BNE.S   .cft_out
        BSR     sect_range
        TST.B   D0
        BNE.S   .cft_out
        BSR     protect_check
        TST.B   D0
        BNE.S   .cft_out
        MOVEQ   #OP_WRITE,D0
        BSR     act_begin
        BSR     fl_format
        BSR     act_done
        TST.B   D0
        BNE.S   .cft_failed
        ADD.L   D2,DM_SECT_WRITTEN
        CLR.L   (TX_BUF).L
        BSR     rsp_retries
        MOVE.L  #RS_BITMAPS,DM_RSP_LEN
        BRA.S   .cft_out
.cft_failed:
        BSR     drive_failed
.cft_out:
        MOVEM.L (SP)+,D1-D2/A2
        RTS

; ---------------------------------------------------------------------------
; cmd_copy_track — sectors read from a track of DRIVE and written to a track of
; TO_DRIVE.
;
; Each status is checked for DRIVE and then TO_DRIVE.  The sectors are in TX_BUF
; between the read and the write, and a sector that couldn't be read is written
; as zeros.
;
; The status line and the spinner follow the drive in use.  The map is of
; TO_DRIVE, and a track with a sector that couldn't be read is marked as an
; error.
; Output: D0.B = STATUS
; Clobbers (saved/restored): D1-D4/A0/A2-A4
; ---------------------------------------------------------------------------
cmd_copy_track:
        MOVEM.L D1-D4/A0/A2-A4,-(SP)
        BSR     find_drive
        TST.B   D0
        BNE     .ct_from
        MOVEA.L A2,A3                   ; A3 = DRIVE
        MOVE.B  (RX_BUF+HDR_LEN+CT_TO_DRIVE).L,D0
        BSR     find_handle             ; A2 = TO_DRIVE
        TST.B   D0
        BNE     .ct_to
        MOVEQ   #ST_UNSUPPORTED,D0
        CMPI.B  #DRV_FLOPPY,DRV_STATE(A3)
        BNE     .ct_out
        CMPI.B  #DRV_FLOPPY,DRV_STATE(A2)
        BNE     .ct_out

        EXG     A2,A3
        BSR     fl_look
        EXG     A2,A3
        BSR     fl_look
        MOVEQ   #ST_NO_MEDIA,D0
        TST.B   FL_DISK(A3)
        BEQ     .ct_from
        TST.B   FL_DISK(A2)
        BEQ     .ct_to
        MOVEQ   #ST_MEDIA_CHANGED,D0
        TST.B   FL_CHANGED(A3)
        BEQ.S   .ct_to_changed
        SF      FL_CHANGED(A3)
        BRA     .ct_from
.ct_to_changed:
        TST.B   FL_CHANGED(A2)
        BEQ.S   .ct_range
        SF      FL_CHANGED(A2)
        BRA     .ct_to

.ct_range:
        MOVE.L  #MAX_COUNT,D1
        EXG     A2,A3
        BSR     sect_range
        EXG     A2,A3
        CMPI.B  #ST_BAD_REQUEST,D0
        BEQ     .ct_out
        TST.B   D0
        BNE     .ct_from
        MOVE.L  D1,D3                   ; the address to read
        LEA     (RX_BUF+HDR_LEN+CT_TO_ADDRESS).L,A0
        BSR     fl_range                ; D1 = the address to write
        TST.B   D0
        BNE     .ct_to
        BSR     protect_check
        TST.B   D0
        BNE     .ct_to

        MOVE.B  FL_UNIT(A2),D0
        BSET    D0,DM_FL_KEEP
        MOVE.B  FL_UNIT(A3),D0
        BSET    D0,DM_FL_KEEP
        MOVE.L  D2,D0
        BSR     prog_begin
        MOVEQ   #OP_WRITE,D0
        BSR     map_begin

        EXG     A2,A3
        MOVEQ   #OP_READ,D0
        BSR     act_drive
        LEA     (TX_BUF).L,A0
        EXG     D1,D3
        BSR     fl_read_most
        MOVE.L  D1,D4                   ; UNREADABLE
        MOVE.L  D3,D1
        EXG     A2,A3
        TST.B   D0
        BNE.S   .ct_failed
        MOVE.L  D4,D3
        MOVE.L  D2,D0
        SUBQ.W  #1,D0
.ct_count:
        LSR.L   #1,D3
        BCS.S   .ct_unread
        ADDQ.L  #1,DM_SECT_READ
.ct_unread:
        DBF     D0,.ct_count
        BSR     prog_tick

        MOVEQ   #OP_WRITE,D0
        BSR     act_drive
        MOVE.B  #1,DM_ATA_FAILED
        BSR     fl_write
        TST.B   D0
        BNE.S   .ct_failed
        ADD.L   D2,DM_SECT_WRITTEN
        BSR     act_done

        TST.L   D4
        BEQ.S   .ct_respond
        MOVE.L  D1,D3
        SWAP    D3                      ; the track
        MOVEQ   #MAP_ERR,D0
        BSR     map_mark
.ct_respond:
        MOVEQ   #2,D0
        BSR     rsp_bitmaps
        BSR     rsp_retries
        ROR.W   #8,D4                   ; bit 0 is in a bitmap's first byte
        SWAP    D4
        ROR.W   #8,D4
        MOVE.L  D4,(A3)
        MOVEQ   #ST_OK,D0
        BRA.S   .ct_out

.ct_failed:
        BSR     act_done
        BSR     drive_failed
        BRA.S   .ct_out

.ct_to:
        MOVE.B  #1,DM_ATA_FAILED
.ct_from:
        CLR.L   (TX_BUF).L
        MOVE.B  DM_ATA_FAILED,(TX_BUF).L
        MOVE.L  #LEN_COPY_REJECT,DM_RSP_LEN
.ct_out:
        MOVEM.L (SP)+,D1-D4/A0/A2-A4
        RTS

; ---------------------------------------------------------------------------
; drive_failed — the payload of a response with STATUS $20 to $2F, from what
; the IDE and floppy routines recorded.
; Clobbers (saved/restored): A0
; ---------------------------------------------------------------------------
drive_failed:
        MOVE.L  A0,-(SP)
        LEA     (TX_BUF).L,A0
        MOVE.B  DM_ATA_CMD,ER_COMMAND(A0)
        MOVE.B  DM_ATA_STATUS,ER_STATUS(A0)
        MOVE.B  DM_ATA_ERROR,ER_ERROR(A0)
        MOVE.B  DM_ATA_FAILED,ER_FAILED(A0)
        MOVE.W  DM_ATA_DONE,ER_DONE(A0)
        MOVE.W  DM_ATA_ELAPSED,ER_ELAPSED(A0)
        MOVE.W  DM_FL_RETRIES,ER_RETRIES(A0)
        CLR.W   ER_MESSAGE_LEN(A0)
        MOVE.L  #LEN_ERROR,DM_RSP_LEN
        MOVEA.L (SP)+,A0
        RTS

; ===========================================================================
; Test patterns
; ===========================================================================

; XORSHIFT x, t — the next value of a xorshift32 generator in x, which is
; never 0.  t is a scratch register.
XORSHIFT MACRO
        MOVE.L  \1,\2
        LSL.L   #8,\2
        LSL.L   #5,\2
        EOR.L   \2,\1                   ; x ^= x << 13
        MOVE.L  \1,\2
        CLR.W   \2
        SWAP    \2
        LSR.L   #1,\2
        EOR.L   \2,\1                   ; x ^= x >> 17
        MOVE.L  \1,\2
        LSL.L   #5,\2
        EOR.L   \2,\1                   ; x ^= x << 5
        ENDM

; ---------------------------------------------------------------------------
; pat_init — the request's generator at its SEED, with its MASK.
; Clobbers: nothing
; ---------------------------------------------------------------------------
pat_init:
        MOVE.L  (RX_BUF+HDR_LEN+TP_SEED).L,DM_PAT_X
        MOVE.L  (RX_BUF+HDR_LEN+TP_MASK).L,DM_PAT_MASK
        CLR.L   DM_PAT_SEED
        CMPI.B  #GEN_RANDOM_SECTOR,(RX_BUF+HDR_LEN+TP_GENERATOR).L
        BNE.S   .pi_out
        MOVE.L  DM_PAT_X,DM_PAT_SEED
.pi_out:
        RTS

; PAT_SECTOR x, t — the generator in x at the start of a sector.  RANDOM_SECTOR
; starts again at SEED, which is never 0.  t is a scratch register.
PAT_SECTOR MACRO
        MOVE.L  DM_PAT_SEED,\2
        BEQ.S   .ps\@
        MOVE.L  \2,\1
.ps\@:
        ENDM

; ---------------------------------------------------------------------------
; pat_fill — the next sectors of the test pattern.
; Input : A0 = where they go, D0.W = sectors, 1 to 127
; Clobbers (saved/restored): D0-D4/A0
; ---------------------------------------------------------------------------
pat_fill:
        MOVEM.L D0-D4/A0,-(SP)
        MOVE.L  DM_PAT_X,D1
        MOVE.L  DM_PAT_MASK,D3
        SUBQ.W  #1,D0
.pf_sector:
        PAT_SECTOR D1,D2
        MOVEQ   #SECTOR_SIZE/4-1,D4
.pf_long:
        XORSHIFT D1,D2
        MOVE.L  D1,D2
        EOR.L   D3,D2
        MOVE.L  D2,(A0)+
        DBF     D4,.pf_long
        DBF     D0,.pf_sector
        MOVE.L  D1,DM_PAT_X
        MOVEM.L (SP)+,D0-D4/A0
        RTS

; ---------------------------------------------------------------------------
; pat_cmp — whether a sector is the next sector of the test pattern.  The
; generator moves on a sector either way.
; Input : A0 = the sector
; Output: Z set if it is
; Clobbers (saved/restored): D0-D4/A0
; ---------------------------------------------------------------------------
pat_cmp:
        MOVEM.L D0-D4/A0,-(SP)
        MOVE.L  DM_PAT_X,D1
        MOVE.L  DM_PAT_MASK,D3
        MOVEQ   #0,D4                   ; set when a long differs
        PAT_SECTOR D1,D2
        MOVE.W  #SECTOR_SIZE/4-1,D0
.pc_long:
        XORSHIFT D1,D2
        MOVE.L  D1,D2
        EOR.L   D3,D2
        CMP.L   (A0)+,D2
        BEQ.S   .pc_same
        MOVEQ   #1,D4
.pc_same:
        DBF     D0,.pc_long
        MOVE.L  D1,DM_PAT_X
        TST.B   D4
        MOVEM.L (SP)+,D0-D4/A0          ; MOVEM to registers leaves the CCR
        RTS

; ---------------------------------------------------------------------------
; pat_skip — the generator moved on one sector, for a sector that couldn't
; be read.
; Clobbers (saved/restored): D0-D2
; ---------------------------------------------------------------------------
pat_skip:
        MOVEM.L D0-D2,-(SP)
        MOVE.L  DM_PAT_X,D1
        MOVE.W  #SECTOR_SIZE/4-1,D0
.pk_long:
        XORSHIFT D1,D2
        DBF     D0,.pk_long
        MOVE.L  D1,DM_PAT_X
        MOVEM.L (SP)+,D0-D2
        RTS

; ---------------------------------------------------------------------------
; bit_set — bit n of a bitmap set: bit n mod 8 of byte n div 8.
; Input : A0 = the bitmap, D0.L = n
; Clobbers (saved/restored): D1
; ---------------------------------------------------------------------------
bit_set:
        MOVE.L  D1,-(SP)
        MOVE.L  D0,D1
        LSR.L   #3,D1
        BSET    D0,(A0,D1.L)            ; the bit number is used mod 8
        MOVE.L  (SP)+,D1
        RTS

; ---------------------------------------------------------------------------
; bit_set_w — bit_set with n in D1.W.
; Clobbers (saved/restored): D0-D1
; ---------------------------------------------------------------------------
bit_set_w:
        MOVEM.L D0-D1,-(SP)
        MOVEQ   #0,D0
        MOVE.W  D1,D0
        BSR     bit_set
        MOVEM.L (SP)+,D0-D1
        RTS
