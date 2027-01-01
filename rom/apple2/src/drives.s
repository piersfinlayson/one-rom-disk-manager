; drives.s — the disk manager's requests on an Apple II's drives
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Provides drv_requests, which ../../6502/dm_defs.s describes.  Two kinds of drive are used, and a
; request on either is done by do_range:
;
;   Disk II   disk.s, a whole track in a turn.  Addresses are a track and sectors of 256 bytes.
;   Block     blocks.s, which calls the code in the card's ROM.  Addresses are blocks of 512 bytes.

    .include "dm_defs.s"
    .include "dm_module_defs.s"
    .include "drv_defs.s"
    .include "plat_defs.s"

.import dm_hdr
.import dm_len
.import dm_buf
.import dm_buf_size
.import dm_max_data
.import dm_done
.import ask_drives
.import call_own
.import transfer_block
.import act_text
.import bitmaps
.import dm_data
.import failed_drive
.import part_drive
.import dm_clear
.import dm_progress_begin
.import dm_progress
.import dm_elapsed
.import dm_now
.import bit_masks

.import plat_activity
.import job
.import plat_drive
.ifdef CONFIG_A2_IIC
.import plat_is_iic
.import own_drives
.endif

.import disk_start
.import disk_there
.import block_track
.import sizes_lo
.import sizes_hi
.importzp sizes_length
.import disk_track
.import disk_format
.import disk_identify
.import disk_off
.import block_count

.export drv_detect
.export drv_requests
.export drv_release
.export drv_list
.export drv_kinds
.export drv_activity
.export drv_count
.export kinds_lo
.export kinds_hi
.export range_kind
.export range_track
.export to_drive
.export to_track
.export rs_op
.export mark_sector
.export drv_failed
.export retries
.export rs_done
.export index_bit
.export finish
.export wait_for
.export wait_start
.export wait_limit
.export find
.export identify
.export transfer
.export drive_command
.export sector_result
.export drive_failed
.export finish_ok
.export finish_failed
.export card_error

TYPE_FLOPPY         = $02
TYPE_BLOCK          = $04
ADDRESSING_LBA      = $01
ADDRESSING_TRACK    = $02
GEN_RANDOM_SECTOR   = $02

; Offsets in a sector range
R_DRIVE             = 0
R_OPTION            = 1         ; GENERATOR or TO_DRIVE
R_SECTOR_SIZE       = 2
R_COUNT             = 4
R_ADDRESS           = 8
LEN_RANGE           = 16
R_TO_ADDRESS        = 16        ; COPY_TRACK

; Offsets in an ADDRESS
A_TRACK             = 0
A_SIDE              = 2
A_DRIVE_NUMBER      = 3
A_SECTOR            = 4
A_BLOCK             = 5         ; the low three bytes of an LBA

; Offsets in a test pattern request
P_PARAMS_LEN        = 16
P_PARAMS            = 20

F_ID                = 16        ; FORMAT_TRACK

LEN_IDENTIFY_RSP    = 92        ; with VOLUME
TB_SHORT            = TB_SIZE - TB_FLAGS
OP_WRITE_BUFFER     = OP_WRITE_SAME
OP_VERIFY           = OP_COMPARE

; TRANSFER's block, which every request for sectors uses
tb_range            = transfer_block + TB_RANGE
tb_flags            = transfer_block + TB_FLAGS
tb_timeout          = transfer_block + TB_TIMEOUT
tb_text_len         = transfer_block + TB_TEXT_LEN
tb_set              = transfer_block + TB_SET
tb_buffer           = transfer_block + TB_BUFFER
tb_failed           = transfer_block + TB_FAILED
tb_differs          = transfer_block + TB_DIFFERS
retries             = transfer_block + TB_RETRIES
rs_op               = tb_range + R_OPTION
tb_size             = tb_range + R_SECTOR_SIZE
tb_count            = tb_range + R_COUNT + 3
tb_address          = tb_range + R_ADDRESS
LEN_ENTRY           = 72
LEN_FAILURE         = 12
BITMAP_SIZE         = (CONFIG_DM_MAX_COUNT + 31) / 32 * 4

SECTORS             = 16
SECTORS_13          = 13
TRACK_LAST          = 39

MARK_NONE           = $FF

; ---------------------------------------------------------------------------
.bss
; ---------------------------------------------------------------------------

