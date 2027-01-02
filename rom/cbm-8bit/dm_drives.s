; dm_drives.s — the disk manager's requests on Commodore drives
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Provides drv_requests, which ../6502/dm_defs.s describes.  A drive's handle
; is its address on the bus.
;
; A 1541 reads or writes one sector while several others pass its head, so the
; sectors of a request are done in an order that has each one just ahead of the
; head when the drive is ready for it.  The CONFIG_DRV_STEP_ values set how far
; ahead, as a fraction of the sectors in the request.
;
; The machine provides:
;
;   plat_busy      Called before the drives are used.
;   plat_activity  Called when drv_activity, DOS_DEVICE, DOS_TRACK or the last
;                  error changes.

    .include "dm_defs.s"
    .include "dm_module_defs.s"
    .include "dos_defs.s"
    .include "dm_drives_defs.s"
.ifdef CONFIG_CBM_IEEE488
not_still           = dos_not_still
.endif

.import dos_find
.import dos_id, dos_reset
.import dos_status
.import dos_reply
.import dos_open
.import dos_read_sector
.import dos_verify_sector
.import dos_write_sector
.import dos_send_buffer
.import dos_write_buffer
.import dos_read_memory
.import dos_text
VAR_IMPORT dos_text_len
VAR_EXPORT reply_room
.ifdef CONFIG_CBM_IEEE488
.import dos_drives
.import dos_stop
.importzp STOP_2031
.importzp STOP_JOBS
.import dos_jobs
.import dos_still
.import dos_not_still
.endif

.import dm_hdr
VAR_IMPORT dm_len
.import dm_buf
.ifdef CONFIG_DM_DATA
VAR_IMPORT dm_data
VAR_IMPORT dm_payload
VAR_IMPORT dm_received
.endif
VAR_IMPORT dm_buf_size
VAR_IMPORT dm_max_data
VAR_IMPORT dm_done
.import dm_clear
.import dm_now
.import dm_since
.import dm_progress_begin
.import dm_progress
.import plat_drive
.import dos_send_const
.import dos_command
.ifndef CONFIG_CBM_IEEE488
.import fill_listeners
.import listen_command
.import head_find
.import memory_byte
.import memory_read
.import memory_set
.import same_sum
.export is_1541
.export drv_unfinished
.export drive_reset_now
.exportzp DRV_TWO_SIDED
.exportzp DRV_KNOCKED
.endif
.import ask_drives
.import call_own
.import module_groups
.import module_screens
.import transfer_block

; In dm_status.s
VAR_IMPORT wait_left
VAR_IMPORT failed_drive
.import bitmaps
.ifdef CONFIG_DM_IN_PLACE       ; the parts of requests that are in image 2
    .include "screen_defs.s"
.else
VAR_IMPORT dm_data
.endif
.ifndef CONFIG_DM_IN_PLACE
.import dm_elapsed
.endif
.import bit_masks
.import in_image2

.ifndef CONFIG_DM_NEVER_BUSY
.import plat_busy
.endif
.import plat_activity
.import job

.export drv_requests
.export finish
.export drv_detect
.export drv_flags
.export media_seen
.import part_drive
.export drv_release
.export bus_waiting
.export bus_start
.export poll
.export wait_start
.export wait_for
.export bus_status
.export index_bit

; The tables' routines
.export find
.export identify
.export transfer
.export drive_command
.export sector_result
.export drive_failed

VAR_EXPORT drv_activity
VAR_EXPORT drv_failed
VAR_EXPORT rs_mark
VAR_EXPORT rs_step
VAR_EXPORT rs_left
VAR_EXPORT rs_total
VAR_EXPORT rs_counted
VAR_EXPORT rs_index
VAR_EXPORT rs_retried
.export request_pages
VAR_EXPORT command_length
.export rs_done
.export drv_identify

    .include "drv_defs.s"

; REMOTE — calls a routine that is in image 2 on a machine that runs code in place.  X is its input.
; Returns A.  Clobbers X, Y
.macro REMOTE routine
.if .defined(.ident(.concat("REMOTE_", .string(routine))))
    lda #.ident(.concat("REMOTE_", .string(routine)))
    jsr in_image2
.else
    jsr routine
.endif
.endmacro


; Seconds before a drive has stopped answering.  A 1541 takes up to 15 seconds with a bad sector.
WAIT_LIMIT          = 30
IDLE_LIMIT          = 1         ; and without a session
T_IDLE_EVENT        = DM_TICKS 1000     ; and for all that a screen's UPDATE does on the bus.  See idle_over
DETECT_LIMIT        = 10        ; and for each dos_find in drv_detect
T_SECOND            = DM_TICKS 1000

RETRIES             = 3         ; of a sector, in all of run_sectors.  See again

TRACKS_SIDE         = 35        ; that a drive's DOS formats

; In a 1541's zero page
TRIES_AT            = $6A       ; how often it tries a sector, and bit 7 set if it doesn't
TRIES_STILL         = $CF       ; move its head for that

; The tick count when a drive was last used, in two bytes of zero page after the
; drive code's.
DRV_AT_USED         = CONFIG_CBM_ZP_BASE + CBM_ZP_LENGTH

; A 1581 writes the last sectors to the disk about half a second after the command
; that wrote them, and a reset loses them.
T_WRITTEN           = DM_TICKS 1000

; ---------------------------------------------------------------------------
VAR_DRIVES
; ---------------------------------------------------------------------------

drv_activity:   .res 1          ; ACT_

rs_step:        .res 1
rs_mark:        .res 1
rs_left:        .res 1          ; the sectors of the set that aren't done
rs_total:       .res 1          ; and all of them
rs_counted:     .res 1          ; 1 if each sector is added to dm_done, or 0
rs_index:       .res 1

