; dos_defs.s — the interface to Commodore's drive DOS commands
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
;   dos_find          Finds the next drive on the bus.
;   dos_id            Resets the drive and reads its ID text.
;   dos_reset         The same, for a drive whose own memory can be wrong.
;   dos_command       Sends a command.
;   dos_status        Reads the drive's status.
;   dos_reply         Reads the reply to a command, for example M-R.
;   dos_open          Opens the drive's sector buffer.
;   dos_read_sector   Reads a sector.
;   dos_verify_sector Compares a sector with data.
;   dos_write_sector  Writes a sector.
;   dos_send_buffer   Sends a sector's data to the drive's sector buffer.
;   dos_write_buffer  Writes the drive's sector buffer to a sector.
;   dos_read_memory   Reads bytes from the drive's memory into dos_text.
;   dos_compare       Compares a sector with the drive's sector buffer, in the
;                     drive.  Only for a drive with a 1541's job queue.
;
; dos_command also formats a disk.  Send "N0:NAME,ID" with dos_command
; for a full format or "N0:NAME" for a quick one, then call dos_status.  A full
; format that fails returns error 21, whatever the cause.  A write-protected disk is
; one cause.
;
; With no disk, a 1581 returns error 74 for I0 and 70 for a read or a write.  A 1571
; returns 21 for U0>M1 and U0>M0, and for an unformatted disk too.
;
; To write the same data to several sectors, call dos_send_buffer once and
; dos_write_buffer for each sector.
;
; Every routine returns with carry clear if it worked.  Otherwise carry is set
; and A is the drive's error number, DOS_ERR_FIRST to 99, or a BUS_ERR_ value.
; Every routine changes A, X and Y.

    .include "bus_defs.s"
    .include "vars.s"

; ---------------------------------------------------------------------------
; Zero page.  The caller sets all of these except DOS_TMP, DOS_LEFT and DOS_ONE.
; ---------------------------------------------------------------------------

; The first eight are the module API's drive block, so their addresses don't change.
DOS_DEVICE      = DOS_ZP_BASE + 0       ; the drive's address on the bus
DOS_TRACK       = DOS_ZP_BASE + 1
DOS_SECTOR      = DOS_ZP_BASE + 2
DOS_DRIVE       = DOS_ZP_BASE + 3       ; 0 or 1, for a unit with two drives
DOS_COUNT       = DOS_ZP_BASE + 4       ; sectors, for dm_drives.s
DOS_BUF_PTR     = DOS_ZP_BASE + 5       ; a 256 byte sector buffer
.assert BUS_END = DOS_ZP_BASE + 7, error, "BUS_END is the last of the drive block"
DOS_CMD_PTR     = DOS_ZP_BASE + 8       ; the text for dos_command, changed by
                                        ; every routine that sends a command
DOS_TMP         = CONFIG_CBM_ZP_BASE

.ifdef CONFIG_CBM_IEEE488
DOS_LEFT        = DOS_ZP_BASE + 10
DOS_ONE         = DOS_ZP_BASE + 11      ; 1 if DOS_DEVICE has DOS 1, or 0.  find_dos_one sets it.
                                        ; For another drive the caller restores its value
CBM_ZP_LENGTH   = DOS_ONE + 1 - CONFIG_CBM_ZP_BASE
.else
CBM_ZP_LENGTH   = DOS_CMD_PTR + 2 - CONFIG_CBM_ZP_BASE
.endif

; ---------------------------------------------------------------------------
; The addresses a drive can have
; ---------------------------------------------------------------------------

DOS_DEVICE_FIRST = 8
DOS_DEVICE_LAST  = 30

; ---------------------------------------------------------------------------
; The status
; ---------------------------------------------------------------------------

DOS_ERR_FIRST   = 20        ; a lower number isn't an error
DOS_MSG_ID      = 73        ; the ID text's number, after a reset

; ---------------------------------------------------------------------------
; A 1541 job's results
; ---------------------------------------------------------------------------

DOS_JOB_OK      = 1
DOS_JOB_DIFFERS = 7         ; the sector isn't the same as the buffer

; ---------------------------------------------------------------------------

; dos_text has the last status read, without its carriage return.  This is the longest, and a
; longer one is cut short.  Commands are built there too, so it is valid only after a routine
; that reads the status.
DOS_TEXT_SIZE   = 40
.ifdef CONFIG_CBM_IEEE488
DOS_TEXT_ROOM   = 58            ; the longest command a drive takes
.else
DOS_TEXT_ROOM   = DOS_TEXT_SIZE
.endif