drv_list:       .res DRIVES_MAX ; handles, the lowest first
drv_kinds:      .res DRIVES_MAX ; KIND_
drv_changes:    .res 4          ; a bit for each drive.  See identify
drv_count:      .res 1
drv_activity:   .res 1          ; ACT_
drv_failed:     .res 1          ; set when a drive failed the request

drive_at:       .res 1          ; its place in drv_list
range_kind:     .res 1
range_track:    .res 1          ; for the display
to_drive:       .res 1
to_address:     .res 8
to_track            = to_address + A_TRACK + 1

rs_mark:        .res 1          ; the bitmap for a sector that fails, or MARK_NONE
rs_counted:     .res 1          ; 1 if each sector is added to dm_done, or 0
rs_left:        .res 1          ; the sectors of the set that don't have a result from a module
rs_total:       .res 1          ; and all of them
rs_index:       .res 1
rs_done:        .res BITMAP_SIZE        ; 0 for each of the set
request_pages:  .res 1          ; the data of a READ
wait_limit:     .res 1          ; seconds from WAIT_AT
transferring:   .res 1          ; set while TRANSFER's block is in use
card_error:     .res 1          ; from the code in the card's ROM, or 0
pattern:        .res 4
shifted:        .res 4

; ---------------------------------------------------------------------------
.segment CONFIG_A2_DRV_CODE
; ---------------------------------------------------------------------------

; ===========================================================================
; Finding the drives
; ===========================================================================

; ---------------------------------------------------------------------------
; drv_detect
; A card with a drive has three bytes in its ROM that ProDOS looks for, and one that is the kind.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

drv_detect:
    jsr disk_start
    lda #0
    sta drv_count
    sta ds_ptr
.ifdef CONFIG_A2_IIC
    lda plat_is_iic             ; a IIc's own drives are where a card's would be, in slots 5 and 6
    beq @cards
    lda #$C5
    sta ds_ptr + 1
    jsr own_drives
    ldx #KIND_NO_ROM
    bcs @own
    tay
    beq @slot_6
    ldx #KIND_35
@own:
    jsr add_drives
@slot_6:
    inc ds_ptr + 1
    bne @disk2                  ; always taken
@cards:
.endif
    lda #$C1
@slot:
    sta ds_ptr + 1
    ldx #2
@id:
    ldy card_at, x
    lda (ds_ptr), y
    cmp card_id, x
    bne @next
    dex
    bpl @id
    ldy #$FF
    lda (ds_ptr), y
    beq @disk2
    cmp #$FF
    beq @disk2_13
.ifdef CONFIG_DM_SLOTS
    ldx ZP_RAM                  ; the code for a card isn't loaded with less than 48 KB
    bne @next
.endif
    jsr block_count             ; A = the drives on the card, X = KIND_
    jsr add_drives
    jmp @next
@disk2_13:
    ldx #KIND_13
    .byte $2C                   ; BIT, over the next instruction
@disk2:
    ldx #KIND_DISK2
    lda #2
    jsr add_drives
    inc drv_handle
    jsr disk_there              ; carry set if its second drive isn't
    bcc @next
    ldy drv_count
    lda #KIND_ABSENT
    sta drv_kinds - 1, y
@next:
.ifdef CONFIG_A2_IIC
    lda plat_is_iic
    bne @out
.endif
    inc ds_ptr + 1
    lda ds_ptr + 1
    cmp #$C8
    bne @slot
@out:
    rts

; add_drives — adds A drives of kind X in the slot of ds_ptr.  drv_x and drv_handle are the
; first's.  Clobbers A, X, Y.
add_drives:
    sta left
    txa
    pha
    lda ds_ptr + 1
    asl a
    asl a
    asl a
    asl a
    sta drv_x
    sta drv_handle
    tax
    ldy drv_count
@drive:
    txa
    sta drv_list, y
    pla
    pha
    sta drv_kinds, y
    inx
    iny
    dec left
    bne @drive
    sty drv_count
    pla
    rts

; ---------------------------------------------------------------------------
; drv_release — turns the motors off, for the machine's own ROM.
; ---------------------------------------------------------------------------

drv_release:
    jmp disk_off

; ===========================================================================
; Checking a request
; ===========================================================================

