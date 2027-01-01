; helper.inc — what the parts of the computer's half share
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
    .include "module.inc"

.if SYSTEM = VIC20
VIC     = 1
PORT_IN  = $911F
PORT_OUT = $912C
KEEP     = %00010001
IDLE_BITS = %11001100
DATA_OUT = %00100000
CLK_OUT  = %00000010
CLK_IN   = %00000001
DATA_IN  = %00000010
CONST    = %01111100            ; the bits of PORT_IN that aren't the lines' and can be 1
JOB_AT   = PAGE * $100 + $0800  ; the job's code: jmp to the job, and jmp to what ends the request
RAM      = PAGE * $100 + $0C00  ; the tables, 16 pages after the module's code
FREE_LOOPS = 235                ; of 15 cycles, for both lines released: 3.1 ms, and the drive waits for 2.6
BIT_LOOPS = 6                   ; of 5 cycles, in a bit that is sent by itself
BYTE_LOOPS = 9
LEAST    = 3                    ; sectors in a request, for which a drive is loaded
.define ORDER $20, $80, $10, $40, $02, $08, $01, $04    ; the bits of four samples that are bits 0 to 7 of a byte
.macro TABLES_IN
.endmacro
.macro TABLES_OUT
.endmacro
.macro SHIFT
    asl a
    asl a
.endmacro
.else
PORT_IN  = $DD00
PORT_OUT = $DD00
KEEP     = %00000111
IDLE_BITS = 0
DATA_OUT = %00100000
CLK_OUT  = %00010000
CLK_IN   = %01000000
DATA_IN  = %10000000
JOB_AT   = PAGE * $100 + $1400
RAM      = UNDER * $100         ; under One ROM
FREE_LOOPS = 210
BIT_LOOPS = 5
BYTE_LOOPS = 9
LEAST    = 4
.define ORDER $08, $02, $04, $01, $80, $20, $40, $10
.macro TABLES_IN
    lda #%00100101
    sta $01
.endmacro
.macro TABLES_OUT
    lda #%00100111
    sta $01
.endmacro
.macro SHIFT
    lsr a
    lsr a
.endmacro
.endif

; HIGH: a part that goes in the last 5 pages of the tables.  LOW: one that goes in the pages before those.  Carry set if One ROM doesn't have it.  On a C64
; they are always in RAM
.macro HIGH part
.ifdef VIC
    lda #part
    jsr high_part
.else
    clc
.endif
.endmacro
.macro LOW part
.ifdef VIC
    lda #part
    jsr low_part
.else
    clc
.endif
.endmacro

FIVES   = 68                    ; in a block
RAW     = RAM                   ; five arrays of 68, none of them across a page
RAW_1   = RAM + FIVES
RAW_2   = RAM + 2 * FIVES
RAW_3   = RAM + $100
RAW_4   = RAM + $100 + FIVES
NIBBLES = RAM + $200            ; from a 5 bit code, and 32 more for the high half of a byte
NIBBLES_HI = NIBBLES + 32
T_A     = RAM + $300            ; for each byte of samples, the parts of the 5 bit codes in it
T_B     = RAM + $400
T_C     = RAM + $500
T_D     = RAM + $600
T_E     = RAM + $700
T_F     = RAM + $800
T_G     = RAM + $900
T_H     = RAM + $A00
T_I     = RAM + $B00
T_J     = RAM + $C00
T_K     = RAM + $D00
T_L     = RAM + $E00
T_BYTE  = RAM + $F00            ; the byte itself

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
S       = ZERO_PAGE + 15        ; 6, the CRC