drv_failed:     .res 1          ; set when a drive failed the request
transferring:   .res 1          ; set while TRANSFER's block is in use

; ---------------------------------------------------------------------------
VAR_DATA
; ---------------------------------------------------------------------------

rs_retried:     .res 1
command_length: .res 1
reply_room:     .res 1          ; the most bytes dos_reply stores, 0 for 256

; ---------------------------------------------------------------------------
.bss
; ---------------------------------------------------------------------------

drv_flags:      .res DOS_DEVICE_LAST + 1    ; for each address on the bus
wait_new:       .res 1          ; not 0 until the time of wait_for has started
request_pages:  .res 1          ; the data of a READ
media_seen:     .res DOS_DEVICE_LAST / 8        ; a bit for each address from 8 on.  See media_note
rs_done:        .res BITMAP_SIZE    ; the indexes done, and those that aren't in the set


; ---------------------------------------------------------------------------
.segment "ROMCODE"
; ---------------------------------------------------------------------------

; ===========================================================================
; Finding and preparing drives
; ===========================================================================

; ---------------------------------------------------------------------------
; drv_detect
; Finds the drives on the bus.
; Returns: carry clear, or carry set and A = BUS_ERR_TIMEOUT
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

drv_detect:
    ldx #DOS_DEVICE_LAST
@clear:
    lda drv_flags, x
.ifdef CONFIG_CBM_IEEE488
    and #DRV_WRONG
.else
    and #DRV_WRONG | DRV_KNOCKED
.endif
    sta drv_flags, x
    dex
    bpl @clear
    ldx #DOS_DEVICE_FIRST
@next:
    lda #DETECT_LIMIT
    jsr wait_for
    txa
    jsr dos_find
    bcs @end
    tax
    lda drv_flags, x
    ora #DRV_PRESENT
    sta drv_flags, x
    inx
    bne @next                   ; always taken
@end:
    cmp #BUS_ERR_TIMEOUT        ; carry set if it is
    rts

.assert BUS_ERR_ABSENT < BUS_ERR_TIMEOUT, error, "drv_detect compares them"

.ifndef CONFIG_CBM_IEEE488
; ---------------------------------------------------------------------------
; drv_unfinished
; Ends a command that the computer was sending to a drive when it last stopped.  The drive keeps what
; it had, and adds the next command to it.  Called once, when the ROM starts.
; UI+ is the next command.  It turns off the light that flashes for an error, and only sends, because a C64
; receives with its screen off.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

drv_unfinished:
    lda #DETECT_LIMIT
    jsr wait_for
    lda #0
    jsr @each                   ; they all listen, so the filling is sent once
    jsr fill_listeners
    lda #1
@each:
    sta DOS_TMP
    ldx #DOS_DEVICE_FIRST
@drive:
    lda drv_flags, x
    bpl @next
    stx DOS_DEVICE
    lda DOS_TMP
    pha
    bne @light
    jsr listen_command
    jmp @sent
@light:
    lda #<cmd_slow
    ldx #>cmd_slow
    ldy #cmd_slow_len
    jsr dos_send_const
@sent:
    pla
    sta DOS_TMP
    ldx DOS_DEVICE
@next:
    inx
    cpx #DOS_DEVICE_LAST + 1
    bne @drive
    rts

.assert DRV_PRESENT = $80, error, "drv_unfinished expects bit 7"
.endif

; ---------------------------------------------------------------------------
; drv_identify
; Identifies each drive that hasn't been since it was found, as IDENTIFY does.  A drive that doesn't
; answer is left out.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

.segment DM_SERVED_CODE

drv_identify:
    ldx #DOS_DEVICE_FIRST
@drive:
    lda drv_flags, x
    bpl @next
    and #DRV_KNOWN
    bne @next
    txa
    pha
    tay
    jsr identify_here
    pla
    tax
@next:
    inx
    cpx #DOS_DEVICE_LAST + 1
    bne @drive
    rts

; identify_here — IDENTIFY for drive Y, with the block in front of dm_buf, so that dm_buf has the response.
identify_here:
    lda #<(dm_buf - I_RESPONSE)
    ldx #>(dm_buf - I_RESPONSE)
    jmp identify

.segment DM_ENTRY_CODE

; ---------------------------------------------------------------------------
; check_drive
; Input: X = a handle
; Returns: carry clear if the ROM has found that drive.  Otherwise carry set and A = ST_NO_DRIVE
; Clobbers: A
; ---------------------------------------------------------------------------

check_drive:
    cpx #DOS_DEVICE_LAST + 1
    bcs @none
    lda drv_flags, x
    eor #DRV_PRESENT
    asl a                       ; carry set if it isn't there
@none:
    lda #ST_NO_DRIVE
    rts

.assert DRV_PRESENT = $80, error, "check_drive expects bit 7"

; ask — calls DRIVE routine A for drive api_y, in its own module or in each.  Returns as ask_drives.
ask:
    ldy api_y
    bmi @own
    jmp ask_drives
@own:
    jmp call_own

; ---------------------------------------------------------------------------
; prepare
; Sets DOS_DEVICE's speed and opens its sector buffer, unless that is done.
; Returns: carry clear, or carry set and A = error
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

prepare:
    ldx DOS_DEVICE
.ifdef CONFIG_CBM_IEEE488
    lda drv_flags, x
    and #DRV_JOBS
    sta dos_jobs
.endif
    lda drv_flags, x
    asl a
    bmi @ready                  ; DRV_READY
