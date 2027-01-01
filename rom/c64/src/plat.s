; plat.s — the C64 side of the disk manager
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; The clock, turning the screen off and what suspend mode requires.
;
; All of the disk manager runs from RAM.  boot.s unpacks this image's part of it, and
; dm_image2.s image 2's.

    .include "plat_defs.s"
    .include "dm_defs.s"
    .include "drv_defs.s"
    .include "screen_defs.s"

.import dm_start
.import dm_since
.import dm_now
.import display_link
.import display_activity
.import display_idle
.import display_drive
.import display_serve
.import drv_identify
.import scr_sid
VAR_IMPORT drv_activity

.export plat_start
.export plat_ticks
.export plat_pipe
.export plat_machine
.export plat_idle
.export plat_link
.export plat_busy
.export plat_activity
.export plat_suspend
.export plat_reboot
.export plat_ring
.export plat_serve
.export plat_drive = display_drive

VIC_CTRL1       = $D011
VIC_RASTER      = $D012
VIC_SPRITE_ON   = $D015
VIC_BORDER      = $D020

VIC_CTRL1_ON    = %00111011     ; screen on, a bitmap of 25 rows
VIC_CTRL1_OFF   = %00101011
VIC_CTRL1_RST8  = %10000000     ; raster line bit 8, when read
VIC_DEN_LINE    = $30           ; the frame's fetches depend on the screen bit
                                ; in this line
COL_BLACK       = 0
COL_RED         = 2
COL_GREEN       = 5
COL_BLUE        = 6
COL_YELLOW      = 7
COL_GREY        = 12

; With the screen on, an RBCP command starts only in these raster lines.  The
; VIC-II takes the bus on lines 48 to 247, and a command takes under 12 lines.
PIPE_FIRST_LINE = 251
PIPE_LAST_LINE  = 30

; The last line to start drawing a part of the screen on.  The longest has to finish before
; PIPE_FIRST_LINE.
DRAW_LAST_LINE  = 90

; A command can end after DRAW_LAST_LINE in every frame.  After this many frames like that,
; the next one starts with drawing.
UNDRAWN_MAX     = 4

CARTRIDGE       = $8000         ; where a cartridge's ROM is in place of the RAM, up to $9FFF
.import dm_buf                  ; for MODULE_PAGE_CARTRIDGE

CIA1_TALO       = $DC04
CIA1_TAHI       = $DC05
CIA1_TBLO       = $DC06
CIA1_TBHI       = $DC07
CIA1_CRA        = $DC0E
CIA1_CRB        = $DC0F
CIA2_TALO       = $DD04
CIA2_TAHI       = $DD05
CIA2_ICR        = $DD0D
CIA2_CRA        = $DD0E

CIA_CRA_RUN     = %00010001     ; load and run continuously
CIA_CRB_RUN     = %01010001     ; the same, counting timer A's timeouts
CIA_CRA_ONCE    = %00011001     ; load and run once
CIA_ICR_TIMER_A = %10000001     ; enables timer A's interrupt

; Timer A's period is CONFIG_DM_TICK_MS.
TICK_PAL        = 985248 / 1000 * CONFIG_DM_TICK_MS - 1
TICK_NTSC       = 1022727 / 1000 * CONFIG_DM_TICK_MS - 1
.assert TICK_NTSC < $10000, error, "A tick is too long for timer A"

; The screen comes back on once no drive has been in use for this long.
T_LIGHT         = DM_TICKS 2000

; ---------------------------------------------------------------------------
.bss
; ---------------------------------------------------------------------------

dark:           .res 1          ; set while the screen is off
sprites:        .res 1          ; the sprites on the screen
undrawn:        .res 1          ; frames since plat_pipe last had time to draw

; ---------------------------------------------------------------------------
.code
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; plat_start — sets up the clock and starts the disk manager.  boot.s jumps to it through the
; first byte of CODE.
; ---------------------------------------------------------------------------

