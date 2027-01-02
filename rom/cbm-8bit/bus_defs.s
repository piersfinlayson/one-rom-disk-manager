; bus_defs.s — the interface to a Commodore drive bus
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; dos.s reaches the drive only through the routines listed here.  iec.s
; provides them for the serial bus, and ieee488.s for IEEE-488.
;
;   bus_init      Releases the bus lines.  Call it once, after the machine's ports are
;                 set up.
;   bus_listen    Makes a device the listener.  A = address, X = secondary.
;   bus_unlisten  Ends bus_listen.
;   bus_talk      Makes a device the talker.  A = address, X = secondary.
;   bus_untalk    Ends bus_talk.
;   bus_send      Sends a byte to the listener.  A = byte, carry set = last.
;   bus_recv      Receives a byte from the talker.  Returns it in A.
;   bus_pause     Leaves the bus alone for A milliseconds.
;
; Every routine except bus_init and bus_pause returns with carry clear if it
; worked.  Otherwise carry is set, A is a BUS_ERR_ value and the lines are
; released.
; Every routine keeps Y and may change X.
;
; The application provides:
;
;   bus_start     Called before a device is made the listener or the talker.  Returns carry set if
;                 there is no time for that.  Keeps A, X, Y.
;   bus_waiting   Called about once a second while a busy device is waited for.
;                 Returns carry set to stop waiting, and the wait fails with
;                 BUS_ERR_TIMEOUT.  It may change A, X and Y but must not call
;                 a bus routine.
;
; Interrupts must be masked.  An interrupt in the middle of a byte can lose a
; bit.

    .include "cbm_config.s"

; ---------------------------------------------------------------------------
; Errors.  Bit 7 separates them from the drive's own error numbers, which are
; two decimal digits.
; ---------------------------------------------------------------------------

BUS_ERR_ABSENT  = $80       ; no device answers at that address
BUS_ERR_TIMEOUT = $81       ; the device stopped answering, or bus_waiting
                            ; stopped the wait

; ---------------------------------------------------------------------------
; Secondary addresses.  The low four bits are the channel.
; ---------------------------------------------------------------------------

BUS_SA_DATA     = $60
BUS_SA_CLOSE    = $E0
BUS_SA_OPEN     = $F0

; ---------------------------------------------------------------------------
; Zero page.  CONFIG_CBM_ZP_BASE is the first of CBM_ZP_LENGTH bytes.
; ---------------------------------------------------------------------------

BUS_END     = CONFIG_CBM_ZP_BASE + 13   ; bit 7 set if the last byte bus_recv
                                        ; returned ends the data
BUS_BYTE    = CONFIG_CBM_ZP_BASE + 1
BUS_TMP0    = CONFIG_CBM_ZP_BASE + 2
BUS_TMP1    = CONFIG_CBM_ZP_BASE + 3
BUS_TMP2    = CONFIG_CBM_ZP_BASE + 4
BUS_TMP3    = CONFIG_CBM_ZP_BASE + 5

DOS_ZP_BASE = CONFIG_CBM_ZP_BASE + 6

; KEY_LOOK — records in key_seen that Space is down, for look_at_key in dm_display.s.  Clobbers A.  Keeps carry.
.macro KEY_LOOK
.ifdef CONFIG_KEY_SEEN
    lda CONFIG_KEY_PORT
    eor #$FF
    ora CONFIG_KEY_SEEN
    sta CONFIG_KEY_SEEN
.endif
.endmacro
