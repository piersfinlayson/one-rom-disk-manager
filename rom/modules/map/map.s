; map.s — a part of Drives with the map of the disk, the rate and the totals
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; REQUIRES BASE 1.0
; REQUIRES SCREEN 1.0
; RAM_PAGES 7, PET 8
; ZERO_PAGE 22
; VARIABLES 48, VIC20 36, PET 61
; ONE_ROM

    .include "module.inc"

    .if SYSTEM = PET
DRIVES_KEPT     = 4                     ; LIST_DRIVES doesn't identify any
STATES_SIZE     = 39                    ; 154 tracks
HEADING_WIDTH   = 25
LAST_MAP_ROW    = 12
READ_ROW        = 15
TOTAL_COLUMN    = 20
SHOW_WIDTH      = 12
    .elseif SYSTEM = VIC20
DRIVES_KEPT     = 2
STATES_SIZE     = 20                    ; 80 tracks
HEADING_WIDTH   = 22
LAST_MAP_ROW    = 10
READ_ROW        = 13
TOTAL_COLUMN    = 15                    ; of a text of 7 characters
SHOW_WIDTH      = 7
    .elseif SYSTEM = C64
DRIVES_KEPT     = 8
STATES_SIZE     = 20
HEADING_WIDTH   = 25
LAST_MAP_ROW    = 11
READ_ROW        = 14
TOTAL_COLUMN    = 20
SHOW_WIDTH      = 12
    .else
DRIVES_KEPT     = 8
STATES_SIZE     = 20
HEADING_WIDTH   = 25
LAST_MAP_ROW    = 10
READ_ROW        = 13
TOTAL_COLUMN    = 20
SHOW_WIDTH      = 12
    .endif

    .if SYSTEM = VIC20
SCREEN_COLUMNS  = 22
    .else
SCREEN_COLUMNS  = 40
    .endif

HEADING_ROW     = 5
FIRST_MAP_ROW   = 6
RATE_WIDTH      = 9
TOTAL_WIDTH     = 7                     ; of the longest text

; Kinds of map.  0 is a drive without one
MAP_35          = 1
    .if SYSTEM = PET
MAP_77          = 2
MAP_154         = 3
MAP_HARD        = 4
KIND_DUAL       = $08                   ; in kinds: the unit has two drives
    .elseif SYSTEM = C64 .or SYSTEM = VIC20
MAP_70          = 2
MAP_80          = 3
    .else
MAP_40          = 2
MAP_800K        = 3
MAP_1440K       = 4
MAP_400K        = 5
    .endif

; Styles of number
NO_POINT        = 0
TENTHS          = 1                     ; the last digit is after a point
NO_LAST         = 2                     ; the last digit isn't drawn

; Zero page, for as long as a routine runs
block           = ZERO_PAGE
event           = ZERO_PAGE + 2
kind            = ZERO_PAGE + 3
layout          = ZERO_PAGE + 4
track           = ZERO_PAGE + 5         ; from 0
state           = ZERO_PAGE + 6
row             = ZERO_PAGE + 7
column          = ZERO_PAGE + 8
shape           = ZERO_PAGE + 9
length          = ZERO_PAGE + 10
value           = ZERO_PAGE + 11        ; four bytes
divisor         = ZERO_PAGE + 15
style           = ZERO_PAGE + 17
power           = ZERO_PAGE + 18
shown           = ZERO_PAGE + 19
pointer         = ZERO_PAGE + 20

copy            = row                   ; four bytes, in times_five
redraw          = length                ; in update_map
key             = pointer               ; in update_map
dual            = pointer + 1           ; in update_map
handle          = track                 ; in identified
position        = state                 ; in identified
entry           = shape                 ; in draw_numbers and put_text
sectors         = state                 ; in count
weight          = row                   ; in count
total_row       = pointer               ; in draw_total
now             = pointer               ; in draw_rate

; Variables
states          = VARIABLES             ; two bits for each track
drives          = states + STATES_SIZE  ; handles, the last one identified first
kinds           = drives + DRIVES_KEPT
map_drive       = kinds + DRIVES_KEPT
map_state       = map_drive + 1         ; 0-2 operation, 3 drive in the unit, 4-6 kind of map, 7 starts again
rate_start      = map_state + 1
rate_sectors    = rate_start + 2
totals          = rate_sectors + 2      ; three bytes each
    .if SYSTEM = PET
map_dual        = totals + 6
columns         = map_dual + 1
VARIABLES_SIZE  = columns + 1 - VARIABLES
    .else
VARIABLES_SIZE  = totals + 6 - VARIABLES
    .endif
    .export VARIABLES_SIZE : absolute

