; images.s — finds and loads the other images
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Image 1 is served all the time.  The others have the rest of the disk manager, in parts, each packed.
; A part starts where the last one ends, and can go on in the next image.  LOAD_SLOT copies an image from One
; ROM's flash to a RAM slot that isn't the active one, and SLOT_PEEK reads it from there.
;
; An image is identified by the number in its header, and not by its slot.  For each image every flash
; slot is read, starting with the one the last was found in.  One ROM doesn't load a slot for another
; kind of ROM.  An image is used only if it was built with this one, and a part only if its CRC is right.
;
; Any RBCP command can fail once and then work, so one failure doesn't end anything here.  An image is
; missing only after PASSES passes over the slots, with One ROM still answering after each.
;
; The first part has routines that only the parts after it require.

    .include "dm_defs.s"
    .include "plat_defs.s"
    .include "rbcp_stage.s"

.import rbcp_issue_cmd
.import rbcp_recover
.import plat_pipe
.import crc_start
.import crc32_start
.import crc32_block

.export images_load
.export part_load
.export command
.export ram_slots
.export image_fault

PASSES              = 3
TRIES               = 4         ; for a command, and for a part

RBCP_CMD_GET_SERVED_SLOT_INFO = $09

; An image's header.  ../../tools/images.py makes it.  Parts are after it, and in image 2 after its table.
H_SIGNATURE         = 0         ; "ORDMIMG", then its number
H_NUMBER            = 7
H_BUILD             = 8         ; 4 bytes
H_LENGTH            = 12
H_TABLE             = 12        ; for each part in plat_defs.s, the byte of a page it starts at, and the page

; A part's header
P_ADDRESS           = 0         ; where its code goes, 2 bytes
P_LENGTH            = 2         ; unpacked, with the list, 2 bytes
P_CRC               = 4         ; 4 bytes
P_LIST              = 8         ; the length of the code, 2 bytes.  See move_part
P_HEADER            = 10

IMAGE_PAGES         = CONFIG_ROM_SIZE / $100

; In GET_RAM_SLOT_INFO_ALL's response
RAM_COUNT           = 0
RAM_ACTIVE          = 1

; Passes of 5 cycles after a page of the back channel is read.  See RX_PAUSE in ../../../6502/dm_pipe.s.
PEEK_PAUSE          = 20

POLY                = $EDB88320

PARTS_END           = $B000     ; every part is well below it

; unpack.s's zero page
ZP_FROM             = CONFIG_IMAGE2_ZP_BASE + 0
ZP_TO               = CONFIG_IMAGE2_ZP_BASE + 2
ZP_LIMIT            = CONFIG_IMAGE2_ZP_BASE + 4
IMG2_LEFT           = CONFIG_IMAGE2_ZP_BASE + 12    ; bytes read from the page, 0 at its end
IMG_PAGE            = CONFIG_IMAGE2_ZP_BASE + 13
IMG_SLOT            = CONFIG_IMAGE2_ZP_BASE + 14    ; flash slot
IMG_RAM_SLOT        = CONFIG_IMAGE2_ZP_BASE + 15
IMG_PASSES          = CONFIG_IMAGE2_ZP_BASE + 16
IMG_PART_TRIES      = CONFIG_IMAGE2_ZP_BASE + 17
IMG_TRIES           = CONFIG_IMAGE2_ZP_BASE + 18
IMG_STACK           = CONFIG_IMAGE2_ZP_BASE + 19

IMG_SLOTS           = ZP_IMAGES + 0     ; flash slots
IMG_UNTRIED         = ZP_IMAGES + 1
IMG_PART            = ZP_IMAGES + 2     ; parts loaded
IMG_LONGEST         = ZP_IMAGES + 3     ; tries for a part
IMG_READY           = ZP_IMAGES + 4     ; not 0 once the first part is loaded, and the CRC-32 tables made
PART_IMAGE          = ZP_IMAGES + 5     ; where the next part starts: the image's number as a character,
PART_PAGE           = ZP_IMAGES + 6     ; the page,
PART_BYTE           = ZP_IMAGES + 7     ; and the byte in it

; ---------------------------------------------------------------------------
.segment "LOWBSS"
; ---------------------------------------------------------------------------

image_fault:    .res 1          ; the number of the image being read, or the one that wasn't loaded, as a
                                ; character, with bit 7 set if there is one from another version
header:         .res P_HEADER
cmd_group:      .res 1
cmd_number:     .res 1
cmd_count:      .res 1
cmd_args:       .res 5