; ---------------------------------------------------------------------------
; check_drive
; Input: A = a drive handle
; Returns: carry clear, Y = its place in drv_list and A = KIND_, or carry set and A = ST_NO_DRIVE
; ---------------------------------------------------------------------------

check_drive:
    ldy drv_count
@look:
    dey
    bmi @none
    cmp drv_list, y
    bne @look
    lda drv_kinds, y
    cmp #KIND_ABSENT
    bcs @none
    rts
@none:
    lda #ST_NO_DRIVE
    sec
    rts

    .include "dm_request.s"
.ifdef CONFIG_DM_SLOTS
.import set_bits
.endif

; ---------------------------------------------------------------------------
; check_range
; Checks the range in TRANSFER's block, and copies it to the variables of the ROM's own drive code.  A module
; checks the address for its own drive.
; Returns: carry clear, or carry set and A = STATUS
; Clobbers: A, X
; ---------------------------------------------------------------------------

check_range:
    lda tb_range + R_DRIVE
    sta range_drive
    bmi @fields
    sty DM_TMP
    jsr check_drive
    ldy DM_TMP
    bcs range_out
    sta range_kind
@fields:
    lda tb_size + 1
    ora tb_range + R_COUNT
    ora tb_range + R_COUNT + 1
    ora tb_range + R_COUNT + 2
    bne @bad
    lda tb_count
    beq @bad
    sta range_count
    lda range_drive
    bmi own_range
    lda range_kind
    cmp #KIND_BLOCK             ; carry set for blocks
    lda #1
    adc #0
    cmp tb_size
    beq use_address
@bad:
    jmp bad_range
use_address:
    lda tb_address + A_TRACK + 1
    sta range_block
    lda tb_address + A_SECTOR + 1
    sta range_sector
    lda range_kind
    lsr a
    beq check_address
    lda tb_address + A_BLOCK + 2        ; high byte first in the request
    sta range_block
    lda tb_address + A_BLOCK + 1
    sta range_block + 1
    lda tb_address + A_BLOCK
    sta range_block + 2
check_address:                  ; Apple's code checks a block's number
    lda tb_address + A_TRACK    ; these are 0 in a block's number too
    ora tb_address + A_SIDE
    ora tb_address + A_DRIVE_NUMBER
    ora tb_address + A_SECTOR
    cmp #1
    bcs past_range
    lda range_kind
    lsr a
    bne block_address
    lda tb_address + A_TRACK + 1
    cmp #TRACK_LAST + 1
    bcs past_range
    lda tb_address + A_SECTOR + 1
    adc tb_count                ; carry is clear
    bcs past_range
    cmp #SECTORS + 1
    bcc range_out
past_range:
    lda #ST_OUT_OF_RANGE
range_out:
    rts
block_address:
    lda tb_address + A_TRACK + 1
    cmp #1
    bcs past_range
    rts
own_range:
    lda #KIND_MODULE
    sta range_kind
    lda tb_size
    beq bad_range
    clc
    rts
bad_range:
    lda #ST_BAD_REQUEST
    sec
    rts
.assert range_sector = range_block + 1, error, "use_address stores to both"

; ===========================================================================
; Doing a request
; ===========================================================================

; ---------------------------------------------------------------------------
; begin
; Starts a request on a drive: PROGRESS, the bitmaps and what run_sectors has as input.
; Input: drv_activity
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

begin:
    lda #0
    sta failed_drive
    sta card_error
    sta drv_failed
    lda #1
    sta rs_counted
    lda #MARK_NONE
    sta rs_mark
    lda range_count
    jsr dm_progress_begin
    ; fall through

; clear_bitmaps — for a new request.  Clobbers A, X.
clear_bitmaps:
    ldx #BITMAP_SIZE * 2 - 1
    lda #0
@clear:
    sta bitmaps, x
    dex
    bpl @clear
    rts

; show — the display has the drive and the track in use.  Clobbers A, X, Y.
show:
    ldx range_block             ; the track, or for blocks NO_TRACK until block_track finds it
    lda range_kind
    cmp #KIND_BLOCK
    bcc @track
    ldx #NO_TRACK
@track:
    stx range_track
    bcc @show
    cmp #KIND_MODULE            ; a II with 32 KB of RAM doesn't have block_track
    beq @show
    jsr block_track
@show:
    jmp plat_activity

