; drv_defs.s — the Apple II's drives, for drives.s, disk.s, blocks.s and a display
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; A drive's handle is its slot times 16, plus its number in the slot from 0, so S6D1 is $60.

    .include "a2_config.s"

; drv_activity
ACT_IDLE        = 0
ACT_READING     = 1
ACT_WRITING     = 2
ACT_TESTING     = 3
ACT_COPYING     = 4
ACT_SECTORS     = 5             ; a module's request on sectors, and ACT_TEXT any other.  act_text has its text
ACT_COMMAND     = 6             ; from here a request isn't on sectors
ACT_DETECTING   = 7
ACT_TEXT        = 8

DRIVES_MAX      = 7 * 4         ; a card has up to 4
NO_TRACK        = $FF           ; in range_track, for a hard disk

; drv_kinds
KIND_DISK2      = 0             ; disk.s controls it
KIND_13         = 1             ; as KIND_DISK2, on a controller that reads 13-sector disks only
KIND_BLOCK      = 2             ; the card's ROM controls it.  See blocks.s
KIND_35         = 3             ; as KIND_BLOCK, for an 800 KB 3.5 inch disk
KIND_35_HIGH    = 4             ; 1440 KB
KIND_35_SINGLE  = 5             ; 400 KB
; Those from KIND_ABSENT on aren't listed for or-dm, and no request is for one.
KIND_MODULE     = 6             ; a module controls it
KIND_ABSENT     = 7             ; a Disk II controller's second drive, which isn't there
KIND_NO_ROM     = 8             ; a IIc's 3.5 inch drives, when One ROM doesn't have Apple's ROM

; do_range's operations
OP_READ         = 0
OP_WRITE        = 1             ; and compares
OP_WRITE_SAME   = 2             ; every sector is the same, at rs_buffer, and isn't compared
OP_COMPARE      = 3             ; with the same sector
OP_FORMAT       = 4             ; OP_WRITE_SAME's sector is the volume number
OPS             = 5

; For a READ of a sector that has a header.  ../../6502/dm_defs.s has the other codes.
ST_NO_DATA      = $24           ; and no data
ST_OTHER_FORMAT = $25           ; and a sector in another format in place of its data

; How a sector failed, for mark_sector
RES_UNREADABLE  = 1             ; or unwritten
RES_DIFFERS     = 2

; Zero page
ds_ptr          = CONFIG_A2_ZP_BASE + 0     ; two bytes
DRV_AT_USED     = CONFIG_A2_ZP_BASE + 2     ; when a drive was last used, two bytes
wanted          = CONFIG_A2_ZP_BASE + 4     ; a bit for each sector still to do, two bytes

; The range that a request is for.  It is the module API's drive block, so its addresses don't change.
range_drive     = CONFIG_A2_ZP_BASE + 6
range_block     = CONFIG_A2_ZP_BASE + 7     ; the first block, low byte first, or for a Disk II
range_sector    = range_block + 1           ; the track and the first sector
range_count     = CONFIG_A2_ZP_BASE + 10
rs_buffer       = CONFIG_A2_ZP_BASE + 11    ; the data for the first sector, two bytes
drv_handle      = range_drive

drv_x           = CONFIG_A2_ZP_2 + 0        ; its slot times 16
drv_track       = CONFIG_A2_ZP_2 + 1
left            = CONFIG_A2_ZP_2 + 2        ; a count, for drives.s to find the drives.  Then it is disk.s's gap
todo            = CONFIG_A2_ZP_2 + 3        ; disk.s's: data fields left to write
DISK_ZP         = CONFIG_A2_ZP_BASE + 13    ; disk.s's, to CONFIG_A2_ZP_BASE + 47