; ---------------------------------------------------------------------------
.segment "S1_CODE"
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; images_load
; Loads the code in every other image.  The RBCP session is open.
; Returns: carry clear, or carry set and A = LINK_NO_IMAGE2, or LINK_NO_DEVICE if One
;          ROM has stopped answering
; Clobbers: A, X, Y, DM_PTR, DM_COUNT, DM_CRC
; ---------------------------------------------------------------------------

images_load:
    lda #<image_page
    sta ZP_NEXT_PAGE
    lda #>image_page
    sta ZP_NEXT_PAGE + 1
    lda #PASSES
    sta IMG_PASSES
    lda #TRIES
    sta IMG_LONGEST
    lda #0
    sta IMG_PART
    sta IMG_READY
@pass:
    jsr ram_slots
    bcs @check
    lda #'2'
    sta image_fault
    lda RBCP_DATA_ADDR + RAM_COUNT
    cmp #2
    bcc @check                  ; there is only the active one
    ldx #0
    lda RBCP_DATA_ADDR + RAM_ACTIVE
    bne @ram_slot
    inx
@ram_slot:
    stx IMG_RAM_SLOT

    ; Starts after this image's flash slot, if One ROM has its number.
    ldx #RBCP_CMD_GET_SERVED_SLOT_INFO
    jsr read_command
    ldx #0
    bcs @first
    ldx RBCP_DATA_ADDR
    inx
@first:
    stx IMG_SLOT
    ldx #RBCP_CMD_GET_FLASH_SLOT_COUNT
    jsr read_command
    bcs @check
    lda RBCP_DATA_ADDR
    beq @check
    sta IMG_SLOTS

@part:
    ldx IMG_PART
    cpx #FIRST_PARTS
    bcs @next
    lda first_parts, x
    bpl @load
    lda #PART_SUSPEND           ; suspend mode's part, or with less RAM the text screens
    ldx ZP_RAM
    beq @load
    lda #PART_SMALL
@load:
    jsr part_load
    jmp @loaded
@next:
    jsr part_next
@loaded:
    bcs @check
    inc IMG_PART
    lda IMG_PART
    ldx ZP_RAM
    cmp part_counts, x
    bne @part
    lda #1                      ; damaged code can be unpacked past its place, over what is in use
    sta IMG_LONGEST
    clc
    rts

@check:
    jsr ram_slots
    lda #LINK_NO_DEVICE
    bcs load_out
    dec IMG_PASSES
    bne @pass
    lda #LINK_NO_IMAGE2
    sec
load_out:
    rts

; ---------------------------------------------------------------------------
; part_load — loads a part that image 2's table has.
; Input: A = PART_FIRST, PART_SUSPEND, PART_SMALL or PART_REST
; Returns: carry clear if it was loaded
; Clobbers: A, X, Y, DM_PTR, DM_COUNT, DM_CRC
; ---------------------------------------------------------------------------

part_load:
    pha
    lda #'2'
    sta PART_IMAGE
    sta image_fault
    jsr find_image
    pla
    bcs load_out
    tax
    lda RBCP_DATA_ADDR + H_TABLE, x
    sta PART_BYTE
    lda RBCP_DATA_ADDR + H_TABLE + 1, x
    sta PART_PAGE
    ; fall through

; ---------------------------------------------------------------------------
; part_next — loads the part that starts at PART_IMAGE, PART_PAGE and PART_BYTE, and changes them to where
; the next one starts.
; Returns: carry clear if it was loaded
; Clobbers: A, X, Y, DM_PTR, DM_COUNT, DM_CRC
; ---------------------------------------------------------------------------

part_next:
    lda IMG_LONGEST
    sta IMG_PART_TRIES
    tsx
    stx IMG_STACK
part_try:
    lda PART_IMAGE
    sta image_fault
    jsr find_image
    bcs load_out
    lda PART_PAGE
    sta IMG_PAGE
    jsr get_page
    bcs load_again
    lda PART_BYTE
    jsr skip
    ldy #0
    sty DM_COUNT
@header:
    jsr GET_BYTE_AT
    ldx DM_COUNT
    sta header, x
    inc DM_COUNT
    cpx #P_HEADER - 1
    bne @header

    ; Damaged code can't unpack more than 255 bytes past the end.  Nothing there is in use until every
    ; part is loaded.
    ldx #1
