; disk.s — a Disk II: motor, head, and tracks of 16 or 13 sectors
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; A Disk II has no processor and no DOS.  The controller's register has the next byte from the disk
; once its bit 7 is set, every 32 cycles.
;
; A track is read or written in one turn of the disk.  A sector goes into two pages as it passes, the
; top 6 bits of its bytes in one and the bottom 2 in the other, and is decoded after the turn.  There is
; room for all 16, at CONFIG_A2_SIX and CONFIG_A2_TWO.
;
; A disk from before DOS 3.3 has 13 sectors on a track.  The top 5 bits are in one page and the bottom 3
; in the other.  The mark in the headers identifies it, and use_mark sets this up for the disk that is in
; the drive.  DOS 3.2 formats only the headers, so a sector that it never wrote has sync bytes in place of
; its data.  A READ of one fails with ST_NO_DATA.  Most disks that programs were sold on have a 16-sector
; boot sector in place of the data of one sector of track 0, so that a 16-sector controller can start them.
; A READ of that fails with ST_OTHER_FORMAT.
;
; Nothing here waits for a drive for ever.  WAIT_ looks for a byte a number of times and then
; fails.
;
; The head's track is worked out from a sector's header.  Without one that can be read, the head is
; moved out until it is certain to have reached track 0, which drives it against its stop.  That
; happens at most once until the motor is turned off.  A disk that isn't formatted is the usual
; reason.
;
; X = the slot times 16 in everything that uses the drive.

    .include "dm_defs.s"
    .include "dm_module_defs.s"
    .include "drv_defs.s"
    .include "plat_defs.s"

.import mark_sector
.import bit_masks
.import rs_op
.import retries
.import dm_done
.import dm_buf
.import index_bit
.import rs_done
.import dm_hdr
.import dm_now
.import dm_since
.import dm_progress
.import plat_count

.export disk_start
.export disk_there
.export disk_track
.export disk_format
.export disk_identify
.export disk_idle
.export motor_on
.export disk_off

; The controller's switches, for slot 0
PHASE       = $C080             ; off, and on at the address after it, for each of 4
MOTOR_OFF   = $C088
MOTOR_ON    = $C089
DRIVE_1     = $C08A
Q6L         = $C08C
Q6H         = $C08D
Q7L         = $C08E
Q7H         = $C08F

.ifdef CONFIG_DM_SLOTS
SIX         = 0                 ; disk_start writes the addresses
TWO         = 0
.else
SIX         = CONFIG_A2_SIX * $100
TWO         = CONFIG_A2_TWO * $100
.endif
TWO_AT_16   = $100 - 86         ; where the bottom bits start in a sector's page
TWO_AT_13   = $100 - 154
.assert SIX & $0FFF = 0 .and TWO & $0FFF = 0, error, "A sector's number is put in with ORA"

to_disk     = CONFIG_A2_TABLES * $100           ; the byte on the disk for 6 or 5 bits
headers     = (dm_buf + $7F) & $FF80            ; for format_track, 128 bytes that don't cross a page
.assert headers + 128 <= dm_buf + $110, lderror, "The headers don't fit in dm_buf"
from_disk   = CONFIG_A2_TABLES * $100 + $80     ; the 6 or 5 bits a disk byte stands for, from $80
NOT_A_BYTE  = $80               ; in from_disk, for any that a disk doesn't have

slot        = drv_x
track_no    = drv_track         ; the track number the headers have to have
volume      = DISK_ZP + 0       ; from the last header, or the one to format with
tries       = DISK_ZP + 1       ; headers to read before it fails
nibbles     = DISK_ZP + 2
tmp         = DISK_ZP + 3
idx         = DISK_ZP + 4
header      = DISK_ZP + 6       ; checksum, sector, track, volume
sector      = DISK_ZP + 10
six_page    = DISK_ZP + 11      ; for a II, whose RAM can be 48, 32 or 16 KB
first       = DISK_ZP + 12      ; the sectors being done, as places in the range, and the one after the last
last        = DISK_ZP + 13
place       = DISK_ZP + 14
turns       = DISK_ZP + 15      ; tries left
drive       = DISK_ZP + 16      ; drv_handle's place in at_track
fresh       = DISK_ZP + 17      ; the sectors wanted before this turn, two bytes
differs     = DISK_ZP + 19      ; two bytes
target      = DISK_ZP + 21      ; for the head, in half tracks
waits       = DISK_ZP + 22
gap         = left              ; sync bytes between sectors, for format
two_page    = DISK_ZP + 25
room_mask   = DISK_ZP + 26      ; for a sector's number: 15, or 0 when there is room for one
one_a_turn  = DISK_ZP + 27      ; set while read_track is to stop after each sector

; Set by use_mark, from `formats`
sectors     = DISK_ZP + 28      ; on a track
two_at      = DISK_ZP + 29      ; TWO_AT_16 or TWO_AT_13
syncs       = DISK_ZP + 30      ; sync bytes before a sector's data, after the first, when a track is formatted
is_13       = DISK_ZP + 31      ; 0 for 16 sectors, or IS_13
step        = DISK_ZP + 32      ; from a sector's number to that of the one after it on a track
FORMAT_SIZE = 5
; The same when one sector is written.  That starts some bytes after its header, and from there to its data is
; then as long as on Apple's disks.
SYNCS_16    = 5
SYNCS_13    = 9
IS_13       = $81               ; bit 0 and another one, for use_mark

mark        = DISK_ZP + 33      ; the last byte of the mark in this disk's headers
seen        = DISK_ZP + 34      ; the same for the last header that was read
.assert seen < CONFIG_A2_ZP_BASE + 48, error, "disk.s has too much zero page"

; Neither is kept while the head moves
two_ptr     = DISK_ZP + 21      ; the sector's pages
six_ptr     = DISK_ZP + 23

