; loading.s — puts our program in a drive
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
.segment "PART2"
.org OVERLAY * 256
.scope loading
loader = DATA * 256
u1:                             ; the first of the commands for dos_command
uj:     .byte "UJ"
uj_length = * - uj
; load: our program in drive.  Carry set if it can't be.  The loader goes to each supported drive first, because one wrong bit can send U3 to another one
load:
    jsr dos_ready_l
    bcs load_dead
    jsr load_once
    bcc started_it
    lda tries
    beq load_fails
    jsr limit_check
    bcs load_fails
    jsr dos_ready_l             ; the loader resets the drive if the program was damaged
    bcs load_dead
    lda #<uj
    ldx #uj_length
    jsr dos_command
    dec tries
    bpl load
load_fails:
    sec
    rts
load_dead:                      ; the DOS doesn't answer, and A says why.  The ROM's code would wait for it again
    jmp fail_with
started_it:
    jsr index
    ora #HAS_CORE | LOADED
    sta has, y
    clc
no_load:
    rts
load_once:
    lda #P_LOW                  ; P_PROGRAM can be there from the last try
    jsr get_part
    bcs no_load
.include "../cbm/each_drive.s"
    lda #<vector                ; one wrong bit can make U3 a command that jumps through $0006
    ldx #>vector
    ldy #8
    jsr send_command
    bcs no_load
    lda #6
    ldx #0
    ldy #2
    jsr peek
    bcs not_loaded_
    lda answer
    bne its_wrong
    lda answer + 1
    cmp #5
    bne its_wrong
    lda #0                      ; last, all of the loader
    ldx #5
    tay
    jsr peek
    bcs not_loaded_
    lda drive                   ; U3, the drive's address, its complement and the sum of the ROM
    ora #$20
    sta u3 + 2
    eor #$FF
    sta u3 + 3
    lda #<u3
    ldx #>u3
    ldy #6
    jsr send_command
    bcs not_loaded_
    jsr ports
    jsr lines_free              ; the DOS has released its lines, and the loader pulls DATA when it has compared the ROM: 20 ms
    bcs not_loaded_
    lda #DATA_IN
    ldy #40
    jsr pulled
    bcs refused
    ldx #50                     ; the DOS pulls DATA for 20 us once a loader that has refused is over.
steady:                         ; The loader waits for 1.6 ms
    dex
    bne steady
    lda #DATA_IN
    bit PORT_IN
    bne refused
    lda Z_BUSY                  ; CLK pulled: the loader releases DATA within 40 us
    sta PORT_OUT
    ldx #110
seen:
    dex
    bne seen
    lda #DATA + 1
    ldx #2
    jsr send_pages
    jsr speed
    jsr next_pages
    bcs not_loaded_
    lda #P_PROGRAM
    ldx #3
    jsr next_pages
    bcs not_loaded_
    lda #P_END
    ldx #2
    jsr next_pages
    bcs not_loaded_
    ldx #JOB_STATUS             ; the program releases DATA when it's ready
    jmp simple
its_wrong:
    sec
not_loaded_:
    rts
refused:                        ; the loader is right, so the drive's ROM has another sum
    lda #0                      ; no more tries
    sta tries
    sec
    rts
; check_rom: carry set and A = UNSUPPORTED if the drive has another ROM
check_rom:
    lda #0
    ldx #$80
    ldy #2
    jsr peek
    bcs another_rom
    lda answer
    cmp #<ROM_START
    bne another_rom
    lda answer + 1
    cmp #>ROM_START
    clc
    beq its_rom
another_rom:
    lda #UNSUPPORTED
    sec
its_rom:
    rts
; next_pages: part A's X pages to the drive.  Carry set if One ROM doesn't have it
next_pages:
    stx pages_left
    jsr get_part
    bcs not_loaded_
    ldx pages_left
    lda #DATA
send_pages:                     ; X pages from page A
    stx pages_left
    sta a_page
each_page:
    lda #0
    ldx a_page
    tay
    jsr send_bits
    inc a_page
    dec pages_left
    bne each_page
    clc
    rts
; speed: A = the part with the drive's loops for this computer, and X = its pages
speed:
.include "../cbm/speed.s"
.ifdef VIC
    lda #P_PAL
    .byte $2C
short:
    lda #P_NTSC
.else
    lda #P_NTSC
    .byte $2C
short:
    lda #P_PAL
.endif
    ldx #1
    rts

.include "../cbm/dos_command.s"
; send_loader: a page to the drive's buffer 2, as the data of a channel
send_loader:
    ldx #$F2
    lda #'2'
    jsr open
    bcs sent_out_l
    lda drive
    ldx #$62
    jsr LISTEN
    bcs sent_out_l
    ldy #1                      ; the second byte first, and the first last
sending:
    ldx #0
    tya
    bne more
    inx                         ; the last
more:
    lda DATA * 256, y
    jsr send_y
    bcs sent_out_l
    iny
    cpy #1
    bne sending
    jmp UNLISTEN
sent_out_l:
    rts
.include "../cbm/dos.s"
vector: .byte "M-W", 6, 0, 2, 0, 5
u3:     .byte "U3", 0, 0, <ROM_SUM, >ROM_SUM
pages_left: .res 1
a_page: .res 1
block_: .res 32
block_size = * - block_
.assert * <= DATA * 256, error, "The part that loads is too long"
.endscope
load_it = loading::load
check_rom = loading::check_rom

; What goes to the drive, from DATA on
.segment "PART3"
.org DATA * 256
    .incbin "../build/helper1581/loader"
    .incbin "../build/helper1581/low"
.if SYSTEM = C64
.segment "PART4"
.org DATA * 256
    .incbin "../build/helper1581/timing_c64_pal"
.segment "PART5"
.org DATA * 256
    .incbin "../build/helper1581/timing_c64_ntsc"
.else
.segment "PART4"
.org DATA * 256
    .incbin "../build/helper1581/timing_vic20_pal"
.segment "PART5"
.org DATA * 256
    .incbin "../build/helper1581/timing_vic20_ntsc"
.endif
.segment "PART6"
.org DATA * 256
    .incbin "../build/helper1581/program", 0, $300
.segment "PART7"
.org DATA * 256
    .incbin "../build/helper1581/program", $300