STARTS_AGAIN    = $80

    .if SYSTEM = VIC20
    .assert VARIABLES_SIZE <= 36, error, "More variables than the VIC-20's small area"
    .endif

    .org PAGE * 256
    MODULE $FF02, 1, 0, 1 << BASE | 1 << SCREEN, 0
    TABLE BASE, 0, 1, base, base_end
    TABLE SCREEN, PART_OF_DRIVES, 1, part_of_drives, part_end
    MODULE_END 0

base:
    jmp start
    jmp nothing                         ; STOP
base_end:

part_of_drives:
    jmp show
    jmp unsupported                     ; UPDATE
    jmp unsupported                     ; KEY
    jmp job
    jmp identified
part_end:

; start — sets the variables
; Returns: carry clear
; Clobbers: A, X, Y
start:
    ldx #VARIABLES_SIZE - 1
    lda #0
@clear:
    sta VARIABLES, x
    dex
    bpl @clear
    jsr start_rate
nothing:
    clc
    rts

unsupported:
    lda #UNSUPPORTED
    sec
    rts

; show — draws the part
; Takes: X = columns
; Returns: UNKNOWN_COMMAND, so that every part has the call
; Clobbers: A, X, Y
show:
    .if SYSTEM = PET
    stx columns
    .endif
    jsr draw_map
    ldx #READ
    jsr show_total
    ldx #WRITE
    jsr show_total
next_module:
    lda #UNKNOWN_COMMAND
    sec
    rts

; job — records a TRANSFER and draws what it changes
; Takes: A, X = TRANSFER's block, Y = event
; Returns: UNKNOWN_COMMAND, so that every part has the call
; Clobbers: A, X, Y
job:
    sta block
    stx block + 1
    sty event
    tya
    and #EVENT_FIRST | EVENT_AFTER
    cmp #EVENT_FIRST                    ; it's set after the TRANSFER too
    bne @started
    jsr start_rate
@started:
    jsr update_map
    lda event
    and #EVENT_AFTER
    beq @out
    jsr count
    jsr draw_rate
@out:
    jmp next_module

; identified — records the kind of map of a drive
; Takes: A, X = IDENTIFY's block, Y = handle
; Returns: UNKNOWN_COMMAND, so that every part has the call
; Clobbers: A, X, Y
identified:
    sta block
    stx block + 1
    sty handle
    jsr find_model
    .if SYSTEM = PET
    ldy #I_DRIVES
    lda (block), y
    cmp #2
    bne @one_drive
    lda kind
    ora #KIND_DUAL
    sta kind
@one_drive:
    .endif
    ldx #0                              ; the place of the same drive, or the last
@find:
    lda drives, x
    cmp handle
    beq @found
    inx
    cpx #DRIVES_KEPT - 1
    bne @find
@found:
    txa
    beq @store
@move:
    lda drives - 1, x
    sta drives, x
    lda kinds - 1, x
    sta kinds, x
    dex
    bne @move
@store:
    lda handle
    sta drives
    lda kind
    sta kinds
    jmp next_module

; find_model — works out the kind of map from IDENTIFY's response
; Returns: kind
; Clobbers: A, X, Y
find_model:
    .if SYSTEM = PET .or SYSTEM = C64 .or SYSTEM = VIC20
    ldy #I_MODEL + I_MODEL_LENGTH
@space:
    dey
    lda (block), y
    cmp #' '
    bne @last
    cpy #I_MODEL + 9                    ; for a MODEL of spaces
    bne @space
@last:
    .if SYSTEM <> PET
    tya
    sec
    sbc #6                              ; before `,00,00`
    tay
    .endif
    sty position                        ; the last digit
    ldx #model_kinds - models - 1
@model:
    ldy position
@digit:
    lda (block), y
    cmp models, x
    bne @next_model
    dey
    dex
    txa
    and #$03
    cmp #$03
    bne @digit
    inx
    txa
    lsr a
    lsr a
    tax
    lda model_kinds, x
    sta kind
    rts
@next_model:
    txa
    and #$FC                            ; the first digit of this one
    tax
    dex
    bpl @model
@capacity:
    .endif
    ldy #I_CAPACITY
    lda #0
@high:
    ora (block), y
    iny
    cpy #I_CAPACITY + 6
    bne @high
    tax
    bne @none
    lda (block), y                      ; the low 16 bits, high byte first
    iny
    ora (block), y
    bne @blocks
    lda #MAP_35                         ; TRACK addressing
    sta kind
    rts
@blocks:
    .if SYSTEM = APPLE2E .or SYSTEM = APPLE2
    ldx #2
@size:
    ldy #I_CAPACITY + 6
    lda (block), y
    cmp capacity_high, x
    bne @next_size
    iny
    lda (block), y
    cmp capacity_low, x
    bne @next_size
    txa
    clc
    adc #MAP_800K
    sta kind
    rts