@place:
    lda header + P_ADDRESS, x
    sta ZP_TO, x
    sta DM_PTR, x
    dex
    bpl @place
    clc
    adc header + P_LENGTH
    sta ZP_LIMIT
    lda DM_PTR + 1
    adc header + P_LENGTH + 1
    sta ZP_LIMIT + 1
    ora DM_PTR + 1              ; a damaged address can't be the drives' switches or the ROM
    cmp #>PARTS_END
    bcs load_again
    jsr UNPACK_AT

    lda IMG_READY
    bne @tables
    jsr crc_bits
    beq @compare                ; always taken
@tables:
    lda header + P_LENGTH
    sta DM_COUNT
    lda header + P_LENGTH + 1
    sta DM_COUNT + 1
    jsr crc32_start
    jsr crc32_block
@compare:
    ldx #3
@crc:
    lda DM_CRC, x
    eor #$FF
    cmp header + P_CRC, x
    bne load_again
    dex
    bpl @crc
    lda IMG_READY
    bne @move
    inc IMG_READY
    jsr crc_start
@move:
    jsr move_part
    lda image_fault
    sta PART_IMAGE
    lda IMG_PAGE
    sta PART_PAGE
    lda IMG2_LEFT
    sta PART_BYTE
    clc
    rts
load_again:
    dec IMG_PART_TRIES
    beq @no
    jmp part_try
@no:
    sec
    rts

; crc_bits — DM_CRC = the CRC-32 of the first part, without the tables.  It is under 256 bytes.
; Input: DM_PTR -> it, and its length is in header
; Returns: Z set
; Clobbers: A, X, Y, DM_COUNT
crc_bits:
    ldx #3
    lda #$FF
@ones:
    sta DM_CRC, x
    dex
    bpl @ones
    ldy #0
@byte:
    sty DM_COUNT
    lda (DM_PTR), y
    eor DM_CRC
    sta DM_CRC
    ldy #8
@bit:
    lsr DM_CRC + 3
    ror DM_CRC + 2
    ror DM_CRC + 1
    ror DM_CRC
    bcc @zero
    ldx #3
@poly:
    lda DM_CRC, x
    eor poly, x
    sta DM_CRC, x
    dex
    bpl @poly
@zero:
    dey
    bne @bit
    ldy DM_COUNT
    iny
    cpy header + P_LENGTH
    bne @byte
    rts

; image_page — next_page for an image, in ../../../6502/unpack.s.  Keeps A and carry.  If the page can't
; be read it returns to part_next's load_again.
image_page:
    php
    pha
    inc IMG_PAGE
    lda IMG_PAGE
    cmp #IMAGE_PAGES
    bcs @image
    jsr get_page
    bcc @there
@failed:
    ldx IMG_STACK
    txs
    bne load_again              ; always taken
@image:
    lda image_fault
    cmp #'0' + CONFIG_DM_SLOTS
    beq @failed                 ; it has all been read, so the packed code is wrong
    inc image_fault
    jsr find_image
    bcs @failed
    lda #H_LENGTH
    jsr skip
@there:
    ldy #0
    pla
    plp
    rts

; ---------------------------------------------------------------------------
; find_image
; Looks in every flash slot for the image in image_fault, and copies it to the RAM slot.
; Returns: carry clear, and its first page is in the back channel, as after get_page.  Carry set if it
;          wasn't found
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

find_image:
    lda IMG_SLOTS
    sta IMG_UNTRIED
@slot:
    lda IMG_SLOT
    cmp IMG_SLOTS
    bcc @try
    lda #0
    sta IMG_SLOT
@try:
    sta rbcp_arg1
    lda IMG_RAM_SLOT
    sta rbcp_arg0
    lda #2
    ldx #RBCP_CMD_LOAD_SLOT
    ldy #RBCP_GRP_MODIFY
    jsr command
    bcs @no                     ; LOAD_SLOT fails for another kind of ROM
    lda #0
    sta IMG_PAGE
    jsr get_page
    bcs @no
    lda image_fault
    eor RBCP_DATA_ADDR + H_NUMBER
    asl a
    bne @no
    ldy #H_NUMBER - 1
@signature:
    lda RBCP_DATA_ADDR, y
    cmp signature, y
    bne @no
    dey
    bpl @signature
    ldy #3
@build:
    lda RBCP_DATA_ADDR + H_BUILD, y
    cmp CONFIG_IMAGE2_BUILD, y
    bne @other_version
    dey
    bpl @build
    asl image_fault             ; clears bit 7
    lsr image_fault
    clc
    rts
@other_version:
    lda image_fault
    ora #$80
    sta image_fault
@no:
    inc IMG_SLOT
    dec IMG_UNTRIED
    bne @slot
    sec
    rts

