; dm_crc.s — the protocol's CRCs
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

    .include "dm_defs.s"

.export crc_start
.export crc32_start
.export crc32_block
.export crc16

.ifdef CONFIG_DM_CRC_TABLES
crc_all0        = CONFIG_DM_CRC_TABLES
crc_all1        = CONFIG_DM_CRC_TABLES + $100
crc_all2        = CONFIG_DM_CRC_TABLES + $200
crc_all3        = CONFIG_DM_CRC_TABLES + $300
.assert <CONFIG_DM_CRC_TABLES = 0, error, "The tables are whole pages"
.else
; ---------------------------------------------------------------------------
.bss
; ---------------------------------------------------------------------------

; For each byte of the CRC-32 table's entries, low byte first: a table of the entries 0 to
; 15, then one of 16 times 0 to 15.  They are in RAM because suspend mode
; uses them, and another image can be in place of this one then.
crc_tables:
.repeat 4, B
.ident(.sprintf("crc_lo%d", B)):    .res 16
.ident(.sprintf("crc_hi%d", B)):    .res 16
.endrepeat
.endif

; ---------------------------------------------------------------------------
.segment "ROMCODE"
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; crc_start
; Makes the tables in RAM.  Called once, before the routines below.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

crc_start:
    ldx #0
@entry:
    txa
.ifndef CONFIG_DM_CRC_TABLES
    cpx #16
    bcc @value
    asl a
    asl a
    asl a
    asl a
@value:
.endif
    sta DM_CRC
    lda #0
    sta DM_CRC + 1
    sta DM_CRC + 2
    sta DM_CRC + 3
    ldy #8
@bit:
    lsr DM_CRC + 3
    ror DM_CRC + 2
    ror DM_CRC + 1
    ror DM_CRC
    bcc @next
    .repeat 4, B                ; the polynomial, $EDB88320
        lda DM_CRC + B
        eor #<($EDB88320 >> (8 * B))
        sta DM_CRC + B
    .endrepeat
@next:
    dey
    bne @bit
    .repeat 4, B
        lda DM_CRC + B
.ifdef CONFIG_DM_CRC_TABLES
        sta crc_all0 + B * $100, x
.else
        sta crc_tables + B * 32, x
.endif
    .endrepeat
    inx
.ifndef CONFIG_DM_CRC_TABLES
    cpx #32
.endif
    bne @entry
    rts

; ---------------------------------------------------------------------------
.code
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; crc32_start
; Starts a CRC-32/ISO-HDLC in DM_CRC.
; Clobbers: A
; ---------------------------------------------------------------------------

crc32_start:
    lda #$FF
    sta DM_CRC
    sta DM_CRC + 1
    sta DM_CRC + 2
    sta DM_CRC + 3
    rts

; ---------------------------------------------------------------------------
; CRC32_BYTE — adds the byte in A to DM_CRC.
;
; With CONFIG_DM_CRC_TABLES there is a table for each value of a byte.  Each entry is
; the exclusive or of the entries for its two halves, so without it two tables of 16 do.
; Clobbers: A, X, and Y without CONFIG_DM_CRC_TABLES
; ---------------------------------------------------------------------------

.ifdef CONFIG_DM_CRC_TABLES
.macro CRC32_BYTE
    eor DM_CRC
    tax
    lda DM_CRC + 1
    eor crc_all0, x
    sta DM_CRC
    lda DM_CRC + 2
    eor crc_all1, x
    sta DM_CRC + 1
    lda DM_CRC + 3
    eor crc_all2, x
    sta DM_CRC + 2
    lda crc_all3, x
    sta DM_CRC + 3
.endmacro
.else
.macro CRC32_BYTE
    eor DM_CRC
    tay
    and #$0F
    tax
    tya
    lsr a
    lsr a
    lsr a
    lsr a
    tay
    lda DM_CRC + 1
    eor crc_lo0, x
    eor crc_hi0, y
    sta DM_CRC
    lda DM_CRC + 2
    eor crc_lo1, x
    eor crc_hi1, y
    sta DM_CRC + 1
    lda DM_CRC + 3
    eor crc_lo2, x
    eor crc_hi2, y
    sta DM_CRC + 2
    lda crc_lo3, x
    eor crc_hi3, y
    sta DM_CRC + 3
.endmacro
.endif

; ---------------------------------------------------------------------------
; crc32_block
; Adds bytes to DM_CRC.
; Input: DM_PTR -> bytes, DM_COUNT = how many, 1 or more.  With CONFIG_DM_CRC_TABLES the
;        page before the bytes is read too, so it can't be the command page
; Returns: DM_PTR past them, DM_COUNT = 0
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

crc32_block:
.ifdef CONFIG_DM_CRC_TABLES
    ldy #0
    lda DM_COUNT
    beq @byte
    clc                         ; the first page can be a short one.  DM_PTR moves back
    adc DM_PTR                  ; so that Y is 0 at its end
    sta DM_PTR
    bcs @same_page
    dec DM_PTR + 1
@same_page:
    tya
    sec
    sbc DM_COUNT
    tay
    inc DM_COUNT + 1
@byte:
    lda (DM_PTR), y
    CRC32_BYTE
    iny
    bne @byte
    inc DM_PTR + 1
    dec DM_COUNT + 1
    bne @byte
    sty DM_COUNT
    rts
.else
    ldy #0
    lda (DM_PTR), y
    CRC32_BYTE
    inc DM_PTR
    bne @count
    inc DM_PTR + 1
@count:
    lda DM_COUNT
    bne @low
    dec DM_COUNT + 1
@low:
    dec DM_COUNT
    lda DM_COUNT
    ora DM_COUNT + 1
    bne crc32_block
    rts
.endif

; ---------------------------------------------------------------------------
.segment "IMG2CODE"
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; crc16
; CRC-16/IBM-3740 of a header's bytes before HCRC.
; Input: DM_PTR -> header
; Returns: A = high byte, X = low byte
; Clobbers: A, X, Y, DM_CRC
; ---------------------------------------------------------------------------

crc16:
    lda #$FF
    sta DM_CRC                  ; low byte
    sta DM_CRC + 1
    ldy #0
@byte:
    lda (DM_PTR), y
    eor DM_CRC + 1
    ldx #8
@bit:
    asl DM_CRC
    rol a
    bcc @next
    eor #$10
    pha
    lda DM_CRC
    eor #$21
    sta DM_CRC
    pla
@next:
    dex
    bne @bit
    sta DM_CRC + 1
    iny
    cpy #F_HCRC
    bne @byte
    ldx DM_CRC
    rts