@next_size:
    dex
    bpl @size
    .endif
@none:
    lda #0
    sta kind
    rts

; update_map — sets the state of the TRANSFER's track, and draws it if the part is displayed
; Takes: block, event
; Clobbers: A, X, Y
update_map:
    ldy #T_FLAGS
    lda (block), y
    and #NOT_COUNTED                    ; a read in a copy
    bne @outside
    jsr find_kind
    beq @outside
    jsr find_track
    bcc @inside
@outside:
    lda event
    and #EVENT_FIRST | EVENT_AFTER
    cmp #EVENT_FIRST
    bne @return
    lda map_state
    ora #STARTS_AGAIN                   ; for the next TRANSFER in the map
    sta map_state
@return:
    rts

@inside:
    lda event
    and #EVENT_AFTER
    beq @before
    jmp @after
@before:
    ldy #T_UNIT
    lda (block), y
    and #$01
    asl a
    asl a
    asl a
    sta key
    ldy #T_OPERATION
    lda (block), y
    and #$07
    ora key
    sta key
    bit event
    bvs @start_again                    ; EVENT_FIRST
    ldy #T_DRIVE
    lda (block), y
    cmp map_drive
    bne @start_again
    lda map_state
    eor key
    and #STARTS_AGAIN | $0F
    bne @start_again
    sta redraw
    jsr map_kind
    jmp @fit
@start_again:
    ldx #STATES_SIZE - 1
    lda #0
@clear:
    sta states, x
    dex
    bpl @clear
    stx redraw                          ; $FF
    .if SYSTEM = PET
    lda dual
    sta map_dual
    .endif
    ldy #T_DRIVE
    lda (block), y
    sta map_drive
    lda kind
@fit:
    tax
@larger:
    lda track
    cmp sizes - 1, x
    bcc @fits
    lda larger - 1, x                   ; find_track has checked that one is large enough
    tax
    stx redraw
    bne @larger
@fits:
    txa
    asl a
    asl a
    asl a
    asl a
    ora key
    sta map_state
    jsr set_layout
    jsr get_state
    cmp #HAS_FAILED
    beq @draw
    lda #IN_PROGRESS
    jsr set_state
@draw:
    bit event
    bpl @done                           ; without EVENT_SHOWN
    lda redraw
    beq @draw_track
    jmp draw_map
@draw_track:
    jmp draw_track

@after:
    jsr set_layout
    jsr get_state
    cmp #HAS_FAILED
    beq @done
    lda event
    lsr a
    bcs @failed
    ldy #T_FAILED
    jsr count_bits
    bne @failed
    ldy #T_OPERATION
    lda (block), y
    cmp #COMPARE                        ; the only one that sets DIFFERS
    bne @worked
    ldy #T_DIFFERS
    jsr count_bits
    bne @failed
@worked:
    lda #DONE
    bne @set
@failed:
    lda #HAS_FAILED
@set:
    jsr set_state
    bit event
    bmi @draw_track
@done:
    rts

; find_kind — finds the kind of map of the block's drive
; Takes: block
; Returns: A and kind, or 0 if the drive has no map, and Z.  dual on a PET
; Clobbers: X, Y
find_kind:
    ldy #T_DRIVE
    lda (block), y
    ldx #DRIVES_KEPT - 1
@find:
    cmp drives, x
    beq @found
    dex
    bpl @find
    ldx #0                              ; a drive that wasn't identified: only sectors of 512 bytes have LBA addressing
    ldy #T_SECTOR_SIZE
    lda (block), y
    cmp #>512
    bcs @store
    ldx #MAP_35
    bne @store                          ; always
@found:
    lda kinds, x
    tax
@store:
    .if SYSTEM = PET
    txa
    and #KIND_DUAL
    sta dual
    txa
    and #$07
    tax
    .endif
    stx kind
    txa                                 ; sets Z
    rts

; find_track — works out the track of the block's address
; Takes: block, kind
; Returns: carry clear and track, or carry set if none of the drive's maps has it
; Clobbers: A, X, Y, value, divisor
find_track:
    .if SYSTEM = APPLE2E .or SYSTEM = APPLE2
    ldx kind
    cpx #MAP_800K
    bcs @blocks
    .endif
    ldy #T_TRACK
    lda (block), y
    bne @none
    iny
    lda (block), y
    .if SYSTEM = PET
    ldx kind
    cpx #MAP_HARD
    beq @from_0
    .endif
    .if SYSTEM = PET .or SYSTEM = C64 .or SYSTEM = VIC20
    sec
    sbc #1
    bcc @none                           ; there is no track 0
@from_0:
    .endif
    sta track
    ldx kind
