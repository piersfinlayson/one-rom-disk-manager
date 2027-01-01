; drive_test.s — calls each routine in dos_defs.s for the MAME test
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; drive_test.lua writes a request to the mailbox and sets mb_go.  This runs
; the request, writes the result to the mailbox and clears mb_go.
;
; The sector requests work through mb_list, a track and sector for each.  They
; write mb_begin before each sector and mb_end after it.  The script times each
; sector from those writes.  It also fills mb_buffer at mb_begin and reads it
; at mb_end, so a whole disk is tested without the memory for one.

    .include "dos_defs.s"

.import bus_init
.import dos_find
.import dos_id
.import dos_command
.import dos_status
.import dos_open
.import dos_read_sector
.import dos_write_sector
.import dos_send_buffer
.import dos_write_buffer
.import dos_verify_sector
.import dos_reply
VAR_IMPORT reply_room

.export test_run
.export bus_waiting
.export bus_start

; Pointer into mb_list, above the drive code's zero page.
ZP_LIST     = CONFIG_CBM_ZP_BASE + CBM_ZP_LENGTH

; ---------------------------------------------------------------------------
.segment "MAILBOX"
; ---------------------------------------------------------------------------

.export mb_go, mb_op, mb_arg, mb_count, mb_begin, mb_end
.export mb_result, mb_carry, mb_waits, mb_limit, mb_ready, mb_cmd, mb_buffer, mb_list

mb_go:      .res 1              ; set to start a request
mb_op:      .res 1              ; index into op_lo and op_hi
mb_arg:     .res 1              ; A for the routine
mb_count:   .res 2              ; sectors in mb_list
mb_begin:   .res 1
mb_end:     .res 1              ; the sector's error, or 0
mb_result:  .res 1              ; A from the routine
mb_carry:   .res 1              ; carry from the routine, in bit 7
mb_waits:   .res 1              ; calls to bus_waiting in the request
mb_limit:   .res 1              ; calls that end a wait
mb_ready:   .res 1              ; MB_READY once the program runs
mb_cmd:     .res 64             ; the text for dos_command
mb_buffer:  .res 256
mb_list:    .res 1600

MB_READY    = $A5
ERR_DIFFERS = 1                 ; in mb_end, from verify_list

; ---------------------------------------------------------------------------
.bss
; ---------------------------------------------------------------------------

sector_op:  .res 1              ; '1' reads, '2' writes, '3' writes the buffer
                                ; and '4' verifies

; ---------------------------------------------------------------------------
.code
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; test_run — runs requests until the machine stops.
; ---------------------------------------------------------------------------

test_run:
    jsr bus_init
    lda #0
    sta mb_go
    sta reply_room              ; 256
    sta DOS_DRIVE
    lda #DOS_DEVICE_FIRST
    sta DOS_DEVICE
    lda #MB_READY
    sta mb_ready
@idle:
    lda mb_go
    beq @idle

    lda #<mb_buffer
    sta DOS_BUF_PTR
    lda #>mb_buffer
    sta DOS_BUF_PTR + 1
    lda #<mb_cmd
    sta DOS_CMD_PTR
    lda #>mb_cmd
    sta DOS_CMD_PTR + 1
    lda #0
    sta mb_waits
    jsr dispatch
    sta mb_result
    ror mb_carry
    lda #0
    sta mb_go
    beq @idle                   ; always taken

dispatch:
    ldx mb_op
    lda op_hi, x
    pha
    lda op_lo, x
    pha
    lda mb_arg
    rts                         ; to the routine

; ---------------------------------------------------------------------------
; bus_start — there is always time.
bus_start:
    clc
    rts

; bus_waiting — counts the calls and ends the wait at mb_limit.
; Returns: carry set to end it
; Clobbers: A
; ---------------------------------------------------------------------------

bus_waiting:
    inc mb_waits
    lda mb_waits
    cmp mb_limit
    rts

; ---------------------------------------------------------------------------
; read_list, write_list, buffer_list, verify_list — run a sector routine for every sector
; in mb_list.  A drive error goes in mb_end and the next sector is tried.
; Returns: carry clear, or carry set and A = the BUS_ERR_ that stopped it
; ---------------------------------------------------------------------------

read_list:
    lda #'1'
    bne run_list                ; always taken
write_list:
    lda #'2'
    bne run_list                ; always taken
buffer_list:
    lda #'3'
    bne run_list                ; always taken
verify_list:
    lda #'4'
run_list:
    sta sector_op
    lda #<mb_list
    sta ZP_LIST
    lda #>mb_list
    sta ZP_LIST + 1
@sector:
    ldy #0
    lda (ZP_LIST), y
    sta DOS_TRACK
    iny
    lda (ZP_LIST), y
    sta DOS_SECTOR
    sta mb_begin
    jsr one_sector
    bcs @error
    lda #0
@error:
    sta mb_end
    cmp #BUS_ERR_ABSENT
    bcs @out

    lda ZP_LIST
    adc #2                      ; carry is clear
    sta ZP_LIST
    bcc @same_page
    inc ZP_LIST + 1
@same_page:
    lda mb_count
    bne @count_lo
    dec mb_count + 1
@count_lo:
    dec mb_count
    lda mb_count
    ora mb_count + 1
    bne @sector
    clc
@out:
    rts

one_sector:
    lda sector_op
    cmp #'2'
    bcc @read
    beq @write
    cmp #'4'
    beq @verify
    jmp dos_write_buffer
@verify:
    jsr dos_verify_sector
    bcs @out
    cmp #1                      ; carry set, and an error, if they differ
    lda #ERR_DIFFERS
@out:
    rts
@read:
    jmp dos_read_sector
@write:
    jmp dos_write_sector

; ---------------------------------------------------------------------------
.rodata
; ---------------------------------------------------------------------------

; The order is OPS in drive_test.lua.
.define OP_TABLE dos_find-1, dos_id-1, dos_command-1, dos_status-1, dos_open-1, read_list-1, write_list-1, dos_send_buffer-1, buffer_list-1, verify_list-1, dos_reply-1

op_lo:  .lobytes OP_TABLE
op_hi:  .hibytes OP_TABLE
