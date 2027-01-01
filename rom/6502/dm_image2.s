; dm_image2.s — finds and loads image 2
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; An 8KB image can't hold the disk manager, so part of it is in another,
; image 2.  It is in one of two places:
;
;   - The BASIC ROM's place in memory, at CONFIG_IMAGE2_BASE_HI.
;   - Another flash slot on One ROM.  LOAD_SLOT copies it to a RAM slot, and SLOT_PEEK
;     reads it from there.  The RAM slot is never the active one, so One ROM goes on
;     serving this image.
;
; The flash slot is the one after the slot this image is served from.  One ROM can't
; report that slot once SLOT_POKE has written to the image, as it does after a reboot
; from suspend mode, or when its host-control plugin is 0.1.7 or earlier.  Then every
; slot is tried, starting with the one after the slot One ROM booted from.
;
; tools/image2.py makes image 2 and describes its header.  Its code is used only
; if it was built with this image and its CRC is right.
;
; Any RBCP command can fail once and then work, so each is tried again.  Image 2 is
; missing only after every place has been tried IMAGE2_PASSES times, with One ROM still
; answering after each.

    .include "dm_defs.s"
    .include "rbcp_stage.s"

.import plat_pipe

.import crc32_start
.import crc32_block

.import rbcp_issue_cmd
.ifdef CONFIG_MODULE_SLOT_PAGE
.import recover                 ; for a module that runs from its slot
.else
.import rbcp_recover
recover             = rbcp_recover
.endif
.import rbcp_cmd_get_boot_slot_info
.import rbcp_cmd_get_flash_slot_count
.import rbcp_cmd_get_ram_slot_info_all
.import rbcp_cmd_get_served_slot_info
.import rbcp_cmd_load_slot
.ifdef CONFIG_MODULE_LOADS_IMAGE
.import image1_flash
.endif
.import rbcp_cmd_slot_peek

.import __IMG2CODE_RUN__
.import __IMG2DATA_RUN__, __IMG2DATA_SIZE__

.export image2_load
.ifdef CONFIG_DM_IN_PLACE
.export unpack                  ; the rest of the image uses these too
.export get_page
.exportzp IMG2_LEFT
.exportzp IMG2_STACK
.endif
.export command
.export load_slot
.exportzp IMG2_SLOT
.exportzp IMG2_RAM_SLOT

image2_first        = __IMG2CODE_RUN__
image2_last         = __IMG2DATA_RUN__ + __IMG2DATA_SIZE__

IMAGE2_PASSES       = 3
IMAGE2_TRIES        = 4         ; for a command, and for an image that has a header

; The header, in the image's page IMAGE2_PAGE.
IMAGE2_PAGE         = $03       ; an image's first three pages are the command page
                                ; and the back channel of the image it can be half of
IMG2_SIGNATURE      = 0
IMG2_BUILD          = 8
IMG2_LENGTH         = 12
IMG2_CRC            = 14
IMG2_CODE           = 18

.ifdef CONFIG_IMAGE2_PAGES
IMAGE_PAGES         = CONFIG_IMAGE2_PAGES
.else
IMAGE_PAGES         = $20
.endif
CONTINUED_PAGE      = $01       ; what follows the last page is in the two pages from here

; In GET_RAM_SLOT_INFO_ALL's response
RAM_COUNT           = 0
RAM_ACTIVE          = 1

; In GET_SERVED_SLOT_INFO's response and GET_BOOT_SLOT_INFO's
INFO_FLASH          = 0
SLOT_UNKNOWN        = $FF

; Passes of 5 cycles after a page of the back channel is read.  See RX_PAUSE in
; dm_pipe.s.
PEEK_PAUSE          = 20

IN_MEMORY           = $FF       ; IMG2_SLOT, for the BASIC ROM's place

