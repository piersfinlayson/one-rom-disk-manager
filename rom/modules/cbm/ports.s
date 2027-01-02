; ports.s — the values of the port
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
; ports: the port's values, which are lost when a routine of the module ends
ports:
    lda PORT_OUT
    and #KEEP
    ora #IDLE_BITS
    sta Z_RELEASE
    ora #DATA_OUT
    sta Z_PULL
    lda Z_RELEASE
    ora #CLK_OUT
    sta Z_BUSY
.ifdef VIC
    lda PORT_IN
    and #CONST
    ora #CLK_IN | DATA_IN
.else
    lda Z_RELEASE
    ora #CLK_IN | DATA_IN
.endif
    sta Z_LAST
    lda #0
    ldx #4
sample:
    SHIFT
    eor Z_LAST
    dex
    bne sample
    sta none
    rts

