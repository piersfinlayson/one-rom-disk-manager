; dm_module.s — the jump tables, and the ROM's calls to modules
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; A module is code that the client sends.  It is in a RAM slot of One ROM, and runs from this
; machine's RAM, or from the slot if there isn't enough.  It calls the routines here through the
; tables, whose addresses the client reads with MODULE_INFO.  This calls the module through the tables
; in its header.  dm_module_defs.s lists what a machine defines.
;
; This has to be the first file that is linked, because the image's start-up code jumps to its first
; byte.
;
; CONFIG_DM_NO_DOS is for a machine whose drives don't have a DOS.

    .include "dm_defs.s"
    .include "dm_module_defs.s"
    .include "screen_defs.s"
    .include "drv_defs.s"
.ifndef CONFIG_DM_IN_PLACE      ; its screen_defs.s includes this
    .include "plat_defs.s"
.endif

.import dm_buf
.import dm_hdr
.import dm_now
.import dm_progress_begin
.ifndef CONFIG_DM_IN_PLACE
.import run_start
.endif
.import request_clear
.ifdef CONFIG_DM_DATA
VAR_IMPORT dm_payload
VAR_IMPORT dm_received
.endif
.import plat_ticks
.import plat_activity
.import poll
.import bit_masks
VAR_IMPORT dm_link
VAR_IMPORT dm_len
VAR_IMPORT dm_data
VAR_IMPORT dm_buf_size
VAR_IMPORT run_block
VAR_IMPORT failed_drive
VAR_IMPORT drv_activity

.import find
.import identify
.import transfer
.import drive_command
.import sector_result
.import drive_failed
.import finish

.import wait_for
.import wait_start
.ifndef CONFIG_DM_NO_DOS
VAR_IMPORT wait_left
.endif
.ifndef CONFIG_DM_NO_DOS
.ifndef CONFIG_DM_NEVER_BUSY
.import plat_busy
.endif
.import bus_listen
.import bus_unlisten
.import bus_talk
.import bus_untalk
.import bus_send
.import bus_recv
.import bus_status
    .include "bus_defs.s"
.endif

.ifdef CONFIG_DM_IN_PLACE       ; the loader, scr_which and key_pressed are in image 2
scr_which       = SCR_WHICH_AT
key_pressed     = KEY_PRESSED_AT
scr_colour      = SCR_COLOUR_AT
.else
.import module_write
.import module_list
.import module_check
.import module_copy
.import module_part
.import module_start_failed
.ifdef CONFIG_MODULE_SLOT_PAGE
.import module_own
.import module_writing
.endif
.importzp scr_which
.importzp key_pressed
.importzp scr_colour
.importzp drawing
.import scr_at
.import scr_put
.endif
.import in_image2
.ifdef CONFIG_MODULE_SLOT_PAGE
.import serve_module
.import serve_slot
.endif

.import transfer_block
.ifdef CONFIG_DM_IN_PLACE
act_on          = ACT_ON_AT
.else
.importzp act_on
.endif
.ifdef CONFIG_DM_SLOTS
.export api_job             = job
.export api_show_part       = show_part
.export api_part_drive      = part_drive
.else
.export job
.export show_part
.export part_drive
.endif
.export tables
.export tables_end
.ifdef CONFIG_DM_SLOTS          ; what calls these can be loaded without this file
.export api_ask_drives      = ask_drives
.export api_call_own        = call_own
.export api_screen_place    = screen_place
.export api_screen_update   = screen_update
.export api_run_command     = run_command
.export api_stop_all        = stop_all
.export api_variables       = module_page
.export api_variables_end
.else
.export ask_drives
.export call_own
.export screen_place
.export screen_update
.export run_command
.export stop_all
.endif
.export req_module_write
.export req_module_start
.export req_module_list

.export module_page
.export module_slot
.export module_groups
.export module_screens
.export module_failed
.export module_out
.export module_place
.export module_new
.export act_text
.ifdef CONFIG_MODULE_SLOT_PAGE
.export call_slot               ; for vic20/tools/slotcode.py
.endif

