; drive.inc — the numbers that the 1581's program shares
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
PORTA   = $4000                 ; bit 0 the side, bit 7 clear once the disk was changed, until the head moves
BUS     = $4001                 ; DATA in 0, DATA out 1, CLK in 2, CLK out 3, ATNA 4, bit 6 clear if protected, ATN in 7
COMMAND = $6000                 ; the disk controller
TRACK   = $6001
SECTOR  = $6002
BYTE    = $6003
FREE    = $10                   ; BUS with both lines released.  ATNA is the reverse of a 1541's
PULL_DATA = $12
PULL_CLK = $18

; The DOS's
RESULTS_AT = $0B                ; a job's track and sector
CHANGED = $25                   ; a tick sets it, and nothing but I0 clears it
MOTOR   = $26
MOTOR_TIME = $2A                ; 2
LISTEN  = $77                   ; its own address
UNWRITTEN = $87                 ; bit 7 is set if the cache has to be written
VERIFY  = $8D                   ; bit 7 is set if the DOS compares what it has written
CACHED  = $95                   ; the cache's track from 0, or NOT_CACHED
CACHED_SIDE = $97
NOT_CACHED = $80
CACHE   = $0C00                 ; a side
DO_JOB  = $FF54                 ; A = the job, and X = its number
DO_COMMAND = $CBF4              ; A to the controller
WAIT_COMMAND = $CBEC            ; until it has ended
ERRORS  = $CD5A                 ; the DOS's number for bits 3, 4 and 6 of the status, 0 or 1 for none
MOTOR_ON = $CD63
SET_SIDE = $CFC0                 ; A = the side, with Z as it is for A
SET_HALF = $CFE3                 ; A = the track from 0.  It changes a bit of ONE_SECTOR
RESET   = $FFFC
ONE_SECTOR = $01E0              ; the controller's command to write
BUFFER  = $01F1                 ; the page of job 0's buffer
JOB_READ_SIDE = $80
JOB_WRITE_SIDE = $A2

; Zero page that the DOS doesn't use
PTR     = $C0                   ; 2
VALUE   = $C2
LAST    = $C3
COUNT   = $C4
LIMIT   = $C5                   ; 2
S       = $C7                   ; 6, the CRC
DIFFER  = $CD
LOW     = $CE
TMP     = $CF
M_ADDRESS = $D0                 ; a message, 16 bytes with its CRC.  Address $3F is every drive, for a reset
M_NUMBER = $D1
M_JOB   = $D2                   ; bit 6 to write: the request's first message.  To read: one try
M_SIDE  = $D3                   ; twice the track from 0, and the side
M_NEXT  = $D4                   ; the side to read ahead, or $FF
M_MASK  = $D5                   ; 3, the sectors of the side
M_LINE  = $D8                   ; the line to pull at once: CLK, or DATA when the computer sends next
LEFT    = $E0                   ; the sector
HAVE    = $E1                   ; the side that the cache has as far as RIGHT says, or $FF
RIGHT   = $E2                   ; 3, its sectors that could be read
WORST   = $E5                   ; the DOS's number for the error of the first sector that couldn't be
PENDING = $E6                   ; 3, the sectors that a write still requires
HOLES   = $E9                   ; not 0 if the cache has a sector that isn't right and isn't in the request
TRIES   = $EA
HOLD    = $EB                   ; 3, the time that a hold has left
SEEN    = $EE                   ; 2, the sectors of the disk with a header, from 1
OWNER   = $F0                   ; the side that PENDING is for, or $FF
STACK   = $F1
ASKED   = $F2                   ; 3, all of a write's sectors

; RAM
ORDER   = $0300                 ; the byte to send as the two lines have it
ARRIVED = $0400                 ; and the byte that was received
ANSWER  = $0500                 ; 10 bytes and their CRC
A_MASK  = ANSWER + 1            ; 3.  To read, the sectors that come.  To write, those that are missing or wrong
A_ERROR = ANSWER + 4
A_CHANGED = ANSWER + 5
A_PORT  = ANSWER + 8
A_STATUS = ANSWER + 9
TAIL    = $0510                 ; the end of a block: its last byte, the sector, the number, 2 of 0 and the CRC

JOB_READ = 1
ONE_TRY = $40                   ; to read, in M_JOB
JOB_WRITE = 2
JOB_ID  = 6
JOB_HOLD = 7
JOB_RESET = 8
JOB_ANSWER = 9
JOB_STATUS = 10
EVERY   = $3F
S_CHANGED = 3
S_CANT_WRITE = 4
S_MISSING = 5                   ; blocks of the write are missing
S_UNFINISHED = 6                ; until the job has ended
S_OUT_OF_ORDER = 7              ; this drive doesn't have the blocks that came before
S_JOB   = $40                   ; and the DOS's error
SECTORS = 20
BURST   = 32
HOLDS   = $F8                   ; the high byte of what HOLD counts up from, to 0
