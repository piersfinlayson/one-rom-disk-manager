; rbcp_config.s — RBCP configuration for the VIC-20 disk manager
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; An 8KB 2364 at $E000-$FFFF, in the kernal socket.

CONFIG_ROM_BASE_HI  = $E0
CONFIG_ROM_SIZE     = $2000

CONFIG_RBCP_CMD_PAGE        = CONFIG_ROM_BASE_HI
CONFIG_RBCP_CMD_PAGE_REL    = CONFIG_RBCP_CMD_PAGE - CONFIG_ROM_BASE_HI

CONFIG_RBCP_BCH_BASE        = CONFIG_ROM_BASE_HI * $100 + $100
CONFIG_RBCP_BCH_START       = CONFIG_RBCP_BCH_BASE - CONFIG_ROM_BASE_HI * $100

; An 8 byte header, PIPE_READ's own 8 bytes, and the 256 bytes it can return.
CONFIG_RBCP_BCH_SIZE        = 272

; The image has $00 where the progress and response bytes go, and neither these
; nor their inverses are $00.
CONFIG_RBCP_COMPLETE        = $BB
CONFIG_RBCP_STATUS_OK       = $CC

CONFIG_RBCP_POLL_TIMEOUT    = $FF
CONFIG_RBCP_NV_POLL_TIMEOUT = $FFFF
CONFIG_RBCP_AUX_POLL_TIMEOUT = $FFFF

; Sends a command again if One ROM didn't receive it.
CONFIG_RBCP_TIMEOUT_RETRIES = $03

; Used by rbcp_reset, which has no back channel to poll.
CONFIG_RBCP_CMD_PAUSE       = $04

CONFIG_RBCP_ZP_BASE         = $F0
CONFIG_RBCP_ZP_LENGTH       = 16
