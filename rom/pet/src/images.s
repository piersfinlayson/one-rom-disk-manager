; images.s — finds and loads the PET's images 2 to 4
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Provides image2_load as ../../6502/dm_image2.s does for the other machines.  boot.s
; includes this, and it runs in place in image 1.
;
; A PET's socket holds 4 KB, so the disk manager is in four images.  Each of the last three
; contains one part of it, packed.  LOAD_SLOT copies an image from One ROM's flash to the RAM
; slot that isn't served, and SLOT_PEEK reads it from there.
;
; An image is identified by the number in its header, so the images can be in any flash slots.
; Every slot is tried for each, starting after the slot of the one before.  LOAD_SLOT fails
; for another type of ROM.  An image is loaded only if it's from the same build as image 1 and
; its CRC is right.
;
; Any RBCP command can fail once and then work.  So an image is reported as missing only after
; PASSES searches, with One ROM still responding after each.

IMAGE_FIRST         = '2'
IMAGE_LAST          = '4'

PASSES              = 3
TRIES               = 4         ; to load an image that is from this build

; An image's header.  ../tools/images.py makes it.
IH_SIGNATURE         = 3         ; signature, then the image's number
IH_NUMBER            = 10
IH_BUILD             = 11        ; 4 bytes
IH_ADDRESS           = 15        ; where its code goes, 2 bytes
IH_LENGTH            = 17        ; unpacked, 2 bytes
IH_CRC               = 19        ; 4 bytes
IH_CODE              = 23
HEADER_KEPT         = IH_CODE - IH_ADDRESS

IMAGE_PAGES         = $10

; In GET_RAM_SLOT_INFO_ALL's response
RAM_COUNT           = 0
RAM_ACTIVE          = 1

SLOT_UNKNOWN        = $FF       ; in GET_SERVED_SLOT_INFO's response


.macro COMMAND routine
    lda #<routine
    ldx #>routine
    jsr command
.endmacro

; ---------------------------------------------------------------------------
; load_images
; Loads the code of images 2 to 4.  The RBCP session is open.
; Returns: carry clear, or carry set and A = LINK_NO_IMAGE2, or LINK_NO_DEVICE if One
;          ROM has stopped responding.  image_fault is then the number of the image that
;          wasn't loaded, as a character, with bit 7 set if there is one from another build
; Clobbers: A, X, Y, DM_PTR, DM_COUNT, DM_CRC
; ---------------------------------------------------------------------------

load_images:
    lda #PASSES
    sta IMG_PASSES
@pass:
    COMMAND rbcp_cmd_get_ram_slot_info_all
    bcs @check
    lda #IMAGE_FIRST
    sta image_fault
    lda RBCP_DATA_ADDR + RAM_COUNT
    cmp #2
    bcc @check
    ldx #0
    lda RBCP_DATA_ADDR + RAM_ACTIVE
    bne @ram_slot
    inx
@ram_slot:
    stx IMG_RAM_SLOT

    ; The first slot tried is the one after this image's, or slot 0 if that isn't known.
    COMMAND rbcp_cmd_get_served_slot_info
    ldx #SLOT_UNKNOWN
    bcs @first
    ldx RBCP_DATA_ADDR
@first:
    stx IMG_SLOT
    COMMAND rbcp_cmd_get_flash_slot_count
    bcs @check
    lda RBCP_DATA_ADDR
    beq @check
    sta IMG_SLOTS

@number:
    lda IMG_SLOTS
    sta IMG_UNTRIED
@slot:
    ldx IMG_SLOT
    inx                         ; SLOT_UNKNOWN to 0
    cpx IMG_SLOTS
    bcc @try
    ldx #0
@try:
    stx IMG_SLOT
    jsr try_image
    bcc @loaded
    dec IMG_UNTRIED
    bne @slot

@check:
    COMMAND rbcp_cmd_get_ram_slot_info_all
    lda #LINK_NO_DEVICE
    bcs @out
    dec IMG_PASSES
    bne @pass
    lda #LINK_NO_IMAGE2
    sec
@out:
    rts

@loaded:
    ldx image_fault
    inx
    txa
    and #$7F                    ; one from another build doesn't matter now
    sta image_fault
    cmp #IMAGE_LAST + 1
    bne @number
    clc
    rts

; ---------------------------------------------------------------------------
; try_image
; Loads the code from flash slot IMG_SLOT if it has the image in image_fault.
; Returns: carry clear if it was loaded
; Clobbers: A, X, Y, DM_PTR, DM_COUNT, DM_CRC
; ---------------------------------------------------------------------------