; ---------------------------------------------------------------------------
; command
; Sends an RBCP command, up to TRIES times.  read_command is for one in the Read group
; without arguments, and ram_slots is GET_RAM_SLOT_INFO_ALL.
; Input: X = command, and for command A = arguments, up to 5, in rbcp_arg0 on, and Y = group
; Returns: carry clear if it worked
;          Otherwise carry set, and Z set if One ROM answered the last try
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

ram_slots:
    ldx #RBCP_CMD_GET_RAM_SLOT_INFO_ALL
read_command:
    lda #0
    ldy #RBCP_GRP_READ
command:
    sta cmd_count
    stx cmd_number
    sty cmd_group
    ldx #4                      ; rbcp_recover changes the arguments
@keep:
    lda rbcp_arg0, x
    sta cmd_args, x
    dex
    bpl @keep
    lda #TRIES
    sta IMG_TRIES
@try:
    ldx #PEEK_PAUSE
@pause:
    dex
    bne @pause
    jsr plat_pipe
    lda cmd_group
    sta rbcp_zp_0
    lda cmd_number
    sta rbcp_zp_1
    ldx #4
@argument:
    lda cmd_args, x
    sta rbcp_arg0, x
    dex
    bpl @argument
    lda cmd_count
    jsr rbcp_issue_cmd
    bcc @out
    lda rbcp_zp_5
    pha
    cmp #STAGE_REFUSED          ; it is less if One ROM didn't answer
    bcs @answered
    jsr plat_pipe
    jsr rbcp_recover
@answered:
    pla
    dec IMG_TRIES
    bne @try
    cmp #STAGE_REFUSED
    sec
@out:
    rts

; ---------------------------------------------------------------------------
; get_page
; Reads page IMG_PAGE of the image into the back channel.
; Returns: carry clear, ZP_FROM -> page, IMG2_LEFT = 0.  Carry set if it couldn't be read
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

get_page:
    lda #0
    sta rbcp_arg0               ; 256 bytes
    sta rbcp_arg1
    sta rbcp_arg3
    lda IMG_PAGE
    sta rbcp_arg2
    lda IMG_RAM_SLOT
    sta rbcp_arg4
    lda #5
    ldx #RBCP_CMD_SLOT_PEEK
    ldy #RBCP_GRP_READ
    jsr command
    bcs page_out
    lda #0
    ; fall through

; skip — ZP_FROM -> byte A of the page, and IMG2_LEFT = A.  Returns carry clear.  Clobbers A.
skip:
    sta IMG2_LEFT
    clc
    adc #<RBCP_DATA_ADDR
    sta ZP_FROM
    lda #>RBCP_DATA_ADDR
    adc #0
    sta ZP_FROM + 1
page_out:
    rts

signature:
    .byte "ORDMIMG"
.assert * - signature = H_NUMBER, error, "The number follows the signature"
poly:
    .dword POLY

; What is loaded.  Suspend mode's part and the text screens go in the same place.  Damaged code can be
; unpacked past the end of its place, so what is after it in RAM is loaded later.
first_parts:
    .byte PART_FIRST, $FF, PART_REST
FIRST_PARTS         = * - first_parts
part_counts:                    ; by ZP_RAM
    .byte PARTS, PARTS_32, PARTS_16

; ---------------------------------------------------------------------------
.segment "S0_CODE"
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; move_part
; With less than 48 KB of RAM the variables and dm_buf are elsewhere.  After a part's code is a list of
; the bytes that are the high byte of an address in them.  Each byte of it is the distance from the last,
; or 255 to go that far and leave the byte there.  0 is the end.
; Returns: carry clear
; Clobbers: A, Y, DM_PTR, DM_COUNT
; ---------------------------------------------------------------------------

move_part:
    ldy ZP_MOVED
    beq @out
    ldy #0
    lda header + P_ADDRESS
    sta DM_PTR
    clc
    adc header + P_LIST
    sta DM_COUNT
    lda header + P_ADDRESS + 1
    sta DM_PTR + 1
    adc header + P_LIST + 1
    sta DM_COUNT + 1
@next:
    lda (DM_COUNT), y
    beq @out
    inc DM_COUNT
    bne @distance
    inc DM_COUNT + 1
@distance:
    tax
    clc
    adc DM_PTR
    sta DM_PTR
    bcc @there
    inc DM_PTR + 1
@there:
    inx
    beq @next
    lda (DM_PTR), y
    clc
    adc ZP_MOVED
    sta (DM_PTR), y
    jmp @next
@out:
    clc
    rts
