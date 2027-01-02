; common.s — the computer's half that stays in RAM
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
.org PAGE * 256
    MODULE 2, 1, 0, 1 << BASE | 1 << DRIVE, 0
    TABLE BASE, 0, 1, base, base_end
    TABLE DRIVE, 0, 1, drives, drives_end
    MODULE_END P_COUNT
base:
    jmp start
    jmp stop
base_end:
drives:
    jmp list
    jmp identify
    jmp transfer
    jmp command
drives_end:

start:
    jsr events_part
    bcs its_status
    jmp part_start
list:                           ; X = 0 once the ROM has used a drive's DOS.  Any other LIST has a block there
    txa
    bne its_status
    .byte $2C
stop:
    lda #1
    sta piece
    jsr events_part
    bcs its_status
    jmp part_stop
identify:
    sta block
    stx block + 1
    sty drive
    jsr events_part
    bcs its_status
    jsr part_identify
    bcs its_status
    jsr loading_part            ; the module's only for a drive with the ROM that it's written for.  A write can't go back to the DOS once the ROM has been told
    bcs its_status              ; that changes of the disk are detected
    jsr check_rom
    bcs its_status
    jsr events_part
    bcs its_status
    jmp identified
command:
    sta block
    stx block + 1
    jsr events_part
    bcs its_status
    jmp part_command
transfer:
    sta block
    stx block + 1
    jsr jobs_part
    bcs its_status
    jmp part_transfer
transfer_error:
    jsr events_part
    bcs its_status
    jmp sector_error
its_status:                     ; One ROM doesn't have the part.  A = BAD_MODULE
    rts
; jobs_part, events_part, loading_part: that part in RAM.  a_part: part A, over the others.  Carry set if One ROM doesn't have it.  Clobbers A, X and Y
events_part:
    lda #P_EVENTS
    .byte $2C
loading_part:
    lda #P_LOADING
    .byte $2C
jobs_part:
    lda #P_JOBS
a_part:
    clc
    adc #1
    cmp part_held
    beq have_part
    pha
    lda #0
    sta part_held
    pla
    pha
    sec
    sbc #1
    jsr get_part
    tax
    pla
    bcs no_part
    sta part_held
have_part:
    clc
    rts
no_part:
    txa
    rts
get_part:                       ; from One ROM's RAM slot
    tay
    lda #<header
    ldx #>header
    jmp PART

.include "../cbm/drives.s"
.include "../cbm/release.s"
.include "../cbm/sets.s"
.include "../cbm/crc_start.s"

.include "../cbm/ports.s"

; need: our program in drive.  Carry set if it isn't, and result_error if that is an error.  fresh isn't 0 after a load
need:
    jsr index
    bmi has_it
    and #LOADED                 ; it has gone, so the drive was switched off or reset, perhaps with another disk
    bne gone
    lda timeout                 ; in UPDATE there isn't time for a load, for example after a reset here
    cmp #3
    bcc gone
    jsr hold_others
    jsr loading_part
    bcs need_out
    inc fresh
    jsr load_it
    php
    jsr events_part
    bcs still_held
    jsr end_holds               ; each other drive was on hold for it
still_held:
    jsr jobs_part
    bcs need_lost
    plp
need_out:
    rts
need_lost:
    plp
    sec
    rts
has_it:
    clc
    rts
gone:
    lda #DRIVE_TIMEOUT
fail_with:
    sta result_error
    sec
    rts

.include "../cbm/ask.s"

; answer_in: the drive's answer.  Until it's right, or the limit.  Carry set if there is none, or if its status isn't 0
answer_in:
    jsr one_answer
    bcc verdict
stored:                         ; the drive still has it, also after a job that ended while the computer was sending
    jsr limit_check
    bcs answer_out
    lda #JOB_ANSWER
    jsr its_job
    lda #CLK_LINE
    sta msg + 8
    jsr ask_the_same
    bcc answer_in
