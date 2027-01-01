; module.inc — the numbers and the header of a module on a 6502
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; The build defines these, assembles the source once for each system, and again with each address one higher.  The
; bytes that differ are what or-dm changes when it loads the module.
;
;   SYSTEM                  C64, VIC20, PET, APPLE2E for a IIe and IIc, or APPLE2 for a II and II+
;   PAGE                    The module's first page
;   ZERO_PAGE               The zero page for modules
;   VARIABLES               Its variables: the byte after its code in RAM, or MODULE_INFO's area.  Always above $FF here
;   BASE_TABLE to CARD_TABLE    The ROM's tables
;   BASE_MINOR to CARD_MINOR    The ROM's minor version of each group

C64             = 1
VIC20           = 2
PET             = 3
APPLE2E         = 4
APPLE2          = 5

; Groups
BASE            = 1
DRIVE           = 2
BUS             = 3
SCREEN          = 4
COMMAND         = 5
CARD            = 6

; The ROM's routines
POLL            = BASE_TABLE + 3 * 0
CLOCK           = BASE_TABLE + 3 * 1
PART            = BASE_TABLE + 3 * 2
FIND            = DRIVE_TABLE + 3 * 0
IDENTIFY        = DRIVE_TABLE + 3 * 1
TRANSFER        = DRIVE_TABLE + 3 * 2
DRIVE_COMMAND   = DRIVE_TABLE + 3 * 3
SECTOR_RESULT   = DRIVE_TABLE + 3 * 4
AT              = SCREEN_TABLE + 3 * 0
PUT             = SCREEN_TABLE + 3 * 1
BLOCK           = SCREEN_TABLE + 3 * 2
BEGIN           = COMMAND_TABLE + 3 * 0
.ifdef BUS_TABLE
LISTEN          = BUS_TABLE + 3 * 0
SEND            = BUS_TABLE + 3 * 1
UNLISTEN        = BUS_TABLE + 3 * 2
TALK            = BUS_TABLE + 3 * 3
RECEIVE         = BUS_TABLE + 3 * 4
UNTALK          = BUS_TABLE + 3 * 5
.endif
.ifdef CARD_TABLE
CALL            = CARD_TABLE + 3 * 0
.endif

; STATUS
OK              = $00
UNKNOWN_COMMAND = $02
BAD_REQUEST     = $03
UNSUPPORTED     = $06
BAD_MODULE      = $09
NO_DRIVE        = $10
OUT_OF_RANGE    = $11
NO_MEDIA        = $12
MEDIA_CHANGED   = $13
WRITE_PROTECTED = $14
DRIVE_ERROR     = $20
DRIVE_TIMEOUT   = $21
TRACK_ERROR     = $22
DRIVE_ABSENT    = $23

; Arguments of a table, and AT's row for the second status line
PART_OF_DRIVES  = $FF
RATE_ROW        = $FF

; Operations
READ            = 0
WRITE           = 1
WRITE_SAME      = 2
COMPARE         = 3
FORMAT          = 4

; AT's Y
TEXT            = 0
ERROR           = 1
LABEL           = 2
HEADING         = 3

; BLOCK's states and shapes
NOT_USED        = 0
DONE            = 1
IN_PROGRESS     = 2
HAS_FAILED      = 3
WHOLE           = 0
LOWER           = 1
UPPER           = 2
NO_GAP          = 3

; JOB's event
EVENT_FAILED    = $01
EVENT_AFTER     = $02
EVENT_FIRST     = $40
EVENT_SHOWN     = $80

; TRANSFER's block, and its FLAGS.  A number of more than one byte is high byte first in the range, 2 to 17
T_SIZE          = 0
T_DRIVE         = 2
T_OPERATION     = 3
T_SECTOR_SIZE   = 4                     ; two bytes
T_COUNT         = 6                     ; four
T_ADDRESS       = 10                    ; eight: a block's number, or
T_TRACK         = 10                    ; two
T_SIDE          = 12
T_UNIT          = 13                    ; the drive in a unit
T_SECTOR        = 14                    ; two
T_FLAGS         = 18
T_TIMEOUT       = 19
T_RETRIES       = 20
T_MESSAGE_LENGTH = 21
T_SET           = 22
T_BUFFER        = 24
T_FAILED        = 26
T_DIFFERS       = 28
T_MESSAGE       = 30
T_LENGTH        = 32
END_AT_FIRST    = $01
NOT_COUNTED     = $02
ONE_TRY         = $04
KNOCKED         = $08           ; in and out: the head has been at the stop in this job

; IDENTIFY's block
I_CONTROLLED    = 2
I_DETECTS       = 8
I_CYLINDERS     = 20                    ; two
I_DRIVES        = 11
I_CAPACITY      = 12                    ; eight bytes, high byte first
I_MODEL         = 24
I_MODEL_LENGTH  = 40
I_LENGTH        = 92                    ; 96 on an Apple II

; RUN's block
R_FAILED        = 3
R_LENGTH        = 4
R_PAYLOAD       = 6
R_BUFFER        = 8
R_ROOM          = 10


; The header, and what is in it.  <groups> has 1 << each group that the module has a table of
.macro MODULE number, major, minor, groups, screens
header:
    .byte >HEADER_SIZE, <HEADER_SIZE
    .word number
    .byte minor, major
    .dword 0                    ; FILE_CRC
    .word 0                     ; LOADED
    .byte groups, screens, <(table_records - header), <(part_records - header)
    .res 24                     ; areas
table_records:
.endmacro

; One for each table.  <end> is the label after its last routine
.macro TABLE group, argument, major, table, end
    .byte group, argument, major, end - table
    .word table
.endmacro

; After the last TABLE, with the number of parts
.macro MODULE_END parts
    .byte 0
part_records:
    .res 8 * (parts)
HEADER_SIZE     = * - header
.assert HEADER_SIZE < 256, error, "The header is longer than a page"
.endmacro
