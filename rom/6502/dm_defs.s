; dm_defs.s — the disk manager protocol on a 6502, and its interfaces
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; PROTOCOL.md defines the protocol.  Nothing here depends on the machine or its
; drives.  The machine and the drives provide the routines listed below.
;
; The machine provides:
;
;   plat_ticks     Returns a count of ticks, A = low byte and X = high byte.
;                  CONFIG_DM_TICK_MS is a tick in milliseconds.  The count wraps
;                  at (CONFIG_DM_TICK_MASK_HI * 256) + 255, which must be over
;                  two minutes.  Keeps Y.
;   plat_pipe      Called before every RBCP command.  Returns when the machine
;                  can send one.  Keeps X and Y.
;   plat_machine   The machine's name for HELLO, 16 bytes padded with spaces.
;   plat_idle      Called repeatedly while no request is being handled.
;   plat_link      Called when dm_link changes.
;   plat_suspend   Called when the machine is about to enter suspend mode.  Makes sure
;                  that no interrupt uses a vector in the image.
;   plat_reboot    Starts the machine as its reset does.  In IMG2CODE.
;
; The drives provide:
;
;   drv_requests   The requests they support, in the form of dm_requests.  In IMG2DATA.
;   drv_release    Makes the drives ready for the machine's own ROM.
;
; The machine sets these before it jumps to dm_run:
;
;   dm_buf_size    The length of the buffer at dm_buf, at least 272 bytes.  With
;                  CONFIG_DM_DATA it is the data buffer's, which READ, WRITE and COPY_TRACK
;                  use for sectors.  dm_data has its page, and dm_buf is then 272 bytes.
;   dm_max_data    MAX_DATA.  At most dm_buf_size - 16, and a multiple of 256.
;
; There are two images, this one and the second Disk Manager ROM image, which is image 2
; here.  dm_image2.s loads it.  Each segment is in one of them:
;
;   CODE, RODATA        This image.  In RAM.
;   ROMCODE, ROMDATA    This image.  In RAM, or in place in the image.
;   IMG2CODE, IMG2DATA  Image 2.  In RAM.
;
; Nothing in IMG2CODE or IMG2DATA can be used until image2_load has loaded them.
;
; Any read of the command page sends One ROM a command byte.  Reads of the rest of the
; image have no effect while the RBCP session is open.  So code in ROMCODE has to be
; outside the command page, and can't change its instructions or run while the session is
; being opened.  It can't run in suspend mode either, when another image can be in this
; one's place.  Suspend mode uses dm_suspend.s, dm_proto.s, dm_frame.s, dm_pipe.s,
; dm_crc.s, the clock and the RBCP library.
;
; A request handler finds the request's payload at dm_buf and its length in
; dm_len.  It returns with the status in A, the response's payload at dm_buf
; and its length in dm_len, which is 0 when the handler is called.

    .include "rbcp_defs.s"
    .include "dm_config.s"
    .include "vars.s"

DM_BUF_LENGTH       = 272

; Segments.  DM_SERVED_CODE is for code that suspend mode doesn't use.  It can stay in image 1 on a
; machine with little RAM.  Others have it in RAM.  DM_ENTRY_CODE and DM_ENTRY_CODE_2 are for code
; that the module API's entries use.  DM_ENTRY_CODE_2 isn't used before image 2 is loaded.
; DM_START_CODE is, so it's in image 1 on every machine.
; On a machine that runs code in place they are in SLOTCODE, which the slot of a module has too.
.ifdef CONFIG_DM_IN_PLACE
.define DM_SERVED_CODE "ROMCODE"
.define DM_ENTRY_CODE "SLOTCODE"
.define DM_ENTRY_CODE_2 "SLOTCODE"
.define DM_START_CODE "SLOTCODE"
.else
.define DM_SERVED_CODE "IMG2CODE"
.define DM_ENTRY_CODE "ROMCODE"
.define DM_ENTRY_CODE_2 "IMG2CODE"
.define DM_START_CODE "ROMCODE"
.endif
; The drives' entries, which a PET has with the screens because its image of the drives is the fullest
.ifdef CONFIG_DM_LIST_WITH_SCREENS
.define DM_LIST_CODE "SCR_CODE"
.else
.define DM_LIST_CODE "IMG2CODE"
.endif

; PLAT_BUSY — calls plat_busy, on a machine that has one.  CONFIG_DM_NEVER_BUSY is for one that doesn't.
.macro PLAT_BUSY
.ifndef CONFIG_DM_NEVER_BUSY
    jsr plat_busy
.endif
.endmacro

DM_MAJOR            = 1
DM_MINOR            = 0

; ---------------------------------------------------------------------------
; Frames
; ---------------------------------------------------------------------------

DM_SOF              = $A5

