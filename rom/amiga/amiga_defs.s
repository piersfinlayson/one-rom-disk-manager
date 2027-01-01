; amiga_defs.s — constants of the Disk Manager
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; The hardware, the screen geometry and the chip RAM layout are in
; amiga-common/amiga_defs.s, which is included before this file.

; ---------------------------------------------------------------------------
; Gayle IDE registers
;
; The 8-bit registers are at every fourth byte and read on D8-D15, so each is
; accessed at its even address.  Gayle connects the drive's DD0-DD7 to the
; CPU's D8-D15, so a word read from the data register stores a sector's bytes
; in the order a PC reads them, and the drive's IDENTIFY strings with each pair
; of characters swapped.
; ---------------------------------------------------------------------------
IDE_DATA            EQU $00DA2000
IDE_ERROR           EQU $00DA2004       ; read
IDE_NSECT           EQU $00DA2008
IDE_LBA0            EQU $00DA200C
IDE_LBA1            EQU $00DA2010
IDE_LBA2            EQU $00DA2014
IDE_SELECT          EQU $00DA2018
IDE_STATUS          EQU $00DA201C       ; read
IDE_COMMAND         EQU $00DA201C       ; write
IDE_DEVCTL          EQU $00DA3018       ; write

; Status register bits
ATA_BSY             EQU 7
ATA_DRDY            EQU 6
ATA_DF              EQU 5
ATA_DRQ             EQU 3
ATA_ERR             EQU 0
ATA_FAULT_MASK      EQU (1<<ATA_DF)|(1<<ATA_ERR)
ATA_ABRT            EQU 2               ; in the Error register

; Device control register.  nIEN disables the drive's interrupt because
; nothing here uses interrupts.
ATA_NIEN            EQU $02
ATA_SRST            EQU $04

; Device register: LBA addressing, with bits 7 and 5 set as older drives
; require.  Bit 4 selects the slave.
ATA_SEL_MASTER      EQU $E0
ATA_SEL_SLAVE       EQU $F0

; Commands.  The 48-bit form of a read or write is its 28-bit form plus 4.
ATA_READ            EQU $20
ATA_WRITE           EQU $30
ATA_EXT             EQU $04
ATA_FLUSH           EQU $E7
ATA_FLUSH_EXT       EQU $EA
ATA_IDENTIFY        EQU $EC

; The highest sector a 28-bit command reaches.
LBA28_LAST          EQU $0FFFFFFF

; IDENTIFY DEVICE words, and the bits read from them.
ID_CYLINDERS        EQU 1
ID_HEADS            EQU 3
ID_SECTORS          EQU 6
ID_SERIAL           EQU 10              ; 10 words
ID_FIRMWARE         EQU 23              ; 4 words
ID_MODEL            EQU 27              ; 20 words
ID_CAPS             EQU 49
ID_CAPS_LBA         EQU 9
ID_LBA28            EQU 60              ; 2 words, low word first
ID_CMDSET2          EQU 83
ID_CMDSET2_VALID    EQU $4000           ; bits 15 and 14 read 01 when the word
ID_CMDSET2_CHECK    EQU $C000           ; is filled in
ID_CMDSET2_LBA48    EQU 10
ID_CMDSET2_FLUSH    EQU 12
ID_CMDSET2_FLUSHX   EQU 13
ID_LBA48            EQU 100             ; 4 words, low word first

; ---------------------------------------------------------------------------
; Floppy drives
;
; CIA-A port A reads the lines of the selected drive and CIA-B port B drives
; them.  Every line is active low except DSKDIREC.
; ---------------------------------------------------------------------------
CIAB_PRB            EQU $00BFD100
CIAB_DDRB           EQU $00BFD300

; CIA-A port A
DSK_RDY             EQU 5
DSK_TRACK0          EQU 4
DSK_PROT            EQU 3
DSK_CHANGE          EQU 2

; CIA-B port B
DSK_MOTOR           EQU 7
DSK_SEL0            EQU 3               ; DF0, with DF1 to DF3 in the bits above
DSK_SIDE            EQU 2               ; 0 selects the upper head, side 1
DSK_DIREC           EQU 1               ; 1 steps out, towards cylinder 0
DSK_STEP            EQU 0
DSK_SEL_ALL         EQU $78
DSK_IDLE            EQU $FF             ; nothing selected, the motor line off

DSKPTH              EQU CUSTOM+$020
DSKLEN              EQU CUSTOM+$024
DSKSYNC             EQU CUSTOM+$07E
INTB_DSKBLK         EQU 1
INTF_DSKBLK         EQU $0002
DMAF_DISK           EQU $0010
DMAF_SPRITE         EQU $0020
COP2LCH             EQU CUSTOM+$084
COLOR17             EQU CUSTOM+$1A2
; Register offsets, for a copper MOVE
COP_COP2LCH         EQU $0084
COP_COPJMP2         EQU $008A
COP_SPR0PTH         EQU $0120
DMAF_SET            EQU $8000
DSKLEN_DMA          EQU $8000
DSKLEN_WR           EQU $4000
ADK_SET             EQU $8000
ADK_PRECOMP_140     EQU $2000
ADK_MFMPREC         EQU $1000
ADK_WORDSYNC        EQU $0400
ADK_FAST            EQU $0100
ADK_DISK            EQU $7700           ; every disk bit, leaving UARTBRK

; A drive's ID.  DF0 doesn't have one and is always fitted.
FL_ID_DD            EQU $FFFFFFFF
FL_ID_HD            EQU $AAAAAAAA

; The drive's cylinders and sides, and the Amiga's track format.  An HD disk has
; twice the sectors on each track of a DD disk, and its tracks take twice as
; long to pass the heads.  FL_SHIFT in a drive's record is 1 for an HD disk and
; 0 for DD.  The values marked DD are shifted left by it for the disk in the
; drive.
FL_UNITS            EQU 4
FL_CYLS             EQU 80
FL_HEADS            EQU 2
FL_SPT              EQU 11              ; DD
FL_SPT_HD           EQU FL_SPT*2
FL_TRACK_BYTES_HD   EQU FL_SPT_HD*SECTOR_SIZE
FL_FORMAT           EQU $FF             ; the format byte of a sector header

; The heads are written with 140 ns of precompensation from this cylinder in.
FL_PRECOMP_CYL      EQU 40

; The most steps out to cylinder 0.  It is over FL_CYLS, so the heads get there
; from any cylinder.
FL_RECAL_STEPS      EQU 85

; A track is read up to FL_READ_TRIES times, with the heads recalibrated
; after FL_READ_RECAL tries.  A track is written up to FL_WRITE_TRIES times,
; each write verified.
FL_READ_TRIES       EQU 5
FL_READ_RECAL       EQU 3
FL_WRITE_TRIES      EQU 2