; For decode and encode, which don't use a header
three       = DISK_ZP + 1       ; places in a sector's pages
five        = DISK_ZP + 2
low         = DISK_ZP + 5       ; the bottom 3 bits of 5 bytes

HDR_SECTOR  = header + 1
HDR_TRACK   = header + 2
HDR_VOLUME  = header + 3

SECTORS     = 16                ; the most on a track
MARK_16     = $96
MARK_13     = $B5
GROUPS      = 51                ; of 5 bytes in a sector of 13
HEADERS     = 34                ; two turns, and a read can start after a header
HEADERS_ANY = 20                ; a turn
HALF_TRACKS = 80                ; of 40 tracks

TURNS       = 5                 ; tries at a track, each up to two turns
TURNS_IDLE  = 2                 ; and while no session is open
CHECK_HEAD  = TURNS - 2         ; the tries left when the head's track is checked

; Waits, in units of 5 ms
STEP        = 1
SETTLE      = 5
SPIN_UP     = 200
TURN        = 40
TURN_WORK   = 30                ; decoding a track, or encoding it
ONE_SECTOR  = 15                ; reading and decoding one of several, about a third of a turn

T_MOTOR     = DM_TICKS 2000     ; the motor is turned off this long after a drive was last used

GAP_MOST    = 23                ; sync bytes between sectors, and `syncs` more.  That fits in a turn at 297 rpm
GAP_STEP    = 4                 ; fewer at each try to find the most that fit.  The last try fits at 310 rpm
GAP_LESS    = 2                 ; fewer sync bytes than the most that fit

NOT_KNOWN   = $FF               ; the only one with bit 7 set

; ---------------------------------------------------------------------------
; WAIT_Y, WAIT_A
; Waits for the next byte, for `looks` times 6 cycles.  A byte is 32 cycles after the last, and a
; sync byte 40. Then it goes to `none`.
; ---------------------------------------------------------------------------

.macro WAIT_Y looks, none
    .repeat looks - 1
        ldy Q6L, x
        bmi :+
    .endrepeat
    ldy Q6L, x
    bpl none
:
.endmacro

.macro WAIT_A looks, none
    .repeat looks - 1
        lda Q6L, x
        bmi :+
    .endrepeat
    lda Q6L, x
    bpl none
:
.endmacro

; IN_SIX, IN_TWO — A = the page in SIX, or in TWO, for sector A
.macro IN_SIX
.ifdef CONFIG_DM_SLOTS
    and room_mask
    ora six_page
.else
    ora #>SIX
.endif
.endmacro

.macro IN_TWO
.ifdef CONFIG_DM_SLOTS
    and room_mask
    ora two_page
.else
    ora #>TWO
.endif
.endmacro

IN_FIELD    = 5                 ; looks for a byte that follows another
IN_SYNC     = 6                 ; and for one that follows a sync byte.  read_header's last is then 47 cycles after
                                ; it.  After a look too few a byte can pass unseen, and with it a header

; ---------------------------------------------------------------------------
.bss
; ---------------------------------------------------------------------------

motor_on:   .res 1              ; set while a motor is on
selected:   .res 1              ; the drive it is
stop_used:  .res 8 * 2          ; for each drive, set once its head has been driven against its stop
data_at:    .res 1              ; each's
gap_used:   .res 1              ; for the last track that was formatted, or 0.  disk_off needs it after stop_used
gap_drive:  .res 1              ; the drive that is for
at_track:   .res 8 * 2          ; half tracks from track 0, or NOT_KNOWN
sums:       .res 16             ; each sector's checksum byte
empty:      .res 2              ; a bit for each sector that has a header and no data of its own
bad_status: .res 1              ; for a READ that failed

; ---------------------------------------------------------------------------
.segment CONFIG_A2_DISK_CODE
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; write_data — writes a data field, with sync bytes before it.
; write_all — writes a track.  It starts with 514 sync bytes, which the end of the last sector goes over.
; With them the track is longer than a turn at 290 rpm whatever the gap is, so that nothing that was there
; before is left.  Then there is a header and a data field for each sector.
; Input: two_ptr, six_ptr and w_sum = the data field, X = slot.  For write_all, todo = the sectors, idx = 0,
;        headers and gap
; Clobbers: A, Y
;
; A byte is written every 32 cycles and a sync byte every 40, counted from one STA to the next.  With 13
; sectors a sync byte is every 36, as in Apple's code for them.
; A branch to another page takes a cycle more, so all of this is in one.
; ---------------------------------------------------------------------------

    .align 256
write_data:
    lda #1
    sta todo
    lda Q6H, x
    lda #$FF
    sta Q7H, x                  ; the first sync byte
    cmp Q6L, x                  ; 40 = 4, 2, 3, 3, 3, then 6, 14 and 5 in put_sync
w_syncs:
    ldy #0                      ; from use_mark
    bit tmp
    bit tmp
    jmp w_sync

put_sync:                       ; 14 cycles before its STA, or 10 with 13 sectors
    jmp put_40                  ; use_mark changes it
put_40:
    nop
put:                            ; 9
    nop
put_36:
    bit tmp
put_4:
    nop
    nop
    sta Q6H, x
    cmp Q6L, x
    rts
.assert >put_40 = >put_36, error, "use_mark changes only the low byte"

write_all:
    lda Q6H, x
    lda #$FF
    sta Q7H, x                  ; the first sync byte
    cmp Q6L, x                  ; 40 = 4, 2, 9, then 6, 14 and 5
    ldy #0
    bit tmp
    bit tmp
    bit tmp
@lead:
    jsr put_sync
    dey
    bne @lead                   ; 36 = 4, 6, 2, 2, 2, then 6, 9 and 5
    nop
    jsr put
    nop                         ; 40 = 4, 6, 2, 3, then 6, 14 and 5
    jmp w_gap