try_image:
    lda #TRIES
    sta IMG_IMAGE_TRIES
    bne try_slot                ; always taken

; unpack_failed — the image's code is damaged, or a page of it couldn't be read.
unpack_failed:
    dec IMG_IMAGE_TRIES
    bne try_slot
    sec
    rts

try_slot:
    lda IMG_RAM_SLOT
    sta rbcp_arg0
    lda IMG_SLOT
    sta rbcp_arg1
    COMMAND load_slot
    bcs @out
    lda #0
    sta IMG_PAGE
    jsr get_page
    bcs @out

    lda image_fault
    eor RBCP_DATA_ADDR + IH_NUMBER
    and #$7F
    bne @no
    ldy #IH_NUMBER - IH_SIGNATURE - 1
@signature:
    lda RBCP_DATA_ADDR + IH_SIGNATURE, y
    cmp signature, y
    bne @no
    dey
    bpl @signature
    ldy #3
@build:
    lda RBCP_DATA_ADDR + IH_BUILD, y
    cmp build, y
    bne @other_build
    dey
    bpl @build

    ldx #HEADER_KEPT - 1        ; the next page goes over it
@header:
    lda RBCP_DATA_ADDR + IH_ADDRESS, x
    sta IMG_HEADER, x
    dex
    bpl @header

    ; Damaged code can unpack up to 255 bytes past the end, where nothing has been loaded yet.
    lda #<(RBCP_DATA_ADDR + IH_CODE)
    sta ZP_FROM
.assert >(RBCP_DATA_ADDR + IH_CODE) = >RBCP_DATA_ADDR, error, "get_page sets the high byte"
    lda #IH_CODE
    sta IMG2_LEFT
    lda IMG_ADDRESS
    sta ZP_TO
    clc
    adc IMG_LENGTH
    sta ZP_LIMIT
    lda IMG_ADDRESS + 1
    sta ZP_TO + 1
    adc IMG_LENGTH + 1
    sta ZP_LIMIT + 1
    tsx
    stx IMG_STACK
    jsr unpack

    ldx #3
@place:
    lda IMG_ADDRESS, x
    sta DM_PTR, x
    dex
    bpl @place
.assert DM_COUNT = DM_PTR + 2 .and IMG_LENGTH = IMG_ADDRESS + 2, error, "These are copied together"
    jsr crc32_start
    jsr crc32_block
    ldx #3
@crc:
    lda DM_CRC, x
    eor #$FF
    cmp IMG_CRC, x
    bne @damaged
    dex
    bpl @crc
    clc
@out:
    rts
@damaged:
    jmp unpack_failed
@other_build:
    lda image_fault
    ora #$80
    sta image_fault
@no:
    sec
    rts

; load_slot — LOAD_SLOT with its arguments where command keeps them.
load_slot:
    lda rbcp_arg0
    ldx rbcp_arg1
    jmp rbcp_cmd_load_slot

; ---------------------------------------------------------------------------
; get_page
; Reads page IMG_PAGE of the image into the back channel.
; Returns: carry clear, ZP_FROM -> page, IMG2_LEFT = 0.  Carry set if it couldn't be read
; Clobbers: A, X, Y, DM_PTR
; ---------------------------------------------------------------------------

get_page:
    lda #<RBCP_DATA_ADDR
    sta ZP_FROM
    lda #>RBCP_DATA_ADDR
    sta ZP_FROM + 1
    lda #0
    sta IMG2_LEFT
    sta rbcp_arg0               ; 256 bytes
    sta rbcp_arg1
    sta rbcp_arg3
    lda IMG_PAGE
    sta rbcp_arg2
    lda IMG_RAM_SLOT
    sta rbcp_arg4
    COMMAND rbcp_cmd_slot_peek
    rts

; next_page — unpack calls this after 256 bytes.  Keeps A and carry.  Image 1's own code is in
; one piece, so it does nothing for that.  If the page can't be read it returns to
; unpack_failed and not to unpack.
next_page_ram:                  ; A and the flags are on the stack
    inc IMG_PAGE
    lda IMG_PAGE
    cmp #IMAGE_PAGES
    bcs @failed                 ; the code is damaged
    jsr get_page
    bcs @failed
    ldy #0
@same:
    pla
    plp
    rts
@failed:
    ldx IMG_STACK
    txs
    jmp unpack_failed