; Waits, in time of day ticks of 64 us, rounded up.
FL_STEP_TICKS       EQU 50              ; 3 ms between steps
FL_SETTLE_TICKS     EQU 240             ; 15 ms after the last step
FL_SIDE_TICKS       EQU 20              ; 1 ms after changing heads
FL_WRITE_TICKS      EQU 35              ; 2 ms after a write, before stepping
FL_OFF_SECS         EQU 2               ; idle time before the motor goes off

; MFM.  A long holds 16 data bits in its even-numbered bits and a clock bit
; in each odd-numbered bit.
MFM_DATA            EQU $55555555
MFM_CLOCK           EQU $AAAAAAAA
SYNC_WORD           EQU $4489
SYNC_LONG           EQU $44894489

; A sector as written: two bytes of 0, two sync words, then the body.  The
; body has the header, the label, the two checksums and the data, each long
; of them as its odd bits and then its even bits.
MS_SYNC             EQU 4
MS_BODY             EQU 8
MFM_SECTOR          EQU 1088
MB_INFO             EQU 0               ; format, track, sector, sectors to the gap
MB_LABEL            EQU 8
MB_HDR_SUM          EQU 40
MB_DATA_SUM         EQU 48
MB_DATA             EQU 56
MB_LEN              EQU MFM_SECTOR-MS_BODY

; A written track is a gap and then the sectors.  It is longer than a
; revolution, so its end overwrites the start of the gap.  Disk DMA drops the
; last word it writes, so a long of 0 follows.
FL_GAP              EQU 1660            ; DD
FL_TRACK_MFM        EQU FL_GAP+FL_SPT*MFM_SECTOR    ; DD, without the long of 0
FL_WBUF_SIZE        EQU FL_TRACK_MFM*2+4

; A read is a revolution of 12,500 bytes and a sector more, so it holds every
; sector whole wherever it starts.  A revolution of an HD disk is 25,000.
FL_READ_WORDS       EQU 6800            ; DD
FL_RBUF_SIZE        EQU FL_READ_WORDS*2*2

; DSKLEN's length field is 14 bits.
    ifgt FL_WBUF_SIZE/2-$3FFF
    fail "an HD track is too long for one disk DMA write"
    endc
    ifgt FL_READ_WORDS*2-$3FFF
    fail "an HD read is too long for one disk DMA read"
    endc

; ---------------------------------------------------------------------------
; Drives
;
; A record for each drive, HD0, HD1 and DF0 to DF3 in that order, whether or
; not it is fitted.  A drive's index is the position of its record.  The
; screen identifies a drive by its index, and a request by its drive handle.
; DRV_STATE records whether there is a drive and whether it is served.
; ---------------------------------------------------------------------------
DRV_STATE           EQU 0               ; DRV_NONE, DRV_SERVED, DRV_NO_LBA or DRV_FLOPPY
DRV_INDEX           EQU 14
DRV_HANDLE          EQU 15              ; its drive handle, when it has one
DRV_SIZE            EQU 32

DRV_NONE            EQU 0
DRV_SERVED          EQU 1
DRV_NO_LBA          EQU 2               ; found, without LBA
DRV_FLOPPY          EQU 3

IX_HD1              EQU 1               ; the highest IDE drive index
IX_DF0              EQU 2
IX_COUNT            EQU 6

; An IDE drive
DRV_LBA48           EQU 1               ; 1 = 48-bit commands
DRV_FLUSH           EQU 2               ; the flush command, or 0 for none
DRV_SELECT          EQU 3               ; ATA_SEL_MASTER or ATA_SEL_SLAVE
DRV_ID              EQU 8               ; long, its IDENTIFY DEVICE data
DRV_CAP_HI          EQU 16              ; long, CAPACITY bits 32 to 63
DRV_CAP             EQU 20              ; long, CAPACITY bits 0 to 31

; A floppy drive.  The flags are 0 or $FF.  FL_SHIFT, FL_SECTORS and
; FL_MASK are for the disk in the drive.
FL_UNIT             EQU 1               ; 0 to 3
FL_HD               EQU 2               ; an HD drive
FL_DISK             EQU 3               ; a disk was in at the last check
FL_SHIFT            EQU 4               ; 1 for an HD disk, 0 for DD
FL_SECTORS          EQU 5               ; on a track, or 0 until fl_density
FL_MASK             EQU 28              ; long, a bit for each sector of a track
FL_CYL              EQU 8               ; the cylinder under the heads
FL_CHANGED          EQU 9               ; the media changed flag
FL_WP               EQU 10              ; the disk is write-protected
FL_NOTIFY           EQU 11              ; a media change that MEDIA_CHANGED
                                        ; hasn't reported

FL_CYL_UNKNOWN      EQU $FF             ; until the heads are recalibrated
FL_NONE             EQU $FF             ; no drive, in the unit variables

; ---------------------------------------------------------------------------
; The protocol.  PROTOCOL.md defines every value here.
; ---------------------------------------------------------------------------
PROTO_MAJOR         EQU 1
PROTO_MINOR         EQU 0

SOF                 EQU $A5
HDR_LEN             EQU 16
CRC_LEN             EQU 4
TYPE_RESPONSE       EQU $80
TYPE_REQUEST_LAST   EQU $7E
TYPE_NOTIFICATION   EQU $FF

; Header offsets
F_SOF               EQU 0
F_TYPE              EQU 1
F_SEQ               EQU 2               ; word
F_STATUS            EQU 4
F_FLAGS             EQU 5
F_LEN               EQU 6               ; word
F_HCRC              EQU 14              ; word

CMD_HELLO           EQU $01
CMD_NOP             EQU $02
CMD_IDENTIFY        EQU $03
CMD_READ            EQU $04
CMD_WRITE           EQU $05
CMD_FLUSH           EQU $06
CMD_WRITE_TEST      EQU $07             ; WRITE_TEST_PATTERN
CMD_VERIFY_TEST     EQU $08             ; VERIFY_TEST_PATTERN
CMD_BYE             EQU $09
CMD_GET_CAPS        EQU $0A             ; GET_CAPABILITIES
CMD_LIST_DRIVES     EQU $0B
CMD_SUSPEND         EQU $0C
CMD_RESUME          EQU $0D
CMD_REBOOT          EQU $0E
CMD_FORMAT_TRACK    EQU $10
CMD_COPY_TRACK      EQU $11
CMD_LAST            EQU CMD_COPY_TRACK