F_SOF               = 0
F_TYPE              = 1
F_SEQ               = 2
F_STATUS            = 4
F_FLAGS             = 5
F_LEN               = 6
F_HCRC              = 14
HDR_LEN             = 16

TYPE_REQUEST_LAST   = $7E
TYPE_RESPONSE       = $80       ; set in the type of a response
TYPE_NOTIFICATION   = $FF

NTF_PROGRESS        = $02
LEN_PROGRESS        = 12

; frame_receive's results
FRAME_NEW           = 0
FRAME_RETRANSMITTED = 1
FRAME_TOO_LONG      = 2
FRAME_BAD_PAYLOAD   = 3

; ---------------------------------------------------------------------------
; Requests
; ---------------------------------------------------------------------------

REQ_HELLO           = $01
REQ_NOP             = $02
REQ_IDENTIFY        = $03
REQ_READ            = $04
REQ_WRITE           = $05
REQ_WRITE_TEST      = $07
REQ_VERIFY_TEST     = $08
REQ_BYE             = $09
REQ_GET_CAPS        = $0A
REQ_LIST_DRIVES     = $0B
REQ_SUSPEND         = $0C
REQ_RESUME          = $0D
REQ_REBOOT          = $0E
REQ_DRIVE_COMMAND   = $0F
REQ_FORMAT_TRACK    = $10
REQ_COPY_TRACK      = $11
REQ_MODULE_WRITE    = $12
REQ_MODULE_START    = $13
REQ_MODULE_LIST     = $14
REQ_MODULE_INFO     = $15
REQ_WRITE_SET       = $16
REQ_READ_SET        = $17

; ---------------------------------------------------------------------------
; Status codes
; ---------------------------------------------------------------------------

ST_OK               = $00
ST_BAD_FRAME        = $01
ST_UNKNOWN_COMMAND  = $02
ST_BAD_REQUEST      = $03
ST_NO_SESSION       = $04
ST_BAD_VERSION      = $05
ST_UNSUPPORTED      = $06
ST_SUSPENDED        = $07
ST_NOT_SUSPENDED    = $08
ST_MEDIA_CHANGED    = $13
ST_BAD_MODULE       = $09
ST_NO_DRIVE         = $10
ST_OUT_OF_RANGE     = $11
ST_WRITE_PROTECTED  = $14
ST_DRIVE_ERROR      = $20
ST_DRIVE_TIMEOUT    = $21
ST_TRACK_ERROR      = $22
ST_DRIVE_ABSENT     = $23

; ---------------------------------------------------------------------------
; dm_link, the connection to the client
; ---------------------------------------------------------------------------

LINK_OPENING        = 0         ; opening the RBCP session
LINK_NO_DEVICE      = 1         ; no device answered
LINK_INCOMPATIBLE   = 2         ; the device's RBCP version or pipes don't match
LINK_CLOSED         = 3         ; no protocol session is open
LINK_OPEN           = 4
LINK_SUSPENDED      = 5         ; suspend mode.  See dm_suspend.s
LINK_NO_IMAGE2      = 6         ; there is no image 2.  See dm_image2.s

; ---------------------------------------------------------------------------
; Times in ticks, low byte then high byte
; ---------------------------------------------------------------------------

.define DM_TICKS(ms) (((ms) + CONFIG_DM_TICK_MS - 1) / CONFIG_DM_TICK_MS)

T_IDLE              = DM_TICKS 1000
T_SESSION           = DM_TICKS 30000
T_STALL             = DM_TICKS 1000     ; a frame is abandoned when the pipe
                                        ; stays full for this long
T_PROGRESS          = DM_TICKS 2000
T_RETRY             = DM_TICKS 1000     ; between tries at opening the session

; ---------------------------------------------------------------------------
; Zero page.  CONFIG_DM_ZP_BASE is the first of DM_ZP_LENGTH bytes.
; ---------------------------------------------------------------------------

DM_PTR      = CONFIG_DM_ZP_BASE + 0
DM_COUNT    = CONFIG_DM_ZP_BASE + 2
DM_CRC      = CONFIG_DM_ZP_BASE + 4     ; low byte first
DM_IDX      = CONFIG_DM_ZP_BASE + 8
DM_TMP      = CONFIG_DM_ZP_BASE + 9     ; three bytes

; Tick counts for dm_since.
DM_AT_RX    = CONFIG_DM_ZP_BASE + 12    ; the last byte received
DM_AT_SESS  = CONFIG_DM_ZP_BASE + 14    ; the last byte received or sent
DM_AT_STALL = CONFIG_DM_ZP_BASE + 16    ; the pipe became full
DM_AT_CMD   = CONFIG_DM_ZP_BASE + 18    ; the request began
DM_AT_PROG  = CONFIG_DM_ZP_BASE + 20    ; the last PROGRESS

DM_ZP_LENGTH = 22
