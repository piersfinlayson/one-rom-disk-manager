; dm_proto.s — the main loop, the session and its requests
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

    .include "dm_defs.s"
    .include "dm_module_defs.s"

.import crc_start
.import pipe_open
.import pipe_find
.import image2_load
.import dm_now
.import dm_since
.import frame_receive
.import frame_skip
.import frame_respond
.import frame_resend
.import frame_bad
.ifndef CONFIG_DM_IN_PLACE
.import frame_notify
.endif

.import dm_hdr
.import dm_ntf
VAR_IMPORT dm_len
VAR_IMPORT dm_max_data
VAR_IMPORT dm_kept
.import dm_buf
.ifdef CONFIG_DM_DATA
VAR_IMPORT dm_payload
VAR_IMPORT dm_received
.endif

.import run_command
.import screen_update
.import req_module_info
.import req_module_write
.import req_module_start
.import req_module_list

.ifdef CONFIG_DM_IN_PLACE
    .include "screen_defs.s"
.else
.import plat_machine
.endif
.import in_image2
.import plat_idle
.import plat_link
.import plat_serve
.import drv_requests

.ifdef CONFIG_DM_SLOTS
.import suspend_request
req_suspend     = suspend_request
.else
.import req_suspend
.endif
.import req_resume
.import req_reboot
VAR_IMPORT susp_next
.import susp_act
.import susp_poll

.ifdef CONFIG_DM_SLOTS
.export serve
.import set_link
.else
.export dm_run
.export set_link
.endif
.export dm_idle
.export dm_clear
.export dm_requests
VAR_EXPORT dm_failed
.export dm_progress_begin
.export dm_progress
.export request_clear

.ifdef CONFIG_DM_SLOTS
.import dm_link
.else
VAR_EXPORT dm_link
.endif
VAR_EXPORT dm_done
.export progress_total

; ---------------------------------------------------------------------------
VAR_SESSION
; ---------------------------------------------------------------------------

.ifndef CONFIG_DM_SLOTS
dm_link:        .res 1
.endif
dm_done:        .res 1          ; sectors completed
dm_failed:      .res 2          ; requests that ended with a STATUS other than OK
                                ; and SUSPENDED

; ---------------------------------------------------------------------------
.bss
; ---------------------------------------------------------------------------

progress_on:    .res 1          ; set while the request sends PROGRESS
progress_total: .res 1

.ifndef CONFIG_DM_SLOTS
; ---------------------------------------------------------------------------
.code
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; dm_run
; Opens the RBCP session, loads image 2's code and jumps to it.  Tries again until a
; device answers.  Stops if there is no image 2.
; ---------------------------------------------------------------------------

dm_run:
    jsr crc_start
    lda #0
    sta dm_kept
    sta progress_on
    lda #LINK_OPENING
@open:
    jsr set_link
    jsr pipe_open
    bcs @failed
    jsr image2_load
    bcs @failed
    jsr pipe_find
    bcs @failed
    jmp serve
@failed:
    jsr set_link
    lda dm_link
    cmp #LINK_NO_IMAGE2
@stop:
    beq @stop
.ifdef CONFIG_DM_WAIT_LOOP      ; its clock is in another image, and nothing is drawn yet
    lda #4                      ; 1.3 seconds
    ldx #0
    ldy #0
@wait:
    iny
    bne @wait
    inx
    bne @wait
    sec
    sbc #1
    bne @wait
.else
    ldy #DM_AT_STALL
    jsr dm_now
@wait:
    jsr plat_idle
    ldy #DM_AT_STALL
    jsr dm_since
    cpx #>T_RETRY
    bcc @wait
    bne @retry
    cmp #<T_RETRY
    bcc @wait
@retry:
.endif
    lda dm_link                 ; keeps the error displayed
    jmp @open
.endif

; ---------------------------------------------------------------------------
.segment DM_ENTRY_CODE
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; dm_progress
; Sends PROGRESS if T_PROGRESS has passed since the last one.  dm_done is the
; sectors completed.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

dm_progress:
    lda progress_on
    beq progress_out
    ldy #DM_AT_PROG
    jsr dm_since
    cpx #>T_PROGRESS
    bcc progress_out
    bne @send
    cmp #<T_PROGRESS
    bcc progress_out
@send:
.ifdef CONFIG_DM_IN_PLACE
    lda #REMOTE_progress_send
    jmp in_image2
.else
    ; fall through to progress_send
    .include "dm_progress_send.s"
.endif
progress_out:
    rts

.ifndef CONFIG_DM_SLOTS
.segment DM_START_CODE

; set_link — A = the new dm_link.
set_link:
    sta dm_link
    jmp plat_link
.endif

; ---------------------------------------------------------------------------
.segment "IMG2CODE"
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; serve
; Handles requests until the machine stops.
; ---------------------------------------------------------------------------