; unpack.s's zero page
ZP_FROM             = CONFIG_IMAGE2_ZP_BASE + 0
ZP_TO               = CONFIG_IMAGE2_ZP_BASE + 2
ZP_LIMIT            = CONFIG_IMAGE2_ZP_BASE + 4
ZP_BITS             = CONFIG_IMAGE2_ZP_BASE + 6
ZP_NUMBER           = CONFIG_IMAGE2_ZP_BASE + 7
ZP_OFFSET           = CONFIG_IMAGE2_ZP_BASE + 8
ZP_BACK             = CONFIG_IMAGE2_ZP_BASE + 10
IMG2_LEFT           = CONFIG_IMAGE2_ZP_BASE + 12    ; bytes left in the page, 0 for 256
IMG2_AT_PAGE        = CONFIG_IMAGE2_ZP_BASE + 13
IMG2_SLOT           = CONFIG_IMAGE2_ZP_BASE + 14
IMG2_RAM_SLOT       = CONFIG_IMAGE2_ZP_BASE + 15
IMG2_PASSES         = CONFIG_IMAGE2_ZP_BASE + 16
IMG2_IMAGE_TRIES    = CONFIG_IMAGE2_ZP_BASE + 17
IMG2_TRIES          = CONFIG_IMAGE2_ZP_BASE + 18
IMG2_STAGE          = DM_TMP                        ; the stage a command failed at
IMG2_STACK          = CONFIG_IMAGE2_ZP_BASE + 19

; And the zero page for modules, because none is loaded before image 2
img2_crc            = CONFIG_MODULE_ZP + 0          ; four bytes
img2_slots          = CONFIG_MODULE_ZP + 4          ; flash slots
img2_untried        = CONFIG_MODULE_ZP + 5

; ---------------------------------------------------------------------------
.segment "ROMCODE"
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; image2_load
; Loads image 2's code.  The RBCP session is open.
; Returns: carry clear, or carry set and A = LINK_NO_IMAGE2, or LINK_NO_DEVICE if One
;          ROM has stopped answering
; Clobbers: A, X, Y, DM_PTR, DM_COUNT, DM_CRC
; ---------------------------------------------------------------------------

image2_load:
    lda #IMAGE2_PASSES
    sta IMG2_PASSES
.ifdef CONFIG_MODULE_LOADS_IMAGE
    lda #<rbcp_cmd_get_served_slot_info
    ldx #>rbcp_cmd_get_served_slot_info
    jsr command
    lda #SLOT_UNKNOWN
    bcs @unknown
    lda RBCP_DATA_ADDR + INFO_FLASH
@unknown:
    sta image1_flash
.endif
@pass:
    lda #IN_MEMORY
    sta IMG2_SLOT
    jsr try_image
    bcc @done

    jsr ram_slots
    bcs @check
    lda RBCP_DATA_ADDR + RAM_COUNT
    cmp #2
    bcc @check                  ; there is only the active one
    ldx #0
    lda RBCP_DATA_ADDR + RAM_ACTIVE
    bne @ram_slot
    inx
@ram_slot:
    stx IMG2_RAM_SLOT
.ifdef CONFIG_MODULE_LOADS_IMAGE
    ldx image1_flash
.else
    lda #<rbcp_cmd_get_served_slot_info
    ldx #>rbcp_cmd_get_served_slot_info
    jsr command
    bcs @search
    ldx RBCP_DATA_ADDR + INFO_FLASH
.endif
    cpx #SLOT_UNKNOWN
    beq @search
    inx
    stx IMG2_SLOT
    jsr try_image
    bcc @done
    bcs @check                  ; always taken

@search:
    lda #<rbcp_cmd_get_flash_slot_count
    ldx #>rbcp_cmd_get_flash_slot_count
    jsr command
    bcs @check
    lda RBCP_DATA_ADDR
    beq @check
    sta img2_slots
    sta img2_untried
    lda #<rbcp_cmd_get_boot_slot_info
    ldx #>rbcp_cmd_get_boot_slot_info
    jsr command
    ldx #SLOT_UNKNOWN
    bcs @first
    ldx RBCP_DATA_ADDR + INFO_FLASH
@first:
    .assert SLOT_UNKNOWN = $FF, error, "The slot after SLOT_UNKNOWN is 0"
    inx
    stx IMG2_SLOT
@slot:
    lda IMG2_SLOT
    cmp img2_slots
    bcc @try
    lda #0
    sta IMG2_SLOT
@try:
    jsr try_image
    bcc @done
    inc IMG2_SLOT
    dec img2_untried
    bne @slot

