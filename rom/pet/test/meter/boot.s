; boot.s — the PET reliability meter's image
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

    .include "rbcp_config.s"
    .include "meter.inc"        ; METER_LENGTH

RAM_START       = $0400

ZP_FROM         = $80
ZP_TO           = $82
ZP_LIMIT        = $84
ZP_BITS         = $86
ZP_NUMBER       = $87
ZP_OFFSET       = $88
ZP_BACK         = $8A

.segment "FILL"
    jmp boot_entry
    .res $100 + CONFIG_RBCP_BCH_SIZE - 3

.segment "BOOT"

boot_entry:
    sei
    cld
    ldx #$FF
    txs
    jsr hardware
    lda #<packed
    sta ZP_FROM
    lda #>packed
    sta ZP_FROM + 1
    lda #<RAM_START
    sta ZP_TO
    lda #>RAM_START
    sta ZP_TO + 1
    lda #<(RAM_START + METER_LENGTH)
    sta ZP_LIMIT
    lda #>(RAM_START + METER_LENGTH)
    sta ZP_LIMIT + 1
    jsr unpack
    jmp RAM_START

    .include "unpack.s"
    .include "hardware.s"

interrupt:
    rti

.segment "IMAGE"

packed:
    .incbin "meter_packed.bin"

.if SOCKET = $F0
.segment "VECTORS"
    .word interrupt             ; $FFFA  NMI
    .word boot_entry            ; $FFFC  reset
    .word interrupt             ; $FFFE  IRQ and BRK
.endif
