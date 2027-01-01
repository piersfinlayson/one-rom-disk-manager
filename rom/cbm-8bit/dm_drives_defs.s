; dm_drives_defs.s — constants for the requests on Commodore drives
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

TYPE_COMMODORE      = $03
ADDRESSING_TRACK    = $02
GEN_RANDOM_SECTOR   = $02
SECTOR_SIZE         = 256

; Offsets in a sector range
R_DRIVE             = 0
R_OPTION            = 1         ; GENERATOR or TO_DRIVE
R_SECTOR_SIZE       = 2
R_COUNT             = 4
R_ADDRESS           = 8
LEN_RANGE           = 16
R_TO_ADDRESS        = 16        ; COPY_TRACK

; Offsets in an ADDRESS
A_TRACK             = 0
A_SIDE              = 2
A_DRIVE_NUMBER      = 3
A_SECTOR            = 4

; Offsets in a test pattern request
P_PARAMS_LEN        = 16
P_PARAMS            = 20

; Offsets in DRIVE_COMMAND
C_TIMEOUT           = 2
C_COMMAND_LEN       = 4
C_COMMAND           = 8
C_REPLY             = 4         ; in the response

LEN_IDENTIFY_RSP    = 88
.ifdef CONFIG_CBM_IEEE488
HARD_DISK_AT        = 13        ; where dos_id's text has the D of CBM DOS V3.0 D9090
.endif
LEN_FAILURE         = 12        ; before MESSAGE

BITMAP_SIZE         = (CONFIG_DM_MAX_COUNT + 31) / 32 * 4

DOS_ERR_ID          = 29        ; the disk's ID has changed
DOS_ERR_PROTECTED   = 26
DOS_ERR_NO_CHANNEL  = 70

; Bits in drv_flags
DRV_PRESENT         = $80
DRV_READY           = $40       ; its sector buffer is open
DRV_FAST            = $20       ; its speed is set
DRV_KNOWN           = $10       ; plat_drive has had its ID
DRV_KNOCKED         = $08       ; head_find has driven it against its stop
DRV_TWO_SIDED       = $04       ; it is a 1571
DRV_WRONG           = $02       ; its own memory can be wrong, so it needs dos_reset
DRV_1541            = $01       ; its DOS is a 1541's
.ifdef CONFIG_CBM_IEEE488
DRV_ONE             = $02       ; it has DOS 1.  No drive here uses DRV_WRONG, which is the same bit
DRV_2031            = $04       ; it is a 2031, which sends and receives slowly
DRV_JOBS            = $01       ; dos_block has a way around its DOS driving the head against its stop
DRV_STILL           = $08       ; its DOS has been told not to drive the head against its stop

.endif

; The sector operations of run_sectors
OP_READ             = 0
OP_WRITE            = 1
OP_WRITE_BUFFER     = 2
OP_VERIFY           = 3
OPS                 = OP_VERIFY + 1             ; what the code here does
OP_FORMAT           = 4         ; only a module does it

LONGEST_1541        = 21        ; sectors on a track of a 5.25 inch disk
.ifdef CONFIG_CBM_IEEE488
LONGEST_5_25        = 29        ; and of one with 77 tracks on a side
.else
LONGEST_5_25        = LONGEST_1541
.endif

; Values for rs_mark.  Any other is the bit in bitmaps where the bitmap starts, or the byte
; if CONFIG_DM_MAX_COUNT is over 128.
MARK_NONE           = $FF       ; any error ends the request
.if CONFIG_DM_MAX_COUNT > 128
MARK_SECOND         = BITMAP_SIZE
.else
MARK_SECOND         = BITMAP_SIZE * 8
.endif

; TRANSFER's block, which every request for sectors uses
tb_range            = transfer_block + TB_RANGE
tb_flags            = transfer_block + TB_FLAGS
tb_timeout          = transfer_block + TB_TIMEOUT
tb_text_len         = transfer_block + TB_TEXT_LEN
tb_set              = transfer_block + TB_SET
tb_buffer           = transfer_block + TB_BUFFER
tb_failed           = transfer_block + TB_FAILED
tb_differs          = transfer_block + TB_DIFFERS
tb_text             = transfer_block + TB_TEXT
retries             = transfer_block + TB_RETRIES
range_device        = tb_range + R_DRIVE
rs_op               = tb_range + R_OPTION
range_size          = tb_range + R_SECTOR_SIZE
range_count         = tb_range + R_COUNT + 3
tb_count            = range_count
tb_size             = range_size
range_address       = tb_range + R_ADDRESS
range_track         = range_address + A_TRACK + 1
range_number        = range_address + A_DRIVE_NUMBER
range_sector        = range_address + A_SECTOR + 1

; Offsets in DRIVE_COMMAND's block
CB_DRIVE            = 2
CB_TIMEOUT          = CB_DRIVE + C_TIMEOUT
CB_LENGTH           = CB_DRIVE + C_COMMAND_LEN + 1
CB_COMMAND          = CB_DRIVE + C_COMMAND
CB_REPLY_LEN        = CB_DRIVE
CB_REPLY            = CB_DRIVE + C_REPLY

