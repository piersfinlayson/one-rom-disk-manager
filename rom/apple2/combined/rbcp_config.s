; rbcp_config.s — RBCP configuration for the Apple II disk manager's 16KB image
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; A 16KB 27128 at $C000-$FFFF, in place of the one ROM of a IIe with a numeric keypad, a IIc or a
; IIc Plus.  $C000-$C0FF can't be read.
;
;   $C100-$DFFF  Image 2.  See ../../6502/dm_image2.s
;   $E000-$FFFF  Image 1, as a IIe's

CONFIG_ROM_BASE_HI  = $C0
CONFIG_ROM_SIZE     = $4000

CONFIG_RBCP_CMD_PAGE        = $E0
CONFIG_RBCP_CMD_PAGE_REL    = CONFIG_RBCP_CMD_PAGE - CONFIG_ROM_BASE_HI

CONFIG_RBCP_BCH_BASE        = $E100
CONFIG_RBCP_BCH_START       = CONFIG_RBCP_BCH_BASE - CONFIG_ROM_BASE_HI * $100

; An 8 byte header, PIPE_READ's 8 bytes, and the 256 bytes it can return.
CONFIG_RBCP_BCH_SIZE        = 512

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