ST_OK               EQU $00
ST_BAD_FRAME        EQU $01
ST_UNKNOWN_COMMAND  EQU $02
ST_BAD_REQUEST      EQU $03
ST_NO_SESSION       EQU $04
ST_BAD_VERSION      EQU $05
ST_UNSUPPORTED      EQU $06
ST_SUSPENDED        EQU $07
ST_NOT_SUSPENDED    EQU $08
ST_NO_DRIVE         EQU $10
ST_OUT_OF_RANGE     EQU $11
ST_NO_MEDIA         EQU $12
ST_MEDIA_CHANGED    EQU $13
ST_WRITE_PROTECTED  EQU $14
ST_DRIVE_ERROR      EQU $20
ST_DRIVE_TIMEOUT    EQU $21
ST_TRACK_ERROR      EQU $22
ST_DRIVE_FIRST      EQU $20             ; the statuses with an error payload
ST_DRIVE_END        EQU $30

; Request payloads.  Every request to a drive starts with RQ_DRIVE, and a
; sector range is the fields to RQ_ADDRESS.
RQ_DRIVE            EQU 0
RQ_SECTOR_SIZE      EQU 2               ; word
RQ_COUNT            EQU 4               ; long
RQ_ADDRESS          EQU 8               ; 8 bytes
RQ_DATA             EQU 16              ; WRITE's

; A TRACK address
AD_TRACK            EQU 0               ; word
AD_SIDE             EQU 2
AD_DRIVE_NUMBER     EQU 3
AD_SECTOR           EQU 4               ; word

; The COPY_TRACK request
CT_TO_DRIVE         EQU 1
CT_TO_ADDRESS       EQU 16              ; 8 bytes

; The LIST_DRIVES request
LQ_FIRST            EQU 0

; The WRITE_TEST_PATTERN and VERIFY_TEST_PATTERN request.  PARAMS are SEED and
; MASK for both generators.
TP_GENERATOR        EQU 1
TP_PARAMS_LEN       EQU 16              ; word
TP_PARAMS           EQU 20
TP_SEED             EQU TP_PARAMS+0     ; long
TP_MASK             EQU TP_PARAMS+4     ; long
GEN_RANDOM          EQU $01
GEN_RANDOM_SECTOR   EQU $02
RANDOM_PARAMS_LEN   EQU 8

; The shortest payload of each request
LEN_HELLO           EQU 4
LEN_IDENTIFY        EQU 4
LEN_READ            EQU 16
LEN_WRITE           EQU 16
LEN_FLUSH           EQU 4
LEN_TEST            EQU 20
LEN_BYE             EQU 44
LEN_LIST_DRIVES     EQU 4
LEN_SUSPEND         EQU 20
LEN_FORMAT_TRACK    EQU 16
LEN_COPY_TRACK      EQU 24

; Response payloads
LEN_HELLO_RSP       EQU 20
LEN_COPY_REJECT     EQU 4               ; COPY_TRACK's, with STATUS $10 to $1F

; IDENTIFY response
IR_TYPE             EQU 0
IR_FLAGS            EQU 1
IR_SECTOR_SIZE      EQU 2
IR_DETECTS          EQU 4
IR_DENSITY          EQU 5
IR_CAPACITY         EQU 8               ; 8 bytes
IR_CYLINDERS        EQU 16
IR_HEADS            EQU 18
IR_SPT              EQU 19
IR_MODEL            EQU 20
IR_SERIAL           EQU 60
IR_FIRMWARE         EQU 80
LEN_IR              EQU 88
IR_FLAG_REMOVABLE   EQU $01
IR_FLAG_PRESENT     EQU $02
IR_FLAG_PROTECTED   EQU $04
; Each bit of FLAGS a drive detects is the same bit in DETECTS.
IR_DETECTS_CHANGE   EQU $08
DENSITY_DD          EQU $01
DENSITY_HD          EQU $02

; Drive types
TYPE_ATA            EQU $01
TYPE_FLOPPY         EQU $02

; ADDRESSING
ADDR_LBA            EQU $01
ADDR_TRACK          EQU $02

; The start of the response to the test pattern commands, FORMAT_TRACK and
; COPY_TRACK
RS_RETRIES          EQU 2               ; word
RS_BITMAPS          EQU 4

; GET_CAPABILITIES response
CAP_COMMANDS        EQU 0
CAP_NOTIFICATIONS   EQU 16
CAP_MAX_COUNT       EQU 48              ; long
CAP_MAX_DATA        EQU 52              ; long
LEN_CAPS            EQU 56

; A LIST_DRIVES entry
LD_LENGTH           EQU 0               ; word
LD_DRIVE            EQU 2
LD_TYPE             EQU 3
LD_ADDRESSING       EQU 4
LD_NAME             EQU 8
LD_COMMANDS         EQU 24
LD_GENERATORS       EQU 40
LD_ENTRY            EQU 72

; Notifications.  NT_DRIVE is MEDIA_CHANGED's, NT_DONE and NT_TOTAL PROGRESS's.
NT_TYPE             EQU 0
NT_DRIVE            EQU 4
NT_DONE             EQU 4               ; long
NT_TOTAL            EQU 8               ; long
NTF_MEDIA_CHANGED   EQU $01
NTF_PROGRESS        EQU $02
LEN_NT_MEDIA        EQU 8
LEN_NT_PROGRESS     EQU 12

; The SUSPEND request.  RESUME_VALUE, REBOOT_VALUE and RESTORE are byte
; fields, each a LENGTH word, a reserved word and the bytes.
SP_CMD_RESP         EQU 0
SP_RAM_SLOT         EQU 1
SP_OFFSET           EQU 4               ; long
SP_RESUME           EQU 8
BF_LENGTH           EQU 0               ; word
BF_BYTES            EQU 4
CMD_RESP_STAY       EQU 0
CMD_RESP_LEAVE      EQU 1
CMD_RESP_RESTORE    EQU 2

; cmd_suspend's OFFSET check requires the command page to follow the
; back-channel region and end the ROM.
    ifne CONFIG_RBCP_BCH_ABS+RBCP_BCH_CPU_SPAN-CONFIG_RBCP_CMD_PAGE_ABS
    fail "the command page doesn't follow the back-channel region"
    endc
    ifne CONFIG_RBCP_CMD_PAGE_ABS+RBCP_CMD_PAGE_SPAN-$1000000
    fail "the command page doesn't end the ROM"
    endc

; Drive failure payload
ER_COMMAND          EQU 0
ER_STATUS           EQU 1
ER_ERROR            EQU 2
ER_FAILED           EQU 3
ER_DONE             EQU 4               ; word
ER_ELAPSED          EQU 6               ; word
ER_RETRIES          EQU 8               ; word
ER_MESSAGE_LEN      EQU 10              ; word
LEN_ERROR           EQU 12

SECTOR_SIZE         EQU 512

; The most sectors a READ or WRITE moves.  Every sector of a READ is read
; before its response is sent, and every sector of a WRITE is received and
; checked before any is written, so a request's sectors must fit in chip RAM.
MAX_SECTORS         EQU 127

MAX_DATA            EQU MAX_SECTORS*SECTOR_SIZE