; ---------------------------------------------------------------------------
; run_sectors
; Does the operation in TRANSFER's block.  A module does it if one controls the drive.  Otherwise the code
; here does.
; Input: transfer_block, rs_mark, rs_counted, and what check_range sets
; Returns: carry clear and A = ST_OK, or carry set and A = STATUS
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

run_sectors:
    lda #TB_SIZE
    sta transfer_block + 1
    lda #0
    sta transfer_block
    sta retries
    sta tb_text_len
    jsr wait_start
    sta tb_timeout
    ldx #3
@address:
    lda results, x
    sta tb_failed, x
    dex
    bpl @address
    jsr set_to_do
    inc transferring
    jsr show
    lda #0
    jsr job
    lda dm_done
    pha
    lda #<transfer_block
    sta api_a
    lda #>transfer_block
    sta api_x
    lda range_drive
    sta api_y
    lda #DRIVE_TRANSFER
    jsr ask
    bcs @not_done
    lda rs_left                 ; each has to have a result
    beq @done
    lda #ST_DRIVE_ERROR
    bne @out                    ; always taken
@not_done:
    cmp #ST_UNSUPPORTED
    bne @out
    lda range_kind
    eor #KIND_MODULE
    beq @unsupported
    lda rs_left                 ; a module has done some of it, and it has the data in an order that isn't known
    cmp rs_total
    bne @some
    lda rs_op
    cmp #OPS
    bcs @unsupported
    jsr check_range             ; the variables again, because a module can have used another drive
    lda rs_op
    beq @check                  ; OP_READ
    cmp #OP_COMPARE
    beq @check
    lda range_drive
    jsr change_bit
    and drv_changes, x          ; see identify
    beq @check
    lda #ST_MEDIA_CHANGED
    bne @out                    ; always taken
@some:
    lda #ST_DRIVE_ERROR
    bne @out                    ; always taken
@check:
    lda tb_buffer
    sta rs_buffer
    lda tb_buffer + 1
    sta rs_buffer + 1
    jsr use_drive
    bne @unsupported            ; its module isn't loaded
    lda rs_op
    cmp #OP_FORMAT
    bne @track
    ldy #0
    lda tb_buffer
    sta ds_ptr
    lda tb_buffer + 1
    sta ds_ptr + 1
    iny
    lda (ds_ptr), y             ; the volume number
    jsr disk_format
    jmp @own
@track:
    jsr disk_track              ; calls mark_sector for each sector that fails
    jmp @own
@own:
    bcs @out
@done:
    lda #ST_OK
    beq @out
@unsupported:
    lda #ST_UNSUPPORTED
@out:
    tax
    pla
    ldy rs_counted              ; what was done before, if this isn't counted
    bne @counted
    sta dm_done
@counted:
    txa                         ; its STATUS
    pha
    cmp #1
    lda #JOB_AFTER / 2
    rol a                       ; and JOB_FAILED
    jsr job
    pla
    dec transferring            ; JOB can't call TRANSFER
    cmp #1                      ; carry set unless it is ST_OK
    rts

; wait_start — allows the time for a sector, for poll.  Returns it in A, in seconds.  Clobbers X, Y.
; wait_for — A seconds.
wait_start:
    lda dm_hdr + F_TYPE
    cmp #TYPE_NONE              ; screen_update's.  A client has to have an answer within 3 seconds
    lda #30
    bcc wait_for
    lda #1                      ; which screen_update has started
    rts
wait_for:
    sta wait_limit
    ldy #WAIT_AT
    jsr dm_now
    lda wait_limit
    rts

results:
    .word bitmaps, bitmaps + BITMAP_SIZE

; ask — calls DRIVE routine A for drive api_y, in its own module or in each.  Returns as ask_drives.
ask:
    ldy api_y
    bmi @own
    jmp ask_drives
@own:
    jmp call_own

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

; change_bit — X = the byte in drv_changes for drive A, and A = its bit.  Clobbers Y, DM_TMP.
change_bit:
    tay
    and #$70
    lsr a
    lsr a
    sta DM_TMP                  ; 4 for each slot
    tya
    and #3
    ora DM_TMP
    jmp index_bit

; use_drive — the range's drive and track, for disk.s and blocks.s.  Returns Z set for a Disk II.  Clobbers A.
use_drive:
    lda range_drive
    and #$F0
    sta drv_x
    lda range_block
    sta drv_track
    lda range_kind
    lsr a
    rts