serve:
    jsr plat_serve
    lda #LINK_CLOSED
    jsr set_link
@request:
    jsr frame_receive
    cmp #FRAME_RETRANSMITTED
    beq @again
    bcs @bad
    jsr execute
    jsr respond
    lda susp_next
    beq @request
    jsr susp_act
    jmp @request
@again:
    jsr frame_resend
    jmp @request

@bad:
    cmp #FRAME_TOO_LONG
    bne @payload
    jsr find_request            ; UNKNOWN_COMMAND and NO_SESSION come first
    bcs @refuse
    lda #ST_BAD_REQUEST
@refuse:
    jsr request_clear
    jsr frame_respond
    jsr frame_skip
    jmp @request
@payload:
    jsr frame_bad
    jmp @request

; ---------------------------------------------------------------------------
; respond
; Sends a response.  Opening or closing a session also discards the kept
; response, so a new client's first request is never treated as a
; retransmission.
; Input: A = STATUS
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

respond:
    pha
    jsr frame_respond
    pla
    bne @out
    lda dm_hdr + F_TYPE
    cmp #REQ_HELLO
    beq @unkeep
    cmp #REQ_BYE
    bne @out
@unkeep:
    lda #0
    sta dm_kept
@out:
    rts

; ---------------------------------------------------------------------------
; execute
; Executes the request in dm_hdr and dm_buf.  In a session a module can do one that isn't in the tables here.
; Returns: A = STATUS, dm_len = the response payload's length, the payload in
;          dm_buf
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

execute:
    ldy #DM_AT_CMD
    jsr dm_now
    ldy #DM_AT_PROG
    jsr dm_now
    jsr find_request
    bcs @not_found
    jsr request_clear
    jsr @call
    jmp @done
@not_found:
    cmp #ST_UNKNOWN_COMMAND     ; a module can have it, in a session
    bne @count
    ldx dm_link
    cpx #LINK_OPEN
    bne @unknown
    jsr run_command
    cmp #ST_UNKNOWN_COMMAND
    bne @done
@unknown:
    jsr request_clear
@done:
    ldx #0
    stx progress_on
@count:
    cmp #ST_OK
    beq @out
    cmp #ST_SUSPENDED
    beq @out
    inc dm_failed
    bne @out
    inc dm_failed + 1
@out:
    rts
@call:
    lda DM_TMP + 2
    pha
    lda DM_TMP + 1
    pha
    rts                         ; to the handler

.segment "IMG2CODE"

; request_clear — sets the response's payload length to 0.  Clobbers X.
request_clear:
.ifdef CONFIG_DM_DATA
    ldx #>dm_buf
    stx dm_payload
.endif
    ldx #0
    stx dm_len
    stx dm_len + 1
    rts

; ---------------------------------------------------------------------------
; find_request
; Finds the handler for the request in dm_hdr and checks the session and the
; length.
; Returns: carry clear and DM_TMP + 1 = the handler's address - 1
;          Otherwise carry set, A = STATUS and dm_len = 0
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

find_request:
    lda #<dm_requests
    ldx #>dm_requests
    jsr search
    bcc @found
    lda #<drv_requests
    ldx #>drv_requests
    jsr search
    bcc @found
    lda #ST_UNKNOWN_COMMAND
    bne @fail                   ; always taken
@found:
    ldx dm_link
    lda dm_hdr + F_TYPE
    cmp #REQ_BYE
    beq @session
    cpx #LINK_SUSPENDED
    beq @suspended
    cmp #REQ_HELLO
    beq @session
    cpx #LINK_OPEN
    bne @no_session
    ldx #ST_NOT_SUSPENDED
    cmp #REQ_RESUME
    beq @status
    cmp #REQ_REBOOT
    bne @session
@status:
    txa
    bne @fail                   ; always taken
@suspended:
    ldx #ST_SUSPENDED
    cmp #REQ_HELLO
    beq @status
    cmp #REQ_RESUME
    beq @session
    cmp #REQ_REBOOT
    beq @session
@no_session:
    lda #ST_NO_SESSION
    bne @fail                   ; always taken
@session:
    iny
    lda dm_hdr + F_LEN
    bne @long_enough            ; the shortest lengths are all under 256
    lda dm_hdr + F_LEN + 1
    cmp (DM_PTR), y
    lda #ST_BAD_REQUEST
    bcc @fail
@long_enough:
    iny
    lda (DM_PTR), y
    sta DM_TMP + 1
    iny
    lda (DM_PTR), y
    sta DM_TMP + 2
    clc
    rts
@fail:
    cmp #ST_UNKNOWN_COMMAND     ; run_command requires its length
    beq @unknown
    jsr request_clear
@unknown:
    sec
    rts

; search — looks for the request's type in the table at A/X.  Returns carry
; clear and (DM_PTR), Y at its entry.  Otherwise carry set.
search:
    sta DM_PTR
    stx DM_PTR + 1
    ldy #0