w_next:
    jsr put_4
    nop                         ; 40 = 4, 6, 2, 3, then 6, 14 and 5
    ldy gap
w_gap:                          ; 40 = 4 and 6 to come back, 2, 3, then 6, 14 and 5
    jsr put_sync
    dey
    bne w_gap
    lda #$D5                    ; 36 = 4, 6, 2, 2, 2, 6, 9 and 5
    jsr put
    lda #$AA                    ; 32 = 4, 6, 2, 6, 9 and 5
    jsr put
w_mark:
    lda #MARK_16                ; use_mark changes it
    jsr put
    ldy idx
@field:                         ; 32 = 4, 6 and 3, or 4, 6 and 3 to come back, then 10, 4 and 5
    bit tmp
    bit tmp
    nop
    nop
    lda headers, y
    sta Q6H, x
    cmp Q6L, x
    iny
    tya
    and #7
    bne @field
    lda #$DE                    ; 32 = 4, 6, 2, 2, 3, then 6, 4 and 5
    sty idx
    jsr put_4
    lda #$AA
    jsr put
    lda #$EB
    jsr put
    lda #$FF
    jsr put
    ldy syncs                   ; 40 = 4, 6, 3, 2, then 6, 14 and 5
    dey

w_sync:
    jsr put_sync
    dey
    bne w_sync
    lda #$D5
    jsr put
    lda #$AA
    jsr put
    lda #$AD
    jsr put
    ldy two_at
@two:                           ; 32 = 4, 6 and 3, or 4, 4, 2 and 3 to come back, then 9, 5 and 5
    bit tmp
    bit tmp
    bit tmp
    lda (two_ptr), y
    sta Q6H, x
    cmp Q6L, x
    nop
    nop
    iny
    bne @two
    nop
@six:                           ; 32 = 4, 4, 2, 2 and 2, or 4, 5, 2 and 3 to come back, then 8, 5 and 5
    nop
    nop
    nop
    nop
    lda (six_ptr), y
    sta Q6H, x
    cmp Q6L, x
    bit tmp
    nop
    iny
    bne @six
    nop                         ; 32 = 4, 5, 2, 2, 2, 2, then 6, 4 and 5
w_sum:
    lda #$FF
    jsr put_4
    lda #$DE
    jsr put
    lda #$AA
    jsr put
    lda #$EB
    jsr put
    lda #$FF
    jsr put
    dec a:todo                  ; 36 = 4, 6, 6, 2, 3, then 6, 4 and 5
    beq @end
    jmp w_next
@end:
    lda Q7L, x
    lda Q6L, x
    rts
.assert >(* - 1) = >write_data, error, "The timed code crosses a page"

    .align 2                    ; read_header's first loop then starts a page

; ---------------------------------------------------------------------------
; read_header — reads the next header whose checksum is right, of any track and either kind of disk.
; Input: X = slot
; Returns: carry clear and the header, or carry set if there isn't one in a turn or no byte comes
; Clobbers: A, Y
; ---------------------------------------------------------------------------

no_header:
    sec
    rts
read_header:
    ldy #<(-PAGES_TURN)
    sty nibbles
@byte:
    iny
    bne @d5
@page:
    inc nibbles
    beq no_header
@d5:
    WAIT_A IN_SYNC, @byte
    cmp #$D5
    bne @byte
@is_d5:
    jsr third_byte
    bpl @byte
    cmp #$D5
    bne @not_d5
    iny                         ; a track can be all $D5 $AA
    bne @is_d5
    beq @page                   ; always taken
@not_d5:
    cmp #MARK_16
    beq @mark
    cmp #MARK_13
    bne @byte
@mark:
    sta seen
    ldy #3
@field:                         ; carry is set, by the CMP and then by each ROL
    WAIT_A IN_FIELD, @byte
    rol a
    sta tmp
    jsr next_byte
    bpl @byte
    and tmp                     ; 25 cycles from this byte to the next
    sta header, y
    dey
    bpl @field
    lda header
    eor header + 1
    eor header + 2
    eor header + 3
    bne @byte                   ; the checksum is wrong
    clc
    rts
.assert >(* - 1) = >@byte, error, "read_header's loops cross a page"

PAGES_TURN  = 27                ; of bytes, which is a little more than a turn

; ---------------------------------------------------------------------------
; third_byte — the byte after $D5 $AA, once the $D5 has been read.
; next_byte — the next byte.
; Input: X = slot
; Returns: N set and A = the byte, or N clear if it isn't $D5 $AA or no byte comes
; Clobbers: A
; ---------------------------------------------------------------------------

not_mark:
    lda #0
mark_out:
    rts
third_byte:
    jsr next_byte
    bpl mark_out
    cmp #$D5                    ; once more, but not for ever.  The last byte stays when a drive stops
    bne @aa
    jsr next_byte
    bpl mark_out
@aa:
    cmp #$AA
    bne not_mark
    ; fall through
next_byte:
    .repeat IN_FIELD - 1
        lda Q6L, x
        bmi @got
    .endrepeat
    lda Q6L, x
@got:
    rts

; ---------------------------------------------------------------------------
; next_header — reads the next header of this track with a sector still to do.
; Input: tries, wanted, track_no, X = slot
; Returns: carry clear and sector, or carry set if there isn't one in `tries` headers
; Clobbers: A, Y
; ---------------------------------------------------------------------------

next_header:
    dec tries
    beq @none
    jsr read_header
    bcs @none
    lda HDR_TRACK
    cmp track_no
    bne next_header
    lda seen
    cmp mark
    bne next_header
    lda HDR_SECTOR
    cmp sectors
    bcs next_header
    sta sector
    jsr sector_bit
    and wanted, x
    ldx slot
    tay
    beq next_header             ; done already
    clc
    rts