FIRST_DRIVE = 8
DRIVES  = 23                    ; 8 to 30
; What a drive has, in has
HAS_CORE = $80                  ; our program runs
SUPPORTED = $40                 ; a 1540 to 1571, and its ROM is one of ours as far as is known
IS_1571 = $20
TWO_SIDED = $10                 ; U0>M1 was sent
LOADED = $08                    ; our program was started, and nothing here has ended it since
NEW_ROM = $04                   ; a 1570 or 1571
HAS_PART = $03                  ; the job's part in it, JOB_
JOB_READ = 1
JOB_WRITE = 2                   ; and to compare
JOB_FORMAT = 3
JOB_PART = 5
JOB_ID  = 6
JOB_HOLD = 7
JOB_RESET = 8
JOB_ANSWER = 9
JOB_STATUS = 10
EVERY   = $3F
S_CANT_WRITE = 4
CLK_LINE = $08
DATA_LINE = $02

; The parts.  LOADED in the header has a bit for each
.ifdef VIC
.enum
P_READING                       ; the code of each job
P_WRITING
P_SETUP_R                       ; what makes the tables to read, in the block's first page
P_DRIVE_R
P_EVENTS
P_LOADING                       ; with the loader and the core
P_SETUP_W                       ; for the tables to write, and what a write needs beside its code
P_DRIVE_W
P_COUNT
.endenum
.else
.enum
P_READING
P_WRITING
P_COUNT
.endenum
.endif

; READY: a routine that waits until the DOS of drive answers, because it doesn't for a second after a reset.  LISTEN does the waiting.  Carry set if the drive is
; off or hangs
.macro READY name
    .local again
name:
    lda #3
    sta Z_LEFT
again:
    lda drive
    ldx #$6F
    jsr LISTEN
    bcs :+
    jmp UNLISTEN
:   cmp #DRIVE_TIMEOUT          ; it hangs, and the ROM has already waited
    beq :+
    dec Z_LEFT
    bne again
    sec
:   rts                         ; carry is set
.endmacro

; What each job's code has for itself.  leave is an rts, with carry set
; GIVE: the job's part in the drive
.macro GIVE part, the_job, sender, leave
    .local have
    lda #the_job
    sta its_part
    jsr index
    and #HAS_PART
    eor its_part
    beq have
    LOW part
    bcs leave
    lda #0
    jsr sender
    bcs leave
have:
.endmacro
; TABLES: the job's tables.  They depend on the port's other bits, which are in key
.macro TABLES part, make, key, the_job, leave
    .local make_them, made
    jsr ports
    lda tables_are
    cmp #the_job
    bne make_them
    lda key
    cmp made_with
    beq made
make_them:
    LOW part
    bcs leave
    jsr make
    lda #0
    sta high_held
    lda key
    sta made_with
    lda #the_job
    sta tables_are
made:
.endmacro
; ALL_DONE: each sector's result, and the request ends
.macro ALL_DONE the_job
    .local some_header, each_result, tell, no_result, its_retries, stopped, its_error
    lda result_error
    ora headers
    ora headers + 1
    ora headers + 2
    bne some_header
    lda track
    sta absent_track
    lda drive
    sta absent_drive
    lda syncs
    sta absent_syncs
some_header:
    ldx #0
each_result:
    txa
    pha
    clc
    adc sector
    sta Z_SECTOR
    jsr index_bit
    sta Z_TMP
    and asked, x
    beq no_result
    lda Z_TMP
    and want, x
    beq tell                    ; 0: right
    lda result_error
    bne no_result               ; the error is for the ones that aren't right
.if the_job = JOB_READ
    jsr zeros                   ; a sector that can't be read
.endif
    lda #1
tell:
    tax
    pla
    pha
    jsr SECTOR_RESULT
    bcs stopped
no_result:
    pla
    tax
    inx
    cpx count
    bne each_result
    lda block                   ; RETRIES
    sta Z_SOURCE
    lda block + 1
    sta Z_SOURCE + 1
    ldy #T_RETRIES
    lda place
    asl a
    adc place
    adc pass
    sbc #0                      ; carry is clear, so less 1
    bcs its_retries
    lda #0
its_retries:
    sta (Z_SOURCE), y
    lda result_error
    cmp #1                      ; carry set if there is one
    rts
stopped:                        ; the request ends with this sector's error
    HIGH P_EVENTS
    pla
    bcs its_error
    jmp sector_error
its_error:
    lda #DRIVE_ERROR
    rts
.endmacro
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