; The largest COUNT of a command whose sectors don't cross the link
MAX_COUNT           EQU 65536

; The largest request payload, a WRITE of MAX_SECTORS.  A header with a
; larger LEN is answered with BAD_REQUEST.
RX_MAX_LEN          EQU RQ_DATA+MAX_DATA

    ifgt MAX_DATA-65516
    fail "MAX_DATA is over 65516"
    endc

; The largest VERIFY_TEST_PATTERN response, two bitmaps of MAX_COUNT bits
LEN_VERIFY_MAX      EQU RS_BITMAPS+2*(MAX_COUNT/8)

    ifgt LEN_VERIFY_MAX-65532
    fail "the VERIFY_TEST_PATTERN response for MAX_COUNT is over 65532"
    endc

; ---------------------------------------------------------------------------
; Timing, in seconds.  PROTOCOL.md defines T_IDLE and T_SESSION.  The CIA-B
; time of day counter measures them, and screen_init finds which Agnus is
; fitted and so how many ticks are in a second.
;
; T_DRIVE is the longest a drive may take over one ATA command or one floppy
; track, and a PROGRESS notification restarts it.  A track or command and the
; 2 s before a PROGRESS together stay under T_RESP.  COPY_TRACK can send a
; PROGRESS between its two tracks.  T_STALL is how long every
; PIPE_WRITE of a frame may fail before the frame is abandoned.  T_DETECT
; bounds how long a drive found at start may stay busy.  A hard drive spinning
; up is busy for several seconds.
; ---------------------------------------------------------------------------
T_DRIVE_SECS        EQU 5
T_IDLE_SECS         EQU 1
T_STALL_SECS        EQU 1
T_SESSION_SECS      EQU 30
T_DETECT_SECS       EQU 31
PROGRESS_SECS       EQU 2               ; between PROGRESS notifications
MEDIA_SECS          EQU 2               ; between checks for a media change

TOD_HZ_PAL          EQU 15625
TOD_HZ_NTSC         EQU 15734
TOD_MASK            EQU $00FFFFFF

; Passes of rx_more's pause loop, 10 cycles each.  70 is about 100 us at
; 7.09 MHz, and longer when chip RAM is contended.
RX_PAUSE            EQU 70

; How long the drives are held in reset, in ticks.  The ATA minimum is 5 us
; asserted and 2 ms after.
SRST_TICKS          EQU 2
SRST_AFTER_TICKS    EQU 40

; ---------------------------------------------------------------------------
; Receiving
;
; PIPE_READ returns up to 256 bytes into the back channel, with each pair of
; bytes swapped.  MOVEP copies them out eight at a time.  MOVEP reads every
; other byte, which works for a single x16 device only.
; ---------------------------------------------------------------------------
    ifne (CONFIG_RBCP_BUS_SHIFT-1)|(CONFIG_RBCP_DEV_SHIFT-1)|(CONFIG_RBCP_ENDIAN_XOR-1)|CONFIG_RBCP_LANE_OFF
    fail "the pipe copy requires a single x16 device"
    endc
    ifgt 8+RBCP_PIPE_READ_DATA+256-CONFIG_RBCP_BCH_SIZE
    fail "the back channel is too small for a 256-byte PIPE_READ"
    endc

; The CPU addresses of the reply's count and flags, and of its first data
; byte.  Region byte N is at CONFIG_RBCP_BCH_ABS + (N xor 1).
RX_COUNT_ABS        EQU CONFIG_RBCP_BCH_ABS+((8+RBCP_PIPE_READ_COUNT)^1)
RX_FLAGS_ABS        EQU CONFIG_RBCP_BCH_ABS+((8+RBCP_PIPE_READ_FLAGS)^1)
RX_DATA_ABS         EQU CONFIG_RBCP_BCH_ABS+8+RBCP_PIPE_READ_DATA

; results of rx_more
RX_NOTHING          EQU 0
RX_GOT              EQU 1
RX_LOST             EQU 2               ; the device discarded bytes

; results of rx_need
NEED_OK             EQU 0
NEED_IDLE           EQU 1               ; T_IDLE passed with the frame part read
NEED_LOST           EQU 2

; ---------------------------------------------------------------------------
; The stage of start-up, in DM_PHASE.  The status line displays it.
; ---------------------------------------------------------------------------
PHASE_SERVING       EQU 0
PHASE_DETECT        EQU 1
PHASE_OPENING       EQU 2

; ---------------------------------------------------------------------------
; Error numbers, indices into err_msgs, for a session that fails to open or
; a resume that fails.  The first ends in the error state, the second in
; suspend mode.
; ---------------------------------------------------------------------------
ERR_NOT_FOUND       EQU 0               ; nothing answered the knock
ERR_FIRMWARE        EQU 1               ; ENTER_CMD_RESP failed, the RBCP
                                        ; version differs or a pipe is missing

; The most times each command that finds the pipes is sent.
OPEN_TRIES          EQU 4

; ---------------------------------------------------------------------------
; Pens.  amiga_dm.s defines the colour of each before the common palette is
; included.  Pens 0 and 2 to 5 are the logo's, and PEN_TEXT and PEN_GOLD come
; from there.
;
; Above BAR_SPLIT the copper sets pens 6, 7, 8, 10, 11, 12 and 13 to the
; shades the top bar's anti-aliased text is drawn in.  aa_pens has the sets.
; ---------------------------------------------------------------------------
PEN_LABEL           EQU 1
PEN_DONE            EQU 6               ; a track read or written
PEN_CUR             EQU 7               ; the track being read or written
PEN_ERR             EQU 8
PEN_DIM             EQU 9
PEN_OK              EQU 11
PEN_DEV             EQU 12              ; the developer counts, and warnings
PEN_EMPTY0          EQU 13              ; a track not yet used, by tens
PEN_RULE            EQU 14
PEN_EMPTY1          EQU 15

AA_GOLD             EQU 0               ; the sets of three, in aa_pens
AA_GREY             EQU 1
AA_STATE            EQU 2

; The display line the copper puts the body's pens back at, under the tabs.
BAR_SPLIT           EQU $2C+21

; ---------------------------------------------------------------------------
; Screen layout, in pixels, for NTSC's 200 lines.  On PAL the body moves down
; by PAL_BODY_PX and the status line and footer by PAL_FOOT_PX.  The header
; doesn't move.
; ---------------------------------------------------------------------------
SCREEN_PX           EQU 320
PAL_BODY_PX         EQU 24
PAL_FOOT_PX         EQU 56

SCR_HOME            EQU 0
SCR_DRIVES          EQU 1
SCR_ABOUT           EQU 2
SCR_COUNT           EQU 3

TEXT_X              EQU 8               ; the left margin
RIGHT_X             EQU 312             ; the right margin
TEXT_H              EQU 8               ; a line of body text

