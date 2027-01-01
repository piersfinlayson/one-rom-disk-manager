; dm_module_defs.s — the module API's constants.  Include dm_defs.s first
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; A machine's dm_config.s has:
;
;   CONFIG_DRV_OPERATIONS   A bit for each operation of TRANSFER that the ROM has for its own drives
;   CONFIG_MODULE_ZP        The zero page for modules, and _ZP_SIZE
;   CONFIG_MODULE_CALL_ZP   Eight bytes of zero page, or six with CONFIG_MODULE_VECTOR
;   CONFIG_MODULE_LOAD_ZP   MODULE_LOAD_ZP_LENGTH bytes of zero page for the loader
;   CONFIG_MODULE_SLOT_PAGE Only if a module can run from its RAM slot: the first page it can
;                           have there, and _SLOT_PAGES, their number
;   MODULE_AREAS            A macro with a record for each area of memory
;   MODULE_RAM              A macro that changes them for the RAM that there is
;   MODULE_TABLE, _REQUESTS, _EVENTS, _LOADER, _SLOT_CODE, _VARIABLES and _VARIABLES_2, segments

.ifndef MODULE_DEFS
MODULE_DEFS     = 1

    .include "vars.s"

MODULES         = 8             ; loaded at once.  The client reads it with MODULE_INFO
OWN_HANDLES     = 16            ; for each module's own drives, from $80 on

; A group's number, and the offsets of its routines in a module's table
GROUP_BASE      = 1
BASE_START      = 3 * 0
BASE_STOP       = 3 * 1
GROUP_DRIVE     = 2
DRIVE_LIST      = 3 * 0
DRIVE_IDENTIFY  = 3 * 1
DRIVE_TRANSFER  = 3 * 2
DRIVE_COMMAND   = 3 * 3
GROUP_BUS       = 3
GROUP_SCREEN    = 4
SCREEN_SHOW     = 3 * 0
SCREEN_UPDATE   = 3 * 1
SCREEN_KEY      = 3 * 2
SCREEN_JOB      = 3 * 3
SCREEN_IDENTIFIED = 3 * 4
GROUP_COMMAND   = 5
COMMAND_RUN     = 3 * 0
GROUP_CARD      = 6             ; in the ROM of an Apple II

GROUP_MAJOR     = 1
GROUP_MINOR     = 0
DRIVE_MINOR     = 1             ; TRANSFER has FLAG_KNOCKED

; key_pressed
KEY_SPACE_CODE  = $20           ; the next screen.  No module has this
KEY_RETURN_CODE = $0D
KEY_SHOW        = 1             ; not a key.  A module's screen has been selected and is empty

; A module's header
H_NUMBER        = 2
H_VERSION       = 4
H_CRC           = 6
H_LOADED        = 10            ; bit n is set if part n is in One ROM
H_GROUPS        = 12            ; bit n is set if it has a table of group n
H_SCREENS       = 13
H_TABLES        = 14            ; the offset of the first table's record
H_PARTS         = 15            ; and of the first part's
H_AREAS         = 16
H_KEPT          = 40            ; what MODULE_START and MODULE_LIST have of it

; An area's record: its kind, 0 after the last, its first page or byte, and their number.  Areas of a kind
; from AREA_SHARED on are every module's.
AREA_RAM        = 1             ; pages
AREA_UNDER      = 2             ; pages under One ROM
AREA_VARIABLES  = 3             ; bytes, for a module that runs from One ROM
AREA_SLOT       = 4             ; RAM slots of One ROM
AREA_WINDOW     = $80           ; pages in which a module runs from its slot
AREA_ZERO_PAGE  = $81

; A table's record: its group, 0 after the last, its argument, major version, 3 * its routines, and address
T_ARGUMENT      = 1
T_ROUTINES      = 3
T_SIZE          = 6

; A part's record
P_SLOT          = 0             ; One ROM's RAM slot
P_SLOT_PAGE     = 1             ; and the first page of it
P_PAGES         = 2
P_PAGE          = 3             ; where it goes in this machine
P_CRC           = 4

; MODULE_WRITE's payload
W_SLOT          = 0
W_PAGE          = 1
W_PLACE         = 2             ; the module that the pages are for, or $FF
W_IMAGE         = 3             ; 1 if the module runs from the slot and these are its first pages
W_LOADED        = 4             ; bits for its H_LOADED
W_DATA          = 8

