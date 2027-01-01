; dm_drive_list.s — the drives' entries in LIST_DRIVES's response
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; Include this in the segment it runs from.  It uses only RAM and RBCP, because a machine that
; runs code in place has it in image 2.


; Offsets in an entry
LEN_ENTRY           = 72
E_NAME              = 8
E_COMMANDS          = 24
E_GENERATORS        = 40

; ---------------------------------------------------------------------------
; list_entry — an entry of LIST_DRIVES.
; Input: X = the drive, or $FF for an entry that a module fills in.  api_a and api_x = its address
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

list_entry:
    ldy #LEN_ENTRY - 1
@copy:
    lda #0
    cpy #E_COMMANDS
    bcs @store
    lda #' '
    cpy #E_NAME
    bcs @store
    lda entry, y
@store:
    sta (api_a), y
    dey
    bpl @copy
    txa
    bmi @out
    ldy #2                      ; DRIVE
    sta (api_a), y
    ldy #E_COMMANDS
    lda #1 << REQ_IDENTIFY | 1 << REQ_READ | 1 << REQ_WRITE | COMMANDS_0
    sta (api_a), y
    iny
    lda #COMMANDS_1 | 1 << (REQ_DRIVE_COMMAND - 8)
    sta (api_a), y
    iny
    lda #COMMANDS_2 | 1 << (REQ_WRITE_SET - 16) | 1 << (REQ_READ_SET - 16)
    sta (api_a), y
    ldy #E_NAME                 ; NAME, the address in decimal
    txa
    jsr two_digits
    cpx #'0'
    beq @ones                   ; one digit
    pha
    txa
    sta (api_a), y
    pla
    iny
@ones:
    sta (api_a), y
@out:
    rts

COMMANDS_0          = 0
COMMANDS_1          = 0
COMMANDS_2          = 0

; two_digits — X and A = the characters of A in decimal, tens and ones.  Keeps Y.
two_digits:
    ldx #'0'
@ten:
    cmp #10
    bcc @last
    sbc #10
    inx
    bne @ten                    ; always taken
@last:
    ora #'0'
    rts

; The start of an entry
entry:
    .byte 0, LEN_ENTRY, 0, TYPE_COMMODORE, ADDRESSING_TRACK, 0, 0, 0

; ---------------------------------------------------------------------------
; identify_response — IDENTIFY's block at api_a and api_x.
; Input: X = 1 for an empty response, or 0 for that of the drive that dos_id has read the ID of
; Clobbers: A, X, Y
; ---------------------------------------------------------------------------

identify_response:
    dex
    bne @drive
    ldy #LEN_IDENTIFY - 1
@empty:
    lda #' '
    cpy #I_RESPONSE + 20        ; MODEL, SERIAL and FIRMWARE
    bcs @store
    lda #0
@store:
    sta (api_a), y
    dey
    bne @empty
    tya
    sta (api_a), y
    iny
    lda #LEN_IDENTIFY
    sta (api_a), y
    rts
@drive:
    ldy #I_RESPONSE
    lda #TYPE_COMMODORE
    sta (api_a), y
    iny
    lda #$01                    ; the media can be removed
.ifdef CONFIG_CBM_IEEE488
    ldx dos_text_len            ; 0 for a drive that isn't known, and dos_text is from before
    cpx #HARD_DISK_AT + 1
    bcc @removable
    ldx dos_text + HARD_DISK_AT
    cpx #'D'
    bne @removable
    lsr a                       ; a D9060's and a D9090's can't be removed
@removable:
.endif
    sta (api_a), y
    iny
    lda #>SECTOR_SIZE
    sta (api_a), y
.ifdef CONFIG_CBM_IEEE488
    ldy #I_RESPONSE + 7
    lda dos_drives              ; DRIVES
    sta (api_a), y
.endif
    lda dos_text_len
    beq @out
    clc
    adc #I_RESPONSE + 20
    tay
    ldx dos_text_len
@model:
    dey
    dex
    lda dos_text, x
    sta (api_a), y
    txa
    bne @model
@out:
    rts