; The header
TAB_Y               EQU 4
TAB_GAP             EQU 14
TAB_H               EQU 16              ; a line of the bar's font
TAB_UL_DY           EQU 17              ; the current tab's underline
TAB_UL_H            EQU 2
DOT_DX              EQU 10              ; the dot before the state
DOT_DY              EQU 6
DOT_SIZE            EQU 5
STATE_CLEAR_X       EQU 160
RULE_TOP_Y          EQU 22

; The status line and footer
RULE_STATUS_Y       EQU 151
STATUS1_Y           EQU 156
STATUS2_Y           EQU 166
RULE_FOOT_Y         EQU 179
FOOT_Y              EQU 184

; Home
LOGO_X              EQU 4
LOGO_Y              EQU 50
HOME_X              EQU 128             ; the name and the address
HOME_TITLE_Y        EQU 62
HOME_TITLE_BLANK    EQU 6               ; blank columns left of the title image

; Drives.  A line a drive from the top, on PAL too.  The totals and the track
; map each have a section, stacked on top of the status line's.
DR_Y                EQU 30
DR_PITCH            EQU 10
DR_ID_X             EQU 8
DR_DESC_X           EQU 48
DR_LINE_X           EQU 4               ; a drive line is cleared from here
DR_LINE_W           EQU 312
DR_DESC_MAX         EQU 25              ; characters of a drive's model
; The totals' section, measured up from the status line's rule.
TOT_RULE_UP         EQU 25              ; the rule above it
TOT_HEAD_UP         EQU 21              ; its heading
TOT_UP              EQU 11              ; the totals
MAP_X               EQU 64
MAP_PITCH           EQU 3               ; a track is a cell 2 wide and 7 high
MAP_CELL_W          EQU 2
MAP_CELL_H          EQU 7
MAP_SIDE_DY         EQU 9
; The track map's section, measured up from the status line's rule.
MAP_RULE_UP         EQU 59              ; the rule above it
MAP_HEAD_UP         EQU 55              ; its heading
MAP_SIDE0_UP        EQU 44              ; side 0, side 1 is MAP_SIDE_DY below
MAP_AREA_H          EQU MAP_HEAD_UP-TOT_RULE_UP ; cleared from the heading down

; The spinner beside the drive in use.  It is a sprite, and the copper turns it
; so that it turns while the CPU is busy.
SPIN_X              EQU 36              ; between the name and the description
SPIN_H              EQU 8               ; lines
SPIN_FRAMES         EQU 4
SPIN_FIELDS         EQU 6               ; fields a frame is displayed for
SPIN_TAILS          EQU SPIN_FRAMES*SPIN_FIELDS
SPIN_SPRITE_LEN     EQU 4+SPIN_H*4+4    ; control words, lines, end
SPIN_TAIL_LEN       EQU 20*4            ; a WAIT, 18 MOVEs and the END
SPIN_WAIT_LINE      EQU 200             ; below every place the sprite is put
SPIN_LIST           EQU $00004000       ; SPIN_TAILS copper lists
SPIN_SPRITES        EQU SPIN_LIST+SPIN_TAILS*SPIN_TAIL_LEN
SPIN_NULL           EQU SPIN_SPRITES+SPIN_FRAMES*SPIN_SPRITE_LEN ; no sprite
SPIN_END            EQU SPIN_NULL+4
SPIN_VSTART0        EQU $2C             ; the sprite position of pixel 0, 0
SPIN_HSTART0        EQU $80

    ifgt SPIN_END-$6000
    fail "the spinner's lists run towards the stack"
    endc
TOT_VAL1_X          EQU 48
TOT_LABEL2_X        EQU 112
TOT_VAL2_X          EQU 176
TOT_LABEL3_X        EQU 240
TOT_VAL3_X          EQU 296
TOT_VAL_W           EQU 60

; About, a section each for the Amiga, the versions, the errors and the URL,
; with a rule between them.  On PAL each section is 14 pixels taller.
AB_HEAD1_Y          EQU 25              ; the Amiga
AB_ROW1_Y           EQU 35
AB_RULE1_Y          EQU 63
AB_HEAD2_Y          EQU 66              ; the versions
AB_ROW2_Y           EQU 76
AB_RULE2_Y          EQU 113
AB_HEAD3_Y          EQU 116             ; the errors
AB_ROW3_Y           EQU 126
AB_RULE3_Y          EQU 136
AB_URL_Y            EQU 140
AB_PITCH            EQU 9
AB_PAL_PX           EQU 14              ; a section's extra height on PAL
AB_PAL_TOP          EQU 7               ; and how much of it is above the text
AB_VAL_X            EQU 176             ; a version
AB_AMIGA_X          EQU 80              ; the left column's values on the Amiga
AB_COL2_X           EQU 184             ; the right column
AB_COL2_VAL_X       EQU 264
AB_ERR1_X           EQU 104             ; the error counts
AB_ERR2_X           EQU 288

; hw_detect
CPU_68000           EQU 0
CPU_68010           EQU 1
CPU_68020           EQU 2
CPU_68030           EQU 3
CPU_68040           EQU 4
CPU_68060           EQU 5
CHIPSET_OCS         EQU 0
CHIPSET_ECS         EQU 1
CHIPSET_AGA         EQU 2
MODEL_A500          EQU 0               ; or A2000
MODEL_A600          EQU 1
MODEL_A1200         EQU 2
MODEL_A3000         EQU 3
MODEL_A4000         EQU 4
VEC_BUS             EQU $08
VEC_ILLEGAL         EQU $10
CACR_ED_BIT         EQU 8               ; 68030 data cache enable
CACR_ED             EQU 1<<CACR_ED_BIT
CACR_CD             EQU 1<<11           ; clear the data cache

INTENAR             EQU CUSTOM+$01C
DENISEID            EQU CUSTOM+$07C
VPOSR_ECS           EQU $2000           ; set by an ECS Agnus and by Alice
VPOSR_AGA           EQU $0200           ; set with it by Alice
DENISEID_ECS        EQU $FC
DENISEID_READS      EQU 32
GAYLE_ID            EQU $00DE1000
GAYLE_ID_HIGH       EQU $D0
RAMSEY_REV          EQU $00DE0043
RAMSEY_REV_D        EQU $0D
RAMSEY_REV_F        EQU $0F

CHIP_STEP           EQU $80000
CHIP_STEP_KB        EQU 512
CHIP_RAM_END        EQU $200000
SLOW_BASE           EQU $C00000
SLOW_END            EQU $DC0000
SLOW_STEP           EQU $40000
SLOW_STEP_KB        EQU 256
BOARD_BASE          EQU $07000000       ; A3000 and A4000 motherboard RAM
BOARD_TOP           EQU $07F00000       ; its highest block
BOARD_STEP          EQU $100000
BOARD_STEP_KB       EQU 1024
PROBE_LONG          EQU $A5C35A3C
PROBE_WORD          EQU $5A3C
PROBE_FIRST         EQU $1234
INT_CLEAR_ALL       EQU $7FFF
INT_SET_MASTER      EQU $C000
INT_MASTER          EQU $4000

