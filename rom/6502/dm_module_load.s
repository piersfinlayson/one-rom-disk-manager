; dm_module_load.s — the module loader: RAM slots, a module's parts and its place
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Include this in the segment it runs from, after dm_defs.s, dm_module_defs.s and a macro
; SLOT_COMMAND number, group, routine that sends an RBCP command with five arguments.  On a
; machine that runs code in place it is in image 2, so it uses only RAM and RBCP.
;
; Each module_ routine returns A = STATUS, or for module_part 0 if the part is right.

.ifdef CONFIG_MODULE_SLOT_PAGE
; module_writing — module_out has the modules that run from the slot that is about to be written, or the next, which the
; pages can go on in.  Returns A = STATUS.  Clobbers X, Y.
module_writing:
.ifdef CONFIG_DM_IN_PLACE       ; the fields of a request that is too long for dm_buf are in the data buffer
    lda #<dm_buf
    sta mz_ram
    lda dm_received
    sta mz_ram + 1
    ldy #W_DATA - 1
@field:
    lda (mz_ram), y
    sta dm_buf, y
    dey
    bpl @field
.endif
    jsr slot_free
    bne slot_out
    lda #0
    sta module_out
    ldy #MODULES - 1
@module:
    lda module_slot, y
    beq @next
    eor dm_buf + W_SLOT
    cmp #2
    bcs @next
    lda bit_masks, y
    ora module_out
    sta module_out
@next:
    dey
    bpl @module
    lda #ST_OK
    rts
.endif

; slot_free — ST_OK if the slot that is about to be written is one that MODULE_INFO has as free, and not the ROM's
; own.  Clobbers X, Y.
slot_free:
    jsr first_slot
    lda #ST_BAD_REQUEST
    bcs slot_out
    cpx dm_buf + W_SLOT
    beq @free
    bcs slot_out
@free:
    lda #ST_OK
slot_out:
    rts

; ---------------------------------------------------------------------------
; module_write — MODULE_WRITE.  What is written isn't checked here.  A module's pages have a
; CRC-32 in MODULE_START, and a part's are in its record.
; Clobbers: X, Y
; ---------------------------------------------------------------------------

module_write:
.ifndef CONFIG_MODULE_SLOT_PAGE ; or module_writing has done it
    jsr slot_free
    bne slot_out
.endif
    lda dm_buf + W_SLOT
    sta mz_number
.ifdef CONFIG_MODULE_LOADS_IMAGE
    lda dm_buf + W_IMAGE
    beq @pages
    lda image1_flash
    sta rbcp_arg1
    lda mz_number
    sta rbcp_arg0
    SLOT_COMMAND RBCP_CMD_LOAD_SLOT, RBCP_GRP_MODIFY, , 2
    lda #0
    bcs @not_loaded             ; module_own copies them
    lda mz_number
@not_loaded:
    sta image1_loaded
@pages:
.endif
    lda dm_buf + W_PAGE
    sta mz_slot + 1
    lda #<(dm_buf + W_DATA)
    sta mz_ram
.ifdef CONFIG_DM_IN_PLACE
    lda dm_received             ; the page of a request that is too long for dm_buf
.else
    lda #>(dm_buf + W_DATA)
.endif
    sta mz_ram + 1
    lda dm_hdr + F_LEN          ; LEN is W_DATA and whole pages
    sta mz_left
    beq @written
    jsr slot_write
@written:
    ldy dm_buf + W_PLACE        ; the module now has these parts
    cpy #MODULES
    bcs @ok
    lda module_page, y
    beq @bad
    sta mz_ram + 1
    lda #0
    sta mz_ram
    ldy #H_LOADED + 1
    ldx #1
@loaded:
    lda (mz_ram), y
    ora dm_buf + W_LOADED, x
    sta (mz_ram), y
    dey
    dex
    bpl @loaded
@ok:
    lda #ST_OK
    rts
@bad:
    lda #ST_BAD_MODULE
    rts

.ifdef CONFIG_DM_IN_PLACE       ; dm_received is dm_buf's page
.assert >(dm_buf + W_DATA) = >dm_buf, lderror, "module_write has the wrong page"
.endif

; ---------------------------------------------------------------------------
; get_header — mz_ram -> the header of the module in place Y.  A module that runs from its slot has
; it in the back channel.
; Returns: carry set if One ROM doesn't have the module's slot any more
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

