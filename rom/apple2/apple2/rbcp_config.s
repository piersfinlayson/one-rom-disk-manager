; rbcp_config.s — RBCP configuration for the Apple II disk manager
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Image 1, a 2KB 2316 in the F8 socket of a II or II+:
;
;   $F800-$F90F  Back channel
;   $F910        "ORDM", then ../src/ii/boot.s and image 1's part of the disk manager
;   $FE00-$FEFF  Command page
;   $FF58        An RTS.  See ../src/blocks.s.  Then the rest of ../src/ii/boot.s
;
; The command page has part of image 1's code in it, because the image is full.  boot.s has read all of
; the image before the session opens.  After a reset One ROM can still be in the last session, and then
; a read of the command page is a command, so boot.s leaves the session before it reads any of it.

CONFIG_ROM_BASE_HI  = $F8
CONFIG_ROM_SIZE     = $0800

CONFIG_RBCP_CMD_PAGE        = $FE
CONFIG_RBCP_CMD_PAGE_REL    = CONFIG_RBCP_CMD_PAGE - CONFIG_ROM_BASE_HI

CONFIG_RBCP_BCH_BASE        = CONFIG_ROM_BASE_HI * $100
CONFIG_RBCP_BCH_START       = 0

; An 8 byte header, PIPE_READ's 8 bytes, and the 256 bytes it can return.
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