; LOADER — calls a routine of the loader.  Returns A, and Z set if it is 0.  Clobbers X, Y
.macro LOADER routine
.if .defined(.ident(.concat("REMOTE_", .string(routine))))
    lda #.ident(.concat("REMOTE_", .string(routine)))
    jsr in_image2
    tax
.else
    jsr .ident(.concat("module_", .string(routine)))
.endif
.endmacro

; LOADER_LAST — LOADER as the last instruction of a request's handler.  Returns A
.macro LOADER_LAST routine
.if .defined(.ident(.concat("REMOTE_", .string(routine))))
    lda #.ident(.concat("REMOTE_", .string(routine)))
    jmp in_image2
.else
    jmp .ident(.concat("module_", .string(routine)))
.endif
.endmacro

; REMOTE — calls a routine that is in image 2 on a machine that runs code in place.  Clobbers A, X, Y
.macro REMOTE routine
.if .defined(.ident(.concat("REMOTE_", .string(routine))))
    lda #.ident(.concat("REMOTE_", .string(routine)))
    jsr in_image2
.else
    jsr routine
.endif
.endmacro

; Seconds for the bus
STOP_LIMIT          = 3
SUSPEND_LIMIT       = 6         ; the client waits 10 for SUSPEND's response

; ---------------------------------------------------------------------------
MODULE_VARIABLES                ; which are 0 at the start
; ---------------------------------------------------------------------------

; A module in each place.  One that isn't loaded has 0 in all of these.
module_page:    .res MODULES    ; the page it runs at
module_slot:    .res MODULES    ; the slot it runs from, or 0 for this machine's RAM
module_groups:  .res MODULES    ; H_GROUPS
module_screens: .res MODULES
module_failed:  .res NUMBERS_FAILED / 8 ; LIST_FAILED

; ---------------------------------------------------------------------------
MODULE_VARIABLES_2
; ---------------------------------------------------------------------------

module_out:     .res 1          ; bit n is set to remove module n
module_place:   .res 1          ; of the module that is being loaded
module_new:     .res 1          ; and its number
act_text:       .res 2          ; BEGIN's text
call_group:     .res 1
call_argument:  .res 1
call_result:    .res 1
.ifdef CONFIG_DM_SLOTS
api_variables_end:
.endif

; ---------------------------------------------------------------------------
MODULE_TABLE
; ---------------------------------------------------------------------------

.ifndef CONFIG_DM_SLOTS
    jmp MODULE_START_AT         ; the image's start-up code jumps to the first byte
.import MODULE_START_AT
.endif

.ifdef MODULE_TABLES_LATE        ; the image's start-up code doesn't use them
    MODULE_EVENTS
.endif
.export table_base
.export table_drive
.export table_screen
.export table_command
tables:
table_base:
    jmp api_poll                ; 0   POLL
    jmp clock                   ; 1   CLOCK
    jmp part                    ; 2   PART
table_drive:
    jmp find                    ; 0   FIND
    jmp identify                ; 1   IDENTIFY
    jmp transfer                ; 2   TRANSFER
    jmp drive_command           ; 3   DRIVE_COMMAND
    jmp sector_result           ; 4   SECTOR_RESULT
table_screen:
    jmp screen_at               ; 0   AT
.ifdef CONFIG_DM_IN_PLACE
    jmp screen_put              ; 1   PUT
.elseif .defined(CONFIG_SCREEN_PUT)
    jmp screen_put
.import screen_put
.else
    jmp scr_put
.endif
    jmp screen_block            ; 2   BLOCK
.import screen_block
table_command:
    jmp begin_command_text      ; 0   BEGIN
.ifdef CONFIG_DM_NO_DOS
.export table_card
.import card_call
table_card:
    jmp card_call               ; 0   CALL
.endif
.ifndef CONFIG_DM_NO_DOS
.export table_bus
table_bus:
    jmp api_listen              ; 0   LISTEN
    jmp api_send                ; 1   SEND
    jmp api_unlisten            ; 2   UNLISTEN
    jmp api_talk                ; 3   TALK
    jmp api_receive             ; 4   RECEIVE
    jmp api_untalk              ; 5   UNTALK