.ifndef CONFIG_CBM_IEEE488
    asl a
    bmi @open                   ; DRV_FAST
    lda #<cmd_fast
    ldx #>cmd_fast
    ldy #cmd_fast_len
    jsr dos_send_const
    bcs @out
    jsr dos_status              ; a drive without the command returns an error
    bcc @fast
    cmp #BUS_ERR_ABSENT
    bcs @out
.endif
@fast:
.ifndef CONFIG_CBM_IEEE488
    jsr still
    bcs @out
.endif
@open:
    jsr dos_open
    bcc @opened
    cmp #BUS_ERR_ABSENT
    bcs @out
    ; After a command that failed on the disk, for example I0, a 1541 returns the
    ; same error for the first open and then opens the buffer for the second.
    jsr dos_open
    bcs @out
@opened:
    ldx DOS_DEVICE
    lda drv_flags, x
    ora #DRV_READY | DRV_FAST
.ifdef CONFIG_CBM_IEEE488
.endif
    sta drv_flags, x
@ready:
    clc
@out:
    rts

.assert DRV_READY = $40 && DRV_FAST = $20, error, "prepare expects bits 6 and 5"

.segment DM_SERVED_CODE

; ---------------------------------------------------------------------------
; drv_release
; Sets every drive to the speed it starts at, because a C64's own kernal can't
; receive at the faster one.  A drive that fails is ignored, but one that doesn't answer in
; time ends it.  It has what stop_all left of its time.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

drv_release:
    PLAT_BUSY
    ldx #DOS_DEVICE_FIRST
@drive:
    stx DOS_DEVICE
    lda drv_flags, x
    bpl @next
    jsr not_still
    jsr unready                 ; keeps A and carry
    bcs @failed
.ifndef CONFIG_CBM_IEEE488
    lda #<cmd_slow
    ldx #>cmd_slow
    ldy #cmd_slow_len
    jsr dos_send_const
.endif
    bcc @next
@failed:                        ; a drive that doesn't answer holds the bus, so no other can
    cmp #BUS_ERR_TIMEOUT
    beq @out
@next:
    ldx DOS_DEVICE
    inx
    cpx #DOS_DEVICE_LAST + 1
    bne @drive
@out:
    rts

.segment DM_ENTRY_CODE

; unready — DOS_DEVICE may have been switched off, or be another drive.  unset — it has
; to be prepared again.  unopened — it only has to have its sector buffer opened again.
; UI- resets a 1540, which then forgets what a drive command changed, so it is sent again
; only to a drive that may have been reset.
; Clobber X and Y.  Keep A and carry.
unready:
.ifdef CONFIG_CBM_IEEE488
    ldy #<~(DRV_READY | DRV_FAST | DRV_KNOWN | DRV_STILL | DRV_2031 | DRV_JOBS)
.else
    ldy #<~(DRV_READY | DRV_FAST | DRV_KNOWN | DRV_TWO_SIDED | DRV_1541)
.endif
    .byte $2C                   ; bit, which skips the next instruction
unset:
.ifdef CONFIG_CBM_IEEE488
    ldy #<~(DRV_READY | DRV_FAST | DRV_STILL)
.else
    ldy #<~(DRV_READY | DRV_FAST)
.endif
    .byte $2C
unopened:
    ldy #<~DRV_READY
    ; fall through

; keep_flags — leaves only the bits in Y of DOS_DEVICE's flags.  Clobbers X.  Keeps A
; and carry.
keep_flags:
    pha
    ldx DOS_DEVICE
    tya
    and drv_flags, x
    sta drv_flags, x
    pla
    rts

; ---------------------------------------------------------------------------
; wait_start, wait_for, bus_waiting, poll
; wait_start allows WAIT_LIMIT for the drive operation about to start, and wait_for the seconds in A.
; During SUSPEND wait_start does nothing.
; While no session is open a client has to have an answer within 3 seconds, so an operation then has less.
; poll sends PROGRESS when it's due.  bus_waiting is poll, and the bus routines call it.
; Returns: poll, carry set once the time has run out, until wait_start or wait_for is called again
; Clobbers: wait_start and wait_for, A.  poll, A, X, Y
;
; A module can use the bus many times in UPDATE, and each wait can be under a second.  So that has a
; time of its own.  Once it has passed, a wait ends when it calls bus_waiting, about a
; second after it started, and bus_start ends whatever starts after that.
; ---------------------------------------------------------------------------

wait_start:
    lda dm_hdr + F_TYPE
    cmp #REQ_SUSPEND            ; stop_all's limit is for all of it
    beq wait_same
    cmp #TYPE_NONE              ; screen_update's
    lda #WAIT_LIMIT
    bcc wait_for
    lda #IDLE_LIMIT
wait_for:
    sta wait_left
    sta wait_new                ; the clock takes a VIC-20 as long as several bytes, so time_left reads it
    lda #0
    sta wait_left + 1
wait_same:
    rts

bus_waiting:
poll:
    KEY_LOOK
    jsr time_left
    bcs @out
    jsr dm_progress
    clc
@out:
    rts

; time_left — counts the seconds that have passed.  Returns carry set once there are none left.  Clobbers A, X, Y.
time_left:
    jsr idle_over
    bcs @out
@count:
    lda wait_left
    ora wait_left + 1
    sec
    beq @out
    ldy #WAIT_AT                ; the end of the last second that was counted
    lda wait_new
    bne @start
    jsr dm_since
    cpx #0
    bne @second
    cmp #T_SECOND
    bcc @out
@second:
    lda WAIT_AT
    clc
    adc #T_SECOND
    sta WAIT_AT
    bcc @same
    inc WAIT_AT + 1
@same:
    lda wait_left
    bne @low
    dec wait_left + 1