; Autoconfig
AC2_BASE            EQU $00E80000
AC3_BASE            EQU $FF000000
AC_MAX_BOARDS       EQU 16
AC_TYPE             EQU $00             ; register offsets
AC_FLAGS            EQU $08
AC_MANUF            EQU $10
AC_ADDR3            EQU $44
AC_ADDR2            EQU $48
AC_ADDR_LOW         EQU $4A
AC_SHUTUP           EQU $4C
AC_TYPE_Z2_Z3_BIT   EQU 7
AC_TYPE_Z2_BIT      EQU 6
AC_TYPE_RAM_BIT     EQU 5
AC_TYPE_SIZE        EQU $07
AC_FLAGS_NOSHUTUP_BIT EQU 6
AC_FLAGS_EXTENDED_BIT EQU 5
AC_EXT_KB           EQU 16384           ; an extended size is this, shifted
AC_PARK2            EQU $20             ; $200000
AC_PARK3            EQU $4000           ; $40000000

; The band byte of a line in a draw_texts list
TX_HEAD             EQU 0
TX_BODY             EQU 1
TX_SECT             EQU $10             ; an About section, its number times 4
TXB_SECT            EQU 4               ; added
TX_FOOT             EQU 2
TX_RIGHT            EQU $80             ; right-aligned on its x
TXB_BODY            EQU 0
TXB_FOOT            EQU 1
TXB_RIGHT           EQU 7

; A track's cell in the map, in DM_FL_MAP
MAP_NONE            EQU 0
MAP_DONE            EQU 1
MAP_CUR             EQU 2
MAP_ERR             EQU 3
MAP_LEN             EQU FL_CYLS*FL_HEADS    ; side 0's cylinders, then side 1's

; The operation in progress on the drive in use, in DM_ACT_OP
OP_READ             EQU 1
OP_WRITE            EQU 2

; The status line displays a READ or WRITE until QUIET_SECS pass without
; another, then Idle.  The rest of the screen is brought up to date at most
; REFRESH_DIV times a second.
QUIET_SECS          EQU 2
REFRESH_DIV         EQU 4
CRC_BLOCK_LONGS     EQU 128             ; longs of a payload between key reads

; The copy of a line of text on the screen, for detecting a change: a pen, up to
; 40 characters and a 0.
REC_LEN             EQU 42
; A drive line: the pen, the description, the size and the name.
LR_PEN              EQU 0
LR_DESC             EQU 1
LR_SIZE             EQU 28
LR_NAME             EQU 38
LINE_LEN            EQU 42
; The totals: the errors' pen, then read, written and errors.
TR_PEN              EQU 0
TR_READ             EQU 1
TR_WRITTEN          EQU 12
TR_ERRORS           EQU 23
TOT_LEN             EQU 34

; ---------------------------------------------------------------------------
; Chip RAM
;
; The variables start clear of amiga-common's and of the library's
; CONFIG_RBCP_DATA_BUF.  The CRC table and the IDENTIFY data follow in the free
; area below the stack.
;
; RX_BUF holds a request as it arrives, with its SOF always at the start, so
; its payload is word aligned.  It has room for the largest request and the
; seven bytes the pipe copy may write past the end.  TX_BUF holds a response
; payload and its CRC.  Both are reached by absolute long address.
; ---------------------------------------------------------------------------
DM_VARS             EQU APP_BASE+$400

DM_DEV_TYPE         EQU DM_VARS+$000    ; 25 bytes, read once
DM_DEV_VER          EQU DM_VARS+$020    ; 25
DM_PROTO            EQU DM_VARS+$040    ; 12

; The counts the screen displays.  test/rbcp_dev_disk.lua has their addresses
; too.
DM_COUNTS           EQU DM_VARS+$050
DM_REQUESTS         EQU DM_COUNTS+$00
DM_SECT_READ        EQU DM_COUNTS+$04
DM_SECT_WRITTEN     EQU DM_COUNTS+$08
DM_BAD_FRAMES       EQU DM_COUNTS+$0C
DM_FAILED           EQU DM_COUNTS+$10
DM_DRIVE_ERRORS     EQU DM_COUNTS+$14
DM_RESETS           EQU DM_COUNTS+$18

DM_TICKS            EQU DM_VARS+$070    ; long, ticks in a second
DM_T_DRIVE          EQU DM_VARS+$074    ; long, T_DRIVE in ticks
DM_T_IDLE           EQU DM_VARS+$078
DM_T_STALL          EQU DM_VARS+$07C
DM_T_DETECT         EQU DM_VARS+$080
DM_DRV_START        EQU DM_VARS+$084    ; long, the tick a drive wait began
DM_DRV_LIMIT        EQU DM_VARS+$088    ; long, ticks it may last
DM_RX_LEN           EQU DM_VARS+$08C    ; long, bytes in RX_BUF
DM_RX_AT            EQU DM_VARS+$090    ; long, the tick the last byte arrived
DM_TX_AT            EQU DM_VARS+$094    ; long, the tick writes began failing
DM_FRAME_LEN        EQU DM_VARS+$098    ; long, the whole length of the request
DM_RSP_LEN          EQU DM_VARS+$09C    ; long, the payload length of the response

DM_PIPE_OUT         EQU DM_VARS+$0A0    ; the pipe to the client
DM_PIPE_IN          EQU DM_VARS+$0A1    ; the pipe from it
DM_HAVE_OUT         EQU DM_VARS+$0A2
DM_HAVE_IN          EQU DM_VARS+$0A3
DM_SESSION          EQU DM_VARS+$0A4    ; 1 = a session is open
DM_NHANDLES         EQU DM_VARS+$0A5    ; the drive handles assigned
DM_STALLED          EQU DM_VARS+$0A6    ; 1 = the last PIPE_WRITE failed
DM_ATA_CMD          EQU DM_VARS+$0A7    ; the failure a drive reports
DM_ATA_STATUS       EQU DM_VARS+$0A8
DM_ATA_ERROR        EQU DM_VARS+$0A9
DM_ATA_DONE         EQU DM_VARS+$0AA    ; word
DM_KEPT             EQU DM_VARS+$0AC    ; 1 = DM_RSP and TX_BUF hold the kept
                                        ; response
DM_PROG_ON          EQU DM_VARS+$0AD    ; 1 = the command sends PROGRESS
DM_KEPT_SEQ         EQU DM_VARS+$0AE    ; word, the kept response's SEQ

