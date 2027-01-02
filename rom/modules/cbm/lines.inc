; lines.inc — the serial bus on a C64 and VIC-20
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
.if SYSTEM = VIC20
VIC     = 1
PORT_IN  = $911F
PORT_OUT = $912C
KEEP     = %00010001
IDLE_BITS = %11001100
DATA_OUT = %00100000
CLK_OUT  = %00000010
CLK_IN   = %00000001
DATA_IN  = %00000010
CONST    = %01111100            ; the bits of PORT_IN that aren't the lines' and can be 1
FREE_LOOPS = 235                ; of 15 cycles, for both lines released: 3.1 ms, and the drive waits for 2.6
BIT_LOOPS = 6                   ; of 5 cycles, in a bit that is sent by itself
BYTE_LOOPS = 9
.macro SHIFT
    asl a
    asl a
.endmacro
.else
PORT_IN  = $DD00
PORT_OUT = $DD00
KEEP     = %00000111
IDLE_BITS = 0
DATA_OUT = %00100000
CLK_OUT  = %00010000
CLK_IN   = %01000000
DATA_IN  = %10000000
FREE_LOOPS = 210
BIT_LOOPS = 5
BYTE_LOOPS = 9
.macro SHIFT
    lsr a
    lsr a
.endmacro
.endif

; READY: a routine that waits until the DOS of drive answers, because it doesn't for a second after a reset.  LISTEN does the waiting.  Carry set if the drive is
; off or hangs
.macro READY name
    .local again
name:
    lda #3
    sta Z_LEFT
again:
    lda drive
    ldx #$6F
    jsr LISTEN
    bcs :+
    jmp UNLISTEN
:   cmp #DRIVE_TIMEOUT          ; it hangs, and the ROM has already waited
    beq :+
    dec Z_LEFT
    bne again
    sec
:   rts                         ; carry is set
.endmacro