get_header:
    ldx #0
    stx mz_ram
    lda module_page, y
    sta mz_ram + 1
.ifdef CONFIG_MODULE_SLOT_PAGE
    lda module_slot, y
    beq @ram
    sta mz_number
    stx mz_slot
    lda mz_ram + 1              ; it's in the slot at the offset that it runs at
    and #>CONFIG_ROM_SIZE - 1
    sta mz_slot + 1
    lda #<RBCP_DATA_ADDR
    sta mz_ram
    lda #>RBCP_DATA_ADDR
    sta mz_ram + 1
    txa                         ; 256 bytes
    jsr slot_arguments
    SLOT_COMMAND RBCP_CMD_SLOT_PEEK, RBCP_GRP_READ, rbcp_cmd_slot_peek
    rts
@ram:
.endif
    clc
    rts

; ---------------------------------------------------------------------------
; module_list — MODULE_LIST.  It has the modules from the place in the request on, as many as 256 bytes hold.  A
; module whose slot has gone is taken out of its place.
; Clobbers: X, Y
; ---------------------------------------------------------------------------

module_list:
    lda dm_buf
    pha
    ldx #LIST_ENTRIES
    jsr dm_clear                ; and sets dm_len
    lda #LEN_PLACE
    sta dm_buf + LIST_LENGTH
    ldx #NUMBERS_FAILED / 8 - 1
@failed:
    lda module_failed, x
    sta dm_buf + LIST_FAILED, x
    dex
    bpl @failed
    pla
    tay
@module:
    cpy #MODULES
    bcs @end
    lda module_page, y
    beq @next
    lda dm_len
    cmp #<(256 - LEN_PLACE + 1)
    bcs @end
    tya
    pha
    jsr get_header
    pla
    pha
    tay
    bcs @gone
    ldx dm_len
    sta dm_buf, x
    lda module_slot, y
    sta dm_buf + 1, x
    lda #0
    sta dm_buf + 2, x
    sta dm_buf + 3, x
    tay
@byte:
    lda (mz_ram), y
    sta dm_buf + 4, x
    inx
    iny
    cpy #H_KEPT
    bne @byte
    inx
    inx
    inx
    inx
    stx dm_len
    bne @back                   ; always taken
@gone:
    lda #0
    sta module_page, y
    sta module_groups, y
    sta module_screens, y
@back:
    pla
    tay
@next:
    iny
    bne @module                 ; always taken
@end:
    lda #ST_OK
    rts

; ---------------------------------------------------------------------------
; module_check — the build in a MODULE_START, and which modules are
; removed: those in S_REMOVE, one with its number, and each that has memory or a slot that it has.
; Returns: bit n of module_out is 1 if module n is one of those.  module_new
; Clobbers: X, Y
; ---------------------------------------------------------------------------

NEW             = dm_buf + S_HEADER

module_check:
    lda #0                      ; START can take 30 seconds, and sends PROGRESS
    jsr dm_progress_begin
    lda dm_buf + S_HEADER + H_NUMBER + 1
    cmp #1                      ; carry set for a number above 255, which isn't recorded
    lda dm_buf + S_HEADER + H_NUMBER
    bcc @number
    lda #$FF
@number:
    sta module_new
    ldx #3
@build:
    lda dm_buf + S_BUILD, x
    cmp CONFIG_IMAGE2_BUILD, x
    bne @no
    dex
    bpl @build
    lda dm_buf + S_REMOVE
    sta module_out
    ldy #MODULES - 1
@module:
    sty mz_byte
    lda module_page, y
    beq @next
    jsr get_header
    bcs @remove
    ldy #H_NUMBER
    lda (mz_ram), y
    cmp NEW + H_NUMBER
    bne @areas
    iny
    lda (mz_ram), y
    cmp NEW + H_NUMBER + 1
    beq @remove
@areas:
    ldx #H_AREAS
@new:
    lda NEW, x
    beq @next                   ; after its last
    bmi @skip                   ; every module's
    ldy #H_AREAS
