; dm_request.s — the checks of the requests on sectors, and the set of a TRANSFER
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Include this in the segment it runs from.  It uses only RAM and RBCP, because a machine that
; runs code in place has it in image 2.  A machine's drive code provides check_range, and tb_count and
; tb_size, the count and the size in TRANSFER's block.

; ---------------------------------------------------------------------------
; request_check
; Copies the range of a request to TRANSFER's block and checks it.  Sets the operation, the activity, and the
; sectors' address.
; Returns: A = STATUS
; Clobbers: X, Y
; ---------------------------------------------------------------------------

request_check:
    lda #<dm_buf
    sta DM_PTR
.ifdef CONFIG_DM_DATA
    lda dm_received
.else
    lda #>dm_buf
.endif
    sta DM_PTR + 1
    ldy #TB_SIZE - TB_FLAGS - 1
    lda #0
@clear:
    sta tb_flags, y
    dey
    bpl @clear
    ldy #LEN_RANGE - 1
@copy:
    lda (DM_PTR), y
    sta tb_range, y
    dey
    bpl @copy
    ldx #requests_end - requests - 4
@request:
    lda requests, x
    cmp dm_hdr + F_TYPE
    beq @found
    dex
    dex
    dex
    dex
    bpl @request
@found:
    lda requests + 1, x
    sta rs_op
    bne @tries                  ; OP_READ is 0
    ldy #1                      ; TRIES
    lda (DM_PTR), y
    beq @tries
    lda #FLAG_ONE_TRY
    sta tb_flags
@tries:
    lda requests + 2, x
    sta drv_activity
    lda requests + 3, x
    sta DM_IDX
    bmi @after
    lda #<dm_buf                ; where the sectors go
    ldx dm_data
    bne @buffer                 ; always taken
@after:                         ; or where they are, after the range
.ifdef CONFIG_DM_DATA
    lda #<(dm_buf + LEN_RANGE)
    ldx dm_received
.assert <dm_buf + LEN_RANGE < 256, lderror, "A WRITE's data starts in the next page"
.else
    lda #<(dm_buf + LEN_RANGE)
    ldx #>(dm_buf + LEN_RANGE)
.endif
@buffer:
    sta tb_buffer
    stx tb_buffer + 1
    lda DM_IDX                  ; LEN is checked before the drive
    lsr a
    bcs @data                   ; R_DATA
    lsr a
    bcc @range
    lda #CONFIG_DM_MAX_COUNT    ; R_SET
    cmp tb_count
    bcc @range                  ; which fails, below
    lda dm_hdr + F_LEN + 1      ; the set is last, with a bit for each sector of the range
    sec
    sbc #LEN_RANGE
    bcc @bad
    asl a
    asl a
    asl a
    cmp tb_count
    bcc @bad
    lda DM_PTR                  ; READ_SET's is after the range, and WRITE_SET's after the sectors too
    adc #LEN_RANGE - 1          ; carry is set
    sta tb_set
    lda DM_PTR + 1
    adc dm_hdr + F_LEN
    sta tb_set + 1
    jsr set_to_do
    beq @bad
    jsr data_pages              ; and a sector for each bit that is 1
    bcs @bad
    sta request_pages
    ldx rs_op
    beq @read_set               ; OP_READ
    cmp dm_hdr + F_LEN
    beq @range
@bad:
    lda #ST_BAD_REQUEST
@out:
    rts
@data:
    lda rs_op
    beq @range                  ; OP_READ
    jsr @pages
    bcs @bad
    lda dm_hdr + F_LEN + 1      ; LEN has to be at least 16 and the pages
    cmp #LEN_RANGE
    lda dm_hdr + F_LEN
    sbc request_pages
    bcc @bad
@range:
    jsr check_range
    bcs @out
    lda #CONFIG_DM_MAX_COUNT
    cmp tb_count
    bcc @bad
    lda DM_IDX
    lsr a
    bcc @ok
    jsr @pages                  ; a READ's sectors have to fit too
    bcs @bad
@ok:
    lda #ST_OK
    rts
@pages:
    lda tb_count
    jsr data_pages
    sta request_pages
    rts
@read_set:                      ; the sectors can go where the set is, so it goes after them
    ldx dm_hdr + F_LEN
    bne @bad
    clc
    adc tb_buffer + 1
    tax
    ldy #0
@push:
    lda (DM_PTR), y             ; set_bits has pointed it at the set
    pha
    iny
    cpy #BITMAP_SIZE
    bne @push
    lda tb_buffer
    sta tb_set
    sta DM_PTR
    stx tb_set + 1
    stx DM_PTR + 1
@pull:
    dey
    pla
    sta (DM_PTR), y
    tya
    bne @pull
    beq @range                  ; always taken

R_DATA          = $01           ; COUNT sectors of data
R_SET           = $02           ; a set
R_AFTER         = $80           ; what tb_buffer points at is after the range
requests:                       ; type, OP_, ACT_ and R_
    .byte REQ_READ, OP_READ, ACT_READING, R_DATA
    .byte REQ_WRITE, OP_WRITE, ACT_WRITING, R_DATA | R_AFTER
    .byte REQ_READ_SET, OP_READ, ACT_READING, R_SET
    .byte REQ_WRITE_SET, OP_WRITE, ACT_WRITING, R_SET | R_AFTER
    .byte REQ_FORMAT_TRACK, OP_FORMAT, ACT_WRITING, R_AFTER
requests_end:

; data_pages — A = the pages that A sectors are.  Carry set if they are more than MAX_DATA.
; Clobbers X, DM_TMP.
data_pages:
    sta DM_TMP
    lda #0
    ldx tb_size
@add:
    clc
    adc DM_TMP
    bcs @out
    dex
    bne @add
    cmp dm_max_data + 1
    beq @fits
@out:
    rts                         ; carry clear if it is less
@fits:
    clc
    rts

; ---------------------------------------------------------------------------
; request_done — the response of READ and FORMAT_TRACK.  Clobbers A, X.
; ---------------------------------------------------------------------------

request_done:
    ldx rs_op
    bne @not_read
    lda request_pages
    sta dm_len + 1
.ifdef CONFIG_DM_DATA
    lda dm_data
    sta dm_payload
.endif
    rts
@not_read:
    cpx #OP_FORMAT
    bne @out
    ldx #4
    jsr dm_clear
    lda retries
    sta dm_buf + 3
@out:
    rts

; set_to_do — rs_done has a 0 for each sector of the set, and rs_left and rs_total their number.  Returns that in A.
; Clobbers X, Y.
set_to_do:
    ldx #BITMAP_SIZE - 1
    lda #0
@clear:
    sta rs_done, x
    dex
    bpl @clear
    lda tb_count
    sta rs_left
    ldy tb_set + 1
    beq @range                  ; every one
    jsr set_bits
@range:
    lda rs_left
    sta rs_total
    rts

.ifndef CONFIG_DM_SLOTS
    .include "dm_set_bits.s"
.endif