@check:
    jsr ram_slots
    lda #LINK_NO_DEVICE
    bcs @out
    dec IMG2_PASSES
    bne @pass
    lda #LINK_NO_IMAGE2
    sec
@out:
    rts
@done:
    clc
    rts

; ---------------------------------------------------------------------------
; try_image — loads the code from the image in IMG2_SLOT.  An image with another
; signature or build isn't tried again.
; Returns: carry clear if it was loaded
; Clobbers: A, X, Y, DM_PTR, DM_COUNT, DM_CRC
; ---------------------------------------------------------------------------

try_image:
    lda #IMAGE2_TRIES
    sta IMG2_IMAGE_TRIES
@try:
    lda IMG2_SLOT
    cmp #IN_MEMORY
    beq @loaded
    sta rbcp_arg1
    lda IMG2_RAM_SLOT
    sta rbcp_arg0
    lda #<load_slot
    ldx #>load_slot
    jsr command
    bcs @out                    ; an image for another kind of ROM fails
@loaded:
    lda #IMAGE2_PAGE
    sta IMG2_AT_PAGE
    jsr get_page
    bcs @out

    ldy #IMG2_BUILD + 3         ; it is a CRC-32 of both images' code
    ldx #3
@build:
    lda (ZP_FROM), y
    cmp CONFIG_IMAGE2_BUILD, x
    bne @no
    dey
    dex
    bpl @build
    ldy #IMG2_CRC + 3
@crc:
    lda (ZP_FROM), y
    sta img2_crc - IMG2_CRC, y
    dey
    cpy #IMG2_CRC
    bcs @crc

    jsr unpack_image
    bcs @again
    jsr check_crc
    bcc @out
@again:
    dec IMG2_IMAGE_TRIES
    bne @try
    sec
@out:
    rts
@no:
    sec
    rts

.segment DM_ENTRY_CODE

; load_slot — LOAD_SLOT with the arguments in place, for command.
load_slot:
    lda rbcp_arg0
    ldx rbcp_arg1
    jmp rbcp_cmd_load_slot

.segment "ROMCODE"

; ram_slots — GET_RAM_SLOT_INFO_ALL.  Returns and clobbers as command does.
ram_slots:
    lda #<rbcp_cmd_get_ram_slot_info_all
    ldx #>rbcp_cmd_get_ram_slot_info_all
    jmp command

.segment DM_ENTRY_CODE

; ---------------------------------------------------------------------------
; command
; Sends an RBCP command, up to IMAGE2_TRIES times.
; Input: A/X = the routine that sends it, which reads its input from rbcp_arg0 to
;        rbcp_arg4
; Returns: carry clear if it worked
;          Otherwise carry set, and Z set if One ROM answered the last try
; Clobbers: A, X, Y, DM_PTR, DM_TMP
; ---------------------------------------------------------------------------

command:
    sta DM_PTR
    stx DM_PTR + 1
    lda #IMAGE2_TRIES
    sta IMG2_TRIES
@try:
    ldx #4                      ; rbcp_recover changes the arguments
@keep:
    lda rbcp_arg0, x
    pha
    dex
    bpl @keep
    ldx #PEEK_PAUSE
@pause:
    dex
    bne @pause
    jsr plat_pipe
    jsr @send
    bcc @worked
    lda rbcp_zp_5
    sta IMG2_STAGE
    cmp #STAGE_REFUSED          ; above it if One ROM answered, and not with what the
    bcs @restore                ; routine requires
    jsr plat_pipe
    jsr recover
@restore:
    ldx #0
@argument:
    pla
    sta rbcp_arg0, x
    inx
    cpx #5
    bne @argument
    dec IMG2_TRIES
    bne @try
    lda IMG2_STAGE
    cmp #STAGE_REFUSED
    lda #0
    bcs @answered
    lda #1
@answered:
    sec
    rts
@worked:
    pla
    pla
    pla
    pla
    pla
    clc
    rts
@send:
    jmp (DM_PTR)

.segment "ROMCODE"

; ---------------------------------------------------------------------------
; get_page
; Finds the page IMG2_AT_PAGE of the image in IMG2_SLOT.  From a RAM slot it is read into
; the back channel.
; Returns: carry clear, ZP_FROM -> page, IMG2_LEFT = 0
; Clobbers: A, X, Y, DM_PTR
; ---------------------------------------------------------------------------