@map:
    lda track
    cmp sizes - 1, x
    bcc @out
    lda larger - 1, x
    tax
    bne @map
@none:
    sec
@out:
    rts

    .if SYSTEM = APPLE2E .or SYSTEM = APPLE2
@blocks:
    ldy #T_ADDRESS + 7
    lda (block), y
    sta value
    dey
    lda (block), y
    sta value + 1
    lda track_blocks - MAP_800K, x
    sta divisor
    lda #0
    sta track
@track:
    lda value
    sec
    sbc divisor
    tay
    lda value + 1
    sbc #0
    bcc @found
    sta value + 1
    sty value
    inc track
    lda track
    and #$0F
    bne @track
    lda divisor                         ; the next 16 tracks have fewer
    sec
    sbc track_fewer - MAP_800K, x
    sta divisor
    lda track
    cmp #80
    bcc @track
    rts
@found:
    clc
    rts
    .endif

; map_kind — the kind of map that is displayed
; Returns: A, and Z set if there isn't one
map_kind:
    lda map_state
    lsr a
    lsr a
    lsr a
    lsr a
    and #$07
    rts

; set_layout — finds the layout of the map that is displayed
; Returns: kind, layout
; Clobbers: A, X
set_layout:
    jsr map_kind
    sta kind
    .if SYSTEM = PET
    ldx columns
    cpx #80
    bne @store
    clc
    adc #MAP_HARD                       ; the layouts for 80 columns follow
@store:
    .endif
    sta layout
    rts

; get_state — reads the state of a track
; Takes: track
; Returns: A and state
; Clobbers: X, Y
get_state:
    lda track
    and #$03
    tax
    lda track
    lsr a
    lsr a
    tay
    lda states, y
@shift:
    dex
    bmi @out
    lsr a
    lsr a
    bpl @shift                          ; always
@out:
    and #$03
    sta state
    rts

; set_state — sets the state of a track
; Takes: A = state, track
; Clobbers: A, X, Y, state
set_state:
    pha
    lda track
    and #$03
    tax
    lda state_bits, x
    sta state
    lda track
    lsr a
    lsr a
    tay
    pla
    tax
    lda states, y
    eor state_fill, x
    and state
    eor states, y
    sta states, y
    rts

; draw_map — draws the heading and all of the map, or empties its rows if there isn't one
; Clobbers: A, X, Y, track, state, row, column, shape, length, value, style, power, shown
draw_map:
    jsr set_layout
    jsr draw_heading
    lda #FIRST_MAP_ROW
    sta row
@row:
    lda row
    ldx #0
    ldy #TEXT
    jsr AT
    lda #0
    sta length
    .if SYSTEM = PET
    lda columns
    .else
    lda #SCREEN_COLUMNS
    .endif
    jsr pad
    inc row
    lda row
    cmp #LAST_MAP_ROW + 1
    bne @row
    lda kind
    beq @out
    jsr draw_numbers
    lda #0
    sta track
@track:
    jsr draw_track
    inc track
    ldx kind
    lda track
    cmp sizes - 1, x
    bcc @track
@out:
    rts

; draw_heading — draws the heading with the drive's name
; Takes: kind
; Clobbers: A, X, Y, shape, length, value, style, power, shown
draw_heading:
    lda #HEADING_ROW
    ldx #0
    ldy #HEADING
    jsr AT
    lda #0
    sta length
    ldx #floppy_text - texts
    .if SYSTEM = PET
    lda kind
    cmp #MAP_HARD
    bne @text
    ldx #hard_text - texts
@text:
    .endif
    jsr put_text
    lda map_drive
    beq @pad                            ; there isn't a map
    bmi @pad                            ; a module's own drive doesn't have a name
    lda #' '
    jsr put
    .if SYSTEM = APPLE2E .or SYSTEM = APPLE2
    lda #'S'
    jsr put
    lda map_drive
    lsr a
    lsr a
    lsr a
    lsr a
    ora #'0'
    jsr put
    lda #'D'
    jsr put
    lda map_drive
    and #$0F
    clc
    adc #'1'
    jsr put
    .else
    lda map_drive
    jsr put_byte
    .endif
    .if SYSTEM = PET
    lda map_dual
    beq @pad
    lda #':'
    jsr put
    lda map_state
    lsr a
    lsr a
    lsr a
    and #$01
    ora #'0'
    jsr put
    .endif
@pad:
    lda #HEADING_WIDTH
    jmp pad

; draw_numbers — draws the numbers of the tracks
; Takes: layout, and kind on a PET
; Clobbers: A, X, Y, shape, length, value, style, power, shown
draw_numbers:
    ldx layout
    lda layout_numbers - 1, x
    sta entry