@none:
    sec
    rts

; sector_done — removes sector from the ones to do.  Returns Z set if none is left, and X = slot.
; Clobbers A, Y.
sector_done:
    jsr sector_bit
    eor wanted, x               ; its bit is set
    sta wanted, x
    ldx slot
    lda wanted
    ora wanted + 1
    rts

; ---------------------------------------------------------------------------
; read_track — reads the sectors in `wanted` into the buffers.
; Input: wanted, track_no, X = slot
; Returns: carry clear if all of them were read, or one if one_a_turn is set.  `wanted` has the rest, and
;          `empty` those that have no data of their own
; Clobbers: A, Y
; ---------------------------------------------------------------------------

DATA_SEARCH = 80                ; bytes after a header.  The most sync bytes before data are about 30

read_track:
    lda Q7L, x
    lda Q6L, x
    lda #HEADERS
    sta tries
read_next:
    jsr next_header
    bcc read_data
    rts

no_data:
    lda tmp                     ; all of them together have at most one 0 bit.  Some copies have $FE in place of
    inc tmp                     ; $FF, and after a slip of a bit a row of those is a row of $FD, $FB and so on
    ora tmp
    cmp #$FF
    bne read_next
mark_empty:
    lda #ST_NO_DATA
    .byte $2C                   ; BIT, over the next instruction
mark_other:
    lda #ST_OTHER_FORMAT
    sta bad_status
    jsr sector_bit
    ora empty, x
    sta empty, x
    jmp read_done

read_data:
    jsr pages                   ; 10 bytes pass before the data, which is 320 cycles
read_from:
    lda #$FF
    sta tmp
    ldy #DATA_SEARCH
@byte:
    dey
    beq no_data
    cpy #DATA_SEARCH - 11       ; the bytes after the header aren't sync bytes
    bcs @d5
    and tmp
    sta tmp
@d5:
    WAIT_A IN_FIELD, @byte
    cmp #$D5
    bne @byte
@is_d5:
    jsr third_byte
    bpl @byte
    cmp #$D5
    bne @not_d5
    dey
    bne @is_d5
    beq no_data                 ; always taken
@not_d5:
    cmp #$AD
    beq read_fields
    cmp mark
    beq mark_empty              ; the next header, so there was no room for data
    cmp #MARK_16
    beq mark_other              ; a 16-sector boot sector on a disk of 13.  On one of 16 a 13's mark is passed over
    bne @byte                   ; always taken

read_fields:
    lda #0                      ; the running exclusive OR of the bytes
    ldy two_at
read_twos:
    sty idx                     ; 28 cycles, and a byte takes 32
    WAIT_Y IN_FIELD, read_again
    eor from_disk - $80, y
    ldy idx
    sta (two_ptr), y
    iny
    bne read_twos
read_sixes:
    sty idx
    WAIT_Y IN_FIELD, read_again
    eor from_disk - $80, y
    ldy idx
    sta (six_ptr), y
    iny
    bne read_sixes
    WAIT_Y IN_FIELD, read_again
    eor from_disk - $80, y
    bne read_again              ; the checksum is wrong, so it is read again
.assert >(* - 1) = >read_from, error, "read_data's loops cross a page"
read_done:
    jsr sector_done
.ifdef CONFIG_DM_SLOTS
    beq @out
    lda one_a_turn
    beq read_again
@out:
.else
    bne read_again
.endif
    clc
    rts
read_again:
    jmp read_next

; ===========================================================================
; Motor and head
; ===========================================================================

; ---------------------------------------------------------------------------
; disk_start — called once, before anything else here.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

disk_start:
    ldx #15
    lda #NOT_KNOWN
@tracks:
    sta at_track, x
    dex
    bpl @tracks
    stx mark                    ; $FF, which isn't a mark
    lda #MARK_16
    jsr use_mark
.ifdef CONFIG_DM_SLOTS
    ldx ZP_RAM
    lda sixes, x
    sta six_page
    lda twos, x
    sta two_page
    lda masks, x
    sta room_mask
    lda #0
    sta one_a_turn
.endif
    rts

; ---------------------------------------------------------------------------
; wait
; Input: A = how long, in units of 5 ms
; Returns: Z set
; Clobbers: A, Y.  Keeps X
; ---------------------------------------------------------------------------

wait:
    sta waits
@again:
    jsr plat_count
    ldy #4
@pause:
    lda #250                    ; 1250 cycles
    sec
@less:
    sbc #1
    bne @less
    dey
    bne @pause
    dec waits
    bne @again
    rts

; count — adds A units of 5 ms to the clock without waiting.  Clobbers A.  Keeps X, Y.
count:
    sta waits
@again:
    jsr plat_count
    dec waits
    bne @again
    rts

; ---------------------------------------------------------------------------
; disk_idle — turns the motor off once no drive has been used for T_MOTOR.
; disk_off — turns it off.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

disk_idle:
    lda motor_on
    beq disk_out
    ldy #DRV_AT_USED
    jsr dm_since
    cpx #>T_MOTOR
    bcc disk_out
    bne disk_off
    cmp #<T_MOTOR
    bcc disk_out
disk_off:
    ldx #16                     ; what uses the drives next is another job
    lda #0
@stop:
    sta stop_used, x
    dex
    bpl @stop
motor_off:
    lda motor_on
    beq disk_out
    lda selected
    and #$F0
    tay
    lda MOTOR_OFF, y
    lda #0
    sta motor_on
disk_out:
    rts

; ---------------------------------------------------------------------------
; disk_select — turns on drv_handle's motor, if it isn't on, waits until it is at speed, and reads
; which track the head is at.
; Returns: X = slot
; Clobbers: A, Y
; ---------------------------------------------------------------------------