; ---------------------------------------------------------------------------
; mark_sector
; disk_track and block_do call this for a sector that failed.
; Input: A = the sector, from 0 at the start of the range, and X = RES_
; Returns: carry clear, or carry set if the request is to end
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

mark_sector:
    ldy rs_mark
    iny
    beq @end
    pha
    and #7
    tay
    pla
    lsr a
    lsr a
    lsr a
    cpx #RES_DIFFERS
    bcs @differs
    adc rs_mark
    bcc @bitmap                 ; always taken
@differs:
    adc #BITMAP_SIZE - 1        ; carry is set
@bitmap:
    tax
    lda bitmaps, x
    ora bit_masks, y
    sta bitmaps, x
    clc
    rts
@end:
    sec
    rts

; ---------------------------------------------------------------------------
; finish, finish_ok, finish_failed, drive_failed
; End a request on a drive.
; Input: finish, A = STATUS.  finish_ok is for ST_OK.  finish_failed, A = STATUS and dm_done = the sectors done.
;        drive_failed, A = STATUS and X = the sectors done
; Returns: A = STATUS
; Clobbers: X, Y
; ---------------------------------------------------------------------------

drive_failed:
    stx dm_done
finish_failed:
    cmp #ST_DRIVE_ERROR
    bcc finish                  ; it doesn't have a payload
    pha
    sta drv_failed
    ldx #LEN_FAILURE
    jsr dm_clear                ; and sets dm_len
    jsr dm_elapsed
    sta dm_buf + 7
    stx dm_buf + 6
    lda card_error
    sta dm_buf + 2
    lda failed_drive
    sta dm_buf + 3
    lda dm_done
    sta dm_buf + 5
    lda retries
    sta dm_buf + 9
    pla
    .byte $2C                   ; BIT, over the next instruction
finish_ok:
    lda #ST_OK
finish:
    pha
    lda #ACT_IDLE
    sta drv_activity
    jsr plat_activity
    pla
    rts

; ===========================================================================
; The requests
; ===========================================================================

req_identify:
    lda #ACT_IDLE               ; the display is for requests on sectors
    sta drv_activity
    sta range_count
    jsr begin
    ldy dm_buf + R_DRIVE
    lda #<(dm_buf - I_RESPONSE)
    ldx #>(dm_buf - I_RESPONSE)
    jsr identify
    bcs @failed
    lda #LEN_IDENTIFY_RSP
    sta dm_len
    jmp finish_ok
@failed:
    jmp finish_failed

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
    ldy #I_RESPONSE + LEN_IDENTIFY_RSP - 1
@empty:
    lda #' '
    cpy #I_RESPONSE + 88        ; VOLUME
    bcs @zero
    cpy #I_RESPONSE + 20        ; MODEL, SERIAL and FIRMWARE
    bcs @store
@zero:
    lda #0
@store:
    sta (api_a), y
    dey
    bpl @empty
    ldy #1
    lda #I_RESPONSE + LEN_IDENTIFY_RSP
    sta (api_a), y
    lda api_y
    bmi @module
    jsr check_drive
    bcs @out
    sta range_kind
    sty drive_at
    lda api_y
    sta range_drive
    jsr use_drive
    beq @disk2
    lda #TYPE_BLOCK
    ldx #2                      ; 512 bytes
    jsr @type
    jmp @model                  ; its module has the rest
@disk2:
    lda #TYPE_FLOPPY
    ldx #1                      ; 256 bytes
    jsr @type
    jsr disk_identify           ; FLAGS, DETECTS, SECTORS_PER_TRACK and VOLUME
@model:
    ldx range_kind
    lda kinds_lo, x
    sec                         ; its place is this far into the block
    sbc #I_RESPONSE + 20
    sta ds_ptr
    lda kinds_hi, x
    sbc #0
    sta ds_ptr + 1
    ldy #I_RESPONSE + 20
@char:
    lda (ds_ptr), y
    beq @named
    sta (api_a), y
    iny
    bne @char                   ; always taken
