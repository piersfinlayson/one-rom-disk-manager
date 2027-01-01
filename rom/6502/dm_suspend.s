; dm_suspend.s — suspend mode: SUSPEND, RESUME and REBOOT
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; PROTOCOL.md's Suspend mode section is the specification.
;
; In suspend mode nothing runs from the image, because another can replace it.
; The code that runs then is all in RAM, in the segments CODE and IMG2CODE.
;
; To resume, the disk manager starts again, so it resumes only with the image it
; was started from.
;
; The image is CONFIG_ROM_SIZE bytes at CONFIG_ROM_BASE_HI.  If it is 16KB, its
; second half is at $E000.  It is all 0 in the back channel.

    .include "dm_defs.s"

VAR_IMPORT dm_link
.import dm_hdr
.import dm_buf
.import set_link
.import drv_release
.ifndef CONFIG_DM_SLOTS
.import stop_all
.endif

.import plat_suspend
.import plat_pipe
.import plat_idle
.import plat_reboot

.import rbcp_reset
.import rbcp_issue_cmd
.import rbcp_cmd_slot_poke
.import rbcp_cmd_slot_poke_knock
.import rbcp_cmd_exit_cmd_resp_ack
.import rbcp_cmd_exit_cmd_resp_restore

.export req_suspend
.export req_resume
.export req_reboot
VAR_EXPORT susp_next
.export susp_act
.export susp_poll
.ifdef CONFIG_DM_IN_PLACE
    .include "screen_defs.s"
.endif
.ifdef REMOTE_suspend           ; for dm_suspend_check.s
.import in_image2
.export susp_field
.export susp_values
.export susp_match
VAR_EXPORT susp_mode
VAR_EXPORT susp_slot
VAR_EXPORT susp_offset
VAR_EXPORT susp_at
VAR_EXPORT susp_len
VAR_EXPORT susp_restore_len
.endif

    .include "dm_suspend_defs.s"

; Values of susp_next
SUSP_ENTER          = 1
SUSP_RESTART        = 2

; image_sum adds these up.
.if CONFIG_ROM_SIZE = $0800
; The back channel is the image's first bytes, and the command page is one of the rest.
IMAGE_FIRST         = (CONFIG_ROM_BASE_HI + >BCH_END + 1) * $100
IMAGE_PAGES         = >CONFIG_ROM_SIZE - >BCH_END - 1
.assert CONFIG_RBCP_BCH_START = 0 .and >BCH_END = 1, error, "The back channel is first"
.elseif CONFIG_RBCP_CMD_PAGE_REL = $20
; A 16KB image in one piece.  Its second half starts with the command page and the back channel.
IMAGE_FIRST         = (CONFIG_ROM_BASE_HI + >BCH_END) * $100
IMAGE_PAGES         = >CONFIG_ROM_SIZE - >BCH_END
.assert CONFIG_RBCP_BCH_START = $2100, error, "The back channel is after the command page"
.else
IMAGE_FIRST         = (CONFIG_ROM_BASE_HI + >(BCH_END + $FF)) * $100
.if CONFIG_ROM_SIZE < $2000
IMAGE_PAGES         = >CONFIG_ROM_SIZE - >(BCH_END + $FF)
.else
IMAGE_PAGES         = $20 - >(BCH_END + $FF)
.endif

.assert CONFIG_RBCP_CMD_PAGE_REL = 0, error, "The command page is the image's first"
.assert CONFIG_RBCP_BCH_START = $100, error, "The back channel is after the command page"
.endif

; ---------------------------------------------------------------------------
VAR_HELPER
; ---------------------------------------------------------------------------

susp_next:      .res 1          ; what to do once the response is sent, or 0
.ifdef CONFIG_DM_SLOTS
.segment "SU_BSS"               ; this code isn't always in RAM
.endif
susp_mode:      .res 1          ; CMD_RESP
susp_slot:      .res 1          ; RAM_SLOT
susp_offset:    .res 2          ; the instruction location in the image
susp_at:        .res 2          ; and its address
susp_len:       .res 1          ; its length
susp_restore_len: .res 1        ; susp_len, or 0
susp_seen:      .res 1          ; set once a resume instruction has failed

; ---------------------------------------------------------------------------
.ifdef CONFIG_DM_SLOTS
.segment "SU_BSS"
.else
.bss
.endif
; ---------------------------------------------------------------------------

.ifdef CONFIG_DM_IN_PLACE       ; until a SUSPEND, the ROM and modules have this
.export transfer_block      = susp_sum
.export module_variables    = susp_sum + 32
.export module_variables_end
.endif
susp_sum:       .res 2          ; from image_sum
susp_values:    .res 3 * SUSP_VALUE_MAX
.ifdef CONFIG_MODULE_VARIABLES_MORE
                .res CONFIG_MODULE_VARIABLES_MORE
