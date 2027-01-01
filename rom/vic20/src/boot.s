; boot.s — the VIC-20 disk manager's ROM image
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; The command page and the back channel, the part of the disk manager that runs in
; place, the reset code, and the code that is copied to RAM.  ../vic20_dm_ram.cfg has
; the addresses.
;
; The disk manager doesn't require a RAM expansion.  Its code and variables are in the
; machine's own RAM.  An 8K or larger expansion follows that RAM, so it makes the buffer
; larger.

    .include "rbcp_config.s"
    .include "dm_config.s"
    .include "screen_defs.s"
    .include "dm_build.inc"     ; DM_BUILD, DM_MAIN_LENGTH and DM_UNPACK

.import vic20_tv_init

VIC_REGS        = $9000
VIC_FIRST       = 2             ; vic20_tv_init sets the first two
VIA1_IER        = $911E
VIA2_IER        = $912E
VIA_IER_NONE    = $7F           ; disables every interrupt

COL_BLACK       = 0

RAM_CODE        = $1200         ; where the code that is copied to RAM goes
RAM_3K          = $04           ; pages
RAM_BLOCK_1     = $20           ; 8K, and the two blocks after it
RAM_BLOCK_4     = $80

; Zero page, before the disk manager starts.  screen_defs.s has unpack.s's.
ZP_KB           = $84
ZP_END          = $85           ; the page after the RAM

.assert COL_BLACK = 0, error, "boot_entry clears zero page with it"

.segment "FILL"

    .res $100 + CONFIG_RBCP_BCH_SIZE, $00
    .incbin "dm_ram.bin.low"

.segment "DATA"

dm_data:
    .incbin "dm_ram.bin.data"
.assert dm_data = $E300, lderror, "vic20_dm_ram.cfg has another address for this"

.segment "BOOT"

; ---------------------------------------------------------------------------
; boot_entry — the reset vector's target.  Interrupts are masked here and never
; unmasked.  RESTORE is an interrupt from VIA1, so it is disabled too.
; ---------------------------------------------------------------------------

boot_entry:
    sei
    cld
    ldx #$FF
    txs
    lda #VIA_IER_NONE
    sta VIA1_IER
    sta VIA2_IER

    ldx #0
@clear:
    lda #' '
    sta SCREEN_BASE, x
    sta SCREEN_BASE + $100, x
    lda #COL_BLACK
    sta COLOUR_RAM, x
    sta COLOUR_RAM + $100, x
    sta $00, x                  ; and zero page, for the disk manager
    inx
    bne @clear
    jsr vic20_tv_init
    ldx #vic_values_len - 1
@vic:
    lda vic_values, x
    sta VIC_REGS + VIC_FIRST, x
    dex
    bpl @vic

    ; An 8K, 16K or 24K expansion.
    ldx #RAM_BLOCK_1
@block:
    stx ZP_END
    ldy #8
    jsr check_ram
    bcs @end
    ldx ZP_TO + 1
    cpx #RAM_BLOCK_4
    bne @block
    stx ZP_END
@end:
    lda ZP_END
    sec
    sbc #RAM_BLOCK_1
    lsr a
    lsr a
    bne @size
    ldx #RAM_3K                 ; the disk manager doesn't use this expansion's RAM
    ldy #3
    jsr check_ram
    lda #0
    bcs @size
    lda #3
@size:
    sta expansion               ; in KB, or 0

; ---------------------------------------------------------------------------
; found — copies code to RAM and starts the disk manager.
; ---------------------------------------------------------------------------

found:
    ldx #3
@build:                         ; dm_image2.s requires image 2 to have the same
    lda build, x
    sta CONFIG_IMAGE2_BUILD, x
    dex
    bpl @build
    ldx #where_end - where - 1
@where:
    lda where, x
    sta ZP_FROM, x
    dex
    bpl @where
    lda #0
    sta IMG2_AT_PAGE
    jsr DM_UNPACK               ; unpack.s, which dm_image2.s has
    lda ZP_END
    jmp dm_data

; ---------------------------------------------------------------------------
; check_ram
; Looks for RAM in each 1K of a block.  Each byte tested keeps its value.
; Input: X = its first page, Y = its length in K
; Returns: carry clear if it is all RAM, and ZP_TO + 1 = the page after it
; Clobbers: A, Y
; ---------------------------------------------------------------------------

check_ram:
    stx ZP_TO + 1
    sty ZP_KB
    ldy #0
    sty ZP_TO
@kb:
    ldx #2                      ; the byte's inverse, then the byte
@write:
    lda (ZP_TO), y
    eor #$FF
    sta (ZP_TO), y
    cmp (ZP_TO), y
    sec
    bne @out
    dex
    bne @write
    lda ZP_TO + 1
    clc
    adc #4
    sta ZP_TO + 1
    dec ZP_KB
    bne @kb
    clc
@out:
    rts

build:
    .dword DM_BUILD

where:                          ; ZP_FROM, ZP_TO and ZP_LIMIT
    .word dm_main, RAM_CODE, RAM_CODE + DM_MAIN_LENGTH
where_end:
.assert ZP_TO = ZP_FROM + 2 && ZP_LIMIT = ZP_FROM + 4, error, "where has them in another order"

; Both VIAs' interrupts are disabled, so neither is raised.
nmi_irq_stub:
    rti

vic_values:
    .byte $16                   ; 22 columns, screen at $1000
    .byte $2E                   ; 23 rows
    .byte 0
    .byte $C2                   ; screen at $1000, the lower case characters
    .byte 0, 0, 0, 0
    .byte 0, 0, 0, 0, 0         ; sound off
    .byte $08                   ; black
vic_values_len  = * - vic_values

.segment "IMAGE"

dm_main:
    .incbin "dm_main_packed.bin"

.segment "VECTORS"

    .byte 0, 0                  ; $FFF8-$FFF9  SLOT_MARK and SLOT_IMAGE1.  See dm_module_defs.s
    .word nmi_irq_stub          ; $FFFA-$FFFB  NMI
    .word boot_entry            ; $FFFC-$FFFD  RESET
    .word nmi_irq_stub          ; $FFFE-$FFFF  IRQ/BRK