@low:
    dec wait_left
    jmp @count
@start:
    lda #0
    sta wait_new
    jsr dm_now
    clc
@out:
    rts

; bus_start — called before a device is made the listener or the talker.  Returns carry set if there is
; no time left for that.  Keeps A, X, Y.
bus_start:
    pha
    txa
    pha
    tya
    pha
    jsr time_left
    pla
    tay
    pla
    tax
    pla
    rts

; idle_over — carry set if this is UPDATE and its time has passed.  Clobbers A, X, Y.
idle_over:
    lda dm_hdr + F_TYPE
    cmp #TYPE_NONE
    clc
    bne @out
    ldy #DM_AT_CMD
    jsr dm_since
    cpx #1                      ; T_IDLE_EVENT is under 256
    bcs @out
    cmp #T_IDLE_EVENT
@out:
    rts

; ===========================================================================
; Failures
; ===========================================================================

; ---------------------------------------------------------------------------
; to_status
; Input: A = a drive's error number or a BUS_ERR_
; Returns: carry set and A = STATUS, with the drive's own message in TRANSFER's block for ST_DRIVE_ERROR
; Clobbers: X, Y
; ---------------------------------------------------------------------------

to_status:
    tax
    bmi @bus
    jsr unopened
    lda #<dos_text
    sta tb_text
    lda #>dos_text
    sta tb_text + 1
    lda dos_text_len
    sta tb_text_len
    lda #ST_DRIVE_ERROR
    sec
    rts
@bus:
    jsr unready                 ; it may have been switched off
    ; fall through

; bus_status — A = the STATUS for A, a BUS_ERR_, if carry is set.  Keeps carry, X, Y.
bus_status:
    bcc @out
    cmp #BUS_ERR_TIMEOUT
    lda #ST_DRIVE_ABSENT
    bcc @absent
    lda #ST_DRIVE_TIMEOUT
@absent:
    sec
@out:
    rts
.assert BUS_ERR_ABSENT < BUS_ERR_TIMEOUT, error, "bus_status compares them"

.ifndef CONFIG_DM_IN_PLACE
    .include "dm_drive_failed.s"
.else
drive_failed:
    sta api_a
    REMOTE drive_failed
    rts
.endif

; ===========================================================================
; Sectors
; ===========================================================================

.segment DM_ENTRY_CODE_2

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
    REMOTE transfer_check
    tax
    bne @back
    jsr run_sectors
@back:
    tax
    pla
    sta api_x
    pla
    sta api_a
    txa
    pha
    REMOTE transfer_results
    pla
    cmp #1                      ; carry set unless it is ST_OK
    rts

.ifndef CONFIG_CBM_IEEE488
.segment "IMG2CODE"
; count_knock — DRV_KNOCKED and FLAG_KNOCKED are both set if one of them is, so the module and head_find together drive the head
; against its stop once in a job at most.  Clobbers A, X.
count_knock:
    ldx range_device
    bmi @out                    ; a module's own drive
    lda tb_flags
    ora drv_flags, x
    and #DRV_KNOCKED
.assert DRV_KNOCKED = FLAG_KNOCKED, error, "count_knock has one for both"
    pha
    ora tb_flags
    sta tb_flags
    pla
    ora drv_flags, x
    sta drv_flags, x
@out:
    rts
.segment DM_ENTRY_CODE_2
.endif

; ---------------------------------------------------------------------------
; run_sectors
; Does the operation in TRANSFER's block.  A module does it if one controls the drive.  Otherwise the
; drive's DOS does, a sector at a time, and its buffer is opened only for that.
;
; The sectors of the set are in tb_buffer one after another.  OP_WRITE_BUFFER and OP_VERIFY have one sector
; there, for all of them.
;
; With rs_mark set to a bitmap, an error that is only for one sector sets its
; bit and the rest are done.  A sector that can't be read is then filled with
; zeros.  Any other error stops it.
; Input: transfer_block, rs_mark, rs_counted, rs_base
; Returns: carry clear and A = ST_OK, or carry set and A = STATUS
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

run_sectors:
    jsr wait_start
    REMOTE transfer_start
    PLAT_BUSY
    inc transferring
    jsr plat_activity           ; the display has the drive in use
    lda #0
    jsr job
.ifndef CONFIG_CBM_IEEE488
    jsr count_knock
.endif
    lda #<transfer_block
    sta api_a
    lda #>transfer_block
    sta api_x
    lda range_device
    sta api_y
    lda #DRIVE_TRANSFER
    jsr ask
.ifndef CONFIG_CBM_IEEE488
    php
    pha
    jsr count_knock
    pla
    plp
.endif
    bcs @not_done
    bit range_device
    bmi @done
    jsr unset                   ; the module can have reset the drive
@done:
    lda rs_left                 ; each has to have a result
    beq @out                    ; ST_OK
    lda #ST_DRIVE_ERROR
    bne @failed                 ; always taken
@not_done:
    bit range_device            ; a module's own drive
    bmi @failed
    cmp #ST_UNSUPPORTED
    beq @own
    jsr unset
    bcs @failed                 ; always taken
@own:
    REMOTE own_check
    tax
    bne @failed
.ifndef CONFIG_CBM_IEEE488
    jsr see_power               ; only here, because its M-R ends a module's program in the drive
.endif
.ifdef CONFIG_CBM_IEEE488
    jsr dos_one_there           ; DOS 1 requires its module
    bcs @failed
.endif
    jsr own_sectors
    php
    pha
    ldy #DRV_AT_USED
    jsr dm_now
.ifndef CONFIG_CBM_IEEE488
    jsr end_holds