@old:
    lda (mz_ram), y
    beq @skip
    eor NEW, x
    bne @other
    iny                         ; its first less the old one's is less than how many the old one has
    lda NEW + 1, x
    sec
    sbc (mz_ram), y
    iny
    cmp (mz_ram), y
    dey
    bcc @remove
    lda (mz_ram), y             ; or the other way round.  Carry is set
    sbc NEW + 1, x
    cmp NEW + 2, x
    dey
    bcc @remove
@other:
    iny
    iny
    iny
    cpy #H_KEPT
    bcc @old
@skip:
    inx
    inx
    inx
    cpx #H_KEPT
    bcc @new
    bcs @next                   ; always taken
@remove:
    ldy mz_byte
    lda bit_masks, y
    ora module_out
    sta module_out
@next:
    ldy mz_byte
    dey
    bpl @module
    lda #ST_OK
    rts
@no:
    lda #ST_UNSUPPORTED
    rts

; ---------------------------------------------------------------------------
; module_copy — copies the module in a MODULE_START to its RAM, compares its CRC-32 and puts
; it in a place.
; Returns: module_place
; Clobbers: X, Y
; ---------------------------------------------------------------------------

module_copy:
    ldy #MODULES
@free:
    dey
    bmi module_full
    lda module_page, y
    bne @free
    sty module_place
.ifdef CONFIG_MODULE_ROOM
    jsr room_loaded             ; no request can use the new one's RAM from here on
    lda #<NEW
    sta mz_ram
    lda #>NEW
    sta mz_ram + 1
    jsr room_header
    jsr room_set
.endif
    lda #<(dm_buf + S_PART)
    ldx #>(dm_buf + S_PART)
    jsr read_part
    lda #ST_BAD_MODULE
    bcs @out
    ldy module_place
    lda NEW + H_SCREENS
    sta module_screens, y
    lda NEW + H_GROUPS
    sta module_groups, y
    lda dm_buf + S_SLOT
    sta module_slot, y
    lda dm_buf + S_PART + P_PAGE
    sta module_page, y
    tya                         ; START's input is its first handle
    asl a
    asl a
    asl a
    asl a
    ora #$80
    sta api_a
.assert OWN_HANDLES = 16, error, "module_copy has 16 handles for each place"
    lda #ST_OK
@out:
    rts
module_full:                    ; it could have used the memory of one that is loaded
    lda #ST_BAD_REQUEST
    rts

.ifdef CONFIG_MODULE_ROOM
; ---------------------------------------------------------------------------
; module_room — sets dm_buf_size and dm_max_data for the RAM between CONFIG_DM_DATA and the first page that a loaded
; module has, or the end of the expansion.  GET_CAPABILITIES calls it.  Without an 8K or larger one they don't change.
; Clobbers: A, X, Y
;
; room_loaded — mz_room = that page.  room_header makes it lower for the areas of the header at mz_ram.
; ---------------------------------------------------------------------------

module_room:
    jsr room_loaded
room_set:
    lda expansion
    cmp #8
    bcc @out
    lda mz_room
    clc                         ; the buffer starts part of the way through its first page
    sbc #>CONFIG_DM_DATA
    sta dm_buf_size + 1
    cmp #ROOM_SECTORS
    bcc @set
    lda #ROOM_SECTORS
@set:
    sta dm_max_data + 1
@out:
    rts
ROOM_SECTORS    = 40            ; MAX_SECTORS in dm_start.s
.assert <-CONFIG_DM_DATA >= 16 + (CONFIG_DM_MAX_COUNT + 31) / 32 * 4, error, "The range and the set of a WRITE_SET don't fit in the first page"

room_loaded:
    lda expansion               ; in KB, from page $20 on
    asl a
    asl a
    adc #$20                    ; carry is clear
    sta mz_room
    ldy #MODULES - 1
@module:
    sty mz_byte
    lda module_page, y
    beq @next
    jsr get_header
    bcs @next                   ; its slot is lost
    jsr room_header
@next:
    ldy mz_byte
    dey
    bpl @module
    rts

room_header:
    ldy #H_AREAS
@area:
    lda (mz_ram), y
    beq @out
    iny
    cmp #AREA_RAM
    bne @other
    lda (mz_ram), y
    cmp mz_room
    bcs @other
    sta mz_room
@other:
    iny
    iny
    cpy #H_KEPT
    bcc @area
@out:
    rts
.endif

