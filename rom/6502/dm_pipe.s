; dm_pipe.s — the RBCP session, and bytes to and from the client
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Everything here runs from RAM with interrupts masked.  Once the session is
; open, the only reads of the image One ROM serves are of the command page and
; the back channel.

    .include "dm_defs.s"
    .include "rbcp_stage.s"

.import rbcp_reset
.import rbcp_cmd_enter_cmd_resp
.import rbcp_check_protocol_version
.import rbcp_cmd_get_pipe_capability
.import rbcp_cmd_get_pipe_info
.import rbcp_cmd_pipe_read
.import rbcp_cmd_pipe_write
.ifdef CONFIG_MODULE_SLOT_PAGE
.import recover                 ; for a module that runs from its slot
.else
.import rbcp_recover
recover         = rbcp_recover
.endif
.import command

.import plat_ticks
.import plat_pipe
.import plat_link
VAR_IMPORT dm_link

.export dm_since
.export dm_now
.ifdef CONFIG_DM_SLOTS
.export pipe_out
.export pipe_in
.else
.export pipe_open
.export pipe_find
.endif
.export pipe_receive
.export pipe_send
VAR_IMPORT dm_resets
VAR_EXPORT dm_lost

PIPE_NONE       = $FF
CMD_PAGE        = CONFIG_RBCP_CMD_PAGE * $100

; Passes of 5 cycles after a read's bytes are copied.  One ROM can miss a
; command that comes within a few microseconds of a burst of reads of the back
; channel.
RX_PAUSE        = 20

RX_DATA         = RBCP_DATA_ADDR + RBCP_PIPE_READ_DATA
.export pipe_data = RX_DATA

; ---------------------------------------------------------------------------
VAR_SESSION
; ---------------------------------------------------------------------------

dm_lost:        .res 1          ; set while it doesn't answer
pipe_out:       .res 1
pipe_in:        .res 1

; ---------------------------------------------------------------------------
.bss
; ---------------------------------------------------------------------------

scan_count:     .res 1

; ---------------------------------------------------------------------------
.ifdef CONFIG_DM_WAIT_LOOP
.segment "IMG2CODE"
.else
.code
.endif
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; dm_now
; Sets a tick count in zero page to now.
; Input: Y = its address
; Clobbers: A, X
; ---------------------------------------------------------------------------

dm_now:
    jsr plat_ticks
    sta $0000, y
    txa
    sta $0001, y
    rts

; ---------------------------------------------------------------------------
; dm_since
; The ticks since a tick count in zero page.
; Input: Y = its address
; Returns: A = low byte, X = high byte
; Clobbers: A, X
; ---------------------------------------------------------------------------

dm_since:
    jsr plat_ticks
    sec
    sbc $0000, y
    pha
    txa
    sbc $0001, y
    and #CONFIG_DM_TICK_MASK_HI
    tax
    pla
    rts

.code
.ifndef CONFIG_DM_SLOTS
; ---------------------------------------------------------------------------
; pipe_open
; Opens the RBCP session and finds the pipes.
; Returns: carry clear, or carry set and A = LINK_NO_DEVICE or
;          LINK_INCOMPATIBLE
; Clobbers: A, X, Y, DM_PTR, DM_TMP
; ---------------------------------------------------------------------------

pipe_open:
    jsr plat_pipe
    jsr rbcp_reset
    jsr plat_pipe
    jsr rbcp_cmd_enter_cmd_resp
    lda #LINK_NO_DEVICE
    bcs @out
    lda #<rbcp_check_protocol_version
    ldx #>rbcp_check_protocol_version
    jsr command
    bcs pipe_failed
@out:
    rts
pipe_failed:                    ; Z is set if One ROM answered
    beq @incompatible
    lda #LINK_NO_DEVICE
    rts
@incompatible:
    lda #LINK_INCOMPATIBLE
    sec
    rts