@number:
    ldx entry
    lda numbers, x
    bmi @out
    pha
    lda numbers + 1, x
    tax
    pla
    ldy #LABEL
    jsr AT
    ldx entry
    lda numbers + 2, x
    .if SYSTEM = PET
    ldx kind
    cpx #MAP_HARD
    bne @from_1
    sec
    sbc #1
@from_1:
    .endif
    jsr put_byte
    lda entry
    clc
    adc #3
    sta entry
    bne @number                         ; always
@out:
    rts

; draw_track — draws the blocks of a track
; Takes: track, layout
; Clobbers: A, X, Y, state, row, column, shape
draw_track:
    jsr get_state
    ldy layout
    ldx layout_segments - 1, y
@find:
    lda track
    cmp segments, x                     ; the first track after the row
    bcc @found
    inx
    inx
    inx
    inx
    bne @find                           ; always
@found:
    lda segments + 1, x
    clc
    adc track
    .if SYSTEM = PET
    cpy #MAP_35 + MAP_HARD              ; two columns for each track
    bne @one_column
    clc
    adc track
@one_column:
    .endif
    sta column
    lda segments + 2, x
    sta row
    lda segments + 3, x
    sta shape
@block:
    lda row
    ldx column
    ldy #TEXT
    jsr AT
    ldx shape
    lda shapes, x
    tax
    lda state
    jsr BLOCK
    .if SYSTEM = PET
    ldx shape
    lda shapes, x
    cmp #NO_GAP
    bne @one_block
    lda state
    ldx #WHOLE
    jsr BLOCK
@one_block:
    .endif
    inc row
    inc shape
    ldx shape
    lda shapes, x
    bpl @block
    rts

; count_bits — counts the bits that are 1 in a bitmap of the block
; Takes: Y = offset of its address in the block
; Returns: A, and Z set if there are none
; Clobbers: X, Y, pointer
count_bits:
    lda (block), y
    sta pointer
    iny
    lda (block), y
    sta pointer + 1
    ldy #T_COUNT + 3
    lda (block), y
    clc
    adc #7
    lsr a
    lsr a
    lsr a
    tay
    ldx #0
@byte:
    dey
    bmi @out
    lda (pointer), y
@bit:
    asl a
    bcc @clear
    inx
@clear:
    cmp #0
    bne @bit
    beq @byte
@out:
    txa
    rts

; count — counts the sectors that were read or written, and draws their total if the part is displayed
; Takes: block, event
; Clobbers: A, X, Y, zero page from state on
count:
    ldy #T_OPERATION
    lda (block), y
    cmp #WRITE + 1                      ; only Read and Write
    bcs @out
    lda event
    lsr a
    bcs @out
    ldy #T_COUNT + 3
    lda (block), y
    sta sectors
    ldy #T_SET
    lda (block), y
    iny
    ora (block), y
    beq @every
    dey
    jsr count_bits
    sta sectors
@every:
    ldy #T_FAILED
    jsr count_bits
    eor #$FF
    sec
    adc sectors
    sta sectors
    ldy #T_SECTOR_SIZE                  ; its high byte, so in units of 256 bytes
    lda (block), y
    beq @out
    sta weight
    ldy #T_OPERATION
    lda (block), y
    tay
    ldx total_offsets, y
@add:
    lda rate_sectors
    clc
    adc sectors
    sta rate_sectors
    bcc @total
    inc rate_sectors + 1
@total:
    lda totals, x
    clc
    adc sectors
    sta totals, x
    bcc @added
    inc totals + 1, x
    bne @added
    inc totals + 2, x
@added:
    dec weight
    bne @add
    bit event
    bpl @out
    tya
    tax
    jmp draw_total
@out:
    rts

; start_rate — starts the measurement of the rate
; Clobbers: A, X, Y
start_rate:
    jsr CLOCK
    sta rate_start
    stx rate_start + 1
    lda #0
    sta rate_sectors
    sta rate_sectors + 1
    rts

; draw_rate — draws the rate and starts it again, if a second has passed
; Clobbers: A, X, Y, zero page from state on
draw_rate:
    jsr CLOCK
    sta now
    stx now + 1
    sec
    sbc rate_start
    sta divisor
    txa
    sbc rate_start + 1
    sta divisor + 1
    lda divisor
    cmp #<1000
    lda divisor + 1
    sbc #>1000
    bcc @out
    lda rate_sectors
    sta value
    lda rate_sectors + 1
    sta value + 1
    lda #0
    sta value + 2
    sta value + 3
    sta rate_sectors
    sta rate_sectors + 1
    lda now
    sta rate_start
    lda now + 1
    sta rate_start + 1
    jsr times_five                      ; tenths of a KB/s = sectors * 2500 / milliseconds
    jsr times_five
    jsr times_five
    jsr times_five
    jsr double
    jsr double
    jsr divide
    jsr set_tenths
    lda #RATE_ROW
    ldx #0
    ldy #LABEL
    jsr AT
    lda #0
    sta length
    jsr put_number
    ldx #rate_text - texts
    jsr put_text
    lda #RATE_WIDTH
    jmp pad