@entry:
    lda (DM_PTR), y
    beq @none
    cmp dm_hdr + F_TYPE
    beq @found
    iny
    iny
    iny
    iny
    bne @entry                  ; always taken
@none:
    sec
    rts
@found:
    clc
    rts

; ---------------------------------------------------------------------------
; dm_idle
; Called while there is no part of a request to handle.  Closes the session if
; no byte has arrived for T_SESSION.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

dm_idle:
    lda dm_link
    cmp #LINK_SUSPENDED
    bne @running
    jsr susp_poll
    jmp plat_idle
@running:
    jmp idle_served

.segment "IMG2CODE"

idle_served:
    cmp #LINK_OPEN
    bne @idle
    ldy #DM_AT_SESS
    jsr dm_since
    cpx #>T_SESSION
    bcc @idle
    bne @close
    cmp #<T_SESSION
    bcc @idle
@close:
    lda #0
    sta dm_kept
    lda #LINK_CLOSED
    jsr set_link
@idle:
    jsr plat_idle
    jmp screen_update

.segment "IMG2CODE"

; ---------------------------------------------------------------------------
; dm_progress_begin
; The request being handled sends PROGRESS while it runs.  A screen's UPDATE doesn't.
; Input: A = its sectors, or 0 if it isn't counted in sectors
; Clobbers: A
; ---------------------------------------------------------------------------

dm_progress_begin:
    sta progress_total
    lda #0
    sta dm_done
    lda dm_hdr + F_TYPE
    eor #TYPE_NONE
    sta progress_on
    rts

.ifndef CONFIG_DM_IN_PLACE
    .include "dm_elapsed.s"
.ifndef CONFIG_DM_SLOTS
    .include "dm_run_start.s"
.export run_start
.endif
VAR_IMPORT run_block
.import transfer_block
VAR_IMPORT failed_drive
.export dm_elapsed
.endif

; ---------------------------------------------------------------------------
; dm_clear
; Sets bytes of dm_buf to 0, and dm_len's low byte to how many.
; Input: X = how many, 0 for 256
; Clobbers: A, X
; ---------------------------------------------------------------------------

dm_clear:
    stx dm_len
    lda #0
@byte:
    dex
    sta dm_buf, x
    bne @byte                   ; from the dex, which sta doesn't change
    rts

; ---------------------------------------------------------------------------
; The session's requests
; ---------------------------------------------------------------------------

    .segment DM_SERVED_CODE

req_hello:
.ifdef REMOTE_hello
    lda #REMOTE_hello
    jsr in_image2
.else
    jsr hello_response
.endif
    tax
    beq @open
    rts
@open:
    lda #LINK_OPEN
    jmp link_ok

.ifndef REMOTE_hello
    .include "dm_hello.s"
.endif

    .segment "IMG2CODE"

req_bye:
    lda dm_link
    cmp #LINK_SUSPENDED
    beq req_nop
    lda #LINK_CLOSED
link_ok:
    jsr set_link
req_nop:
    lda #ST_OK
    rts

; GET_CAPABILITIES is in image 2 on a machine that runs code in place.  Its plat.s has
; req_get_caps, which calls it.
.ifdef REMOTE_caps
.import req_get_caps
.else
    .include "dm_caps.s"
.import get_header
.import module_groups
.export dm_set_commands = set_commands
.endif

; ---------------------------------------------------------------------------
.segment "IMG2DATA"
; ---------------------------------------------------------------------------

; Suspend mode uses these.

; Each entry is a request's type, its shortest payload, and its handler's
; address less 1.  A type of 0 ends the table.
.macro DM_REQUEST type, length, handler
    .byte type, length
    .word handler - 1
.endmacro

dm_requests:
    DM_REQUEST REQ_HELLO,    4,  req_hello
    DM_REQUEST REQ_NOP,      0,  req_nop
    DM_REQUEST REQ_BYE,      44, req_bye
    DM_REQUEST REQ_GET_CAPS, 0,  req_get_caps
    DM_REQUEST REQ_SUSPEND,  20, req_suspend
    DM_REQUEST REQ_RESUME,   0,  req_resume
    DM_REQUEST REQ_REBOOT,   0,  req_reboot
.ifdef CONFIG_DM_SLOTS          ; api_start puts the type there once the module API is loaded
.export module_requests
module_requests:
    DM_REQUEST 0,                8,         req_module_write
.else
    DM_REQUEST REQ_MODULE_WRITE, 8,         req_module_write
.endif
    DM_REQUEST REQ_MODULE_START, LEN_START, req_module_start
    DM_REQUEST REQ_MODULE_LIST,  4,         req_module_list
    DM_REQUEST REQ_MODULE_INFO,  0,         req_module_info
    .byte 0

.export bit_masks
bit_masks:
    .byte $01, $02, $04, $08, $10, $20, $40, $80
