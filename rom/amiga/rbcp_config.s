; rbcp_config.s — RBCP configuration for the Amiga Disk Manager ROM
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Target: Amiga 600 (68000, 16-bit bus) with a single word-organised (x16)
; Kickstart ROM.  It builds at 256 KB and at 512 KB.
; Change CONFIG_ROM_KB below and everything else follows.

; ---------------------------------------------------------------------------
; ROM geometry
;
; The Amiga maps its Kickstart ROM at the top of the 16 MB address space, so
; the base address follows from the size.  256 KB puts it at $FC0000, 512 KB
; at $F80000.  The Makefile reads CONFIG_ROM_KB from this file to size-check the
; output image, so keep the "EQU <number>" form on that line.
; ---------------------------------------------------------------------------
    ifnd CONFIG_ROM_KB
CONFIG_ROM_KB               EQU 256             ; 256 or 512
    endc
CONFIG_ROM_BASE             EQU ($1000000-(CONFIG_ROM_KB*1024))

; ---------------------------------------------------------------------------
; Bus mapping — see the BUS MAPPING commentary in rbcp_defs.s
;
; One x16 device on a 16-bit bus:
;   BUS_SHIFT  1  one device bus cycle is 2 CPU address bytes
;   DEV_SHIFT  1  the device supplies 2 bytes per bus cycle
;   DEV_MASK   1  region offset bit 0 selects within the pair
;   LANE_OFF   0  the device occupies the whole bus width
;   ENDIAN_XOR 1  the specification puts the even region offset on D0-D7,
;                 which on a big-endian 68K is the HIGHER CPU address of the
;                 pair — so the two bytes of every device word appear at the
;                 opposite CPU addresses to their region offsets
; ---------------------------------------------------------------------------
CONFIG_RBCP_BUS_SHIFT       EQU 1
CONFIG_RBCP_DEV_SHIFT       EQU 1
CONFIG_RBCP_DEV_MASK        EQU 1
CONFIG_RBCP_LANE_OFF        EQU 0
CONFIG_RBCP_ENDIAN_XOR      EQU 1

; ---------------------------------------------------------------------------
; ROM image layout
;
;   CONFIG_ROM_BASE .. $FFFBFF   application code and data
;   $FFFC00 .. $FFFDFF           back-channel region  (512 bytes, zeroed)
;   $FFFE00 .. $FFFFFF           command page         (512 bytes, zeroed)
;
; Both regions are at the top of the image and so are at the same CPU address
; for 256 KB and 512 KB.  The device-side values differ between the two sizes,
; and rbcp_defs.s derives them from CONFIG_ROM_BASE.
; ---------------------------------------------------------------------------
CONFIG_RBCP_BCH_SIZE        EQU 512             ; DEVICE bytes, incl. header

CONFIG_RBCP_CMD_PAGE_ABS    EQU ($1000000-(256<<CONFIG_RBCP_BUS_SHIFT))
CONFIG_RBCP_BCH_ABS         EQU (CONFIG_RBCP_CMD_PAGE_ABS-((CONFIG_RBCP_BCH_SIZE>>CONFIG_RBCP_DEV_SHIFT)<<CONFIG_RBCP_BUS_SHIFT))

; ---------------------------------------------------------------------------
; Complete and status-OK sentinel values
;
; Before each ENTER_CMD_RESP the Disk Manager ROM chooses each value, or its
; inverse, so it differs from what the progress or response location holds.
; After a session, a resume or a reboot of One ROM the region may hold a
; value from an earlier session, or from another image.  None of $BB, $44,
; $CC and $33 is $AA.
; ---------------------------------------------------------------------------
CONFIG_RBCP_COMPLETE        EQU $BB             ; inverse $44 = pending
CONFIG_RBCP_STATUS_OK       EQU $CC             ; inverse $33 = failed

; ---------------------------------------------------------------------------
; Timeouts and retries — arbitrary loop counts, no fixed unit.  0 = forever.
;
; A command that times out isn't sent again.  A PIPE_READ sent twice removes
; bytes from the pipe twice, and a PIPE_WRITE sent twice adds its bytes to the
; pipe twice.  Either breaks the frame in flight.
; ---------------------------------------------------------------------------
CONFIG_RBCP_POLL_TIMEOUT    EQU $0000FFFF
CONFIG_RBCP_NV_POLL_TIMEOUT EQU $00FFFFFF
CONFIG_RBCP_TIMEOUT_RETRIES EQU 0
CONFIG_RBCP_CMD_PAUSE       EQU $100            ; the pause between reset stages
CONFIG_RBCP_AUX_POLL_TIMEOUT EQU $00FFFFFF

; ---------------------------------------------------------------------------
; Scratch RAM used by the RBCP library — 32 bytes of chip RAM, clear of the
; exception vector table.
; ---------------------------------------------------------------------------
CONFIG_RBCP_SCRATCH_BASE    EQU $00001000
CONFIG_RBCP_SCRATCH_SIZE    EQU 32

; ---------------------------------------------------------------------------
; Un-swap buffer for the response data section
;
; rbcp_read_data copies device bytes out of the back-channel data section into
; this buffer in linear order.  The longest read is a 24-byte device name.
; Pipe data is copied out by amiga_dm_proto.s and doesn't use it.
; ---------------------------------------------------------------------------
CONFIG_RBCP_DATA_BUF        EQU $00002200
CONFIG_RBCP_DATA_BUF_SIZE   EQU 48

; ---------------------------------------------------------------------------
; The library's optional commands.  Suspend mode writes RESTORE and puts the
; back-channel region back with SLOT_POKE, and leaves command-response mode
; with EXIT_CMD_RESP_RESTORE.
; ---------------------------------------------------------------------------
CONFIG_RBCP_SLOT_POKE       EQU 1
CONFIG_RBCP_EXIT_RESTORE    EQU 1
CONFIG_RBCP_CHOSEN_VALUES   EQU 1
