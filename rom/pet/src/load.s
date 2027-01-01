; load.s — images.s, which runs from RAM.  unpack.s runs in place in image 1
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

    .include "dm_defs.s"
    .include "dm_module_defs.s"
    .include "plat_defs.s"

.import command
.import image_fault
.import crc32_start
.import crc32_block
.import rbcp_cmd_get_flash_slot_count
.import rbcp_cmd_get_ram_slot_info_all
.import rbcp_cmd_get_served_slot_info
.import rbcp_cmd_load_slot
.import rbcp_cmd_slot_peek

.export image2_load = load_images
.export next_page_ram

signature       = SIGNATURE
build           = CONFIG_IMAGE2_BUILD
unpack          = UNPACK_AT

.segment "ROMCODE"

    .include "images.s"

VIA_T1CL        = $E844
VIA_T1CH        = $E845
VIA_T1LL        = $E846
VIA_T2CL        = $E848
VIA_T2CH        = $E849
VIA_ACR         = $E84B
ACR_VAL         = %01000000     ; timer 1 runs continuously, timer 2 counts cycles
MAX_SECTORS     = 29            ; the longest track of an 8050
WRITE_FIELDS    = 16            ; the bytes before a WRITE's data in dm_buf

.import dm_buf
VAR_IMPORT status_payload
VAR_IMPORT status_data
VAR_IMPORT dm_payload
VAR_IMPORT dm_data
VAR_IMPORT dm_buf_size
VAR_IMPORT dm_max_data
.import display_start
.import dm_run
.export setup

; setup — starts the clock, sets the buffer's size and starts the disk manager.  boot.s jumps to it.
setup:
    jsr hardware
    ; plat_ticks requires timer 1 to start before timer 2.
    ldx #ACR_VAL
    stx VIA_ACR
    ldx #<T1_LATCH
    stx VIA_T1LL
    ldx #>T1_LATCH
    stx VIA_T1CH                ; starts it
.assert >T1_LATCH = $FF, error, "Timer 2 starts from $FFFF"
    stx VIA_T2CL
    stx VIA_T2CH                ; starts it

    lda #<dm_buf                ; a request and its sectors are in the same buffer
    sta status_payload
    sta status_data
    lda #>dm_buf
    sta dm_payload
    sta dm_data
    lda #<($10000 - dm_buf)
    sta dm_buf_size
    lda RAM_PAGES
    cmp #CONFIG_MODULE_PAGE     ; modules have the RAM after a track, or after a sector
    lda #CONFIG_MODULE_PAGE - 1
    bcs @end_page
    lda #MODULE_PAGE_16 - 1
@end_page:
.assert dm_buf + MAX_SECTORS * 256 + WRITE_FIELDS <= (CONFIG_MODULE_PAGE - 1) * 256, lderror, "A track goes into the modules' RAM"
.assert dm_buf + DM_BUF_LENGTH <= (MODULE_PAGE_16 - 1) * 256, lderror, "A sector goes into the modules' RAM"
    sec
    sbc #>(dm_buf + $FF)
    sta dm_buf_size + 1
    lda dm_buf_size
    cmp #WRITE_FIELDS
    lda dm_buf_size + 1
    sbc #0
    cmp #MAX_SECTORS
    bcc @set
    lda #MAX_SECTORS
@set:
    sta dm_max_data + 1

    jsr display_start
    jmp dm_run

    .include "hardware.s"