DM_RSP              EQU DM_VARS+$0B0    ; 16, the response header, even

DM_LAST_SEQ         EQU DM_VARS+$0C0    ; word, the last request's SEQ
DM_LBA_HI           EQU DM_VARS+$0C2    ; word, LBA bits 32 to 47
DM_CMD_T0           EQU DM_VARS+$0C4    ; long, the tick the command began
DM_PROG_AT          EQU DM_VARS+$0C8    ; long, the tick of the last PROGRESS
DM_PROG_DONE        EQU DM_VARS+$0CC    ; long, DONE
DM_PROG_TOTAL       EQU DM_VARS+$0D0    ; long, TOTAL
DM_T_PROGRESS       EQU DM_VARS+$0D4    ; long, PROGRESS_SECS in ticks
DM_MEDIA_AT         EQU DM_VARS+$0D8    ; long, the tick of the last media check
DM_T_MEDIA          EQU DM_VARS+$0DC    ; long, MEDIA_SECS in ticks

DM_SCREEN           EQU DM_VARS+$0E0    ; SCR_HOME, SCR_DRIVES or SCR_ABOUT
DM_PHASE            EQU DM_VARS+$0E1    ; PHASE_
DM_ERR              EQU DM_VARS+$0E2    ; 0, or the ERR_ start-up ended with + 1
DM_LOST             EQU DM_VARS+$0E3    ; 1 while the device isn't answering
DM_ACTIVE           EQU DM_VARS+$0E4    ; 1 until QUIET_SECS pass after a request
DM_ACT_OP           EQU DM_VARS+$0E5    ; OP_READ or OP_WRITE
DM_ACT_DRIVE        EQU DM_VARS+$0E6    ; its drive's index
DM_ACT_TRACK        EQU DM_VARS+$0E7    ; the floppy track, or $FF
DM_MAP_UNIT         EQU DM_VARS+$0E8    ; the floppy drive the map displays, or FL_NONE
DM_MAP_DIRTY        EQU DM_VARS+$0E9    ; 1 = draw the whole map again
DM_FORCE            EQU DM_VARS+$0EB    ; 1 = draw every field, changed or not
DM_RATE             EQU DM_VARS+$0F2    ; word, tenths of a KB a second, or $FFFF
DM_ACT_AT           EQU DM_VARS+$0F4    ; long, the tick the last READ or WRITE ended
DM_RATE_T0          EQU DM_VARS+$0F8    ; long, the tick the rate was last measured
DM_RATE_BASE        EQU DM_VARS+$0FC    ; long, sectors moved by then
DM_SCR_AT           EQU DM_VARS+$100    ; long, the tick the screen was brought up to date
DM_T_QUIET          EQU DM_VARS+$104    ; long, QUIET_SECS in ticks
DM_T_REFRESH        EQU DM_VARS+$108    ; long
DM_MAP_OP           EQU DM_VARS+$10C    ; OP_READ or OP_WRITE, what the map displays

DM_REC              EQU DM_VARS+$110    ; 64, a line being built
DM_SH_STATE         EQU DM_VARS+$150    ; 2, the state at the top right
DM_SH_L1            EQU DM_VARS+$152    ; REC_LEN, the status line
DM_SH_L2            EQU DM_VARS+$17C    ; REC_LEN

DM_NTF              EQU DM_VARS+$1C0    ; 32, a notification or a BAD_FRAME
                                        ; response, even
DM_PAT_X            EQU DM_VARS+$1E0    ; long, the test pattern generator
DM_PAT_MASK         EQU DM_VARS+$1E4    ; long, its MASK
DM_HANDLES          EQU DM_VARS+$1E8    ; IX_COUNT words, each handle's record
DM_PAT_SEED         EQU DM_VARS+$1F4    ; long, RANDOM_SECTOR's SEED, or 0 for RANDOM
DM_FL_PRB           EQU DM_VARS+$200    ; CIA-B port B with nothing selected
DM_FL_SEL           EQU DM_VARS+$201    ; the unit selected, or FL_NONE
DM_FL_MOTORS        EQU DM_VARS+$202    ; bit n set while unit n's motor runs
DM_FL_CUNIT         EQU DM_VARS+$203    ; the unit FL_TRACK holds a track of,
DM_FL_CTRACK        EQU DM_VARS+$204    ; or FL_NONE, and the track
DM_FL_KEEP          EQU DM_VARS+$205    ; bit n set when the command uses unit n
                                        ; with another
DM_FL_RETRIES       EQU DM_VARS+$206    ; word, RETRIES
DM_FL_T0           EQU DM_VARS+$208    ; long, the tick the track began
DM_FL_IDLE          EQU DM_VARS+$20C    ; long, the tick a drive was last used
DM_FL_T_HALF        EQU DM_VARS+$210    ; long, half a second in ticks
DM_FL_T_OFF         EQU DM_VARS+$214    ; long, FL_OFF_SECS in ticks
DM_TW_START         EQU DM_VARS+$218    ; long, the tick tick_wait began
DM_TW_LIMIT         EQU DM_VARS+$21C    ; long, ticks it waits
DM_ATA_ELAPSED      EQU DM_VARS+$220    ; word, ms waited when the drive failed
DM_ATA_FAILED       EQU DM_VARS+$222    ; FAILED, 1 when TO_DRIVE failed
DM_T_SESSION        EQU DM_VARS+$224    ; long, T_SESSION in ticks
DM_SESS_AT          EQU DM_VARS+$228    ; long, the tick of the last response or byte received
DM_FL_GOOD          EQU DM_VARS+$22C    ; long, the sectors fl_read_track decoded
DM_END_FL           EQU DM_VARS+$230

DM_SH_LINES         EQU DM_VARS+$230    ; LINE_LEN a drive line
DM_SH_TOT           EQU DM_SH_LINES+IX_COUNT*LINE_LEN   ; TOT_LEN
DM_SH_ERRS          EQU DM_SH_TOT+TOT_LEN+2 ; REC_LEN
DM_SH_FW            EQU DM_SH_ERRS+REC_LEN  ; REC_LEN
DM_SH_RBCP          EQU DM_SH_FW+REC_LEN    ; REC_LEN
DM_SH_RSTS          EQU DM_SH_RBCP+REC_LEN  ; REC_LEN
DM_TMP              EQU DM_SH_RSTS+REC_LEN  ; 42, a drive's model
DM_FL_MAP           EQU DM_TMP+42           ; MAP_LEN, the map of DM_MAP_UNIT
DM_DRV0             EQU DM_FL_MAP+MAP_LEN   ; DRV_SIZE each, in index order
DM_DRV1             EQU DM_DRV0+DRV_SIZE
DM_FL0              EQU DM_DRV0+IX_DF0*DRV_SIZE

