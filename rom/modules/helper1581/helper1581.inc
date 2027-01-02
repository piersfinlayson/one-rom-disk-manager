; helper1581.inc — what the parts of the computer's half share
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
    .include "module.inc"
.include "../cbm/lines.inc"

; Zero page
Z_RELEASE = ZERO_PAGE + 0       ; the port with CLK and DATA released, with DATA pulled, and with CLK pulled
Z_PULL  = ZERO_PAGE + 1
Z_BUSY  = ZERO_PAGE + 2
Z_TMP   = ZERO_PAGE + 3
Z_BURSTS = ZERO_PAGE + 4
Z_INDEX = ZERO_PAGE + 5
Z_CHECK = ZERO_PAGE + 6
Z_LEFT  = ZERO_PAGE + 7
Z_OUT   = ZERO_PAGE + 8         ; 2
Z_SOURCE = ZERO_PAGE + 10       ; 2
Z_LAST  = ZERO_PAGE + 12
Z_SECTOR = ZERO_PAGE + 13
Z_END   = ZERO_PAGE + 14
none    = ZERO_PAGE + 15        ; four samples of released lines
S       = ZERO_PAGE + 16        ; 6, the CRC

FIRST_DRIVE = 8
DRIVES  = 23                    ; 8 to 30
; What a drive has, in has
HAS_CORE = $80                  ; our program runs
SUPPORTED = $40                 ; a 1581, and its ROM is ours as far as is known
LOADED  = $08                   ; our program was started, and nothing here has ended it since
ANOTHERS = $04                  ; and nothing else: another module's program can be in it
HAS_PART = 0
; drive.inc has these and S_ too
JOB_READ = 1
JOB_WRITE = 2
JOB_ID  = 6
JOB_HOLD = 7
JOB_RESET = 8
JOB_ANSWER = 9
JOB_STATUS = 10
ONCE    = $40                   ; to read, one try of a sector.  To write, the request's first message
EVERY   = $3F
S_CANT_WRITE = 4
S_MISSING = 5
E_DIFFERS = 7                   ; the error of a sector that isn't on the disk as it was sent
CLK_LINE = $08
DATA_LINE = $02
NO_SIDE = $FF
TRACKS  = 80
SIDE    = 20                    ; sectors
LEAST   = 4                     ; sectors in a request, for which a drive is loaded
ROM_SUM = $F058                 ; of the parts of 318045-02 that loader.s has
ROM_START = $194D               ; what it has at $8000, its own checksum
OVERLAY = PAGE + 5              ; the parts' page
DATA    = PAGE + 8
STAGE   = (PAGE + 10) * 256      ; the block that is sent

; The parts
.enum
P_JOBS
P_LOADING
P_LOW                           ; the loader, and the program's first two pages
P_PAL
P_NTSC
P_PROGRAM                       ; its other pages
P_END
P_EVENTS                        ; START, IDENTIFY and DRIVE_COMMAND
P_COUNT
.endenum
; PAD: n cycles, but 1.  It clobbers N, V and Z
.macro PAD n
    .if (n) .mod 2
        bit $FF
        .repeat ((n) - 3) / 2
            nop
        .endrepeat
    .else
        .repeat (n) / 2
            nop
        .endrepeat
    .endif
.endmacro