.endif
tables_end:

; ---------------------------------------------------------------------------
MODULE_REQUESTS
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; req_module_write — writes pages of a module to a RAM slot.
; req_module_list — what is loaded.
; req_module_start — removes the modules in a new one's place, copies it, checks it and
; starts it.
; Return: as a request's handler
; ---------------------------------------------------------------------------

req_module_write:
.ifdef CONFIG_MODULE_SLOT_PAGE
    LOADER writing              ; one that runs from the slot is stopped first
    bne start_out
    jsr stop_modules
.endif
.ifndef CONFIG_DM_NO_DOS
    PLAT_BUSY
.endif
    LOADER_LAST write

req_module_list:
    LOADER_LAST list

req_module_start:
.ifndef CONFIG_DM_NO_DOS
    PLAT_BUSY
.endif
    LOADER check
    bne start_out
    jsr stop_modules
    lda dm_buf + S_PART + P_PAGES       ; without pages it only removes modules.  0 is ST_OK
    beq start_out
    LOADER copy
    bne start_out
.ifdef CONFIG_MODULE_SLOT_PAGE
    LOADER own
    bne @remove
.endif
    jsr wait_start
    lda #BASE_START             ; module_copy has set api_a
    ldy module_place
    jsr call_base
    tax
    beq started
    pha
    LOADER start_failed
    pla
@remove:
    pha
    ldy module_place
    jsr remove
    pla
start_out:
    rts
started:                        ; Drives can be displayed already
    jsr show_part
    lda #ST_OK
    rts

; ---------------------------------------------------------------------------
; stop_all, stop_modules
; Call STOP in every module, or in each with a bit in module_out, and remove it.  They have STOP_LIMIT
; for the bus together.  stop_all is for SUSPEND, and its limit is for drv_release too.
; Clobber: A, X, Y
; ---------------------------------------------------------------------------

stop_all:
    lda #$FF
    sta module_out
    lda #SUSPEND_LIMIT
    .byte $2C                   ; bit, which skips the next instruction
stop_modules:
    lda #STOP_LIMIT
    jsr wait_for
    ldy #MODULES - 1
@module:
    lda module_page, y
    beq @next
    lda bit_masks, y
    and module_out
    beq @next
    tya
    pha
.if .not (.defined(CONFIG_DM_NO_DOS) .or .defined(CONFIG_DM_NEVER_BUSY))
    PLAT_BUSY
    pla
    pha
    tay
.endif
    lda #BASE_STOP
    jsr call_base
    pla
    tay
    jsr remove
@next:
    dey
    bpl @module
    rts

; call_base — routine A of module Y's BASE.  Returns A = STATUS.
call_base:
    sta call_routine
    ldx #GROUP_BASE
    jmp call_group_x

; ---------------------------------------------------------------------------
; run_command
; Has a module execute a request that isn't the ROM's.
; Returns: A = STATUS, or ST_UNKNOWN_COMMAND if none does
; Clobbers: X, Y
; ---------------------------------------------------------------------------

run_command:
    REMOTE run_start
    lda #10
    jsr wait_for
    lda dm_hdr + F_TYPE
    ldx #GROUP_COMMAND
    jsr call_first
    bcc @done
    cmp #ST_DRIVE_ERROR
    bcc @status
    pha
    jsr request_clear
    pla
    ldx #0
    jsr drive_failed
    jmp finish
@done:
    lda dm_buf_size + 1         ; a response that is longer than the room is cut
    cmp dm_len + 1
    bcs @fits
    sta dm_len + 1
@fits:
    lda #ST_OK
@status:
    jmp finish

; ---------------------------------------------------------------------------
; screen_update
; Has the module of the screen that is selected draw what has changed.  Before that it gets SHOW once the
; screen is empty, and KEY after Return.  While no session is open UPDATE can use drives, for a second.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

screen_update:
    lda #0                      ; nothing runs now
    sta running
.ifndef CONFIG_DM_IN_PLACE
    lda drawing                 ; it isn't empty yet
    bne @out
