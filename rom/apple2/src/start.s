; start.s — starts the disk manager on an Apple II
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; As ../../cbm-8bit/dm_start.s, but the drives are found once image 2 is loaded.

    .include "dm_defs.s"
    .include "drv_defs.s"

.import drv_activity
.import display_start
.import dm_run
.import dm_buf
.import dm_buf_size
.import dm_max_data
.import dm_payload
.import dm_data
.import status_payload
.import status_data
.import __STATUS_RUN__, __STATUS_SIZE__, __FIXED_SIZE__

.import __BSS_RUN__, __BSS_SIZE__

.export start

; ---------------------------------------------------------------------------
.segment "ROMCODE"
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; start
; Interrupts are masked and the clock is set up.
; ---------------------------------------------------------------------------

start:
    ; Clears BSS and whole pages past it, which are dm_buf.
    lda #<__BSS_RUN__
    sta DM_PTR
    lda #>__BSS_RUN__
    sta DM_PTR + 1
    ldx #>(__BSS_SIZE__ + 255)
    ldy #0
    tya
@clear:
    sta (DM_PTR), y
    iny
    bne @clear
    inc DM_PTR + 1
    dex
    bne @clear

    ldx #<(__STATUS_SIZE__ + __FIXED_SIZE__)
    lda #0
@status:
    sta __STATUS_RUN__ - 1, x
    dex
    bne @status
    lda #<dm_buf                ; a request and its sectors are in the same buffer
    sta status_payload
    sta status_data
    lda #>dm_buf
    sta dm_payload
    sta dm_data
    lda #<BUFFER_SIZE
    sta dm_buf_size
    lda #>BUFFER_SIZE
    sta dm_buf_size + 1
    lda #CONFIG_A2_MAX_SECTORS
    sta dm_max_data + 1
    jsr display_start
    jmp dm_run

BUFFER_SIZE = CONFIG_A2_BUFFER_END * $100 - dm_buf
.assert BUFFER_SIZE >= CONFIG_A2_MAX_SECTORS * 256 + 16, lderror, "dm_buf doesn't hold a WRITE of a track"
.assert ACT_IDLE = 0, error, "drv_activity starts as 0"