; pipe_find — finds the pipes, once the other images are loaded.  Returns and clobbers as pipe_open.
.ifdef CONFIG_DM_IN_PLACE
.segment "LOWCODE"
.else
.segment "IMG2CODE"
.endif
pipe_find:
    lda #<rbcp_cmd_get_pipe_capability
    ldx #>rbcp_cmd_get_pipe_capability
    jsr command
    bcs @failed                 ; an older device doesn't have pipes
    lda RBCP_DATA_ADDR + RBCP_PIPE_CAP_COUNT
    sta scan_count

    ; The lowest numbered pipe in each direction, looked for from the highest
    ; so that the lowest is found last.
    lda #PIPE_NONE
    sta pipe_out
    sta pipe_in
@pipe:
    dec scan_count
    bmi @found
    lda scan_count
    sta rbcp_arg0
    lda #<get_pipe_info
    ldx #>get_pipe_info
    jsr command
    bcs @no_info
    ldx scan_count
    lda RBCP_DATA_ADDR + RBCP_PIPE_INFO_FLAGS
    lsr a                       ; RBCP_PIPE_FLAG_OUT
    bcc @not_out
    stx pipe_out
@not_out:
    lsr a                       ; RBCP_PIPE_FLAG_IN
    bcc @pipe
    stx pipe_in
    bcs @pipe                   ; always taken
@found:
    lda pipe_out
    ora pipe_in
    bmi @incompatible
    clc
    rts
@no_info:
    beq @pipe                   ; One ROM answered, so try the next pipe
@failed:
    jmp pipe_failed
@incompatible:
    lda #LINK_INCOMPATIBLE
    sec
    rts

; get_pipe_info — GET_PIPE_INFO for the pipe in rbcp_arg0, for command.
get_pipe_info:
    lda rbcp_arg0
    jmp rbcp_cmd_get_pipe_info

.assert RBCP_PIPE_FLAG_OUT = 1 .and RBCP_PIPE_FLAG_IN = 2, error, "pipe_open shifts the flags out"
.endif

; ---------------------------------------------------------------------------
.segment "IMG2CODE"
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; pipe_receive
; Reads bytes from the client.  They are at pipe_data until the next RBCP
; command.
;
; If One ROM stops answering this resets it and returns no bytes.
; Input: A = the most to read, 0 for 256
; Returns: carry clear, A = the bytes read, 0 for 256
;          Carry set if there are none
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

pipe_receive:
    sta DM_TMP
    lda dm_lost
    beq @read
    lda dm_link
    cmp #LINK_SUSPENDED
    beq @none
@read:
    ldx #RX_PAUSE
@pause:
    dex
    bne @pause
    jsr plat_pipe
    lda DM_TMP
    ldx pipe_in
    jsr rbcp_cmd_pipe_read
    bcs @lost
    ldy #DM_AT_RX
    lda RBCP_DATA_ADDR + RBCP_PIPE_READ_FLAGS
    and #RBCP_PIPE_READ_FLAG_FULL
    bne @full
    lda RBCP_DATA_ADDR + RBCP_PIPE_READ_COUNT
    beq @none
    sta DM_TMP
@full:
    jsr dm_now
    ldy #DM_AT_SESS
    jsr dm_now
    lda DM_TMP
    clc
    rts
@lost:
    jsr pipe_recover
@none:
    sec
    rts

; pipe_recover — puts One ROM back in command-response mode.  dm_lost is set while it
; doesn't answer, and plat_link is called when that changes.  In suspend mode it only sets
; dm_lost, because One ROM can have restarted with another image.  The pipes then aren't
; read again until the disk manager starts again.  Clobbers A, X, Y.
pipe_recover:
    lda dm_link
    cmp #LINK_SUSPENDED
    beq @suspended
    inc dm_resets
    bne @reset
    inc dm_resets + 1
@reset:
    lda dm_lost
    bne @recover
    inc dm_lost
    jsr plat_link               ; before the tries, which can take seconds