.endif
    lda scr_which
    cmp #SCR_COUNT
    lda key_pressed
    bcs @module
    cmp #KEY_RETURN_CODE        ; which the ROM's own screens don't use
    bne @out
    lda #0
    sta key_pressed
@out:
    rts
@module:
    beq @update
    cmp #KEY_SPACE_CODE
    beq @out                    ; it's about to be another screen
    sta api_a
    ldx #0
    stx key_pressed
    stx api_y                   ; SHOW's first row
    ldx #SCREEN_KEY
    cmp #KEY_SHOW
    bne @event
    lda #ROWS_MODULE
    sta api_a
    MODULE_COLUMNS
    sta api_x
    ldx #SCREEN_SHOW
@event:
    txa
    ldx scr_which
    jsr screen_call
@update:
    lda #TYPE_NONE              ; PROGRESS isn't sent, and the bus has less time
    sta dm_hdr + F_TYPE
.ifndef CONFIG_DM_NO_DOS
    ldy #DM_AT_CMD              ; idle_over measures from this
    jsr dm_now
.endif
    lda #1
    jsr wait_for
    lda #<dm_buf
    sta api_a
.ifdef CONFIG_DM_DATA
    lda dm_data
.else
    lda #>dm_buf
.endif
    sta api_x
    ldy dm_buf_size + 1
    lda dm_link
    cmp #LINK_OPEN
    bne @size
    ldy #0
@size:
    sty api_y
    lda #SCREEN_UPDATE
    ldx scr_which
    jsr screen_call
    lda drv_activity
    beq @idle
    jmp finish
@idle:
    rts

; ---------------------------------------------------------------------------
; screen_call
; Calls routine A of the module that has screen X, counted from the ROM's first.
; Input: api_a, api_x, api_y
; Returns: carry set if none has it
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

screen_call:
    sta call_routine
    jsr screen_place
    bcs @out
    sta call_argument
    lda #GROUP_SCREEN
    sta call_group
    jsr call_module
    clc
@out:
    rts

; screen_place — Y = the module that has screen X, and A = its number there, from 0.  Carry set if none has.
screen_place:
    txa
    sec
    sbc #SCR_COUNT
    bcc @none
    ldy #MODULES - 1
@module:
    cmp module_screens, y
    bcc @there
    sbc module_screens, y
    dey
    bpl @module
@none:
    sec
@there:
    rts

; ---------------------------------------------------------------------------
MODULE_EVENTS
; ---------------------------------------------------------------------------

; remove — takes module Y out of its place.  From its screen the next is Home.  Drives is drawn again, because
; the module can have a part of it.  Keeps Y.
remove:
    ldx #$FF                    ; the one before Home
    lda scr_which
    cmp #SCR_COUNT
    bcs @again
    cmp #SCR_DRIVES
    bne @remove
    inx                         ; SCR_HOME, the one before Drives
.assert SCR_HOME = 0 .and SCR_DRIVES = 1, error, "remove has the screen before Drives"
@again:
    stx scr_which
    lda #KEY_SPACE_CODE
    sta key_pressed
@remove:
    lda #0
    sta module_page, y
    sta module_slot, y
    sta module_groups, y
    sta module_screens, y
    rts

; ---------------------------------------------------------------------------
; ask_drives
; Calls DRIVE routine A of each module, for a drive that the ROM found.  For TRANSFER and
; DRIVE_COMMAND only until one does it.  For IDENTIFY it sets I_CONTROLLED once one controls the drive.
; Input: api_a and api_x = the block, api_y = the handle
; Returns: carry clear, or carry set and A = STATUS, ST_UNSUPPORTED if none did it.  api_a, api_x and
;          api_y are as they were
; Clobbers: X, Y
;
; call_own — the same for a module's own drive, in only that module.
; ---------------------------------------------------------------------------

ask_drives:
    ldy #MODULES - 1
@module:
    jsr call_drive
    ldx call_routine
    cpx #DRIVE_TRANSFER
    bcs @one
    cpx #DRIVE_LIST             ; which each module gets
    beq @next
    tax
    bne @next                   ; this module doesn't control it
    ldy #I_CONTROLLED
    lda #1
    sta (api_a), y
    bne @next                   ; always taken