@named:
    lda #DRIVE_IDENTIFY
    jsr ask_drives
    jsr block_kind
    ; If a module detects that the disk is changed, the client doesn't check it before a write.  So the code here, which
    ; can't detect it, doesn't write to the drive until the client identifies it again without the module.
    lda api_y
    jsr change_bit
    sta DM_TMP
    ora drv_changes, x
    pha
    ldy #I_DETECTS
    lda (api_a), y
    and #DETECTS_CHANGE
    cmp #1                      ; carry set if it has it
    pla
    bcs @detects
    ldy dm_hdr + F_TYPE         ; a module can identify it too
    cpy #REQ_IDENTIFY
    bne @identified
    eor DM_TMP
@detects:
    sta drv_changes, x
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
@type:                          ; TYPE and SECTOR_SIZE
    ldy #I_RESPONSE
    sta (api_a), y
    iny
    iny
    txa
    sta (api_a), y
    rts

; ---------------------------------------------------------------------------

; block_kind — a block drive's kind, from the capacity that its module filled in.  Clobbers A, X, Y.
block_kind:
    lda range_kind              ; the capacity that its module filled in is the kind of a block drive
    lsr a
    beq @same
    ldy #I_RESPONSE + 15
    lda (api_a), y
    sta tb_text_len
    dey
    lda (api_a), y
    ora tb_text_len
    beq @same                   ; no module, or no disk
    lda (api_a), y
    ldx #sizes_length - 1
@size:
    cmp sizes_hi, x
    bne @next
    lda tb_text_len
    cmp sizes_lo, x
    beq @found
    lda (api_a), y
@next:
    dex
    bpl @size
    ldx #<(KIND_BLOCK - KIND_35)
@found:
    txa
    clc
    adc #KIND_35
    ldy drive_at
    cmp drv_kinds, y
    beq @same
    sta drv_kinds, y
    jsr plat_drive
@same:
    rts

; ---------------------------------------------------------------------------

req_list_drives:                ; one drive in each response
    lda #<dm_buf
    ldx #>dm_buf
    ldy dm_buf
    jsr find
    bcs @done
    lda #LEN_ENTRY
    sta dm_len
@done:
    lda #ST_OK
    rts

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
    tya
    bmi @modules
    ldx #0
@look:
    cpx drv_count
    bcs @first
    lda drv_list, x
    cmp api_y
    bcc @next
    lda drv_kinds, x
    cmp #KIND_ABSENT
    bcc @rom
@next:
    inx
    bne @look                   ; always taken
@rom:
    jsr list_entry
    lda #DRIVE_LIST
    jsr ask_drives              ; each can add to it
    clc
    rts
@first:
    lda #$80
    sta api_y
@modules:
    ; fall through to find_own
.ifdef CONFIG_DM_SLOTS
    jmp find_own
.import find_own
.export empty_entry
.else
    .include "find_own.s"
.endif

; empty_entry — what every entry has at api_a and api_x.  Clobbers A, Y.
empty_entry:
    ldy #LEN_ENTRY - 1
@copy:
    lda #0
    cpy #entry_len
    bcs @store
    lda entry, y
@store:
    sta (api_a), y
    dey
    bpl @copy
    rts

; list_entry — the entry for place X in drv_list.  Clobbers A, Y.
list_entry:
    jsr empty_entry
.ifdef CONFIG_DM_SLOTS
    lda ZP_RAM
    cmp #RAM_16
    bcc @room
    ldy #24 + 2
    lda #1 << (REQ_FORMAT_TRACK - 16) | 1 << (REQ_WRITE_SET - 16)
    sta (api_a), y
@room:
.endif
    lda drv_kinds, x
    lsr a
    beq @disk2
    ldy #24 + 2                 ; a block drive has no FORMAT_TRACK or COPY_TRACK
    lda #1 << (REQ_WRITE_SET - 16)
    sta (api_a), y
    ldy #3
    lda #TYPE_BLOCK
    sta (api_a), y
    iny
    lda #ADDRESSING_LBA
    sta (api_a), y
@disk2:
    lda drv_list, x
    ldy #2                      ; DRIVE
    sta (api_a), y
    pha
    and #$0F
    clc
    adc #'1'
    ldy #11                     ; NAME, for example S6D1, is at 8
    sta (api_a), y
    pla
    lsr a
    lsr a
    lsr a
    lsr a
    ora #'0'
    ldy #9
    sta (api_a), y
    rts

; ---------------------------------------------------------------------------