plat_start:
    ; A PAL VIC-II has lines past 263.
@line_256:
    lda VIC_CTRL1
    bpl @line_256
    ldx #0
    stx ZP_PAL
    ldx #<TICK_NTSC
    ldy #>TICK_NTSC
@last_lines:
    lda VIC_RASTER
    cmp #<270
    bcs @pal
    lda VIC_CTRL1
    bmi @last_lines
    bpl @timers                 ; always taken
@pal:
    inc ZP_PAL
    ldx #<TICK_PAL
    ldy #>TICK_PAL
@timers:
    stx CIA1_TALO
    sty CIA1_TAHI
    lda #$FF
    sta CIA1_TBLO
    sta CIA1_TBHI
    lda #CIA_CRB_RUN
    sta CIA1_CRB
    lda #CIA_CRA_RUN
    sta CIA1_CRA

    ; A cartridge's ROM can be in place of the RAM from $8000 to $9FFF.
    lda CARTRIDGE
    eor #$FF
    sta CARTRIDGE
    cmp CARTRIDGE
    php
    eor #$FF
    sta CARTRIDGE
    lda #CONFIG_MODULE_PAGE
    plp
    beq @start
    lda #MODULE_PAGE_CARTRIDGE
@start:
    jmp dm_start

; ---------------------------------------------------------------------------
; plat_ticks — the count of timer A's timeouts, from timer B, which counts
; down.
; Returns: A = low byte, X = high byte
; ---------------------------------------------------------------------------

plat_ticks:
    ldx CIA1_TBHI
    lda CIA1_TBLO
    cpx CIA1_TBHI
    bne plat_ticks
    eor #$FF
    pha
    txa
    eor #$FF
    tax
    pla
    rts

; ---------------------------------------------------------------------------
; plat_pipe — returns when an RBCP command can be sent.
;
; While the VIC-II fetches the bitmap it takes the bus from the processor, and One ROM can
; then miss a byte of a command or receive it twice.  With the screen off there are no
; fetches.  With it on, this waits for the lines above and below the picture, and draws
; what has changed on the screen while it waits.
; Clobbers: A
; ---------------------------------------------------------------------------

plat_pipe:
    lda dark
    bne @out
    txa
    pha
    tya
    pha
    ldx #1                      ; 0 once this frame has been counted or drawn in
@line:
    lda VIC_CTRL1
    bmi @now                    ; line 256 or after
    lda VIC_RASTER
    cmp #PIPE_FIRST_LINE
    bcs @now
    cmp #PIPE_LAST_LINE + 1
    bcc @now
    cmp #DRAW_LAST_LINE
    bcs @late
    jsr draw
    ldx #0
    stx undrawn
    beq @line                   ; always taken
@late:
    txa
    beq @line
    dex
    inc undrawn
    bne @line                   ; always taken
@now:
    lda undrawn
    cmp #UNDRAWN_MAX
    bcs @line
    pla
    tay
    pla
    tax
@out:
    rts

; draw — draws a part of the screen.  Clobbers A, X, Y.
draw:
    lda #CPU_PORT_DRAW
    sta CPU_PORT
    jsr display_idle
drawn:
    lda #CPU_PORT_ROMS
    sta CPU_PORT
    rts

; ---------------------------------------------------------------------------
; plat_busy — turns the screen off before a drive is used.
;
; The drives send faster than a C64 with its screen on can receive.  See
; cmd_fast in ../cbm-8bit/dm_drives.s.
; Clobbers: A
; ---------------------------------------------------------------------------

plat_busy:
    lda dark
    bne busy_now
    lda #VIC_CTRL1_OFF
    sta VIC_CTRL1
    lda #0                      ; a sprite takes the bus even with the screen off
    sta VIC_SPRITE_ON
    inc dark
@not_line:                      ; waits for the line to begin
    lda VIC_RASTER
    cmp #VIC_DEN_LINE
    beq @not_line
