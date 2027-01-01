; vars.s — where the variables that are used most go
; Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
;
; An instruction that uses zero page is a byte shorter.  A machine that has room for them
; defines VARS_IN_ZP when it assembles, has the segments VARS1 to VARS4 in zero page, and
; clears them when it starts.

.ifndef VAR_DEFS
VAR_DEFS            = 1

.ifdef VARS_IN_ZP
.define VAR_IMPORT  .importzp
.define VAR_EXPORT  .exportzp
.define VAR_DRIVES  .segment "VARS1" : zeropage
.define VAR_SESSION .segment "VARS2" : zeropage
.define VAR_HELPER  .segment "VARS3" : zeropage
.define VAR_DATA    .segment "VARS4" : zeropage
.define VAR_CALL    .segment "VARS5" : zeropage
.else
.define VAR_IMPORT  .import
.define VAR_EXPORT  .export
.define VAR_DRIVES  .bss
.define VAR_SESSION .bss
.define VAR_HELPER  .bss
.define VAR_DATA    .bss
.define VAR_CALL    .bss
.endif

.endif