.endif
    pla
    plp
    bcc @done
    jsr to_status
@failed:
    sec
@out:
    ; fall through

; job_after — calls JOB after a TRANSFER.  A = its STATUS.  Returns A, and carry set unless it is ST_OK.  Clobbers X, Y.
job_after:
    pha
    cmp #1
    lda #JOB_AFTER / 2
    rol a                       ; and JOB_FAILED
    jsr job
    pla
    dec transferring
    cmp #1
    rts


.ifdef CONFIG_CBM_IEEE488
; dos_one_there — carry set and A = STATUS if DOS_DEVICE has DOS 1, or doesn't answer.  A drive that hasn't been
; identified since it was found is identified first.  Clobbers X, Y.
dos_one_there:
    ldx DOS_DEVICE
    lda drv_flags, x
    and #DRV_KNOWN
    bne @known
    jsr ask_id
    bcs @failed
    jsr known
@known:
    ldx DOS_DEVICE
    lda drv_flags, x
    and #DRV_ONE
    cmp #1
    lda #ST_UNSUPPORTED
    rts
@failed:
    jmp to_status
.endif

; own_sectors — the drive's DOS does them.  Returns carry clear, or carry set and A = error.  Clobbers X, Y.
own_sectors:
    lda tb_buffer
    sta DOS_BUF_PTR
    lda tb_buffer + 1
    sta DOS_BUF_PTR + 1
    jsr prepare_op
    bcc @ready
    jsr again
    bcs @out
@ready:
    lda #0
    beq @free                   ; always taken

@sector:
    lda range_sector
    clc
    adc rs_index
    sta DOS_SECTOR
    ldx rs_op
    cpx #OP_WRITE_BUFFER
    bcs @one_buffer
    lda rs_index                ; its place in the buffer
    ldx tb_set + 1
    beq @place
    lda rs_total
    sec
    sbc rs_left
@place:
    clc
    adc tb_buffer + 1
    sta DOS_BUF_PTR + 1
@one_buffer:

    jsr sector_op
    bcs @error
    ldx rs_op
    cpx #OP_VERIFY
    bcc @counted
    tax                         ; A = 0 if the sector is the same
    beq @counted
    lda #MARK_SECOND            ; DIFFERS
    jsr mark
@counted:
    jsr count_done
    beq @finished
    jsr wait_start              ; each sector has all of the time, and the first has what is left
    lda rs_index
    clc
    adc rs_step
@wrap:
    cmp range_count
    bcc @free
    sbc range_count
@free:                          ; the next one that isn't done
    sta rs_index
    jsr index_bit
    and rs_done, x
    beq @sector
    ldx rs_index
    inx
    txa
    bne @wrap                   ; always taken

@finished:
    clc
@out:
    rts

@error:                         ; carry is set, and by each comparison that ends it
    ldx rs_mark
    cpx #MARK_NONE
    beq @out
    cmp #DOS_ERR_PROTECTED
    beq @out
    cmp #DOS_ERR_ID             ; this and the errors above it aren't one sector's
    bcs @out
    txa
    jsr mark
    lda rs_op
    bne @counted                ; OP_READ is 0
    tay
@zero:
    sta (DOS_BUF_PTR), y
    iny
    bne @zero
    beq @counted                ; always taken

; count_done — rs_index is done.  Returns Z set after the last one.  Clobbers A, X, Y.
count_done:
    lda rs_index
    jsr index_bit
    ora rs_done, x
    sta rs_done, x
    lda dm_done
    clc
    adc rs_counted
    sta dm_done
    jsr dm_progress
    dec rs_left
    rts

; ---------------------------------------------------------------------------
; sector_result — SECTOR_RESULT.
; Input: A = the sector's place in the range, X = 0 if it's done, 1 if it failed, 2 if it
;        differs
; Returns: carry clear.  Carry set and A = ST_DRIVE_ERROR if the transfer ends
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

sector_result:
    cmp range_count
    bcs @wrong
    sta rs_index
    txa
    pha
    jsr wait_start              ; each sector has all of the time
    lda rs_index
    jsr index_bit
    and rs_done, x
    bne @not_in_set
    pla
    beq @done
    ldy rs_mark
    bmi @end                    ; MARK_NONE
    lsr a
    beq @mark
    lda #MARK_SECOND
@mark:
    jsr mark
@done:
    jsr count_done
    clc
    rts
@not_in_set:
    pla
@wrong:
    inc rs_left                 ; it never reaches 0
@end:
    lda #ST_DRIVE_ERROR
    sec
    rts
.assert MARK_NONE & $80, error, "sector_result tests bit 7"

.ifndef CONFIG_CBM_IEEE488

; still — a 1541's DOS knocks the head against its stop when it can't read a sector.  Bit 7
; of $6A turns that off, and bit 6 the half tracks it tries first, which at track 1 are
; against the stop too.  Its other bits are the tries.  The DOS also relies on the knock to
; find the head again, so head_find comes first.  not_still puts back what the drive has
; after a reset.  Return as dos_send_const.  Clobber A, X, Y.
still:
    jsr is_1541
    bcc not_1541
    jsr @try
    bcc not_1541                ; otherwise once more
@try:
    jsr head_find
    bcs not_1541
    lda #TRIES_STILL            ; 15 tries.  The DOS has 5, and up to 25 with the others
    bne set_tries               ; always taken
not_still:
    jsr is_1541
    bcc not_1541
    lda #$05
set_tries:
    ldx #TRIES_AT
    jmp memory_set

; is_1541 — carry set if DOS_DEVICE's DOS is a 1541's.  Returns A = its flags / 2 and X =
; DOS_DEVICE.
is_1541:
    ldx DOS_DEVICE
    lda drv_flags, x
    lsr a                       ; DRV_1541