@out:
    rts

; show_total — draws a total and empties the rest of its columns
; Takes: X = READ or WRITE
; Clobbers: A, X, Y, zero page from state on
show_total:
    jsr draw_total
    lda #SHOW_WIDTH
    jmp pad

; draw_total — draws a total
; Takes: X = READ or WRITE
; Returns: length
; Clobbers: A, X, Y, zero page from state on
draw_total:
    txa
    clc
    adc #READ_ROW
    sta total_row
    ldy total_offsets, x
    lda totals, y
    sta value
    lda totals + 1, y
    sta value + 1
    lda totals + 2, y
    sta value + 2
    lda #0
    sta value + 3
    lda value
    eor #1
    ora value + 1
    ora value + 2
    bne @not_one
    inc value                           ; one sector is displayed as 1 KB
@not_one:
    lda value                           ; rounds it to the nearest KB
    clc
    adc #2
    sta value
    bcc @rounded
    inc value + 1
    bne @rounded
    inc value + 2
@rounded:
    lda value + 2
    bne @megabytes
    lda value + 1
    cmp #$10                            ; 1024 KB in sectors of 256 bytes
    bcs @megabytes
    lsr a
    ror value
    lsr a
    ror value
    sta value + 1
    lda #NO_POINT
    sta style
    lda #kilobytes_text - texts
    beq @draw                           ; always, because it's the first text
    .assert kilobytes_text = texts, error, "draw_total requires it to be the first text"
@megabytes:                             ; tenths of a MB = sectors * 10 / 4096 = sectors * 5 * 32 / 65536
    lda value                           ; without what is over a KB
    and #$FC
    sta value
    jsr times_five
    ldx #5
@double:
    jsr double
    dex
    bne @double
    lda value + 2
    sta value
    lda value + 3
    sta value + 1
    jsr set_tenths
    lda #megabytes_text - texts
@draw:
    pha
    lda total_row
    ldx #TOTAL_COLUMN
    ldy #TEXT
    jsr AT
    lda #0
    sta length
    .if SYSTEM = VIC20
    ldy style
    ldx wide_power, y
    lda value
    cmp powers_low, x
    lda value + 1
    sbc powers_high, x
    bcs @wide
    lda #' '
    jsr put
@wide:
    .endif
    jsr put_number
    pla
    tax
    jsr put_text
    lda #TOTAL_WIDTH

; pad — draws spaces up to a width
; Takes: A = width, length
; Clobbers: A, X, Y, power, length
pad:
    sta power
@space:
    lda length
    cmp power
    bcs @out
    lda #' '
    jsr put
    jmp @space
@out:
    rts

; put_text — draws a text
; Takes: X = its offset in texts
; Clobbers: A, X, Y, shape, length
put_text:
    stx entry
@character:
    ldx entry
    lda texts, x
    beq @out
    jsr put
    inc entry
    bne @character                      ; always
@out:
    rts

; put — draws a character and counts it
; Takes: A = character
; Clobbers: A, X, Y, length
put:
    inc length
    jmp PUT

; put_byte — draws a number of one byte
; Takes: A = number
; Clobbers: A, X, Y, value, style, power, shown, length
put_byte:
    sta value
    lda #0
    sta value + 1
    sta style                           ; NO_POINT

; put_number — draws a number without leading zeros
; Takes: value, 2 bytes, and style
; Clobbers: A, X, Y, value, power, shown, length
put_number:
    lda #0
    sta power
    sta shown
@digit:
    ldx power
    ldy #'0'
@subtract:
    lda value
    cmp powers_low, x
    lda value + 1
    sbc powers_high, x
    bcc @subtracted
    sta value + 1
    lda value
    sbc powers_low, x                   ; carry is set
    sta value
    iny
    bne @subtract                       ; always
@subtracted:
    cpy #'0'
    bne @show
    lda shown
    bne @show
    txa
    clc
    adc style
    cmp #4
    bcc @next                           ; a leading zero
@show:
    sty shown
    cpx #4
    bne @put
    lda style
    beq @put
    lda #'.'
    jsr put
@put:
    lda shown
    jsr put
@next:
    inc power
    lda power
    ldx style
    cmp power_ends, x
    bne @digit
    rts

