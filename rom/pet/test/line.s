; line.s — lines of text for the PET's tests that run by themselves
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Displays each line, and sends it to the PC over the first pipe.  The test provides texts, less
; than 256 bytes, each ended by 0.  It starts with find_pipe, which also opens the session with
; One ROM.  row is where the next line is displayed.

    .include "stress_defs.s"

.import texts
.import rbcp_reset
.import rbcp_cmd_enter_cmd_resp
.import rbcp_cmd_get_pipe_capability
.import rbcp_cmd_get_pipe_info
.import rbcp_cmd_pipe_write
.import plat_row, plat_put
.import num_txt, num_first, num_dec

.export start_line, put_text, put, put_hex, put_number, send_line, find_pipe
.export row

LINE_LENGTH     = 40
TRIES           = 4

; ---------------------------------------------------------------------------
.bss
; ---------------------------------------------------------------------------

line:           .res LINE_LENGTH + 24
line_len:       .res 1
line_at:        .res 1
chunk:          .res 1
next_chunk:     .res 1          ; in line
tries:          .res 1
pipe:           .res 1
have_pipe:      .res 1
row:            .res 1

; ---------------------------------------------------------------------------
.code
; ---------------------------------------------------------------------------

; start_line, put_text, put, put_hex and put_number build the line.  X = a text's offset in texts,
; and A = the character or byte.  Clobber A, X, Y, but put keeps X and Y.
start_line:
    lda #0
    sta line_len
put_text:
@char:
    lda texts, x
    beq put_out
    jsr put
    inx
    bne @char                   ; always taken
put:
    sty line_at
    ldy line_len
    sta line, y
    inc line_len
    ldy line_at
put_out:
    rts
put_hex:
    pha
    lsr a
    lsr a
    lsr a
    lsr a
    jsr @digit
    pla
    and #15
@digit:
    cmp #10
    bcc @number
    adc #6
@number:
    adc #'0'
    jmp put
put_number:
    jsr num_dec
    ldx num_first
@digit:
    lda num_txt, x
    jsr put
    inx
    cpx #10
    bne @digit
    rts

; send_line — displays the line at row and sends it with a newline.  Clobbers A, X, Y.
send_line:
    lda row
    jsr plat_row
    ldy #0
@show:
    cpy #LINE_LENGTH - 1
    bcs @shown
    lda #' '
    cpy line_len
    bcs @blank
    lda line, y
@blank:
    ldx #COLR_PLAIN
    jsr plat_put
    iny
    bne @show                   ; always taken
@shown:
    lda have_pipe
    beq @out
    lda #$0A
    jsr put
    ldy #0
@chunk:
    sty line_at
    cpy line_len
    bcs @out
    ldx #0
@fill:
    lda line, y
    sta rbcp_arg0, x
    iny
    inx
    cpx #RBCP_PIPE_WRITE_MAX
    beq @full
    cpy line_len
    bcc @fill
@full:
    sty next_chunk
    stx chunk
    lda #0
    sta tries
@again:
    lda chunk
    ldx pipe
    jsr rbcp_cmd_pipe_write
    bcc @went
    dec tries                   ; a full pipe is read by the PC in time
    bne @again
@went:
    ldy next_chunk
    jmp @chunk
@out:
    rts

; find_pipe — opens the session with One ROM and finds the first pipe to the PC.
find_pipe:
    lda #0
    sta have_pipe
    lda #TRIES
    sta tries
@enter:
    jsr rbcp_reset
    jsr rbcp_cmd_enter_cmd_resp
    bcc @entered
    dec tries
    bne @enter
    rts
@entered:
    jsr rbcp_cmd_get_pipe_capability
    bcs @out
    lda RBCP_DATA_ADDR + RBCP_PIPE_CAP_COUNT
    beq @out
    sta chunk
    lda #0
    sta pipe
@pipe:
    lda pipe
    jsr rbcp_cmd_get_pipe_info
    bcs @next
    lda RBCP_DATA_ADDR + RBCP_PIPE_INFO_FLAGS
    and #RBCP_PIPE_FLAG_OUT
    bne @found
@next:
    inc pipe
    dec chunk
    bne @pipe
@out:
    rts
@found:
    lda #1
    sta have_pipe
    rts
