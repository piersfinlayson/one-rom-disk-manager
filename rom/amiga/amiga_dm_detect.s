; amiga_dm_detect.s — the Amiga's model, CPU, chipset and RAM, for About
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Run once at start, before anything else uses chip RAM above $80000.

; ---------------------------------------------------------------------------
; hw_detect — sets DM_HW_CPU, DM_HW_CHIPSET, DM_HW_MODEL, DM_HW_CHIP,
; DM_HW_SLOW and DM_HW_FAST.
; Clobbers: nothing
; ---------------------------------------------------------------------------
hw_detect:
        MOVEM.L D0-D5/A0-A2,-(SP)
        BSR     cpu_detect
        LEA     chipset_detect(PC),A2
        BSR     guarded
        LEA     model_detect(PC),A2
        BSR     guarded
        LEA     chip_detect(PC),A2
        BSR     guarded
        LEA     slow_detect(PC),A2
        BSR     guarded
        LEA     zorro2_detect(PC),A2
        BSR     guarded
        CMPI.B  #MODEL_A3000,DM_HW_MODEL    ; A3000 and A4000 have a 32-bit
        BCS.S   .out                        ; address bus, and the rest
        LEA     zorro3_detect(PC),A2        ; would reach chip RAM
        BSR     guarded
        LEA     board_detect(PC),A2
        BSR     guarded
.out:
        MOVEM.L (SP)+,D0-D5/A0-A2
        RTS

; ---------------------------------------------------------------------------
; guarded — runs the probe at A2, and ends it if there is a bus error.  An
; A3000 or A4000 can raise one at an address without a device.  A probe stores
; each result as it finds it, so a bus error doesn't lose one.
; Input : A2 = the probe
; Clobbers: D0-D5/A0-A2
; ---------------------------------------------------------------------------
guarded:
        MOVE.L  VEC_BUS.W,-(SP)
        LEA     .done(PC),A0
        MOVE.L  A0,VEC_BUS.W
        MOVE.L  SP,DM_HW_SP
        JSR     (A2)
.done:
        MOVEA.L DM_HW_SP,SP             ; past the bus error's stack frame
        MOVE.L  (SP)+,VEC_BUS.W
        RTS

; ---------------------------------------------------------------------------
; cpu_detect — DM_HW_CPU = CPU_.  Each step uses an instruction the CPUs
; before it don't have, and the illegal instruction trap ends the search.
; vasm builds for the 68000, so the later instructions are DC.W.
; Clobbers: D0-D1/A0-A1
; ---------------------------------------------------------------------------
cpu_detect:
        MOVE.L  VEC_ILLEGAL.W,-(SP)
        LEA     .done(PC),A0
        MOVE.L  A0,VEC_ILLEGAL.W
        MOVEA.L SP,A1                   ; the trap leaves a frame on the stack

        MOVEQ   #CPU_68000,D1
        DC.W    $4E7A,$0801             ; MOVEC VBR,D0: 68010 and later
        MOVEQ   #CPU_68010,D1
        DC.W    $4E7A,$0002             ; MOVEC CACR,D0: 68020 and later
        MOVEQ   #CPU_68020,D1

        LEA     .early(PC),A0
        MOVE.L  A0,VEC_ILLEGAL.W
        DC.W    $4E7A,$0004             ; MOVEC ITT0,D0: 68040 and 68060
        MOVEQ   #CPU_68040,D1
        LEA     .done(PC),A0
        MOVE.L  A0,VEC_ILLEGAL.W
        DC.W    $4E7A,$0808             ; MOVEC PCR,D0: 68060
        MOVEQ   #CPU_68060,D1
        BRA.S   .done

        ; A 68030 has a data cache enable bit in CACR and a 68020 doesn't.
        ; The cache is cleared as it is enabled and disabled.
.early:
        MOVEA.L A1,SP
        MOVE.L  #CACR_ED|CACR_CD,D0
        DC.W    $4E7B,$0002             ; MOVEC D0,CACR
        DC.W    $4E7A,$0002             ; MOVEC CACR,D0
        BTST    #CACR_ED_BIT,D0
        BEQ.S   .cacr_off
        MOVEQ   #CPU_68030,D1
.cacr_off:
        MOVE.L  #CACR_CD,D0
        DC.W    $4E7B,$0002             ; MOVEC D0,CACR

.done:
        MOVEA.L A1,SP
        MOVE.L  (SP)+,VEC_ILLEGAL.W
        MOVE.B  D1,DM_HW_CPU
        RTS

; ---------------------------------------------------------------------------
; chipset_detect — DM_HW_CHIPSET = CHIPSET_.  ECS is both an ECS Agnus and an
; ECS Denise.
;
; An OCS Denise doesn't have a DENISEID register and reads of it vary, so a
; Denise is ECS only if every read returns DENISEID_ECS.
; Clobbers: D0-D1
; ---------------------------------------------------------------------------
chipset_detect:
        MOVE.W  (VPOSR).L,D0
        ANDI.W  #VPOSR_ECS|VPOSR_AGA,D0
        BEQ.S   .out
        CMPI.W  #VPOSR_ECS|VPOSR_AGA,D0
        BNE.S   .denise
        MOVE.B  #CHIPSET_AGA,DM_HW_CHIPSET
        RTS
