; serve.s — the first thing done once every image is loaded
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

    .include "dm_defs.s"
    .include "drv_defs.s"
    .include "plat_defs.s"

.import command
.import open_session
.import retry_wait
.import set_link
.import plat_link
.import display_start
.import display_link
.import pipe_out
.import pipe_in
.import serve
.import dm_buf
.import dm_buf_size
.import dm_max_data
.import dm_payload
.import dm_data
.import status_payload
.import status_data
.import api_start
.import big_screen
.import small_screen

.export serve_first
.export scr_init
.export scr_begin
.export scr_step
.export scr_at
.export scr_put
.export scr_state
.export scr_space
.export scr_machine
.export screen_block

PIPE_NONE       = $FF
JMP_OPCODE      = $4C

; ---------------------------------------------------------------------------
.bss
; ---------------------------------------------------------------------------

scan_count:     .res 1

; A JMP to each of the routines that draw the screen, which are ../screen.s's or small.s's
vectors:
scr_init:       .res 3
scr_begin:      .res 3
scr_step:       .res 3
scr_at:         .res 3
scr_put:        .res 3
scr_state:      .res 3
scr_space:      .res 3
scr_machine:    .res 3
screen_block:   .res 3
VECTORS         = * - vectors

; ---------------------------------------------------------------------------
.segment "S2_CODE"
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; serve_first
; Starts the screens, checks One ROM's RBCP version and finds the lowest numbered pipe in each
; direction, looked for from the highest so that the lowest is found last.
; ---------------------------------------------------------------------------

serve_first:
    ; A language card's RAM is in place of the ROMs when it is on, and image 1's mark isn't there.
    lda RAM_ON
    ldx #MARK_LENGTH - 1
@mark:
    lda IMAGE_MARK, x
    cmp mark, x
    bne @more_ram
    dex
    bpl @mark
    bmi @buffer                 ; always taken
@more_ram:
    inc ZP_MORE_RAM
@buffer:
    lda ROM_ON

    ldx ZP_RAM
    sec
    lda #0
    sbc #<dm_buf
    sta dm_buf_size
    lda buffer_ends, x
    sbc #>dm_buf
    sta dm_buf_size + 1
    lda #<dm_buf                ; a request and its sectors are in the same buffer
    sta status_payload
    sta status_data
    lda #>dm_buf
    sta dm_payload
    sta dm_data
    cpx #RAM_16
    beq @no_modules
    jsr api_start
@no_modules:
    ldx ZP_RAM
    lda sectors, x
    sta dm_max_data + 1

    lda #<big_screen
    ldy #>big_screen
    cpx #0
    beq @screen
    lda #<small_screen
    ldy #>small_screen
@screen:
    sta DM_PTR
    sty DM_PTR + 1
    ldx #0
    ldy #0
@vector:
    lda #JMP_OPCODE
    sta vectors, x
    lda (DM_PTR), y
    sta vectors + 1, x
    iny
    lda (DM_PTR), y
    sta vectors + 2, x
    iny
    inx
    inx
    inx
    cpx #VECTORS
    bne @vector
    lda #<display_link
    sta plat_link + 1
    lda #>display_link
    sta plat_link + 2
    jsr display_start

check_device:
    ldx #RBCP_CMD_GET_PROTOCOL_VERSION
    ldy #RBCP_GRP_READ
    lda #0
    jsr command
    bcs @failed
    ldx #2                      ; major and minor have to be the same, and patch at least it
@version:
    lda RBCP_DATA_ADDR, x
    cmp version, x
    beq @next
    cpx #2
    bcc @incompatible
    cmp version, x
    bcc @incompatible
@next:
    dex
    bpl @version

    lda #PIPE_NONE
    sta pipe_out
    sta pipe_in
    ldx #RBCP_CMD_GET_PIPE_CAPABILITY
    ldy #RBCP_GRP_PIPES
    lda #0
    jsr command
    bcs @failed                 ; an older device doesn't have pipes, so this fails
    lda RBCP_DATA_ADDR + RBCP_PIPE_CAP_COUNT
    sta scan_count
@pipe:
    dec scan_count
    bmi @found
    lda scan_count
    sta rbcp_arg0
    ldx #RBCP_CMD_GET_PIPE_INFO
    ldy #RBCP_GRP_PIPES
    lda #1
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
    jmp serve
@no_info:
    beq @pipe                   ; the command failed
@failed:
    beq @incompatible
    lda #LINK_NO_DEVICE         ; it stopped answering
    .byte $2C                   ; BIT, over the next instruction
@incompatible:
    lda #LINK_INCOMPATIBLE
@retry:
    jsr set_link
    jsr retry_wait
    jsr open_session
    bcs @retry
    jmp check_device

.assert RBCP_PIPE_FLAG_OUT = 1 .and RBCP_PIPE_FLAG_IN = 2, error, "check_device shifts the flags out"

; ---------------------------------------------------------------------------
.segment "S2_DATA"
; ---------------------------------------------------------------------------

version:
    .byte RBCP_SUPPORTED_PROTOCOL_MAJOR, RBCP_SUPPORTED_PROTOCOL_MINOR, RBCP_SUPPORTED_PROTOCOL_PATCH
buffer_ends:                    ; by ZP_RAM
    .byte CONFIG_A2_BUFFER_ENDS
sectors:
    .byte CONFIG_A2_SECTORS
mark:
    .byte "ORDM"
MARK_LENGTH     = * - mark
