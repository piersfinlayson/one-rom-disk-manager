; blocks.s — drives that the code in a card's ROM reads and writes a block at a time
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; The ProDOS block call.  The card's ROM has the call's low byte at $CnFF.  Its input is at $42
; to $47, and it returns carry set and A = its error if it fails.
;
; ProDOS makes the call with its RAM in place of Apple's ROM, so a card doesn't use that ROM.  It
; can call an RTS at CARD_RTS, to find which slot it is in from the stack.

    .include "dm_defs.s"
    .include "drv_defs.s"
    .include "dm_module_defs.s"
    .include "plat_defs.s"

.import mark_sector
.import card_error
.import range_kind
.import range_track
.import rs_op
.import dm_done
.import index_bit
.import rs_done
.import dm_progress
.import plat_count

.export block_count
.export block_track

.ifdef CONFIG_A2_IIC
.import plat_is_iic
.import own_in
.import own_out
.endif

; The call's zero page.  Under ProDOS a card's code can change CARD_ZP to CARD_ZP + 5, and not
; the rest.  The display uses all of these at other times, so block_call keeps them.
CARD_ZP     = $3A
COMMAND     = $42
UNIT        = $43
BUFFER      = $44
BLOCK       = $46
KEPT        = BLOCK + 2 - CARD_ZP

CARD_RTS    = $FF58
RTS_OPCODE  = $60

CALL_STATUS = 0
CALL_READ   = 1
CALL_WRITE  = 2
CALL_FORMAT = 3

CAN_FORMAT  = $08               ; in $CnFE

; Offsets in DRIVE_COMMAND's request, and the length of its response without a reply
C_TIMEOUT   = 2
C_LENGTH    = 4
C_COMMAND   = 8

E_IO        = $27
E_NO_DEVICE = $28
E_PROTECTED = $2B
E_OFFLINE   = $2F

ST_NO_MEDIA = $12

; How long the 3.5 inch card's code takes for a block, in 5 ms.  It tries for about 2 s before E_IO.
TIME_READ   = 60 / 5
TIME_WRITE  = 130 / 5

.bss
call_at:    .res 2
per:        .res 1
MODULE_VARIABLES_2
kept:       .res KEPT
result:     .res 1
result_x:   .res 1
result_y:   .res 1
.export card_call
; ---------------------------------------------------------------------------
.segment CONFIG_A2_BLOCK_CODE
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; block_count — the drives on the card at ds_ptr, up to the 2 that the call has numbers for.  If a card's
; disks can be removed, their kind is 3.5 inch until block_identify has read the size of one.
; Returns: A = how many, X = KIND_
; Clobbers: Y
; ---------------------------------------------------------------------------

block_count:
    ldx #KIND_35
    ldy #$FE
    lda (ds_ptr), y
    bmi @removable
    dex
    .assert KIND_35 = KIND_BLOCK + 1, error, "block_count subtracts 1"
@removable:
    and #$30
    beq @one
    lda #1
@one:
    clc
    adc #1
    rts

; ---------------------------------------------------------------------------
; card_call — CARD's CALL.  Calls a routine of a module while it can use the code in a card's ROM, or the drives' code
; in a IIc's own.  No session is open on a IIc then, so the routine calls nothing in this ROM.
; Input: A/X = the routine
; Returns: what the routine returned.  Carry set and A = ST_DRIVE_ABSENT if One ROM can't serve a IIc's own ROM.  The
;          routine wasn't called then
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

card_call:
    sta call_at
    stx call_at + 1
    ldx #KEPT - 1
@keep:
    lda CARD_ZP, x
    sta kept, x
    dex
    bpl @keep
.ifdef CONFIG_A2_IIC
    lda plat_is_iic
    beq @card
    jsr own_in
    lda #ST_DRIVE_ABSENT
    sta result
    php
    bcs @back                   ; it isn't in place, so there is nothing to undo
    plp
@card:
.endif
.ifndef CONFIG_A2_IIE
    lda ZP_MORE_RAM             ; without that RAM, image 1 has the RTS
    beq @rts_there
.endif
    lda RAM_ON
    lda RAM_ON
    lda #RTS_OPCODE
    sta CARD_RTS
@rts_there:
    jsr @call
    bit ROM_ON                  ; keeps carry
    sta result
    stx result_x
    sty result_y
    php
.ifdef CONFIG_A2_IIC
    lda plat_is_iic
    beq @back
    jsr own_out
@back:
.endif
    ldx #KEPT - 1
@restore:
    lda kept, x
    sta CARD_ZP, x
    dex
    bpl @restore
    ldy result_y
    ldx result_x
    lda result
    plp
    rts
@call:
    jmp (call_at)

; ---------------------------------------------------------------------------
; block_track
; Input: range_block, range_kind
; Returns: range_track = the track that has it, on a 3.5 inch disk, or NO_TRACK.  Both
;          sides are one track.  An 800 KB or a 400 KB disk has fewer blocks on a track after every 16
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

block_track:
    ldy range_kind
    lda per_track - KIND_BLOCK, y
    beq @out                    ; a hard disk
    sta per
    lda range_block
    sta call_at
    lda range_block + 1
    sta call_at + 1
    ldx #0
@track:
    lda call_at
    sec
    sbc per
    pha
    lda call_at + 1
    sbc #0
    bcc @got
    sta call_at + 1
    pla
    sta call_at
    inx
    cpx #TRACKS_35
    beq @last
    txa
    and #15
    bne @track
    lda per
    sec
    sbc per_less - KIND_BLOCK, y
    sta per
    bne @track                  ; always taken
@got:
    pla
@last:
    stx range_track
@out:
    rts

TRACKS_35   = 80

; ---------------------------------------------------------------------------
.segment CONFIG_A2_BLOCK_DATA
; ---------------------------------------------------------------------------

.export sizes_lo
.export sizes_hi
.export sizes_length : zeropage
sizes_lo:
    .byte <1600, <2880, <800
sizes_hi:
    .byte >1600, >2880, >800
sizes_length = * - sizes_hi

; Blocks on a track, from KIND_BLOCK, and how many fewer after every 16 tracks
per_track:
    .byte 0, 24, 36, 12
per_less:
    .byte 0, 2, 0, 1