.denise:
        MOVEQ   #DENISEID_READS-1,D1
.read:
        MOVE.W  (DENISEID).L,D0
        CMPI.B  #DENISEID_ECS,D0
        BNE.S   .out
        DBF     D1,.read
        MOVE.B  #CHIPSET_ECS,DM_HW_CHIPSET
.out:
        RTS

; ---------------------------------------------------------------------------
; model_detect — DM_HW_MODEL = MODEL_.
;
; An A3000 or A4000 has a Ramsey, and an A600 or A1200 has a Gayle.  The second
; of each pair has AGA.  Anything else is an A500 or A2000.  After a write,
; Gayle's ID is read a bit at a time in bit 7, most significant first.
;
; Ramsey is looked for only behind a 68030 or later, which every A3000 and
; A4000 has.
; Clobbers: D0-D2
; ---------------------------------------------------------------------------
model_detect:
        CMPI.B  #CPU_68030,DM_HW_CPU
        BCS.S   .gayle
        MOVE.B  (RAMSEY_REV).L,D0
        CMPI.B  #RAMSEY_REV_D,D0
        BEQ.S   .ramsey
        CMPI.B  #RAMSEY_REV_F,D0
        BNE.S   .gayle
.ramsey:
        MOVEQ   #MODEL_A3000,D0
        BRA.S   .aga

.gayle:
        CLR.B   (GAYLE_ID).L
        MOVEQ   #0,D1
        MOVEQ   #8-1,D2
.bit:
        MOVE.B  (GAYLE_ID).L,D0
        LSL.B   #1,D0
        ROXL.B  #1,D1
        DBF     D2,.bit
        ANDI.B  #$F0,D1
        CMPI.B  #GAYLE_ID_HIGH,D1
        BNE.S   .out
        MOVEQ   #MODEL_A600,D0
.aga:
        CMPI.B  #CHIPSET_AGA,DM_HW_CHIPSET
        BNE.S   .set
        ADDQ.B  #1,D0                   ; the AGA model follows
.set:
        MOVE.B  D0,DM_HW_MODEL
.out:
        RTS

; ---------------------------------------------------------------------------
; chip_detect — DM_HW_CHIP = chip RAM in KB, from 512 KB in 512 KB steps.
;
; Past the fitted RAM an address reads as nothing or as one lower down, so a
; block counts when it holds a pattern and address 0 is unchanged.
; Clobbers: A0
; ---------------------------------------------------------------------------
chip_detect:
        MOVE.W  #CHIP_STEP_KB,DM_HW_CHIP
        MOVEA.L #CHIP_RAM_512K,A0
        CLR.L   0.W
.block:
        MOVE.L  #PROBE_LONG,(A0)
        CLR.L   4.W                     ; the bus no longer holds the pattern
        CMPI.L  #PROBE_LONG,(A0)
        BNE.S   .out
        TST.L   0.W
        BNE.S   .out
        ADDI.W  #CHIP_STEP_KB,DM_HW_CHIP
        ADDA.L  #CHIP_STEP,A0
        CMPA.L  #CHIP_RAM_END,A0
        BCS.S   .block
.out:
        RTS

; ---------------------------------------------------------------------------
; slow_detect — DM_HW_SLOW = slow RAM in KB, from $C00000 in 256 KB blocks.
;
; Without slow RAM the custom chip registers repeat through this range, and
; writing INTENA in a block changes what INTENAR reads.  A block counts when it
; holds a pattern and the first block is unchanged.
; Interrupts are masked, and INTENA is left clear.
; Clobbers: D1-D2/A0
; ---------------------------------------------------------------------------
slow_detect:
        MOVEA.L #SLOW_BASE,A0
.block:
        MOVE.W  #INT_CLEAR_ALL,INTENA-CUSTOM(A0)
        MOVE.W  INTENAR-CUSTOM(A0),D1
        MOVE.W  #INT_SET_MASTER,INTENA-CUSTOM(A0)
        MOVE.W  INTENAR-CUSTOM(A0),D2
        MOVE.W  #INT_CLEAR_ALL,INTENA-CUSTOM(A0)
        TST.W   D1
        BNE.S   .ram
        CMPI.W  #INT_MASTER,D2
        BEQ.S   .out
.ram:
        CMPA.L  #SLOW_BASE,A0
        BNE.S   .probe
        MOVE.W  #PROBE_FIRST,(A0)
.probe:
        MOVE.W  #PROBE_WORD,2(A0)
        CLR.L   4.W
        CMPI.W  #PROBE_WORD,2(A0)
        BNE.S   .out
        CMPI.W  #PROBE_FIRST,(SLOW_BASE).L
        BNE.S   .out
        ADDI.W  #SLOW_STEP_KB,DM_HW_SLOW
        ADDA.L  #SLOW_STEP,A0
        CMPA.L  #SLOW_END,A0
        BCS.S   .block
