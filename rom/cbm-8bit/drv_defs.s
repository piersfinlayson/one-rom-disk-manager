; drv_defs.s — dm_drives.s's interface to a display
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

; drv_activity
ACT_IDLE            = 0
ACT_READING         = 1
ACT_WRITING         = 2
ACT_TESTING         = 3
ACT_COPYING         = 4
ACT_SECTORS         = 5         ; a module's request on sectors, and ACT_TEXT any other.  act_text has its text
ACT_COMMAND         = 6         ; from here a request isn't on sectors
ACT_DETECTING       = 7
ACT_TEXT            = 8

; drv_error_len is the length of the drive's message in drv_error, 0 if there
; has been no error, or one of these.
DRV_ERROR_ABSENT    = $80       ; the drive didn't respond
DRV_ERROR_TIMEOUT   = $81       ; the drive stopped responding