disk_select:
    ldy #DRV_AT_USED
    jsr dm_now
    ldx slot
    lda drv_handle
    cmp selected
    bne @other
    lda motor_on
    bne disk_out
@other:
    jsr motor_off
    ldy drv_handle              ; $60 and $61, so it is the slot times 16 and the drive's number
    sty selected
    lda DRIVE_1, y
    tya
    lsr a                       ; to 12 and 13.  Carry is the drive's number
    php
    lsr a
    lsr a
    plp
    adc #0
    sta drive
    lda Q7L, x
    lda Q6L, x
    lda MOTOR_ON, x
    inc motor_on
    lda #SPIN_UP
    jsr wait
    ; fall through

; at_header — sets at_track, and the disk's kind, from the next header.  Returns carry set if none can be
; read.  Clobbers A, Y.
at_header:
    jsr read_header
    bcs @out
    lda seen
    jsr use_mark
    lda HDR_TRACK
    cmp #HALF_TRACKS / 2
    bcs @out
    asl a                       ; carry is clear after it
    ldy drive
    sta at_track, y
@out:
    rts

; ---------------------------------------------------------------------------
; disk_seek — moves the head to drv_track.
; Input: X = slot
; Clobbers: A, Y
; ---------------------------------------------------------------------------

disk_seek:
    ldy drive
    lda at_track, y
    bpl @known
    jsr find_head
@known:
    lda drv_track
    asl a
    sta target
    ; fall through

; move — moves the head to the half track in target.  A phase that is on pulls the head to it from
; the one next to it, and there are four.
move:
    ldy drive
    lda at_track, y
    cmp target
    beq @out
@step:
    ldy drive
    ldx at_track, y
    txa
    cpx target
    beq @there
    inx
    bcc @moved
    dex
    dex
@moved:
    pha
    txa
    sta at_track, y
    jsr phase_of                ; the next one on, and then the one the head is at off
    lda PHASE + 1, y
    pla
    jsr phase_of
    lda PHASE, y
    lda #STEP
    jsr wait
    beq @step                   ; always taken
@there:
    lda #SETTLE
    jsr wait
    lda target
    jsr phase_of
    lda PHASE, y
    ldx slot
@out:
    rts

; ---------------------------------------------------------------------------
; disk_there — whether drv_handle's drive is there.
; Returns: carry clear if the data from it changes in 7 ms
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

disk_there:
    jsr disk_select
    ldy #0
    lda Q6L, x
@look:
    cmp Q6L, x
    bne @there
    pha                         ; for the time
    pla
    pha
    pla
    iny
    bne @look
    sec
    rts
@there:
    clc
    rts

; ---------------------------------------------------------------------------
; disk_identify — fills in IDENTIFY's response.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

disk_identify:
    jsr disk_select
    jsr protected
    lda #$01                    ; the media can be removed
    bcc @writable
    lda #$05                    ; and is write-protected
@writable:
    ldy #I_RESPONSE + 1
    sta (api_a), y
    lda #$04                    ; write protection is detected
    ldy #I_RESPONSE + 4
    sta (api_a), y
    lda #SECTORS
    jsr @sectors
    jsr read_header             ; of whichever track the head is at
    bcs @out
    lda HDR_VOLUME
    ldy #I_RESPONSE + 88
    sta (api_a), y
    lda seen
    jsr use_mark
    lda sectors
@sectors:
    ldy #I_RESPONSE + 19
    sta (api_a), y
@out:
    rts

; phase_of — Y = the offset of half track A's phase.  Clobbers A.
phase_of:
    and #3
    asl a
    ora slot
    tay
    rts

; begin — selects drv_handle's drive, seeks drv_track, and sets up for all of the range's sectors.
; Clobbers A, X, Y.
begin:
    jsr disk_select
    jsr disk_seek
    lda #0
    sta first
    lda range_count
    sta last
    lda dm_hdr + F_TYPE
    cmp #TYPE_NONE              ; idle_event's.  A client has to have an answer within 3 seconds
    lda #TURNS
    bcc @tries
    lda #TURNS_IDLE
@tries:
    sta turns
begin_out:
    rts

; ---------------------------------------------------------------------------
; disk_track — does rs_op on the range's sectors of drv_track.
; Input: rs_op, rs_buffer, range_sector, range_count
; Returns: carry clear, or carry set and A = STATUS
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

disk_track:
    jsr begin
    lda rs_op
    beq read_some
    cmp #OP_COMPARE
    beq read_some

write_some:
    jsr protected
    lda #ST_WRITE_PROTECTED
    bcs begin_out
    lda #<encode
    ldy #>encode
    jsr each
    jsr all_wanted
    jsr write_track
    bcs @again
    jsr turned
    lda rs_op
    cmp #OP_WRITE_SAME
    beq @done
    jsr all_wanted              ; reads them back and compares them
    jsr read_track
    lda #<check_sector
    ldy #>check_sector
    jsr each
    lda wanted
    ora wanted + 1
    beq @done
@again:
    jsr turned
    jsr retry
    bne write_some
@done:
    beq results                 ; always taken

read_some:
    jsr all_wanted
.ifdef CONFIG_DM_SLOTS
    lda room_mask
    eor #15
    sta one_a_turn
.endif
@more:
    lda wanted
    sta fresh
    lda wanted + 1
    sta fresh + 1
    jsr read_track
    jsr turned
    lda #<take
    ldy #>take
    jsr each
    lda wanted
    ora wanted + 1
    beq results
.ifdef CONFIG_DM_SLOTS
    lda one_a_turn              ; each time that a sector was read isn't a try
    beq @retry
    ldx slot
    lda wanted
    cmp fresh
    bne @more
    lda wanted + 1
    cmp fresh + 1
    bne @more
@retry:
.endif
    jsr retry
    bne @more                   ; for the ones that are left