@one:
    cmp #ST_UNSUPPORTED
    bne call_status
@next:
    lda call_routine
    ldy call_place
    dey
    bpl @module
    lda #ST_UNSUPPORTED
    bne call_status             ; always taken

call_own:
    pha
    lda api_y
    lsr a
    lsr a
    lsr a
    lsr a
    and #MODULES - 1
.assert MODULES = 8 .and OWN_HANDLES = 16, error, "call_own has the place in bits 4 to 6"
    tay
    lda module_groups, y
    and #1 << GROUP_DRIVE
    bne @loaded
    pla
    lda #ST_NO_DRIVE
    bne call_status             ; always taken
@loaded:
    pla
    jsr call_drive
call_status:
    cmp #1                      ; carry set unless it is ST_OK
    rts

; call_drive — DRIVE routine A of module Y, unless one of its DRIVE routines is running.
; Returns: A = STATUS.  Keeps api_a, api_x, api_y, call_routine and call_place.  Clobbers X, Y
call_drive:
    sta call_routine
    sty call_place
    lda module_groups, y
    and #1 << GROUP_DRIVE
    beq @no
    lda bit_masks, y
    and running
    bne @no
    ldx #CALL_KEPT - 1               ; what the module calls can change these
@keep:
    lda call_kept, x
    pha
    dex
    bpl @keep
    lda bit_masks, y
    ora running
    sta running
    lda call_routine
.ifndef CONFIG_DM_NO_DOS
    cmp #DRIVE_TRANSFER         ; run_sectors has started its time
    beq @call
.endif
    jsr wait_start
    lda call_routine
    cmp #DRIVE_COMMAND
    bne @call
.ifdef CONFIG_DM_NO_DOS
    lda dm_hdr + F_TYPE         ; all of an UPDATE has a second
    cmp #TYPE_NONE
    beq @call
.endif
    ldy #5                      ; TIMEOUT in its block
    lda (api_a), y
    tax
    dey
    lda (api_a), y
.ifdef CONFIG_DM_NO_DOS
    beq @low
    ldx #$FF
@low:
    txa
    jsr wait_for
.else
    stx wait_left
    sta wait_left + 1
.endif
@call:
    ldy call_place
    ldx #GROUP_DRIVE
    jsr call_group_x
    sta call_result
    ldx #0
@back:
    pla
    sta call_kept, x
    inx
    cpx #CALL_KEPT
    bne @back
    lda call_result
    rts
@no:
    lda #ST_UNSUPPORTED
    rts

; call_group_x — routine call_routine of module Y's group X.  Returns A = STATUS.
call_group_x:
    stx call_group
    ldx #0
    stx call_argument
    jsr call_module
    bcc @worked
    cmp #ST_OK                  ; a failure without a STATUS
    bne @out
    lda #ST_DRIVE_ERROR
@out:
    rts
@worked:
    lda #ST_OK
    rts

; ---------------------------------------------------------------------------
; call_module
; Calls a routine of module Y.
; Input: call_group, call_argument, call_routine, and api_a, api_x and api_y for its registers
; Returns: as the routine.  Carry set and A = ST_UNKNOWN_COMMAND if it has no such table or routine
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

call_module:
.ifdef CONFIG_MODULE_SLOT_PAGE
    lda module_slot, y
    bne call_slot
.endif
call_ram:
    lda module_page, y
    beq @none
    sta DM_PTR + 1
    lda #0
    sta DM_PTR
    ldy #H_TABLES
    lda (DM_PTR), y
    tay
@record:
    lda (DM_PTR), y
    beq @none
    cmp call_group
    bne @next
    iny
    lda (DM_PTR), y
    dey
    cmp call_argument
    beq @found
@next:
    tya
    clc
    adc #T_SIZE
    tay
    bne @record                 ; always taken
@found:
    iny
    iny
    iny
    lda call_routine
    cmp (DM_PTR), y
    bcs @none
    iny
    adc (DM_PTR), y             ; carry is clear
    sta vector
    iny
    lda (DM_PTR), y
    adc #0
    sta vector + 1
    lda api_a
    ldx api_x
    ldy api_y
    jmp (vector)