not_1541:
    rts

.segment DM_SERVED_CODE


.segment DM_ENTRY_CODE_2

.endif

; mark — sets the current sector's bit in the bitmap that starts at A, a MARK_.
; Clobbers A, X, Y.
mark:
.if CONFIG_DM_MAX_COUNT > 128
    sta DM_TMP
    lda rs_index
    jsr index_bit
    pha
    txa
    clc
    adc DM_TMP
    tax
    pla
.else
    clc
    adc rs_index
    jsr index_bit
.endif
    ora bitmaps, x
    sta bitmaps, x
    rts

; index_bit — A = index.  Returns X = its byte in a bitmap, A = its bit.
; Clobbers Y.
index_bit:
    pha
    and #7
    tay
    pla
    lsr a
    lsr a
    lsr a
    tax
    lda bit_masks, y
    rts

.ifdef CONFIG_CBM_IEEE488

; keep_still — stops the drive's DOS driving the head against its stop, if it hasn't been told
; since IDENTIFY or a reset.  Returns carry clear, or carry set and A = error.  Clobbers X, Y.
keep_still:
    ldx DOS_DEVICE
    lda drv_flags, x
    and #DRV_STILL
    bne @out
    jsr dos_still
    bcs @failed
    ldx DOS_DEVICE
    lda drv_flags, x
    ora #DRV_STILL
    sta drv_flags, x
@out:
    clc
@failed:
    rts

.endif

; ---------------------------------------------------------------------------
; sector_op
; Does rs_op on one sector.  If the drive has closed its sector buffer, for
; example after it was switched off and on, opens it and tries again.  Nothing in the bus's
; protocol finds a wrong bit, so a 1541's own checksum of the data is compared with it.
; Returns: as the DOS routine
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

sector_op:
.ifdef CONFIG_CBM_IEEE488
    jsr keep_still
    bcs @out
.endif
    jsr @op
.ifndef CONFIG_CBM_IEEE488
    bcs @error
    ldx rs_op
    cpx #OP_VERIFY              ; that one finds it
    bcs @same
    jsr same_sum
    bcc @out
    lda #DOS_ERR_NO_CHANNEL
    ldx rs_op                   ; a write can have gone to another sector, so it isn't done
    bne op_failed               ; again
@error:
.else
    bcc @out
.endif
    jsr again
    bcc sector_op
@out:
    rts
.ifndef CONFIG_CBM_IEEE488
@same:
    clc
    rts
.endif
@op:
    ldx rs_op
    beq @read
    dex                         ; OP_WRITE
    beq @write
    dex                         ; OP_WRITE_BUFFER
    beq @write_buffer
    jmp dos_verify_sector
@write_buffer:
    jmp dos_write_buffer
@read:
    jmp dos_read_sector
@write:
    jmp dos_write_sector

; ---------------------------------------------------------------------------
; again, prepare_op
; prepare_op prepares the drive, and sends it the pattern for an operation that uses one.
; again does that if the drive had closed its sector buffer, RETRIES times in all.
; Input: again, A = the error.  DOS_BUF_PTR -> the pattern
; Returns: carry clear, or carry set and A = error
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

again:
    cmp #DOS_ERR_NO_CHANNEL
    bne op_failed
    ldx rs_retried
    cpx #RETRIES
    bcs op_failed
    inc rs_retried
    jsr unset
prepare_op:
    jsr prepare
    bcs op_out
    lda rs_op
    cmp #OP_WRITE_BUFFER
    clc
    bne op_out
@pattern:
    jmp dos_send_buffer
op_failed:
    sec
op_out:
    rts

.segment DM_SERVED_CODE


.segment DM_SERVED_CODE

; ---------------------------------------------------------------------------
; begin, begin_command
; Start a request on a drive: PROGRESS, the bitmaps and what run_sectors has as input.
; begin_command is for a request without sectors, and sets drv_activity.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

begin_command:
    lda #ACT_COMMAND
    sta drv_activity
    lda #0
    sta range_count
    jsr begin
    PLAT_BUSY
    jmp plat_activity
begin:
    REMOTE request_start
    jsr wait_start
    lda range_count
    jmp dm_progress_begin

; ---------------------------------------------------------------------------
; finish, request_ok, sectors_failed, failed_none_done
; End a request on a drive.
; Input: finish, A = STATUS.  sectors_failed and failed_none_done, A = STATUS.  DONE is
;        what run_sectors did, or 0.
; Returns: A = STATUS
; Clobbers: X, Y
; ---------------------------------------------------------------------------

request_ok:
    lda #ST_OK
    jmp finish
sectors_failed:                 ; DONE is what run_sectors did
    ldx #1
    .byte $2C                   ; bit, which skips the next instruction
failed_none_done:
    ldx #0
    jsr drive_failed
    jmp finish
finish_out:
    rts

.segment DM_ENTRY_CODE
finish:
    pha
    lda #ACT_IDLE
    sta drv_activity
    jsr plat_activity
    pla
    rts

; ===========================================================================
; Finding and identifying, for requests and modules
; ===========================================================================

; ---------------------------------------------------------------------------
; find — FIND.
; Input: A/X = an entry of LIST_DRIVES, Y = a handle
; Returns: carry clear and the entry of the first drive from that handle on.  Otherwise carry set and
;          A = ST_NO_DRIVE
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

find:
    sta api_a
    stx api_x
    sty api_y
@look:
    ldx api_y
    bmi @modules
    jsr check_drive
    bcs @next
    REMOTE list_entry
    lda #DRIVE_LIST
    jsr ask_drives              ; each can add to it
    clc
    rts