; set_tenths — chooses how a number of tenths is drawn: a decimal below 100, none from there on
; Takes: value, 2 bytes
; Returns: style
; Clobbers: A, X
set_tenths:
    ldx #TENTHS
    lda value
    cmp #<1000
    lda value + 1
    sbc #>1000
    bcc @store
    inx                                 ; NO_LAST
@store:
    stx style
    rts

; times_five — multiplies value by 5
; Clobbers: A, X, Y, row, column, shape, length
times_five:
    ldx #3
@copy:
    lda value, x
    sta copy, x
    dex
    bpl @copy
    jsr double
    jsr double
    ldx #0
    ldy #4
    clc
@add:
    lda value, x
    adc copy, x
    sta value, x
    inx
    dey
    bne @add
    rts

; double — multiplies value by 2
; Returns: carry, the bit that doesn't fit in value
double:
    asl value
    rol value + 1
    rol value + 2
    rol value + 3
    rts

; divide — divides value by divisor
; Takes: value, 4 bytes, and divisor.  The result is below 65536
; Returns: value, 2 bytes, and the remainder in the 2 above
; Clobbers: A, Y
divide:
    ldy #16
@bit:
    jsr double
    bcs @subtract
    lda value + 2
    cmp divisor
    lda value + 3
    sbc divisor + 1
    bcc @next
@subtract:
    lda value + 2                       ; carry is set
    sbc divisor
    sta value + 2
    lda value + 3
    sbc divisor + 1
    sta value + 3
    inc value
@next:
    dey
    bne @bit
    rts

powers_low:
    .byte <10000, <1000, <100, <10, <1
powers_high:
    .byte >10000, >1000, >100, >10, >1
power_ends:                             ; for each style
    .byte 5, 5, 4
    .if SYSTEM = VIC20
wide_power:                             ; for each style, the least number with 4 characters
    .byte 1, 2, 0
    .endif

total_offsets:
    .byte 0, 3

state_bits:
    .byte $03, $0C, $30, $C0
state_fill:
    .byte $00, $55, $AA, $FF

texts:
kilobytes_text:
    .byte " KB", 0
megabytes_text:
    .byte " MB", 0
rate_text:
    .byte " KB/s", 0
floppy_text:
    .byte "Floppy disk map:", 0
    .if SYSTEM = PET
hard_text:
    .byte "Hard disk map:", 0
    .endif

; For each map: its tracks, and the next larger map or 0.
; For each layout: segments has the first track after the row, the column less the row's first track, the row, and the
; offset in shapes.  numbers has row, column and number, and ends with $FF.
; Tracks are from 0
.macro SEGMENT first, after, column, row, shape
    .byte after, <(column - first), row, shape - shapes
.endmacro

    .if SYSTEM = C64
models:         .byte "1571", "1581"
model_kinds:    .byte MAP_70, MAP_80
sizes:          .byte 35, 70, 80
larger:         .byte MAP_70, MAP_80, 0
layout_segments:
    .byte s_35 - segments, s_70 - segments, s_80 - segments
layout_numbers:
    .byte n_35 - numbers, n_70 - numbers, n_80 - numbers
shapes:
five:           .byte 1, 0, 0, 0, 2, $FF
two:            .byte 0
one:            .byte 0, $FF
segments:
s_35:
    SEGMENT 0, 35, 2, 6, five
s_70:
    SEGMENT 0, 35, 3, 7, two
    SEGMENT 35, 70, 3, 10, two
s_80:
    SEGMENT 0, 30, 3, 7, one
    SEGMENT 30, 60, 3, 9, one
    SEGMENT 60, 80, 3, 11, one
numbers:
n_35:
    .byte 11, 2, 1, 11, 11, 10, 11, 21, 20, 11, 31, 30, 11, 35, 35, $FF
n_70:
    .byte 7, 0, 1, 10, 0, 36, $FF
n_80:
    .byte 7, 0, 1, 9, 0, 31, 11, 0, 61, $FF

    .elseif SYSTEM = VIC20
models:         .byte "1571", "1581"
model_kinds:    .byte MAP_70, MAP_80
sizes:          .byte 35, 70, 80
larger:         .byte MAP_70, MAP_80, 0
layout_segments:
    .byte s_35 - segments, s_70 - segments, s_80 - segments
layout_numbers:
    .byte n_35 - numbers, n_70 - numbers, n_80 - numbers
shapes:
three:          .byte 1, 0, 2, $FF
two:            .byte 0, 0, $FF
lower:          .byte 1, $FF
segments:
s_35:
    SEGMENT 0, 18, 3, 6, three
    SEGMENT 18, 35, 3, 9, two
s_70:
    SEGMENT 0, 18, 3, 6, lower
    SEGMENT 18, 35, 3, 7, lower
    SEGMENT 35, 53, 3, 9, lower
    SEGMENT 53, 70, 3, 10, lower