results:
.ifdef CONFIG_DM_SLOTS
    lda #0
    sta one_a_turn
.endif
    lda #<result
    ldy #>result
    ; fall through

; ---------------------------------------------------------------------------
; each — calls the routine at A/Y for each sector from `first` up to `last`, with place, sector =
; its number, and ds_ptr -> its data.
; Returns: carry clear, or carry set and A = bad_status once the routine returns with carry set
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

each:
    sta @call + 1
    sty @call + 2
    lda #0
    sta data_at
    lda first
@next:
    sta place
    clc
    adc range_sector
    sta sector
    lda place
    jsr index_bit
    and rs_done, x
    bne @skip                   ; it isn't in the set
    lda rs_buffer
    sta ds_ptr
    ldx rs_op
    lda data_at                 ; the sectors of the set are one after another
    inc data_at
    cpx #OP_WRITE_SAME          ; for this and OP_COMPARE every sector has the same data
    bcc @own
    lda #0
    clc
@own:
    adc rs_buffer + 1
    sta ds_ptr + 1
@call:
    jsr $FFFF
    lda bad_status
    bcs @out
@skip:
    clc
    lda place
    adc #1
    cmp last
    bne @next
    clc
@out:
    rts

; sector_bit — X = sector's byte in `wanted` and A = its bit.  Clobbers Y.
sector_bit:
    lda sector
    ldx #0
    cmp #8
    bcc @first
    inx
@first:
    and #7
    tay
    lda bit_masks, y
    rts

; is_empty — Z clear if sector has no data.  Clobbers A, X, Y.
is_empty:
    jsr sector_bit
    and empty, x
    rts

; all_wanted — `wanted` for all of them, `empty` for none, and X = slot.
all_wanted:
    lda #0
    sta wanted
    sta wanted + 1
    sta differs
    sta differs + 1
    sta empty
    sta empty + 1
    lda #<want
    ldy #>want
    jsr each
    ldx slot
    rts
want:
    jsr sector_bit
    ora wanted, x
    sta wanted, x
    clc
    rts

; check_sector — puts a sector back in `wanted` if it was read and is different from the data written.
check_sector:
    jsr sector_bit
    and wanted, x
    bne taken
    jsr is_empty
    bne want
    jsr compare
    bcs want
    bne want
taken:
    clc
    rts

; take — decodes or compares a sector that this turn read.  If one of its bytes isn't a disk byte, it is
; read again, because its checksum can be right by chance.
take:
    jsr sector_bit
    and fresh, x
    beq taken
    and wanted, x
    bne taken
    jsr is_empty
    bne taken
    lda rs_op
    bne @compare
    jsr decode
    bcs want
    rts
@compare:
    jsr compare
    bcs want
    beq taken
    ldy #0                      ; it stopped at the first difference, so look at the rest for a byte that
@look:                          ; isn't a disk byte
    lda (six_ptr), y
    bmi want
    iny
    bne @look
    jsr sector_bit
    ora differs, x
    sta differs, x
    clc
    rts

; result — a sector is done.  `wanted` has the ones that failed, and `differs` the ones that aren't
; the same.
result:
    jsr sector_bit
    pha
    and wanted, x
    bne @failed
    pla
    pha
    and empty, x
    bne @no_data
    inc dm_done
    pla
    and differs, x
    beq taken
    ldx #RES_DIFFERS
    bne @mark                   ; always taken
@failed:
    lda #ST_TRACK_ERROR
    sta bad_status
@no_data:                       ; read_track has set bad_status
    pla
    lda rs_op
    bne @unreadable
    tay                         ; a sector that can't be read is zeros
@zero:
    sta (ds_ptr), y
    iny
    bne @zero
@unreadable:
    ldx #RES_UNREADABLE
@mark:
    lda place
    jmp mark_sector

; turned — counts the time of a turn and of the work on a track, and sends PROGRESS.  Returns X =
; slot.
; Clobbers: A, Y
turned:
    lda #TURN + TURN_WORK
.ifdef CONFIG_DM_SLOTS
    ldx one_a_turn
    beq @count
    lda #ONE_SECTOR
@count:
.endif
    jsr count
    ldy #DRV_AT_USED
    jsr dm_now
    jsr dm_progress
    ldx slot
    rts

; ---------------------------------------------------------------------------
; disk_format — formats drv_track.
;
; The most sync bytes between sectors that fit depends on the drive's speed.  It is found once for a
; drive, until the motor is turned off, and then GAP_LESS fewer are used.
; Input: A = the volume number, range_count = the sectors, 16 or 13
; Returns: carry clear, or carry set and A = STATUS
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

disk_format:
    pha
    jsr begin
    pla
    sta volume
    jsr format_mark
    lda drv_handle
    cmp gap_drive
    bne @search
    lda gap_used
    bne @found
@search:                        ; the most that fit
    lda syncs
    sec
    adc #GAP_MOST - 1
@try:
    sta gap
    jsr @one
    bcs @out
    beq @fits
    lda gap
    sbc #GAP_STEP - 1           ; carry is clear
    dec turns
    bne @try
@failed:
    lda #ST_TRACK_ERROR
    sec
@out:
    rts
@fits:
    lda gap
    sbc #GAP_LESS - 1           ; carry is clear
@found:
    sta gap
@use:
    jsr @one
    bcs @out
    beq @good
    jsr retry
    bne @use
    beq @failed                 ; always taken
@good:
    lda gap
    sta gap_used
    lda drv_handle
    sta gap_drive
    clc
    rts

; Formats and reads back.  Returns carry set and A = STATUS if it is write-protected, or Z set if
; every sector can be read.
@one:
    jsr format_mark             ; finding the head can have read a header of the other kind
    jsr protected
    lda #ST_WRITE_PROTECTED
    bcs @out
    jsr format_track
    jsr turned
    jsr all_wanted
    jsr read_track
    jsr turned
    lda wanted
    ora wanted + 1
    ora empty
    ora empty + 1
    clc
    rts