@next:
    inc api_y
    bne @look                   ; always taken
@modules:
    ldx #$FF                    ; an empty entry
    REMOTE list_entry
    lda #DRIVE_LIST
    jsr call_own
    bcs @not_this
    ldy #2                      ; its handle has to be one that this module can have
    lda (api_a), y
    cmp api_y
    bcc @not_this
    eor api_y
    and #<~(OWN_HANDLES - 1)
    clc
    beq @out
@not_this:
    lda api_y                   ; the next module's first
    ora #OWN_HANDLES - 1
    sta api_y
    inc api_y
    bmi @modules
    lda #ST_NO_DRIVE
    sec
@out:
    rts

; ---------------------------------------------------------------------------
; identify — IDENTIFY.
; Input: A/X = the block, Y = the handle
; Returns: carry clear, or carry set and A = STATUS
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

identify:
    sta api_a
    stx api_x
    sty api_y
    PLAT_BUSY
    ldx #1                      ; an empty response
    REMOTE identify_response
    lda api_y
    bmi @module
    tax
    jsr check_drive
    bcs @out
    lda api_y
    sta DOS_DEVICE
.ifdef CONFIG_CBM_IEEE488
    jsr unset
.else
    jsr as_new
.endif
    jsr ask_id
    bcs @failed
    jsr known
    ldx #0
    REMOTE identify_response
    lda #DRIVE_IDENTIFY
    jsr ask_drives
    REMOTE media_note
@identified:
    jsr part_drive
    clc
@out:
    rts
@module:
    lda #DRIVE_IDENTIFY
    jsr call_own
    bcc @identified
    rts
@failed:
    jmp to_status

.ifndef CONFIG_CBM_IEEE488
; see_power — a 1541 that was switched off and on has forgotten to keep its head still.  If bit 7
; of TRIES_AT is clear, has DOS_DEVICE prepared as a new one.
; Its next command finds a bus error.  Clobbers A, X, Y.
see_power:
    jsr is_1541
    bcc @out
    and #DRV_FAST / 2           ; A = its flags / 2, and X = DOS_DEVICE
    beq @out                    ; still hasn't run since the last reset
    ldx #TRIES_AT
    jsr memory_byte
    bcs @out
    bpl as_new
@out:
    rts

; end_holds — while a drive's DOS is used, a module has its other drives leave the bus alone.  This ends
; that, with a LIST whose block is at page 0.  Keeps A, X and P.  Clobbers Y.
end_holds:
    php
    pha
    txa
    pha
    lda api_x
    pha
    lda #0
    sta api_x
    lda #DRIVE_LIST
    jsr ask_drives
    pla
    sta api_x
    pla
    tax
    pla
    plp
    rts

; as_new — nothing that was done to DOS_DEVICE counts.  Clobbers A, X, Y.
as_new:
    jsr unset
    ldy #<~DRV_KNOCKED
    jmp keep_flags
.endif

; ask_id — dos_id, which resets the drive, so it first waits until a drive has written
; the sectors it has in memory.  Returns as dos_id.  Clobbers A, X, Y.
ask_id:
    ldy #DRV_AT_USED
    jsr dm_since
    cpx #0
    bne @reset
    cmp #T_WRITTEN
    bcc ask_id
@reset:
    jsr wait_start
.ifndef CONFIG_CBM_IEEE488
    ldx DOS_DEVICE
    lda drv_flags, x
    and #DRV_WRONG
    beq @id
    jmp drive_reset_now
@id:
.endif
    jmp dos_id

.ifndef CONFIG_CBM_IEEE488
; drive_reset_now — dos_reset, for when DOS_DEVICE may not have what it was sent.  Until it has
; worked, ask_id does it too.  Clobbers A, X, Y.
drive_reset_now:
    jsr unset
    lda drv_flags, x            ; X = DOS_DEVICE
    ora #DRV_WRONG
    sta drv_flags, x
    jsr dos_reset
    bcs @out
    ldy #<~DRV_WRONG
    jmp keep_flags              ; carry is clear
@out:
    rts
.endif

; known — calls plat_drive for DOS_DEVICE.  Clobbers A, X, Y.
known:
    ldx DOS_DEVICE
    lda drv_flags, x
.ifdef CONFIG_CBM_IEEE488       ; asking for the ID resets the drive
    and #<~(DRV_STILL | DRV_2031 | DRV_JOBS)
    ora #DRV_KNOWN
    ldy dos_stop
    cpy #STOP_2031
    bne @not_2031
    ora #DRV_2031
@not_2031:
    cpy #STOP_JOBS
    bne @no_jobs
    ora #DRV_JOBS
@no_jobs:
    and #<~DRV_ONE
    ldy DOS_ONE
    beq @later_dos
    ora #DRV_ONE
@later_dos:
.else
    and #<~(DRV_TWO_SIDED | DRV_1541)
    ora #DRV_KNOWN
    pha
.ifdef CONFIG_DM_IN_PLACE
    lda #REMOTE_model
    jsr in_image2
.else
    jsr find_model
.assert MODEL_1541 = DRV_1541 .and MODEL_1571 = DRV_1541 | DRV_TWO_SIDED, error, "find_model returns flags"
.endif
    sta DM_TMP
    pla
    ora DM_TMP
    ldx DOS_DEVICE
.endif
    sta drv_flags, x
    jmp plat_drive

.assert DOS_TEXT_SIZE <= 40, error, "MODEL is 40 characters"

; ---------------------------------------------------------------------------
; drive_command — DRIVE_COMMAND.
; Input: A/X = the block: its size, high byte first, and DRIVE_COMMAND's payload, which its response
;        goes over
; Returns: carry clear, or carry set and A = STATUS
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