get_page:
    lda #0
    sta IMG2_LEFT
    lda IMG2_AT_PAGE
.ifdef COMBINED
    cmp #IMAGE2_PAGE            ; the pages that follow the last are at the start of the
    bcs @first_half             ; other half
    adc #IMAGE_PAGES - CONTINUED_PAGE
@first_half:
.endif
    ldx IMG2_SLOT
    cpx #IN_MEMORY
    bne @peek
    ldx #0
    stx ZP_FROM
.ifdef COMBINED
    cmp #IMAGE_PAGES            ; which isn't next to it in memory
    bcc @next_to_it
    adc #$E0 - $C0 - 1          ; carry is set
@next_to_it:
.endif
    clc
    adc #CONFIG_IMAGE2_BASE_HI
    sta ZP_FROM + 1
    clc
    rts
@peek:
    sta rbcp_arg2
    lda #0
    sta rbcp_arg0               ; 256 bytes
    sta rbcp_arg1
    sta rbcp_arg3
    lda IMG2_RAM_SLOT
    sta rbcp_arg4
    lda #<rbcp_cmd_slot_peek
    ldx #>rbcp_cmd_slot_peek
    jsr command
    lda #<RBCP_DATA_ADDR
    sta ZP_FROM
    lda #>RBCP_DATA_ADDR
    sta ZP_FROM + 1
    rts

; ---------------------------------------------------------------------------
; unpack_image
; Unpacks the code after the header.  Damaged code can't unpack more than 255 bytes past
; the end, and nothing there is in use yet.
; Returns: carry clear, or carry set if a page couldn't be read
; Clobbers: A, X, Y, DM_PTR
; ---------------------------------------------------------------------------

unpack_image:
    lda ZP_FROM
    clc
    adc #IMG2_CODE
    sta ZP_FROM
    bcc @same_page
    inc ZP_FROM + 1
@same_page:
    lda #IMG2_CODE
    sta IMG2_LEFT
    lda #<image2_first
    sta ZP_TO
    lda #>image2_first
    sta ZP_TO + 1
    lda #<image2_last
    sta ZP_LIMIT
    lda #>image2_last
    sta ZP_LIMIT + 1
    tsx
    stx IMG2_STACK
    jsr unpack
    clc
    rts

; next_page — unpack calls this at the end of a page.  Keeps A and carry.  If the page
; can't be read it returns from unpack_image instead, with carry set.
UNPACK_PAGE         = 1
next_page:
    php
    pha
    ldx IMG2_AT_PAGE
.ifdef CONFIG_DM_IN_PLACE
    beq @done                   ; 0 for packed data that can be read as memory
.endif
    inx
    cpx #IMAGE_PAGES
    bne @in_image
    ldx #CONTINUED_PAGE
@in_image:
    stx IMG2_AT_PAGE
.ifdef CONFIG_DM_IN_PLACE
    cpx #IMAGE2_PAGE
    bne @get
    ldx #0                      ; the last page is the first
    stx IMG2_AT_PAGE
@get:
.else
    cpx #IMAGE2_PAGE
    beq @failed                 ; it has all been read, so the packed code is wrong
.endif
    jsr get_page
    bcs @failed
    ldy #0
@done:
    pla
    plp
    rts
@failed:
    ldx IMG2_STACK
    txs
    rts

; ---------------------------------------------------------------------------
; check_crc
; Returns: carry clear if the unpacked code's CRC is the header's
; Clobbers: A, X, Y, DM_PTR, DM_COUNT, DM_CRC
; ---------------------------------------------------------------------------

check_crc:
    lda #<image2_first
    sta DM_PTR
    lda #>image2_first
    sta DM_PTR + 1
    lda #<(image2_last - image2_first)
    sta DM_COUNT
    lda #>(image2_last - image2_first)
    sta DM_COUNT + 1
    jsr crc32_start
    jsr crc32_block
    ldx #3
@byte:
    lda DM_CRC, x
    eor #$FF
    cmp img2_crc, x
    bne @wrong
    dex
    bpl @byte
    clc
    rts
@wrong:
    sec
    rts

    .include "unpack.s"