answer_out:
    rts
its_job:
    sta msg + 2
    rts
; verdict: what the answer means.  The disk was changed, before anything else
verdict:
    lda #MEDIA_CHANGED
    ldx answer + 5
    bne is_error
    lda answer + 9
    beq no_error
    cmp #S_CANT_WRITE
    bne another_error
    lda #WRITE_PROTECTED
is_error:
    jmp fail_with
another_error:
    sec
    rts
; one_answer: carry set if it's damaged, if it's another request's, or after the limit
one_answer:
    lda #CLK_IN
    jsr wait_for
    bcs answer_out
    ldx #>answer
    ldy #0
    lda #16
    sta Z_END
    lda #<answer
    jsr receive
    bcs answer_out
    lda #<answer
    ldx #>answer
    ldy #2
    jsr crc
    bne another_error
    lda answer
    eor msg + 1
    cmp #1
    rts
no_error:
    clc
    rts

.include "../cbm/crc.s"

; receive: bytes Y to Z_END to A/X, once the drive releases CLK.  DATA released is the start, and DATA is pulled after it.  A byte takes 66 cycles, and the
; samples are 15 cycles apart.  Carry set if the drive isn't ready within 65 ms.  Clobbers A and X
GAP     = 34                    ; cycles from the edge to the first sample.  build.py has it too
receive:
    sta Z_OUT
    stx Z_OUT + 1
    lda #CLK_IN
    jsr is_ready
    bcs received
    lda Z_RELEASE
    sta PORT_OUT
    PAD GAP - 4
receive_byte:
    lda PORT_IN
    .repeat 3
    SHIFT
    PAD 7
    eor PORT_IN
    .endrepeat
    eor none
    sta (Z_OUT), y
    iny
    cpy Z_END
    bne receive_byte
    .assert >* = >receive_byte, error, "The loop crosses a page"
    lda Z_PULL
settled:                        ; the drive pulls its line within 35 us, and sees this one
    sta PORT_OUT
    ldx #16
settling:
    dex
    bne settling
    clc
received:
    rts
; is_ready: until line A is released, 65 ms at most.  Then carry is set.  Clobbers X
is_ready:
    ldx #20
    stx Z_LEFT
    ldx #0
not_ready:
    bit PORT_IN
    bne line_free
    dex
    bne not_ready
    dec Z_LEFT
    bne not_ready
    sec
    rts
line_free:
    clc
    rts

the_block:
    lda block
    sta Z_SOURCE
    lda block + 1
    sta Z_SOURCE + 1
    rts

; The variables
has:    .res DRIVES             ; for each address on the bus
msg:    .res 16
answer: .res 16
block:  .res 2                  ; TRANSFER's
fields:                         ; from TRANSFER's block, in the order of offsets
drive:  .res 1
operation: .res 1
count:  .res 1
track:  .res 1
sector: .res 1
flags:  .res 1
timeout: .res 1
set:    .res 2
buffer: .res 2
asked:  .res 3                  ; the sectors of the request on this side of the disk
want:   .res 3                  ; those that aren't right yet
bad:    .res 3                  ; those that the drive couldn't read or write
todo:   .res 3                  ; those of this job
side_end:
base_sector: .res 1             ; 0 or SIDE
places_before: .res 1                  ; pages of BUFFER that the other side had
passes: .res 1
error_number: .res 1            ; the DOS's, less 18
first_message: .res 1
fresh:  .res 1
result_error: .res 1
tries:  .res 1                  ; one count for a side, with every load and every job that didn't end
target: .res 1                  ; the drive that is loaded
no_id:  .res 1
since:  .res 2                  ; when the request started
limit:  .res 1                  ; in 256 ms
number: .res 1
piece:  .res 1
its_part: .res 1
part_held: .res 1               ; + 1.  0 in the file, because no part is in RAM yet
.assert * <= OVERLAY * 256, error, "The part that stays is too long"