@none:
    lda #ST_UNKNOWN_COMMAND
    sec
    rts

.ifdef CONFIG_MODULE_SLOT_PAGE
call_slot:                      ; its slot is served while it runs
    tax
    lda image1_slot
    pha
    lda image1_mark
    pha
    tya
    pha
    txa
    jsr serve_module
    pla
    tay
    bcs @gone
    jsr call_ram
    sta call_result
    pla                         ; keeps carry
    sta image1_mark
    pla
    sta image1_slot
    php
    jsr serve_slot
    plp
    lda call_result
    rts
@gone:
    pla
    pla
    jsr remove
    lda #ST_UNSUPPORTED
    sec
    rts
.endif

; ===========================================================================
; The tables' own routines
; ===========================================================================

; POLL.  A = the milliseconds since the last call, for a machine without a timer.
api_poll:
    jsr poll
    lda #ST_DRIVE_TIMEOUT       ; if carry is set
    rts

; ---------------------------------------------------------------------------
; clock — CLOCK.  A tick counts as CLOCK_TICK ms on every machine that has ticks of about that.
; Returns: A = low byte, X = high byte
; ---------------------------------------------------------------------------

.if CONFIG_DM_TICK_MS < 32
CLOCK_SHIFT     = 4             ; 16
.else
CLOCK_SHIFT     = 6             ; 64
.endif

clock:
    jsr plat_ticks
    stx DM_TMP
    ldy #CLOCK_SHIFT
@double:
    asl a
    rol DM_TMP
    dey
    bne @double
    ldx DM_TMP
    clc
    rts

; ---------------------------------------------------------------------------
; part — PART.
; Input: A/X = the module's header, Y = the part
; Returns: carry clear if it is there and right.  Otherwise carry set and A = ST_BAD_MODULE
; ---------------------------------------------------------------------------

part:
    sta mz_part
    stx mz_part + 1
    sty mz_byte
    LOADER part
    cmp #1
    lda #ST_BAD_MODULE
    rts

; ---------------------------------------------------------------------------
; begin_command_text — BEGIN.
; Input: A/X = the text, Y = the number of sectors, or 0
; ---------------------------------------------------------------------------

begin_command_text:
    sta act_text
    stx act_text + 1
    tya
    pha
    jsr dm_progress_begin
    pla
    beq @text
    lda #ACT_SECTORS            ; TRANSFER displays it, with its drive and track
    sta drv_activity
    clc
    rts
@text:
    lda #ACT_TEXT
    sta drv_activity
    jsr plat_activity
    clc
    rts

; ---------------------------------------------------------------------------
MODULE_SCREEN
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; screen_at — AT.  A = row or ROW_RATE, X = column, Y = 0 for text, 1 for an error, 2 for a label or 3 for a heading.
; ---------------------------------------------------------------------------

.ifndef CONFIG_DM_IN_PLACE
screen_at:
.ifdef COL_LABEL                ; the others don't have colours
    pha
    lda module_colours, y
    sta scr_colour
    pla
.endif
    cmp #ROW_RATE
    bne @row
.if COL_LINE_2 <> COL_TEXT
    lda #COL_LINE_2
    sta scr_colour
.endif
    lda #ROW_STATUS + 1 - ROW_MODULE
@row:
    clc
    adc #ROW_MODULE
    jmp scr_at
.ifdef COL_LABEL
module_colours:
    .byte COL_TEXT, COL_ERROR, COL_LABEL, COL_HEADING
.endif
.else
.import screen_at               ; the display's own are in image 2
.import screen_put
.endif

; ---------------------------------------------------------------------------
; job
; Calls JOB of the module that has a part of Drives, before and after a TRANSFER.  Does nothing for one in
; UPDATE, or in RUN without a BEGIN that has a number of sectors.
; Input: A = 0, JOB_AFTER or JOB_AFTER | JOB_FAILED
; Clobbers: A, X, Y
;
; show_part — calls its SHOW if Drives is displayed.  Clobbers A, X, Y.
; part_drive — calls its DRIVE after an IDENTIFY, with that block at api_a and api_x and the handle in api_y.  Clobbers A, X, Y.
; part_shown — Z set if it is, and not still being drawn.  Clobbers X.
; ---------------------------------------------------------------------------

