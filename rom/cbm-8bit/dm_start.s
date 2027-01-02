; dm_start.s — starts the disk manager on a Commodore machine
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

    .include "plat_defs.s"
    .include "dm_defs.s"

.import bus_init
.import drv_detect
.import drv_unfinished
VAR_IMPORT drv_activity
.import display_start
.import plat_activity
.import dm_run
.import finish
.import dm_buf
.ifdef CONFIG_DM_DATA
VAR_IMPORT dm_data
.endif
VAR_IMPORT dm_buf_size
VAR_IMPORT dm_max_data

.import __FIXED_RUN__, __BSS_RUN__, __BSS_SIZE__
.ifndef CONFIG_DM_DATA
VAR_IMPORT status_payload
VAR_IMPORT dm_payload
VAR_IMPORT status_data
VAR_IMPORT dm_data
.endif

; dm_status.s's variables that aren't in zero page, and then BSS
CLEAR_SIZE          = __BSS_RUN__ + __BSS_SIZE__ - __FIXED_RUN__

    .include "drv_defs.s"

.export dm_start

; MAX_DATA, in sectors of 256 bytes.
MAX_SECTORS         = 40        ; a track of a 1581
SET_SIZE            = (CONFIG_DM_MAX_COUNT + 31) / 32 * 4

; ---------------------------------------------------------------------------
.segment "ROMCODE"
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; dm_start
; Interrupts are masked and the machine's ports and screen are set up.
; Input: A = the page after the last of the RAM that follows this code
; ---------------------------------------------------------------------------

dm_start:
    pha
    ; Clears the variables and whole pages past them.
    lda #<__FIXED_RUN__
    sta DM_PTR
    lda #>__FIXED_RUN__
    sta DM_PTR + 1
    ldx #>(CLEAR_SIZE + 255)
    ldy #0
    tya
@clear:
    sta (DM_PTR), y
    iny
    bne @clear
    inc DM_PTR + 1
    dex
    bne @clear

.ifndef CONFIG_DM_DATA
    lda #<dm_buf                ; a request and its sectors are in the same buffer
    sta status_payload
    sta status_data
    lda #>dm_buf
    sta dm_payload
    sta dm_data
.assert dm_buf + MAX_SECTORS * 256 + 16 + SET_SIZE <= CONFIG_MODULE_PAGE * 256, lderror, "A track goes into the modules' RAM"
.endif
    lda #<-dm_buf
    sta dm_buf_size
    pla
.ifdef CONFIG_DM_DATA
    clc                         ; the buffer starts part of the way through its first page
    sbc dm_data
.else
    sec
    sbc #>(dm_buf + 255)
.endif
    sta dm_buf_size + 1

    tax                         ; pages, less one if the range and the set of a
    lda dm_buf_size             ; WRITE_SET don't fit after them
    cmp #16 + SET_SIZE
    bcs @pages
    dex
@pages:
    cpx #MAX_SECTORS
    bcc @set
    ldx #MAX_SECTORS
@set:
    stx dm_max_data + 1

    jsr bus_init
    lda #ACT_DETECTING
    sta drv_activity
    jsr display_start
    jsr plat_activity
    jsr drv_detect
    jsr drv_unfinished
    jsr finish
    jmp dm_run