; Suspend mode
DM_SUSP             EQU DM_DRV0+IX_COUNT*DRV_SIZE   ; 1 in suspend mode
DM_SUSP_PIPES       EQU DM_SUSP+1       ; 1 while suspend mode reads the pipes
DM_SUSP_SEEN        EQU DM_SUSP+2       ; INSTR_, the last poll's match
DM_SUSP_ERR         EQU DM_SUSP+3       ; 0, or the ERR_ a resume ended with + 1
DM_AFTER            EQU DM_SUSP+4       ; AFTER_, done once the response is sent
DM_SP_CMD_RESP      EQU DM_SUSP+5       ; the SUSPEND request's CMD_RESP
DM_SP_SLOT          EQU DM_SUSP+6       ; its RAM_SLOT
DM_SP_LEN           EQU DM_SUSP+8       ; word, the instruction location's length
DM_SP_RESTORE_LEN   EQU DM_SUSP+10      ; word, RESTORE's LENGTH
DM_SP_OFFSET        EQU DM_SUSP+12      ; long, the instruction location
DM_SP_REBOOT        EQU DM_SUSP+16      ; long, REBOOT_VALUE's bytes
DM_SP_RESTORE       EQU DM_SUSP+20      ; long, RESTORE's bytes

; hw_detect's results
DM_HW_CPU           EQU DM_SUSP+24      ; CPU_
DM_HW_CHIPSET       EQU DM_SUSP+25      ; CHIPSET_
DM_HW_MODEL         EQU DM_SUSP+26      ; MODEL_
DM_HW_CHIP          EQU DM_SUSP+28      ; word, KB
DM_HW_SLOW          EQU DM_SUSP+30      ; word, KB
DM_HW_FAST          EQU DM_SUSP+32      ; long, KB
DM_HW_SP            EQU DM_SUSP+36      ; long, the stack a probe began with
DM_END              EQU DM_SUSP+40

    ifgt DM_SH_L2+REC_LEN-DM_NTF
    fail "the screen's lines run into DM_NTF"
    endc
    ifgt DM_HANDLES+IX_COUNT*2-DM_PAT_SEED
    fail "DM_HANDLES runs into DM_PAT_SEED"
    endc
    ifne DM_DRV0&1
    fail "the drive records are not even"
    endc
    ifgt DM_END_FL-DM_SH_LINES
    fail "the floppy variables run into DM_SH_LINES"
    endc
    ifgt DM_END-$3000
    fail "the variables run into CRC_TABLE"
    endc

CRC_TABLE           EQU $00003000       ; 256 longs
ID_MASTER           EQU $00003400       ; 512 bytes of IDENTIFY DEVICE data
ID_SLAVE            EQU $00003600
BCH_COPY            EQU $00003800       ; the back-channel region as it was
                                        ; before command-response mode
BCH_COPY_END        EQU BCH_COPY+CONFIG_RBCP_BCH_SIZE

    ifgt BCH_COPY_END-$4000
    fail "BCH_COPY runs past $4000"
    endc

RX_BUF              EQU $00012000
RX_BUF_SIZE         EQU HDR_LEN+RX_MAX_LEN+CRC_LEN+8
TX_BUF              EQU $00040000
TX_BUF_SIZE         EQU MAX_DATA+CRC_LEN

; The images the blitter draws, copied out of the ROM at start, between RX_BUF
; and the RAM code.  The logo's mask is spread to four planes.  amiga_dm.s
; checks the sizes, which the images' files define.
CHIP_LOGO           EQU $00022000
CHIP_LOGO_MASK      EQU CHIP_LOGO+LOGO_BYTES
CHIP_TITLE          EQU CHIP_LOGO_MASK+LOGO_BYTES
CHIP_IMAGES_END     EQU CHIP_TITLE+ADM_TITLE_BYTES

    ifgt RX_BUF+RX_BUF_SIZE-CHIP_LOGO
    fail "RX_BUF runs into the images"
    endc

; The floppy buffers.  FL_WBUF holds a track to write and FL_RBUF a track
; read, both as MFM.  FL_TRACK holds the sectors of a track and FL_VERIFY
; those of a track read again to verify it.  Each is the size of an HD
; disk's.
;
; FL_RBUF and FL_VERIFY share PAT_BUF, the sectors of an ATA test pattern.
; None of the three holds anything between commands, and a command uses
; either a floppy drive or an ATA disk.
FL_WBUF             EQU $00050000
FL_TRACK            EQU $00057000
PAT_BUF             EQU $00060000
PAT_BUF_END         EQU PAT_BUF+MAX_DATA
FL_RBUF             EQU PAT_BUF
FL_VERIFY           EQU $00067000

    ifgt TX_BUF+TX_BUF_SIZE-FL_WBUF
    fail "TX_BUF runs into FL_WBUF"
    endc
    ifgt FL_WBUF+FL_WBUF_SIZE-FL_TRACK
    fail "FL_WBUF runs into FL_TRACK"
    endc
    ifgt FL_TRACK+FL_TRACK_BYTES_HD-PAT_BUF
    fail "FL_TRACK runs into PAT_BUF"
    endc
    ifgt FL_RBUF+FL_RBUF_SIZE-FL_VERIFY
    fail "FL_RBUF runs into FL_VERIFY"
    endc
    ifgt FL_VERIFY+FL_TRACK_BYTES_HD-PAT_BUF_END
    fail "FL_VERIFY runs past PAT_BUF"
    endc
    ifgt LEN_VERIFY_MAX+CRC_LEN-TX_BUF_SIZE
    fail "TX_BUF is too small for a VERIFY_TEST_PATTERN response"
    endc

; The SUSPEND request's payload, kept for suspend mode.  RESUME_VALUE's bytes
; are at SUSP_BUF + SP_RESUME + BF_BYTES.
SUSP_BUF            EQU $00070000
SUSP_RESUME         EQU SUSP_BUF+SP_RESUME+BF_BYTES

    ifgt PAT_BUF_END-SUSP_BUF
    fail "PAT_BUF runs into SUSP_BUF"
    endc

; Everything fits an Amiga with 512 KB of chip RAM.
CHIP_RAM_512K       EQU $00080000

    ifgt SUSP_BUF+RX_MAX_LEN-CHIP_RAM_512K
    fail "SUSP_BUF runs past 512 KB of chip RAM"
    endc

; The RAM data section, copied from the ROM at start.
RAM_DATA_BASE       EQU $00030000

; The instruction location's contents, in DM_SUSP_SEEN
INSTR_NONE          EQU 0
INSTR_RESUME        EQU 1
INSTR_REBOOT        EQU 2

; The action once the response is sent, in DM_AFTER
AFTER_NONE          EQU 0
AFTER_SUSPEND       EQU 1
AFTER_RESUME        EQU 2
AFTER_REBOOT        EQU 3
