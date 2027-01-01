; rbcp_config.s — RBCP configuration for the PET reliability meter
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; As ../../rbcp_config.s, but with a back channel of 64 bytes and no retries.  A retry
; would hide what the meter counts.

CONFIG_ROM_BASE_HI  = SOCKET
CONFIG_ROM_SIZE     = $1000

CONFIG_RBCP_CMD_PAGE        = SOCKET
CONFIG_RBCP_CMD_PAGE_REL    = CONFIG_RBCP_CMD_PAGE - CONFIG_ROM_BASE_HI

CONFIG_RBCP_BCH_BASE        = SOCKET * $100 + $100
CONFIG_RBCP_BCH_START       = CONFIG_RBCP_BCH_BASE - CONFIG_ROM_BASE_HI * $100
CONFIG_RBCP_BCH_SIZE        = 64

CONFIG_RBCP_COMPLETE        = $BB
CONFIG_RBCP_STATUS_OK       = $CC

CONFIG_RBCP_POLL_TIMEOUT    = $FF
CONFIG_RBCP_NV_POLL_TIMEOUT = $FFFF
CONFIG_RBCP_AUX_POLL_TIMEOUT = $FFFF
CONFIG_RBCP_TIMEOUT_RETRIES = $00
CONFIG_RBCP_CMD_PAUSE       = $04

CONFIG_RBCP_ZP_BASE         = $F0
CONFIG_RBCP_ZP_LENGTH       = 16