drive_command:
    sta api_a
    stx api_x
    PLAT_BUSY
    ldy #CB_DRIVE
    lda (api_a), y
    sta api_y
    bmi @own
    tax
    jsr check_drive
    bcs @out
    lda #DRIVE_COMMAND
    jsr ask_drives
    bcc @out
    cmp #ST_UNSUPPORTED
    beq @dos
    sec
@out:
    rts
@own:
    lda #DRIVE_COMMAND
    jmp call_own

@dos:
    lda api_y
    sta DOS_DEVICE
    jsr time_left               ; a module can have waited for the drive until it ran out
    lda #BUS_ERR_TIMEOUT
    bcs @failed
.ifdef CONFIG_CBM_IEEE488
    lda running                 ; the module uses this for its own commands
    bne @its_own
    jsr dos_one_there
    bcs @out
@its_own:
.endif
.ifndef CONFIG_CBM_IEEE488
    jsr still
    bcc @still
    cmp #BUS_ERR_TIMEOUT
    beq @failed
@still:
.else
    jsr keep_still
    bcs @failed
.endif
    jsr wait_start              ; for command_start, which has the seconds
    REMOTE command_start        ; it can close the sector buffer
    lda command_length
    jsr dos_command
    bcs @failed
    jsr dos_reply
    bcs @failed
    sta command_length
    txa
    pha
    ldy #DRV_AT_USED
    jsr dm_now
    pla
    tax
    REMOTE command_end
    clc
    rts
@failed:
    jmp to_status


.segment DM_SERVED_CODE

; ===========================================================================
; The requests
; ===========================================================================

req_identify:
    jsr begin_command
    ldy dm_buf + R_DRIVE
    jsr identify_here
    bcs id_failed
    lda #LEN_IDENTIFY_RSP
    sta dm_len
    jmp request_ok
id_failed:
    jmp failed_none_done

; ---------------------------------------------------------------------------

req_list_drives:
    ldy dm_buf
    bne @list
    lda #ACT_DETECTING
    sta drv_activity
    jsr plat_activity
    jsr drv_detect
    bcc @detected
    lda #ST_DRIVE_TIMEOUT
    jmp failed_none_done
@detected:
.ifndef CONFIG_CBM_IEEE488
    jsr drv_identify
.endif
    lda #ACT_IDLE
    jsr finish
    ldy #0
@list:                          ; one drive in each response
    lda #<dm_buf
    ldx #>dm_buf
    jsr find
    bcs @done
    lda #72
    sta dm_len
@done:
    lda #ST_OK
    rts

; ---------------------------------------------------------------------------

; READ, WRITE, READ_SET, WRITE_SET and FORMAT_TRACK, which only a module can do
req_sectors:
    REMOTE request_check
    tax
    bne rw_out
    jsr begin
    jsr run_sectors
    bcs @failed
    REMOTE request_done
    jmp request_ok
@failed:
    jmp sectors_failed
rw_out:
    rts


; ---------------------------------------------------------------------------

req_drive_command:
    REMOTE command_check
    tax
    bne @out
    jsr begin_command
    lda #<(dm_buf - CB_DRIVE)
    ldx #>(dm_buf - CB_DRIVE)
    jsr drive_command
.ifndef CONFIG_CBM_IEEE488
    jsr end_holds
.endif
    bcs @failed
    lda dm_buf + 1              ; REPLY_LEN, which a module can have set, to a multiple of 4
    clc
    adc #C_REPLY + 3
    and #$FC
    sta dm_len
    lda dm_buf
    adc #0
    sta dm_len + 1
    jmp request_ok
@failed:
    jmp failed_none_done
@out:
    rts

; ---------------------------------------------------------------------------
.segment CONFIG_CBM_DATA
; ---------------------------------------------------------------------------

; A 1541 starts at the speed a C64 can receive with its screen on.  UI- makes it send
; faster and UI+ sets it back.  A VIC-20 can receive at the faster speed, and a C64 only
; with its screen off.  A 1540 always sends at the faster speed, and takes both as UI.
; In a 1571 neither changes the mode U0>M1 selects.
cmd_fast:       .byte "UI-"
cmd_fast_len    = * - cmd_fast
cmd_slow:       .byte "UI+"
cmd_slow_len    = * - cmd_slow

; Suspend mode uses this, so it is in RAM.

.segment "IMG2DATA"

.macro DRV_REQUEST type, length, handler
    .byte type, length
    .word handler - 1
.endmacro

drv_requests:
    DRV_REQUEST REQ_IDENTIFY,      4,  req_identify
    DRV_REQUEST REQ_READ,          16, req_sectors
    DRV_REQUEST REQ_WRITE,         16, req_sectors
    DRV_REQUEST REQ_WRITE_SET,     20, req_sectors
    DRV_REQUEST REQ_READ_SET,      20, req_sectors
    DRV_REQUEST REQ_FORMAT_TRACK,  20, req_sectors
    DRV_REQUEST REQ_LIST_DRIVES,   4,  req_list_drives
    DRV_REQUEST REQ_DRIVE_COMMAND, 8,  req_drive_command
    .byte 0

.ifndef CONFIG_DM_IN_PLACE
.segment DM_SERVED_CODE
    .include "dm_transfer.s"
.ifndef CONFIG_CBM_IEEE488
    .include "dm_models.s"
.endif
    .include "dm_request_check.s"
    .include "dm_request.s"
    .include "dm_transfer_check.s"
.ifndef REMOTE_list_entry
.segment DM_LIST_CODE
    .include "dm_drive_list.s"
.endif
.endif