; module_start_failed — records the number of a module whose START has failed.  Clobbers A, X, Y.
module_start_failed:
    lda module_new
    cmp #NUMBERS_FAILED
    bcs @out
    jsr index_bit
    ora module_failed, x
    sta module_failed, x
@out:
    rts

; ---------------------------------------------------------------------------
; module_part — PART, with the header in mz_part and the part in mz_byte.  If the part isn't
; right, One ROM can have restarted.  Its bit in H_LOADED is then 0, so the client sends it again.
; Returns: A = 0 if it is right, or 1
; Clobbers: X, Y
; ---------------------------------------------------------------------------

module_part:
    lda mz_byte
    pha
    lda mz_part + 1
    pha
    ldy #H_PARTS
    lda mz_byte
    asl a
    asl a
    asl a
    adc (mz_part), y            ; carry is clear
    sta mz_part
    jsr read_record
    pla
    sta mz_ram + 1
    pla
    bcs @lost
    lda #0
    rts
@lost:
    pha
    and #7
    tax
    pla
    lsr a
    lsr a
    lsr a
    ora #H_LOADED
    tay
.assert H_LOADED & 1 = 0, error, "module_part adds 0 or 1"
    lda #0
    sta mz_ram
    lda bit_masks, x
    eor #$FF
    and (mz_ram), y
    sta (mz_ram), y
    lda #1
    rts

.ifdef CONFIG_MODULE_SLOT_PAGE
; ---------------------------------------------------------------------------
; module_own — puts image 1's own pages in the slot that module module_place runs from: those from
; CONFIG_MODULE_OWN_PAGE, and the last, which starts the machine after a reset.  A page is read
; twice from image 1's slot, and read back.  Does nothing for a module that runs from RAM.
; Clobbers: X, Y
; ---------------------------------------------------------------------------

LAST_PAGE           = >CONFIG_ROM_SIZE - 1

module_own:
    ldy module_place
    lda module_slot, y
.ifdef CONFIG_MODULE_LOADS_IMAGE
    bne @own
    rts                         ; ST_OK
@own:
.else
    beq @out                    ; ST_OK
.endif
.if CONFIG_MODULE_OWN_PAGES > 0
    lda #CONFIG_MODULE_OWN_PAGE
.else
    lda #LAST_PAGE
.endif
@page:
    sta mz_own
    lda image1_slot
    jsr peek_own
.ifdef CONFIG_MODULE_LOADS_IMAGE
    bcc @copy
    jmp @wrong
.else
    bcs @wrong
.endif
@copy:                          ; X is 0
    lda RBCP_DATA_ADDR, x
    sta dm_buf, x
    inx
    bne @copy
    lda image1_slot
    jsr same_own
    bne @wrong
    ldy module_place
.ifdef CONFIG_MODULE_LOADS_IMAGE
    lda module_slot, y
    cmp image1_loaded
    bne @not_there
    stx image1_loaded           ; X is 0
    jsr same_own                ; one page is enough to compare, because One ROM has put all of the image there
    bne @different
    lda #LAST_PAGE
    bne @page                   ; always taken
@different:
    ldy module_place
@not_there:
.endif
    lda mz_own
    cmp #LAST_PAGE
    bne @write
.if .defined(MODULE_LAST_PAGE)   ; image 1 doesn't have the code for that
.import last_page
    ldx #MODULE_LAST_PAGE - 1
@code:
    lda last_page, x
    sta dm_buf, x
    dex
    bpl @code
.elseif .defined(CONFIG_DM_IN_PLACE)       ; image 2's has the code for that
@last:                          ; X is 0
    lda last_page, x
    sta dm_buf, x
    inx
    bne @last
.endif
    lda module_slot, y
    sta dm_buf + <SLOT_MARK
    lda image1_slot
    sta dm_buf + <SLOT_IMAGE1
@write:
    lda module_slot, y
    sta mz_number
    lda #<dm_buf
    sta mz_ram
    lda #>dm_buf
    sta mz_ram + 1
    lda #1
    sta mz_left
    lda mz_own
    sta mz_slot + 1
    jsr slot_write
    ldy module_place                ; slot_write can have gone on to the next slot
    lda module_slot, y
    jsr same_own
    bne @wrong
    lda mz_own
    cmp #LAST_PAGE
    beq @done