@recover:
    jsr plat_pipe
    jsr recover
    bcs @out
    lda #0
    sta dm_lost
    jmp plat_link
@suspended:
    lda #1
    sta dm_lost
@out:
    rts

; ---------------------------------------------------------------------------
; pipe_send
; Sends bytes to the client, four in each PIPE_WRITE.
;
; PIPE_WRITE writes all four bytes or none, so after a failure the same four are
; sent again.  The bytes are abandoned when the pipe stays full for T_STALL, or
; when One ROM stops answering.  The client then sends its request again.
; Input: DM_PTR -> bytes, DM_COUNT = how many, a multiple of 4
; Returns: carry clear, or carry set if they were abandoned
; Clobbers: A, X, Y, DM_PTR, DM_COUNT
; ---------------------------------------------------------------------------

pipe_send:
    lda DM_COUNT
    ora DM_COUNT + 1
    bne @more
    clc
    rts
@more:
    lda #0
    sta DM_TMP                  ; set once the pipe has been full
send_again:
    jsr plat_pipe

    ; A command byte is sent by reading the address that has it as the low byte.
    ; Storing the bytes in the instructions that read them, and polling here, takes
    ; about 85 cycles a byte less than rbcp_cmd_pipe_write.
    ldy #0
    .repeat RBCP_PIPE_WRITE_MAX, B
        lda (DM_PTR), y
        sta write_bytes + B * 3 + 1
        iny
    .endrepeat
    lda pipe_out
    sta write_pipe + 1
    ldx RBCP_TOKEN_LSB_ADDR
    lda CMD_PAGE + RBCP_GRP_PIPES
    lda CMD_PAGE + RBCP_CMD_PIPE_WRITE
write_bytes:
    .repeat RBCP_PIPE_WRITE_MAX
        lda CMD_PAGE
    .endrepeat
write_pipe:
    lda CMD_PAGE
    lda CMD_PAGE + RBCP_PIPE_WRITE_MAX
    ldy #0
@token:
    cpx RBCP_TOKEN_LSB_ADDR
    bne @received
    dey
    bne @token
    beq send_library            ; it wasn't received
@received:
    ldy #0
    lda #RBCP_COMPLETE
@progress:
    cmp RBCP_PROGRESS_ADDR
    beq @complete
    dey
    bne @progress
    ldx #STAGE_UNFINISHED
    bne send_failed             ; always taken
@complete:
    lda RBCP_RESPONSE_ADDR
    cmp #RBCP_STATUS_OK
    beq sent_4
    ldx #STAGE_REFUSED
    bne send_failed             ; always taken

sent_4:
    lda DM_PTR
    clc
    adc #RBCP_PIPE_WRITE_MAX
    sta DM_PTR
    bcc @count
    inc DM_PTR + 1
@count:
    lda DM_COUNT
    bne @low
    dec DM_COUNT + 1
@low:
    sec
    sbc #RBCP_PIPE_WRITE_MAX
    sta DM_COUNT
    jmp pipe_send

send_library:                   ; which sends a command up to 4 times
    ldy #RBCP_PIPE_WRITE_MAX - 1
@argument:
    lda (DM_PTR), y
    sta rbcp_arg0, y
    dey
    bpl @argument
    lda #RBCP_PIPE_WRITE_MAX
    ldx pipe_out
    jsr rbcp_cmd_pipe_write
    bcc sent_4
    ldx rbcp_zp_5
send_failed:
    cpx #STAGE_REFUSED
    bne @lost
    ldy #DM_AT_STALL
    lda DM_TMP
    bne @stalled
    inc DM_TMP
    jsr dm_now
@try:
    jmp send_again
@stalled:
    jsr dm_since
    cpx #>T_STALL
    bcc @try
    bne @abandon
    cmp #<T_STALL
    bcc @try
@abandon:
    sec
    rts
@lost:
    jsr pipe_recover
    sec
    rts