; ---------------------------------------------------------------------------
; decode, compare — sector, from the buffers to ds_ptr, or compared with what is there.
; NOT_A_BYTE has bit 7 set, so then some of the buffers' bytes have it too.
; Returns: carry set if there was one.  compare, carry clear and Z set if they are the same
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

compare:
    ldy #$D1                    ; CMP (ds_ptr), Y and BNE
    ldx #$D0
    bne dec_start               ; always taken
decode:
    ldy #$91                    ; STA (ds_ptr), Y, and BIT, which does nothing here
    ldx #$24
dec_start:
    sty dec_store
    stx dec_store + 2
    sty dec_store_13
    stx dec_store_13 + 2
    jsr pages
    lda six_ptr + 1
    sta dec_six + 2
    lda two_ptr + 1
    sta dec_a + 2
    sta dec_b + 2
    ldy two_at
@look:
    lda (two_ptr), y
    bmi dec_bad
    iny
    bne @look
    lda is_13
    bne dec_13

    ; The first of the bottom bits' bytes has 2 bits each of the data's bytes 0, 86 and 172, lowest first,
    ; and so on.
dec_again:
    ldx #TWO_AT_16
dec_six:
    lda $FF00, y
    bmi dec_bad
dec_a:
    lsr $FF00, x
    rol a
dec_b:
    lsr $FF00, x
    rol a
dec_store:
    sta (ds_ptr), y
    bne dec_different
    iny
    beq dec_different           ; Z is set
    inx
    bne dec_six
    beq dec_again               ; always taken
dec_different:
    clc
    rts
dec_bad:
    sec
    rts

    ; 13 sectors.  A group of 5 bytes has its top bits GROUPS apart, and the groups are from the last down.
    ; Three of the bottom bits' bytes have the 3 bits of one byte each, and then a bit each of the fourth's
    ; and the fifth's.  Byte 255 is on its own.
dec_13:                         ; Y is 0
    sty idx
    ldy #TWO_AT_13              ; byte 255's bits go where a 52nd group's first would be
    lda (two_ptr), y
    asl a
    asl a
    ldy #0
    sta (two_ptr), y
    lda #GROUPS - 1
    sta five
    lda #<(-GROUPS)
    sta three
dec_group:
    ldx #0
    ldy three
    inc three
@three:
    lda (two_ptr), y
    lsr a
    rol low + 4
    lsr a
    rol low + 3
    sta low, x
    tya
    sec
    sbc #GROUPS
    tay
    inx
    cpx #3
    bne @three
    ldx #0
dec_five:
    ldy five
    lda (six_ptr), y
    bmi dec_bad
    asl a
    asl a
    asl a
    sta tmp
    lda low, x
    and #7
    ora tmp
    ldy idx
dec_store_13:
    sta (ds_ptr), y
    bne dec_different
    inc idx
    beq dec_different           ; Z is set
    lda five                    ; after 5 of these it is one less, for the next group
    clc
    adc #GROUPS
    sta five
    inx
    cpx #5
    bne dec_five
    beq dec_group                  ; always taken

; ---------------------------------------------------------------------------
; encode — sector's data at ds_ptr to the bytes to write, in the buffers and sums.
; Returns: carry clear
; Clobbers: A, X, Y, ds_ptr
; ---------------------------------------------------------------------------

encode:
    jsr pages
    lda is_13
    bne enc_13

    ; The bottom 2 bits.  The bytes are read from 257 down, so that byte 0's end up lowest.  Bytes 257 and
    ; 256 don't exist.
    lda two_ptr + 1
    sta @t1 + 2
    sta @t2 + 2
    ldy #TWO_AT_16
    lda #0
@clear:
    sta (two_ptr), y
    iny
    bne @clear
    ldx #$FD                    ; past those two
@pair:
    dey
    lda (ds_ptr), y
    lsr a
@t1:
    rol $FF00, x
    lsr a
@t2:
    rol $FF00, x
    dex
    cpx #TWO_AT_16 - 1
    bne @same
    ldx #$FF
@same:
    tya
    bne @pair

    ; Each byte is written as the exclusive OR of it and the one before.  The top bits are bits 2 to 7 of the
    ; bytes at ds_ptr.
enc_bytes:
    lda #0
    sta tmp
    ldy two_at
@two:
    lda (two_ptr), y
    tax
    eor tmp
    stx tmp
    tax
    lda to_disk, x
    sta (two_ptr), y
    iny
    bne @two
@six:
    lda (ds_ptr), y
    lsr a
    lsr a
    tax
    eor tmp
    stx tmp
    tax
    lda to_disk, x
    sta (six_ptr), y
    iny
    bne @six
    lda tmp
    tax
    lda to_disk, x
    ldy sector
    sta sums, y
    clc
    rts

    ; 13 sectors.  As dec_13.
enc_13:
    ldy #0
    sty idx
    lda #GROUPS - 1
    sta five
    lda #TWO_AT_13 + 1
    sta three
@group:
    ldx #0
@five:
    ldy idx
    lda (ds_ptr), y
    sta low, x
    lsr a
    and #$7C                    ; bits 3 to 7, a place down for enc_bytes
    ldy five
    sta (six_ptr), y
    inc idx
    beq @last
    tya
    clc
    adc #GROUPS
    sta five
    inx
    cpx #5
    bne @five
    ldx #2
    ldy three
    inc three
@three:
    lda low, x
    lsr low + 3
    rol a
    lsr low + 4
    rol a
    and #$1F
    sta (two_ptr), y
    tya
    clc
    adc #GROUPS
    tay
    dex
    bpl @three
    bmi @group                  ; always taken