.if CONFIG_MODULE_OWN_PAGES > 0
    clc
    adc #1
    cmp #CONFIG_MODULE_OWN_PAGE + CONFIG_MODULE_OWN_PAGES
.ifdef CONFIG_MODULE_LOADS_IMAGE
    beq @last_page
    jmp @page
@last_page:
.else
    bne @page
.endif
    lda #LAST_PAGE
    jmp @page
.endif
@done:
    lda #ST_OK
@out:
    rts
@wrong:
    lda #ST_BAD_MODULE
    rts

; peek_own — reads page mz_own of slot A to the back channel.  Returns X = 0, and carry set if it
; couldn't be read.  Clobbers A, Y.
peek_own:
    sta mz_number
    lda mz_own
    sta mz_slot + 1
    lda #0
    sta mz_slot
    jsr slot_arguments          ; 256 bytes
    SLOT_COMMAND RBCP_CMD_SLOT_PEEK, RBCP_GRP_READ, rbcp_cmd_slot_peek
    ldx #0
    rts

; same_own — Z set, and X = 0, if that page of slot A is the same as dm_buf.  Clobbers A, Y.
same_own:
    jsr peek_own
    bcs @differs
@byte:
    lda RBCP_DATA_ADDR, x
    cmp dm_buf, x
    bne @out
    inx
    bne @byte
@out:
    rts
@differs:
    lda #1
    rts
.endif

; ---------------------------------------------------------------------------
; read_part, read_record
; Copy the part that has its record at A/X, or at mz_part, to its page and compare its
; CRC-32.  A part for a module that runs from its slot stays there.
; Returns: carry clear if it is right
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

read_part:
    sta mz_part
    stx mz_part + 1
read_record:
    ldy #P_PAGE
    lda (mz_part), y
    sta mz_ram + 1
    dey
    lda (mz_part), y
    sta mz_left
    dey
    lda (mz_part), y
    sta mz_slot + 1
    dey
    lda (mz_part), y
    sta mz_number
    sty mz_ram
    sty mz_slot
    jsr crc32_start
@page:
.ifndef CONFIG_DM_NO_DOS
    KEY_LOOK                    ; a part takes longer than a key is pressed for
.endif
    lda #0                      ; 256 bytes
    jsr slot_arguments
    SLOT_COMMAND RBCP_CMD_SLOT_PEEK, RBCP_GRP_READ, rbcp_cmd_slot_peek
    bcs @out
    lda mz_ram
    ldx mz_ram + 1
.ifdef CONFIG_MODULE_SLOT_PAGE
    bpl @to_ram
    lda #<RBCP_DATA_ADDR
    ldx #>RBCP_DATA_ADDR
    bne @check                  ; always taken
@to_ram:
.endif
    ldy #0
@copy:
    lda RBCP_DATA_ADDR, y
    sta (mz_ram), y
    iny
    bne @copy
    tya
@check:
    sta DM_PTR
    stx DM_PTR + 1
    ldx #0
    stx DM_COUNT
    inx
    stx DM_COUNT + 1
    jsr crc32_block
    jsr next_page
    bne @page
    ldx #3
    ldy #P_CRC + 3
@byte:
    lda DM_CRC, x
    eor #$FF
    cmp (mz_part), y
    bne @wrong
    dey
    dex
    bpl @byte
    clc
    rts
@wrong:
    sec
@out:
    rts

; ---------------------------------------------------------------------------
; slot_write
; Writes mz_left pages at mz_ram to slot mz_number and those after it, from page mz_slot + 1.  An error isn't
; returned, because what is written has a CRC-32 or is read back.
;
; This sends SLOT_POKE without the library.  One ROM buffers each address that is read from it, and has room for 64.  A
; program that runs from One ROM fills that faster than One ROM empties it, and the command is lost.  So slot_send runs
; from RAM, here in the modules' zero page, because no module runs during a load.  A page starts with a wait in
; slot_answer, in which One ROM reads what's in the buffer.  It discards what's there when it completes a command.
; Clobbers: A, X, Y, rbcp_zp_0 to rbcp_zp_2, rbcp_arg0 to rbcp_arg6, and with CONFIG_DM_IN_PLACE the modules' zero page
; ---------------------------------------------------------------------------