.endif
module_variables_end:

; ---------------------------------------------------------------------------
.segment "IMG2CODE"
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; req_suspend
; Checks the request and makes the drives ready for the machine's own kernal.  All of
; it is done before the response, because the image can be replaced after it.
; Returns: A = STATUS
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

req_suspend:
.ifndef CONFIG_DM_SLOTS         ; which does it before this, because this code's variables go over the jump table
    jsr stop_all                ; before susp_check, whose variables TRANSFER uses too
.endif
    lda #<dm_buf
    sta DM_PTR
    lda #>dm_buf
    sta DM_PTR + 1
.ifdef REMOTE_suspend
    lda #REMOTE_suspend
    jsr in_image2
    tax
    bne @bad
    ldx #V_RESUME               ; neither value can be in the image, which is image 1
    jsr susp_match
    beq @bad
    ldx #V_REBOOT
    jsr susp_match
    beq @bad
.else
    jsr susp_check
    bcs @bad
.endif
    jsr drv_release
    jsr plat_suspend
    jsr susp_prepare
    lda #LINK_SUSPENDED
    jsr set_link
    lda #ST_OK
    rts
@bad:
    lda #ST_BAD_REQUEST
    rts

; ---------------------------------------------------------------------------
.segment "ROMCODE"
; ---------------------------------------------------------------------------

.ifndef REMOTE_suspend
    .include "dm_suspend_check.s"
.endif

.segment "IMG2CODE"

; susp_field — copies the field at offset Y in the payload to susp_values, X.  Returns
; carry clear, A = its length and Z set if that is 0, and Y = the offset after it.
; Otherwise carry set.
susp_field:
    tya
    clc
    adc #BF_BYTES
    jsr @inside
    bcs @out
    lda (DM_PTR), y
    bne @long
    iny
    lda (DM_PTR), y
    cmp #SUSP_VALUE_MAX + 1
    bcs @out
    sta DM_IDX
    sta DM_TMP
    iny
    iny
    iny
    adc #3                      ; the padding.  Carry is clear
    and #$FC
    sty DM_TMP + 1
    adc DM_TMP + 1
    sta DM_TMP + 1
    jsr @inside
    bcs @out
@copy:
    dec DM_TMP
    bmi @copied
    lda (DM_PTR), y
    sta susp_values, x
    iny
    inx
    bne @copy                   ; always taken
@copied:
    ldy DM_TMP + 1
    lda DM_IDX
    clc
    rts
@long:
    sec
@out:
    rts
@inside:                        ; carry clear if A isn't past the payload's end
    cmp DM_COUNT
    beq @fits
    rts
@fits:
    clc
    rts

; ---------------------------------------------------------------------------
.segment "IMG2CODE"
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; susp_prepare
; Does everything that requires this image, or One ROM in command-response mode.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

susp_prepare:
    lda #SUSP_ENTER
    sta susp_next
    lda #0
    sta susp_seen
    jsr image_sum
    sta susp_sum
    stx susp_sum + 1
    lda susp_mode
    cmp #2
    bne @out

    ; Puts back the back channel after the response header, which
    ; EXIT_CMD_RESP_RESTORE writes.
    jsr plat_pipe
    lda #RBCP_GRP_READ
    sta rbcp_zp_0
    lda #RBCP_CMD_GET_RAM_SLOT_INFO_ALL
    sta rbcp_zp_1
    lda #0
    jsr rbcp_issue_cmd
    bcs @out
    lda RBCP_DATA_ADDR + RAM_ACTIVE
    sta rbcp_arg4
    lda #0
    sta rbcp_arg0
    sta rbcp_arg3
    lda #<RBCP_DATA_ADDR
    sta DM_PTR
    lda #>RBCP_DATA_ADDR
    sta DM_PTR + 1
@byte:
    ldy #0
    lda (DM_PTR), y
    beq @next
    lda DM_PTR
    sta rbcp_arg1
    lda DM_PTR + 1
    sec
    sbc #CONFIG_ROM_BASE_HI
    sta rbcp_arg2
    jsr plat_pipe
    jsr rbcp_cmd_slot_poke
@next:
    inc DM_PTR
.if CONFIG_ROM_SIZE = $0800 .or <BCH_END <> 0
    bne @same_page
    inc DM_PTR + 1
@same_page:                     ; it ends part way through a page
    lda DM_PTR
    cmp #<BCH_END
    bne @byte
    lda DM_PTR + 1
    cmp #CONFIG_ROM_BASE_HI + >BCH_END
.else
    bne @byte
    inc DM_PTR + 1
    lda DM_PTR + 1
    cmp #>IMAGE_FIRST
.endif
    bne @byte
@out:
    rts

    .segment "IMG2CODE"