@line:
    lda VIC_RASTER
    cmp #VIC_DEN_LINE
    bne @line
    lda VIC_CTRL1               ; line 304 has the same low byte
    bmi @not_line
busy_now:
    ldy #ZP_BUSY_AT
    jmp dm_now

; ---------------------------------------------------------------------------
; plat_activity — draws the activity, and sets the border to its colour.  With the
; screen off the border fills the display.  It is called when a drive request
; starts and ends.
;
; The first call is before the disk manager looks for drives, and turns the screen
; on.  boot.s turns it off until there is something to display.  Looking for drives
; only sends to them, which a C64 can do with its screen on.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

plat_activity:
    jsr busy_now
    lda dark
    beq @draw
    ldx drv_activity
    beq @draw                   ; between requests, so the colour doesn't change
    .assert ACT_IDLE = 0, error, "border_colours has no entry for ACT_IDLE"
    lda border_colours - 1, x
    sta VIC_BORDER
@draw:
    lda #CPU_PORT_DRAW
    sta CPU_PORT
    jsr display_activity
    lda dark
    bne drawn
    lda #VIC_CTRL1_ON
    sta VIC_CTRL1
    bne drawn                   ; always taken

plat_link:
    lda #CPU_PORT_DRAW
    sta CPU_PORT
    jsr display_link
    jmp drawn

; ---------------------------------------------------------------------------
; plat_serve — called once image 2 is loaded, before the first request.  Reads the values
; on About and Drives.  drv_identify turns the screen off, and this turns it on again
; because nothing uses the drives after it.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

plat_serve:
    jsr scr_sid
    jsr display_serve
    jsr drv_identify
    jmp light

; ---------------------------------------------------------------------------
; plat_idle — turns the screen back on.  Until then it draws what has changed, and after
; that plat_pipe does.
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

plat_idle:
    lda dark
    beq @out
    jsr draw
    ldy #ZP_BUSY_AT
    jsr dm_since
    cpx #>T_LIGHT
    bne light
    cmp #<T_LIGHT
    bcs light
@out:
    rts

; light — turns the screen on.  Clobbers A.
light:
    lda #0
    sta dark
    lda #COL_BLACK
    sta VIC_BORDER
    lda sprites
    sta VIC_SPRITE_ON
    lda #VIC_CTRL1_ON
    sta VIC_CTRL1
    rts

; plat_ring — turns the sprites in A on, or has them turned on with the screen.  Clobbers A.
plat_ring:
    sta sprites
    lda dark
    bne @out
    lda sprites
    sta VIC_SPRITE_ON
@out:
    rts

; ---------------------------------------------------------------------------
; plat_suspend — makes RESTORE do nothing, because its NMI goes through a vector in the
; image.
;
; The processor takes an NMI when the line is pulled, and CIA2 pulls it until its
; interrupt register is read.  So one timer interrupt that nothing reads keeps the
; line pulled.
; Clobbers: A
; ---------------------------------------------------------------------------

plat_suspend:
    lda #0
    sta CIA2_TALO
    sta CIA2_TAHI
    lda #CIA_ICR_TIMER_A
    sta CIA2_ICR
    lda #CIA_CRA_ONCE
    sta CIA2_CRA
    rts

; ---------------------------------------------------------------------------
.segment "IMG2CODE"
; ---------------------------------------------------------------------------

; ---------------------------------------------------------------------------
; plat_reboot — starts the machine as its reset does.
; ---------------------------------------------------------------------------

plat_reboot:
    lda CIA2_ICR                ; RESTORE works again
    jmp ($FFFC)

; ---------------------------------------------------------------------------
.rodata
; ---------------------------------------------------------------------------

plat_machine:
    .byte "C64             "

border_colours:                 ; in the order of ACT_, from ACT_READING
    .byte COL_BLUE, COL_RED, COL_GREEN, COL_YELLOW, COL_GREY, COL_GREY
