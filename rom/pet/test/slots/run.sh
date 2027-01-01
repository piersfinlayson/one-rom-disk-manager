#!/bin/sh
# run.sh — runs the PET's test of One ROM's RAM slots in MAME with a fake One ROM.
#
# usage: run.sh <rom-path> <case>...
#
# <rom-path> has the test in the kernal's place.  A case is none, or a fault that the test has to
# report: wrong, address, lost, switch, refused or few.  See slots_test.lua.
# PET_SHA256 is the start of the image's sha256.  If it is set, no other image is run.
#
# Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

set -e
here=$(cd "$(dirname "$0")" && pwd)
[ $# -ge 2 ] && [ -d "$1" ] || { echo "usage: $0 <rom-path> <case>..." >&2; exit 1; }
roms=$(cd "$1" && pwd)
shift
work="$here/../../build/mame/slots"
mkdir -p "$work"
work=$(cd "$work" && pwd)
cp "$here/../../build/pet_slots_f000.bin" "$work/image.bin"
sum=$(shasum -a 256 "$work/image.bin" | cut -d' ' -f1)
echo "sha256: pet_slots_f000.bin $sum"
case "$sum" in "$PET_SHA256"*) ;; *) echo "Not run. The image isn't $PET_SHA256"; exit 1 ;; esac
unzip -p "$roms/cbm4032f.zip" 901465-22.ud9 | cmp - "$work/image.bin" || { echo "Not run. The kernal in $roms is another image"; exit 1; }
export PET_ONE_ROM="$here/../../../cbm-8bit/test/one_rom.lua" PET_IMAGE1="$work/image.bin" PET_FAULT
failed=0
for PET_FAULT in "$@"; do
    SDL_VIDEODRIVER=dummy nice -n 19 mame cbm4032f -ieee8 "" -rompath "$roms" \
        -video none -sound none -skip_gameinfo -nothrottle -seconds_to_run 300 \
        -cfg_directory "$work/cfg" -nvram_directory "$work/nvram" -snapshot_directory "$work" \
        -autoboot_script "$here/slots_test.lua" > "$work/$PET_FAULT.log" 2>&1 || true
    sed -n '/^START/,$p' "$work/$PET_FAULT.log" | grep -v '^Average speed' || true
    grep -q '^PASS' "$work/$PET_FAULT.log" || { failed=$((failed + 1)); echo "FAIL the whole log is $work/$PET_FAULT.log"; }
done
echo "$failed of $# cases failed"
[ "$failed" = 0 ]