; ---------------------------------------------------------------------------
; susp_act
; Does what is in susp_next, after a response.  Returns only in suspend mode with
; the pipes in use.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

susp_act:
    lda susp_next
    ldx #0
    stx susp_next
    cmp #SUSP_ENTER
    bne restart
    lda susp_mode
    beq susp_out
    jsr plat_pipe
    lda susp_mode
    lsr a
    beq @leave
    ldx #7
    lda #0
@header:
    sta rbcp_arg0, x
    dex
    bpl @header
    lda #8
    jsr rbcp_cmd_exit_cmd_resp_restore
    jmp @poll
@leave:
    jsr rbcp_cmd_exit_cmd_resp_ack
@poll:
    jsr susp_poll
    jsr plat_idle
    jmp @poll

; ---------------------------------------------------------------------------
; susp_poll
; Reads the instruction location, and executes the instruction if it contains one.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

susp_poll:
    ldx #V_REBOOT
    jsr susp_match
    beq restart
    ldx #V_RESUME
    jsr susp_match
    beq resume
    lda #0
    sta susp_seen
susp_out:
    rts
resume:
    lda susp_seen
    bne susp_out
    inc susp_seen
    jsr image_same
    bne susp_out
    ; fall through

; ---------------------------------------------------------------------------
; restart
; Writes RESTORE and starts the machine from the image, which is this one for a
; resume.
; ---------------------------------------------------------------------------

restart:
    jsr plat_pipe
    jsr rbcp_reset
    lda #0
    sta rbcp_arg3
    sta DM_IDX
    lda susp_slot
    sta rbcp_arg4
@byte:
    ldx DM_IDX
    cpx susp_restore_len
    beq @done
    lda susp_values + V_RESTORE, x
    sta rbcp_arg0
    txa
    clc
    adc susp_offset
    sta rbcp_arg1
    lda susp_offset + 1
    adc #0
    sta rbcp_arg2
    jsr plat_pipe
    jsr rbcp_cmd_slot_poke_knock
    inc DM_IDX
    bne @byte                   ; always taken
@done:
    jmp plat_reboot

; ---------------------------------------------------------------------------
; req_resume, req_reboot
; Returns: A = STATUS
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

req_resume:
    jsr image_same
    beq req_reboot
    lda #ST_SUSPENDED
    rts
req_reboot:
    lda #SUSP_RESTART
    sta susp_next
    lda #ST_OK
    rts

; susp_match — Z set if the value at X in susp_values is at the instruction location.
; Clobbers A, X, Y, DM_PTR.
susp_match:
    lda susp_at
    sta DM_PTR
    lda susp_at + 1
    sta DM_PTR + 1
    ldy #0
@byte:
    lda (DM_PTR), y
    cmp susp_values, x
    bne @out
    inx
    iny
    cpy susp_len
    bne @byte
@out:
    rts

; image_same — Z set if image_sum's result is the one it had when the request was
; received.  Clobbers A, X, Y.
image_same:
    jsr image_sum
    cmp susp_sum
    bne @out
    cpx susp_sum + 1
@out:
    rts

; image_sum — the sum of the image's first 8K after the back channel, less the
; instruction location.  Returns A = low byte, X = high byte.  Clobbers Y.
image_sum:
    lda #>IMAGE_FIRST
    sta DM_PTR + 1
    lda #0
    sta DM_PTR
    sta DM_TMP
    sta DM_TMP + 1
    ldx #IMAGE_PAGES
    tay
.if CONFIG_ROM_SIZE = $0800
@page:
    lda DM_PTR + 1
    cmp #CONFIG_RBCP_CMD_PAGE
    beq @next_page
.endif
@byte:
    lda (DM_PTR), y
    clc
    adc DM_TMP
    sta DM_TMP
    bcc @no_carry
    inc DM_TMP + 1
@no_carry:
    iny
    bne @byte
.if CONFIG_ROM_SIZE = $0800
@next_page:
    inc DM_PTR + 1
    dex
    bne @page
    lda susp_at + 1
    cmp #>IMAGE_FIRST
    bcc @done
.else
    inc DM_PTR + 1
    dex
    bne @byte
.endif

.if CONFIG_ROM_SIZE > $2000 .and CONFIG_RBCP_CMD_PAGE_REL = 0
    lda susp_offset + 1
    cmp #$20
    bcs @done
.endif
    lda susp_at
    sta DM_PTR
    lda susp_at + 1
    sta DM_PTR + 1
@less:                          ; Y is 0
    lda DM_TMP
    sec
    sbc (DM_PTR), y
    sta DM_TMP
    bcs @no_borrow
    dec DM_TMP + 1
@no_borrow:
    iny
    cpy susp_len
    bne @less
@done:
    lda DM_TMP
    ldx DM_TMP + 1
    rts