; MODULE_START's
S_BUILD         = 0
S_SLOT          = 4             ; the slot it runs from, or 0
S_REMOVE        = 5             ; bit n is set to remove the module in place n
S_PART          = 8             ; the record of its own pages
S_HEADER        = 16
LEN_START       = S_HEADER + H_KEPT

; MODULE_LIST's request has the first place, and its response
LIST_FAILED     = 0             ; bit n is set if START of module number n has failed
NUMBERS_FAILED  = 64
LIST_LENGTH     = 8             ; LEN_PLACE
LIST_ENTRIES    = 12            ; the place, S_SLOT, two reserved bytes and the header
LEN_PLACE       = 4 + H_KEPT

; RUN's block, which is in dm_status.s
LEN_RUN         = 12

; IDENTIFY's block: its size, a byte that is 1 if a module controls the drive, a reserved byte, and
; IDENTIFY's response
I_CONTROLLED    = 2
I_RESPONSE      = 4
LEN_IDENTIFY    = I_RESPONSE + 88
I_DETECTS       = I_RESPONSE + 4
DETECTS_CHANGE  = $08           ; a media change is detected

; TRANSFER's block
TB_RANGE        = 2             ; 16 bytes, with the operation in its second
TB_FLAGS        = 18
TB_TIMEOUT      = 19
TB_RESULTS      = 20
TB_RETRIES      = 20
TB_TEXT_LEN     = 21
TB_SET          = 22
TB_BUFFER       = 24
TB_FAILED       = 26
TB_DIFFERS      = 28
TB_TEXT         = 30
TB_SIZE         = 32

FLAG_END        = $01           ; end at the first sector that fails
FLAG_NOT_COUNTED = $02
FLAG_ONE_TRY    = $04           ; READ's TRIES is 1
FLAG_KNOCKED    = $08           ; in and out: the drive's head has been at its stop in this job
FLAGS_SECTORS   = $10           ; from this bit on they change which sectors are written, so an unknown one fails

SCREEN_PART     = $FF           ; in place of a screen's number: a part of Drives
ROW_RATE        = $FF           ; AT's row for the second status line

; JOB's event.  0 is before a TRANSFER
JOB_FAILED      = $01           ; it failed, with JOB_AFTER
JOB_AFTER       = $02
JOB_FIRST       = $40           ; no drive was used for sectors in the two seconds before it
JOB_SHOWN       = $80           ; the part is displayed

TYPE_NONE       = $7F           ; dm_hdr's type in UPDATE.  No request has it

; Zero page.  The registers for a module's routine, and what else call_drive keeps while one runs.  api_a and
; api_x are the address of a block
call_kept            = CONFIG_MODULE_CALL_ZP
api_a           = call_kept + 0
api_x           = call_kept + 1
api_y           = call_kept + 2
call_routine    = call_kept + 3
call_place      = call_kept + 4      ; the module
running         = call_kept + 5      ; bit n is set while a DRIVE routine of module n runs
CALL_KEPT            = 6
.ifdef CONFIG_MODULE_VECTOR
vector          = CONFIG_MODULE_VECTOR
.else
vector          = call_kept + CALL_KEPT
.endif

; The loader's zero page.  Only it uses these, and nothing that it calls does
MZ              = CONFIG_MODULE_LOAD_ZP
mz_ram          = MZ + 0
mz_slot         = MZ + 2        ; an address in the slot
mz_left         = MZ + 4
mz_byte         = MZ + 5
mz_number       = MZ + 6        ; the RAM slot
mz_part         = MZ + 7        ; two bytes
mz_own          = MZ + 9
mz_room         = MZ + 7        ; not at the same time as mz_part
MODULE_LOAD_ZP_LENGTH = 10

CMD_PAGE_AT     = CONFIG_RBCP_CMD_PAGE * $100

; A slot that a module runs from has these in its last page.  Image 1 has 0 in both.
SLOT_MARK       = (CONFIG_ROM_BASE_HI + >CONFIG_ROM_SIZE - 1) * $100 + $F8  ; the slot's number
SLOT_IMAGE1     = SLOT_MARK + 1                                             ; and image 1's

.endif
