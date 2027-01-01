; dm_run_start.s — RUN's block, for a request that isn't the ROM's.  Include this in the segment it runs from
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

; Clobbers A.
run_start:
    lda #0
    sta failed_drive
.ifndef CONFIG_DM_NO_DOS
    sta transfer_block + TB_TEXT_LEN    ; no message yet
.endif
    jsr dm_progress_begin
    lda #COMMAND_RUN
    sta call_routine
    lda #<run_block
    sta api_a
    lda #>run_block
    sta api_x
    lda #LEN_RUN
    sta run_block + 1
.ifdef CONFIG_DM_DATA
    lda dm_received
    sta dm_payload
.endif
    rts