@last:
    lda low
    and #7
    ldy #TWO_AT_13
    sta (two_ptr), y
    lda six_ptr
    sta ds_ptr
    lda six_ptr + 1
    sta ds_ptr + 1
    jmp enc_bytes

; ---------------------------------------------------------------------------
; write_track — writes the sectors in `wanted` from the buffers and sums.
; Input: as read_track
; Returns: carry clear if all were written
; Clobbers: A, Y
; ---------------------------------------------------------------------------

write_track:
    lda #HEADERS
    sta tries
@next:
    jsr next_header
    bcs @out
    jsr pages                   ; the 3 bytes after the header are 96 cycles
    ldy sector
    lda sums, y
    sta w_sum + 1
    jsr write_data
    jsr sector_done
    bne @next
    clc
@out:
    rts

; protected — carry set if the disk is write-protected.  Input: X = slot.  Clobbers A.
protected:
    lda Q6H, x
    lda Q7L, x
    asl a
    lda Q6L, x
    rts

; ---------------------------------------------------------------------------
; format_track — writes a whole track of sectors that are all 0.
; Input: track_no, volume, gap = sync bytes between sectors, and X = slot
; Clobbers: A, Y
; ---------------------------------------------------------------------------

format_track:
    ldy #0                      ; the headers, 8 bytes each
    sty sector
@header:
    lda volume
    jsr @four
    lda track_no
    jsr @four
    lda sector
    jsr @four
    lda volume
    eor track_no
    eor sector
    jsr @four
    lda sector                  ; the next on the track.  After the last it is 0 again
    clc
    adc step
    cmp sectors
    bcc @next
    sbc sectors
@next:
    sta sector
    tax                         ; for Z
    bne @header
    jsr pages                   ; sector 0's, for the data of each
    ldx slot
    lda to_disk
    sta w_sum + 1
    ldy #0
    sty idx
@zero:
    sta (two_ptr), y
    sta (six_ptr), y
    iny
    bne @zero
    lda sectors
    sta todo
    jmp write_all
@four:
    pha
    lsr a
    ora #$AA
    sta headers, y
    iny
    pla
    ora #$AA
    sta headers, y
    iny
    rts

; format_mark — sets up for the kind of disk that range_count is for.  Returns as use_mark.
format_mark:
    lda #MARK_16
    ldy range_count
    cpy #SECTORS
    beq use_mark
    lda #MARK_13
    ; fall through

; ---------------------------------------------------------------------------
; use_mark — sets up for a disk whose headers have a mark that ends in A.
; Returns: X = slot
; Clobbers: A, Y
; ---------------------------------------------------------------------------

use_mark:
    cmp mark
    beq @out
    sta mark
    sta w_mark + 1
    cmp #MARK_13                ; it is this or MARK_16, which is lower
    ldy #FORMAT_SIZE - 1
    ldx #<put_40
    lda #SYNCS_16
    bcc @sync
    ldy #FORMAT_SIZE * 2 - 1
    ldx #<put_36
    lda #SYNCS_13
@sync:
    stx put_sync + 1
    sta w_syncs + 1
    ldx #FORMAT_SIZE - 1
@byte:
    lda formats, y
    sta sectors, x
    dey
    dex
    bpl @byte
    inx
    stx gap_used
    ; from_disk and to_disk.  A disk's bytes have bit 7 set, and two 1 bits together in the other 7.  With 13
    ; sectors they never have two 0 bits together, and with 16 at most once.
    ldy #$80
@each:
    lda #NOT_A_BYTE
    sta from_disk - $80, y
    tya
    and #$7F
    sta tmp
    asl a
    bit tmp
    beq @no
    ora tmp
    eor #$FF
    and #$7E                    ; a bit for each two 0 bits together
    beq @yes
    ora is_13
@first:
    lsr a
    bcc @first
    bne @no                     ; there is another
@yes:
    txa
    sta from_disk - $80, y
    tya
    sta to_disk, x
    inx
@no:
    iny
    bne @each
@out:
    ldx slot
    rts

; ---------------------------------------------------------------------------
; find_head — finds which track the head is at.
;
; A header has its track's number.  If none can be read, the head is moved out as far as it can
; have to go.  It is against its stop for most of that, so it is done once for each drive until the
; motors are turned off.
; Input: X = slot
; Clobbers: A, Y
; ---------------------------------------------------------------------------

find_head:
    jsr at_header
    bcc @out
    ldy drive
    lda stop_used, y
    bne @out
    lda #1
    sta stop_used, y
    lda #HALF_TRACKS
    sta at_track, y
    lda #0
    sta target
    jsr move
@out:
    rts

; retry — after a turn that didn't do everything.  Returns Z set if there are no tries left, and X
; = slot.
; Clobbers: A, Y
retry:
    inc retries
    ldx slot
    dec turns
    beq @out
    lda turns
    cmp #CHECK_HEAD
    bne @out                    ; Z is clear
    jsr find_head
    jsr disk_seek
    lda #1
@out:
    rts

; pages — two_ptr and six_ptr -> sector's pages.  Clobbers A.
pages:
    lda #0
    sta two_ptr
    sta six_ptr
    lda sector
    IN_SIX
    sta six_ptr + 1
    lda sector
    IN_TWO
    sta two_ptr + 1
    rts

; ---------------------------------------------------------------------------
.segment CONFIG_A2_DISK_DATA
; ---------------------------------------------------------------------------

.ifdef CONFIG_DM_SLOTS
sixes:                          ; by ZP_RAM
    .byte CONFIG_A2_SIXES
twos:
    .byte CONFIG_A2_TWOS
masks:
    .byte 15, 15, 0
.endif

; Each is `sectors` to `step`
formats:
    .byte 16, TWO_AT_16, 5, 0, 1
    .byte 13, TWO_AT_13, 13, IS_13, 10