; READ, WRITE, WRITE_SET and FORMAT_TRACK
req_sectors:
    jsr request_check
    tax
    bne rw_out
    lda dm_hdr + F_TYPE
    cmp #REQ_FORMAT_TRACK
    bne @start
    lda range_kind              ; a module checks its own drive's
    cmp #KIND_MODULE
    beq @start
    lda range_sector
    bne @bad
    lda range_count             ; 13 is for a disk from before DOS 3.3
    cmp #SECTORS
    beq @start
    cmp #SECTORS_13
    bne @bad
@start:
    jsr begin
    jsr run_sectors
    bcs @failed
    jsr request_done
    jmp finish_ok
@failed:
    jmp finish_failed
@bad:
    lda #ST_BAD_REQUEST
rw_out:
    rts

; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------

req_drive_command:
    lda #ACT_COMMAND
    sta drv_activity
    lda #0
    sta range_count
    jsr begin
    lda #<(dm_buf - 2)
    ldx #>(dm_buf - 2)
    jsr drive_command
    bcs @failed
    lda #4
    sta dm_len
    jmp finish_ok
@failed:
    jmp finish_failed

; ---------------------------------------------------------------------------
; drive_command — DRIVE_COMMAND.  The code here has only the command that formats a 3.5 inch disk.  A hard disk
; isn't formatted, although its card may be able to.
; Input: A/X = the block: its size, high byte first, and DRIVE_COMMAND's payload, which its response
;        goes over
; Returns: carry clear, or carry set and A = STATUS
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

drive_command:
    sta api_a
    stx api_x
    ldy #2
    lda (api_a), y
    sta api_y
    lda #DRIVE_COMMAND
    jsr ask
    bcc @out
@out:
    rts
@unsupported:
    lda #ST_UNSUPPORTED
@fails:
    sec
    rts

; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
.segment CONFIG_A2_DRV_DATA
; ---------------------------------------------------------------------------

card_at:
    .byte $01, $03, $05
card_id:
    .byte $20, $00, $03

; The model of a drive, by KIND_, for IDENTIFY and the display
.ifdef CONFIG_A2_IIC
.define KINDS str_disk2, str_disk2, str_hard, str_35, str_35, str_35, str_module, str_absent, str_no_rom
.else
.define KINDS str_disk2, str_disk2, str_hard, str_35, str_35, str_35, str_module, str_absent
.endif
kinds_lo:
    .lobytes KINDS
kinds_hi:
    .hibytes KINDS
str_disk2:      .byte "Disk II", 0
str_hard:       .byte "Hard disk", 0
str_35:         .byte "3.5 inch disk", 0
str_absent:     .byte "Not detected"
str_module:     .byte 0
.ifdef CONFIG_A2_IIC
str_no_rom:     .byte "Apple ROM image not found", 0
.endif

; A LIST_DRIVES entry for a Disk II, less the zeros after it.
entry:
    .byte 0, LEN_ENTRY, 0, TYPE_FLOPPY, ADDRESSING_TRACK, 0, 0, 0
    .byte "S D             "
    .byte 1 << REQ_IDENTIFY | 1 << REQ_READ | 1 << REQ_WRITE | 1 << REQ_WRITE_TEST
    .byte 1 << (REQ_VERIFY_TEST - 8)
    .byte 1 << (REQ_COPY_TRACK - 16) | 1 << (REQ_FORMAT_TRACK - 16) | 1 << (REQ_WRITE_SET - 16)
    .res 13
    .byte 1 << GEN_RANDOM_SECTOR
entry_len       = * - entry

.macro DRV_REQUEST type, length, handler
    .byte type, length
    .word handler - 1
.endmacro

drv_requests:
    DRV_REQUEST REQ_IDENTIFY,      4,  req_identify
    DRV_REQUEST REQ_READ,          16, req_sectors
    DRV_REQUEST REQ_WRITE,         16, req_sectors
    DRV_REQUEST REQ_WRITE_SET,     20, req_sectors
    DRV_REQUEST REQ_LIST_DRIVES,   4,  req_list_drives
    DRV_REQUEST REQ_FORMAT_TRACK,  20, req_sectors
    DRV_REQUEST REQ_DRIVE_COMMAND, 12, req_drive_command
    .byte 0

    .include "module_drives.s"