POKE_SLOT       = rbcp_arg0             ; SLOT_POKE's bytes, the last one first
POKE_TO         = rbcp_arg1             ; three bytes, high byte first
POKE_BYTE       = rbcp_arg4
POKE_COMMAND    = rbcp_arg5
POKE_GROUP      = rbcp_arg6
POKE_LAST       = 6
POKE_TOKEN      = rbcp_zp_2             ; before it

.ifdef CONFIG_DM_IN_PLACE
slot_send       = CONFIG_MODULE_ZP
slot_answer     = CONFIG_MODULE_ZP + slot_answer_code - slot_send_code
.assert slot_send_end - slot_send_code <= CONFIG_MODULE_ZP_SIZE, error, "slot_send is longer than the modules' zero page"
.else
slot_send       = slot_send_code
slot_answer     = slot_answer_code
.endif

slot_write:
    lda #0
    sta mz_slot
.ifdef CONFIG_DM_IN_PLACE
    ldx #slot_send_end - slot_send_code - 1
@code:
    lda slot_send_code, x
    sta CONFIG_MODULE_ZP, x
    dex
    bpl @code
.endif
@page:
    lda #0
    sta rbcp_zp_0
    sta POKE_TO
    lda #CONFIG_RBCP_CMD_PAGE
    sta rbcp_zp_1
    lda #RBCP_GRP_MODIFY
    sta POKE_GROUP
    lda #RBCP_CMD_SLOT_POKE
    sta POKE_COMMAND
    lda mz_slot + 1
    sta POKE_TO + 1
    lda mz_number
    sta POKE_SLOT
    lda RBCP_TOKEN_LSB_ADDR
    sta POKE_TOKEN
    ldx #0
    jsr slot_answer             ; nothing was sent, so it waits as long as it can
@next:
    ldy mz_slot
    sty POKE_TO + 2
    lda (mz_ram), y
    sta POKE_BYTE
    lda RBCP_TOKEN_LSB_ADDR
    sta POKE_TOKEN
    ldx #POKE_LAST
    jsr slot_send
    txa
    beq @library
    lda RBCP_RESPONSE_ADDR
    cmp #RBCP_STATUS_OK
    bne @library
    inc mz_slot
    bne @next
@sent:
    jsr next_page
    bne @page
    rts
@library:                       ; it sends it up to 4 times, and resets One ROM's command mode
    ldy mz_slot
    lda (mz_ram), y
    jsr slot_arguments
    SLOT_COMMAND RBCP_CMD_SLOT_POKE, RBCP_GRP_MODIFY, rbcp_cmd_slot_poke
    inc mz_slot
    bne @page
    beq @sent                   ; always taken

; slot_send — sends the X + 1 bytes from POKE_SLOT, the last one first, and waits for COMPLETE.  It runs at any address.
; slot_answer — the wait.  X is how long, and 0 is the longest.
; Returns: X = 0 if there was no COMPLETE
; Clobbers: A, Y
slot_send_code:
    ldy POKE_SLOT, x
    lda (rbcp_zp_0), y
    dex
    bpl slot_send_code          ; X is $FF after the last
slot_answer_code:
    lda RBCP_TOKEN_LSB_ADDR
    cmp POKE_TOKEN
    beq @wait
    bit RBCP_PROGRESS_ADDR      ; bit 7 is COMPLETE's, and is 0 before it
    bmi @answered
@wait:
    dex
    bne slot_answer_code
@answered:
    rts
slot_send_end:
.assert RBCP_COMPLETE & $80, error, "slot_answer tests bit 7 of COMPLETE"

; next_page — the next page of a run, which goes on in the next slot after the last page of one.
; Returns Z set after the last.  Clobbers A.
next_page:
    inc mz_ram + 1
    inc mz_slot + 1
    lda mz_slot + 1
    cmp #>CONFIG_ROM_SIZE
    bcc @same
    lda #0
    sta mz_slot + 1
    inc mz_number
@same:
    dec mz_left
    rts

; slot_arguments — A, the address at mz_slot, and slot mz_number.  Clobbers A.
slot_arguments:
    sta rbcp_arg0
    lda mz_slot
    sta rbcp_arg1
    lda mz_slot + 1
    sta rbcp_arg2
    lda #0
    sta rbcp_arg3
    lda mz_number
    sta rbcp_arg4
    rts