job:
    ldx drv_activity
    dex                         ; $FF for ACT_IDLE
    cpx #ACT_COMMAND - 1
    bcs part_out
    ldx act_on
    dex
    bne @later
    ora #JOB_FIRST
@later:
    jsr part_shown
    bne @hidden
    ora #JOB_SHOWN
@hidden:
    sta api_y
    ldy #<transfer_block
    ldx #>transfer_block
    lda #SCREEN_JOB
    bne call_part               ; always taken
.assert SCR_DRIVES = 1, error, "part_shown compares scr_which with 1"

part_shown:
    ldx scr_which
    dex
.ifndef CONFIG_DM_IN_PLACE
    bne @out
    ldx drawing
@out:
.endif
    rts

part_drive:
    ldy api_a
    ldx api_x
    lda #SCREEN_IDENTIFIED
    bne call_part               ; always taken

show_part:
    jsr part_shown
    bne part_out
    lda #ROW_MAP - ROW_MODULE
    sta api_y
    MODULE_COLUMNS
    tax
    ldy #LABEL_ROWS + 1
    lda #SCREEN_SHOW
.assert SCREEN_SHOW = 0, error, "show_part falls through with 0"
call_part:
    sta call_routine
    sty api_a
    stx api_x
    lda #SCREEN_PART
    ldx #GROUP_SCREEN
    ; fall through

; call_first — routine call_routine of the first module that has a table of group X with the argument A.
; Input: api_a, api_x and api_y, as call_module
; Returns: as the routine.  Carry set and A = ST_UNKNOWN_COMMAND if none has it
; Clobbers: A, X, Y
call_first:
    sta call_argument
    stx call_group
    ldy #MODULES - 1
@module:
    ldx call_group
    lda bit_masks, x
    and module_groups, y
    beq @next
    tya
    pha
    jsr call_module
    tax
    pla
    tay
    txa
    bcc part_out
    cmp #ST_UNKNOWN_COMMAND
    beq @next
    bcs part_out
    lda #ST_DRIVE_ERROR         ; a failure without a STATUS
    sec
    rts
@next:
    dey
    bpl @module
    lda #ST_UNKNOWN_COMMAND
    sec
part_out:
    rts

; ---------------------------------------------------------------------------
MODULE_EVENTS
; ---------------------------------------------------------------------------

.ifndef CONFIG_DM_NO_DOS
; ---------------------------------------------------------------------------
; The bus, for a module.  SEND has 1 in X for the last byte, and RECEIVE returns it.  An error is a
; STATUS.
; ---------------------------------------------------------------------------

api_listen:
.ifndef CONFIG_DM_NEVER_BUSY
    jsr plat_busy_kept
.endif
    jsr bus_listen
    jmp answered
api_send:
    cpx #1                      ; carry set for the last
    jsr bus_send
    jmp bus_status
api_unlisten:
    jsr bus_unlisten
    jmp bus_status
api_talk:
.ifndef CONFIG_DM_NEVER_BUSY
    jsr plat_busy_kept
.endif
    jsr bus_talk
answered:                       ; the time starts again only when the drive has answered
    bcs @failed
    jsr wait_start
    clc
    rts
@failed:
    jmp bus_status
api_untalk:
    jsr bus_untalk
    jmp bus_status
api_receive:
    jsr bus_recv
    bcs @failed
    ldx #0
    bit BUS_END
    bpl @out
    inx
@out:
    rts
@failed:
    jmp bus_status

; plat_busy_kept — plat_busy.  Keeps A and X.  Clobbers Y.
.ifndef CONFIG_DM_NEVER_BUSY
plat_busy_kept:
    pha
    txa
    pha
    PLAT_BUSY
    pla
    tax
    pla
    rts
.endif
.endif