s_80:
    SEGMENT 0, 16, 3, 6, lower
    SEGMENT 16, 32, 3, 7, lower
    SEGMENT 32, 48, 3, 8, lower
    SEGMENT 48, 64, 3, 9, lower
    SEGMENT 64, 80, 3, 10, lower
numbers:
n_35:
    .byte 7, 0, 1, 9, 0, 19, $FF
n_70:
    .byte 6, 0, 1, 7, 0, 19, 9, 0, 36, 10, 0, 54, $FF
n_80:
    .byte 6, 0, 1, 7, 0, 17, 8, 0, 33, 9, 0, 49, 10, 0, 65, $FF

    .elseif SYSTEM = PET
models:         .byte "8050", "8250", "9060", "9090"
model_kinds:    .byte MAP_77, MAP_154, MAP_HARD, MAP_HARD
sizes:          .byte 35, 77, 154, 153
larger:         .byte MAP_77, MAP_154, 0, 0
layout_segments:                        ; 40 columns, then 80
    .byte s_35 - segments, s_77 - segments, s_154 - segments, s_154 - segments
    .byte w_35 - segments, w_77 - segments, w_154 - segments, w_154 - segments
layout_numbers:
    .byte n_35 - numbers, n_77 - numbers, n_154 - numbers, n_154 - numbers
    .byte m_35 - numbers, m_77 - numbers, m_154 - numbers, m_154 - numbers
shapes:
four:           .byte 0, 0
two:            .byte 0
one:            .byte 0, $FF
upper:          .byte 2, $FF
wide:           .byte 3, 3, 3, 3, $FF
segments:
s_35:
    SEGMENT 0, 35, 2, 7, four
s_77:
    SEGMENT 0, 30, 4, 7, one
    SEGMENT 30, 60, 4, 9, one
    SEGMENT 60, 77, 4, 11, one
s_154:
    SEGMENT 0, 36, 4, 7, upper
    SEGMENT 36, 72, 4, 8, upper
    SEGMENT 72, 108, 4, 9, upper
    SEGMENT 108, 144, 4, 10, upper
    SEGMENT 144, 154, 4, 11, upper
w_35:
    SEGMENT 0, 35, 4, 7, wide
w_77:
    SEGMENT 0, 77, 2, 7, four
w_154:
    SEGMENT 0, 77, 3, 7, two
    SEGMENT 77, 154, 3, 10, two
numbers:
n_35:
    .byte 12, 2, 1, 12, 11, 10, 12, 21, 20, 12, 31, 30, 12, 36, 35, $FF
n_77:
    .byte 7, 0, 1, 9, 0, 31, 11, 0, 61, $FF
n_154:
    .byte 7, 0, 1, 8, 0, 37, 9, 0, 73, 10, 0, 109, 11, 0, 145, $FF
m_35:
    .byte 12, 4, 1, 12, 22, 10, 12, 42, 20, 12, 62, 30, 12, 72, 35, $FF
m_77:
    .byte 12, 2, 1, 12, 11, 10, 12, 21, 20, 12, 31, 30, 12, 41, 40, 12, 51, 50, 12, 61, 60, 12, 71, 70
    .byte 12, 78, 77, $FF
m_154:
    .byte 7, 0, 1, 10, 0, 78, $FF

    .else
capacity_high:  .byte >1600, >2880, >800        ; in the order of the kinds from MAP_800K on
capacity_low:   .byte <1600, <2880, <800
track_blocks:   .byte 24, 36, 12
track_fewer:    .byte 2, 0, 1
sizes:          .byte 35, 40, 80, 80, 80
larger:         .byte MAP_40, 0, 0, 0, 0
layout_segments:
    .byte s_35 - segments, s_40 - segments, s_80 - segments, s_80 - segments, s_80 - segments
layout_numbers:
    .byte n_35 - numbers, n_40 - numbers, n_80 - numbers, n_80 - numbers, n_80 - numbers
shapes:
three:          .byte 0, 0
one:            .byte 0, $FF
segments:
s_35:
    SEGMENT 0, 35, 2, 7, three
s_40:
    SEGMENT 0, 40, 0, 7, three
s_80:
    SEGMENT 0, 30, 4, 6, one
    SEGMENT 30, 60, 4, 8, one
    SEGMENT 60, 80, 4, 10, one
numbers:
n_35:
    .byte 10, 2, 0, 10, 12, 10, 10, 22, 20, 10, 32, 30, 10, 36, 34, $FF
n_40:
    .byte 10, 0, 0, 10, 10, 10, 10, 20, 20, 10, 30, 30, 10, 38, 39, $FF
n_80:
    .byte 6, 0, 0, 8, 0, 30, 10, 0, 60, $FF
    .endif

module_end:
