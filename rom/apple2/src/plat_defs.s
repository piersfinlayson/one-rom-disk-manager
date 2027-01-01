; plat_defs.s — the Apple II for the disk manager.  Include a2_config.s before it
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

KBD             = $C000
KBDSTRB         = $C010         ; a IIe's bit 7 is 1 while any key is down
RDVBLBAR        = $C019         ; a IIe's bit 7 is 0 while the video is blanked
TEXT_OFF        = $C050
ROM_HALF        = $C028         ; changes to the other half of a IIc's 32 KB ROM
SPEED           = $C05A         ; a IIc Plus's.  See boot.s
SPEED_ON        = $C05B         ; and 4 MHz again
TEXT_ON         = $C051
MIXED_OFF       = $C052
PAGE_1          = $C054
PAGE_2          = $C055
HIRES_ON        = $C057
CARDS_OFF       = $CFFF         ; no card has $C800-$CFFE after a read of this
ROM_ON          = $C082         ; and not the RAM at the same addresses
RAM_ON          = $C08B         ; the RAM, which can be written to after two reads of this

RAMRD_AUX       = $C003         ; $0200-$BFFF is the other 64 KB, for reads
RAMWRT_AUX      = $C005         ; and for writes
SLOT_ROMS       = $C006         ; $C100-$CFFF is the cards' ROMs, for a write
INTERNAL_ROM    = $C007         ; or the machine's
SLOT_3_INTERNAL = $C00A         ; $C300 is the machine's ROM whichever of those it is
SLOT_3_CARD     = $C00B
IIE_SWITCHES    = $C000         ; eight of them, at even addresses.  A write turns one off

TEXT_PAGE       = $0400

; The address that Apple's ROM jumps to on a reset, and a check byte
SOFT_RESET      = $03F2
SOFT_RESET_CHECK = $03F4

; Zero page.  Nothing else runs, so the whole page is free.  $02-$7F is the
; display's, $88-$9F loads image 2, $A0-$B5 is the protocol's, $C0-$EF the drive code's and
; $F0-$FF the RBCP library's.
ZP_CLOCK        = $80           ; ticks, two bytes
ZP_CLOCK_PART   = $82
.ifdef CONFIG_A2_IIE
ZP_BLANKED      = $83           ; bit 7 of RDVBLBAR when it was last read
ZP_MORE_RAM     = $84           ; set by boot.s if the machine has 128 KB
.else
ZP_MORE_RAM     = $83           ; set if the machine has 64 KB
ZP_NEXT_PAGE    = $84           ; two bytes: the routine for unpack.s's next page
ZP_MOVED        = $9F           ; the pages the variables are moved by.  0 for 48 KB
ZP_IMAGES       = $B6           ; eight bytes: images.s's
.endif

TICK_PARTS      = 16            ; in a tick that is counted.  A power of 2.  See ii/plat.s

.ifndef CONFIG_A2_IIE
; In image 1, from ii/boot.s
IMAGE_MARK      = $F910
UNPACK_AT       = $F914
GET_BYTE_AT     = $F990

; The parts that image 2's table has, for part_load in ii/images.s
PART_FIRST      = 0
PART_SUSPEND    = 2
PART_SMALL      = 4
PART_REST       = 6             ; the others follow it
PARTS           = 10
PARTS_32        = 8             ; with 32 KB of RAM.  The module API's is the last of them
PARTS_16        = 7
.endif
