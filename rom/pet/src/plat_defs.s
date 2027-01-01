; plat_defs.s — the PET for the disk manager
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

; Zero page.  All of it is free.  dm_config.s has the protocol's, cbm_config.s the drive
; code's, rbcp_config.s the RBCP library's and screen_defs.s the screens'.

; For unpack.s and images.s, which only run at the start
ZP_FROM         = $60
ZP_TO           = $62
ZP_LIMIT        = $64
ZP_BITS         = $66
ZP_NUMBER       = $67
ZP_OFFSET       = $68
ZP_BACK         = $6A
IMG2_LEFT       = $6C           ; bytes left in the page, 0 for 256
IMG_PAGE        = $6D
IMG_SLOTS       = $6F           ; how many flash slots there are
IMG_UNTRIED     = $70
IMG_PASSES      = $72
IMG_IMAGE_TRIES = $73
IMG_STACK       = $74
IMG_HEADER      = $75           ; from H_ADDRESS
IMG_ADDRESS     = $75
IMG_LENGTH      = $77
IMG_CRC         = $79

IMG_SLOT        = $E2           ; image 4's flash slot once it is loaded
IMG_RAM_SLOT    = $E3           ; and its RAM slot

image1_slot     = $84           ; the RAM slot that is served, which is image 1's or a module's, and
image1_mark     = $85           ; its SLOT_MARK.  See ../../6502/dm_module_slot.s
call_mark       = $9B           ; dm_module_slot.s

; $82 is dm_config.s's RAM_PAGES.
ZP_TIMERS       = $86           ; plat_ticks, two bytes
ZP_ARGS         = $88           ; command
COMMAND_ARGS    = 5
ZP_TRIES        = $8D

; Timer 1's period is TICK_DRIFT less than the 65536 cycles timer 2 takes.  See plat_ticks.
TICK_DRIFT      = 32
T1_LATCH        = $10000 - TICK_DRIFT - 2       ; a period is the latch and 2

; In image 1.  See boot.s
SIGNATURE       = CONFIG_ROM_BASE_HI * $100 + $300
IMAGE2_LOAD     = SIGNATURE + 7
UNPACK_AT       = CONFIG_ROM_BASE_HI * $100 + $210  ; unpack.s

MARK_4          = 'O'           ; image 4's SLOT_MARK