.out:
        RTS

; ---------------------------------------------------------------------------
; zorro2_detect, zorro3_detect — the RAM on the expansion boards in one
; configuration space, added to DM_HW_FAST.
;
; Autoconfig presents one board at a time until it is shut up or assigned an
; address.  The Disk Manager ROM doesn't use the boards, so each is shut up, or
; assigned an address if it can't be.  RESET, which a reboot executes, undoes
; both.
;
; A register is two nibbles, each in bits 7-4 of a byte.  The low nibble is 2
; bytes above the high one in Zorro II space and $100 above in Zorro III.
; Clobbers: D0-D5/A0-A2
; ---------------------------------------------------------------------------
zorro2_detect:
        MOVEA.L #AC2_BASE,A0
        MOVEQ   #2,D5
        BRA.S   ac_scan

zorro3_detect:
        MOVEA.L #AC3_BASE,A0
        MOVE.W  #$100,D5
        ; fall through

ac_scan:
        MOVEQ   #AC_MAX_BOARDS-1,D4
.board:
        MOVEQ   #AC_MANUF,D0
        BSR     ac_byte
        NOT.B   D1
        MOVE.B  D1,D2
        LSL.W   #8,D2
        MOVEQ   #AC_MANUF+4,D0
        BSR     ac_byte
        NOT.B   D1
        MOVE.B  D1,D2                   ; the manufacturer, 0 or $FFFF for
        TST.W   D2                      ; no board
        BEQ     .out
        CMPI.W  #$FFFF,D2
        BEQ     .out

        MOVEQ   #AC_TYPE,D0             ; the one register not inverted
        BSR     ac_byte
        MOVE.B  D1,D3                   ; D3 = the type
        MOVEQ   #AC_FLAGS,D0
        BSR     ac_byte
        NOT.B   D1
        MOVE.B  D1,D2                   ; D2 = the flags
        BTST    #AC_TYPE_Z2_Z3_BIT,D3   ; set for Zorro II and III
        BEQ.S   .out
        BTST    #AC_TYPE_RAM_BIT,D3
        BEQ.S   .shut
        MOVEQ   #AC_TYPE_SIZE,D1
        AND.B   D3,D1
        BTST    #AC_FLAGS_EXTENDED_BIT,D2
        BNE.S   .extended
        ADD.W   D1,D1
        LEA     ac_sizes(PC),A1
        MOVEQ   #0,D0
        MOVE.W  (A1,D1.W),D0
        BRA.S   .add
.extended:
        CMPI.B  #AC_TYPE_SIZE,D1        ; reserved
        BEQ.S   .shut
        MOVE.L  #AC_EXT_KB,D0
        LSL.L   D1,D0
.add:
        ADD.L   D0,DM_HW_FAST
.shut:
        BTST    #AC_FLAGS_NOSHUTUP_BIT,D2
        BNE.S   .place
        CLR.B   AC_SHUTUP(A0)
        BRA.S   .next
.place:
        BTST    #AC_TYPE_Z2_BIT,D3      ; clear for Zorro III
        BEQ.S   .place3
        CLR.B   AC_ADDR_LOW(A0)
        MOVE.B  #AC_PARK2,AC_ADDR2(A0)  ; this write configures the board
        BRA.S   .next
.place3:
        MOVE.W  #AC_PARK3,AC_ADDR3(A0)
.next:
        DBF     D4,.board
.out:
        RTS

; The sizes in KB, in the order of the type byte's size bits.
ac_sizes:
        DC.W    8192,64,128,256,512,1024,2048,4096

; ---------------------------------------------------------------------------
; ac_byte — a register of the board at A0.
; Input : D0.W = the register's offset, D5.W = the low nibble's offset,
;         A0 = the configuration space
; Output: D1.B = the register as read
; Clobbers: A2
; ---------------------------------------------------------------------------
ac_byte:
        MOVEM.L D2,-(SP)
        LEA     (A0,D0.W),A2
        MOVE.B  (A2),D1
        ANDI.B  #$F0,D1
        MOVE.B  (A2,D5.W),D2
        LSR.B   #4,D2
        OR.B    D2,D1
        MOVEM.L (SP)+,D2
        RTS

; ---------------------------------------------------------------------------
; board_detect — the RAM on an A3000 or A4000 motherboard, added to
; DM_HW_FAST.  It ends at $08000000, so it is counted downwards in 1 MB
; blocks.  A block counts when its address can be stored in it without changing
; the top block.
; Clobbers: A0
; ---------------------------------------------------------------------------
board_detect:
        MOVEA.L #BOARD_TOP,A0
.block:
        MOVE.L  A0,(A0)
        CLR.L   4.W                     ; the bus no longer holds the address
        CMPA.L  (A0),A0
        BNE.S   .out
        CMPI.L  #BOARD_TOP,(BOARD_TOP).L
        BNE.S   .out
        ADDI.L  #BOARD_STEP_KB,DM_HW_FAST
        SUBA.L  #BOARD_STEP,A0
        CMPA.L  #BOARD_BASE,A0
        BCC.S   .block
.out:
        RTS
