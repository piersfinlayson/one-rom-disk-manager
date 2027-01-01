; module_drives.s — TRANSFER and SECTOR_RESULT, which only modules call, on an Apple II
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Included at the end of drives.s, which has the routines that these use.

; ---------------------------------------------------------------------------
MODULE_EVENTS
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; transfer — TRANSFER.
; Input: A/X = the block, which this copies
; Returns: carry clear, or carry set and A = STATUS.  The block's results
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

transfer:
    ldy transferring
    beq @free
    lda #ST_UNSUPPORTED         ; one inside another
    sec
    rts
@free:
    sta api_a
    stx api_x
    pha
    txa
    pha
    jsr transfer_check
    tax
    bne @back
    jsr run_sectors
@back:
    tax
    pla
    sta api_x
    pla
    sta api_a
    jsr transfer_results
    txa
    cmp #1                      ; carry set unless it is ST_OK
    rts

; ---------------------------------------------------------------------------
; sector_result — SECTOR_RESULT.
; Input: A = the sector's place in the range, X = 0 if it's done, 1 if it failed, 2 if it differs
; Returns: carry clear.  Carry set and A = ST_DRIVE_ERROR if the transfer ends
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

sector_result:
    cmp tb_count
    bcs @wrong
    sta rs_index
    txa
    pha
    jsr wait_start              ; each sector has all of the time
    lda rs_index
    jsr index_bit
    pha
    and rs_done, x
    bne @not_in_set
    pla
    ora rs_done, x
    sta rs_done, x
    dec rs_left
    pla
    tax
    beq @done
    lda rs_index
    jsr mark_sector
    bcs @end
    bcc @progress               ; always taken
@done:
    inc dm_done
@progress:
    jsr dm_progress
    clc
    rts
@not_in_set:
    pla
    pla
@wrong:
    inc rs_left                 ; it never reaches 0
@end:
    lda #ST_DRIVE_ERROR
    sec
    rts

; ---------------------------------------------------------------------------
; poll — counts A milliseconds, and sends PROGRESS when it's due.
; Returns: carry set once wait_limit has passed
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

poll:
@count:
    sbc #5                      ; carry set or clear, so it's 5 or 6
    bcc @counted
    pha
    jsr plat_count
    pla
    sec
    bcs @count                  ; always taken
@counted:
    jsr dm_progress
    ldy #WAIT_AT
    jsr dm_since
    stx DM_TMP                  ; 64 ticks are a second
    asl a
    rol DM_TMP
    asl a
    rol DM_TMP
    lda DM_TMP
    cmp wait_limit
    rts
.export poll
.import plat_count
.import dm_since

    .include "dm_transfer_check.s"
.ifdef CONFIG_DM_SLOTS
    .include "find_own.s"
    .include "dm_set_bits.s"
.export api_find_own
.export api_set_bits
.endif
