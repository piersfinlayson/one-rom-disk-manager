; dm_suspend_defs.s — SUSPEND's request
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

; Offsets in SUSPEND's payload, and of the fields after the first.
SP_CMD_RESP         = 0
SP_RAM_SLOT         = 1
SP_OFFSET           = 4
SP_FIELDS           = 8         ; RESUME_VALUE, REBOOT_VALUE and RESTORE
BF_BYTES            = 4

SUSP_VALUE_MAX      = 32        ; the longest value

; Offsets in susp_values
V_RESUME            = 0
V_REBOOT            = SUSP_VALUE_MAX
V_RESTORE           = 2 * SUSP_VALUE_MAX

RAM_SLOT_INVALID    = $AA
RAM_ACTIVE          = 1         ; in GET_RAM_SLOT_INFO_ALL's response

BCH_END             = CONFIG_RBCP_BCH_START + CONFIG_RBCP_BCH_SIZE
