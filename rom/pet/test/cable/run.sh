#!/bin/sh
# run.sh — runs the PET's cable test in MAME with a fake One ROM, and puts in some wrong bits.
#
# usage: run.sh <rom-path>
#
# <rom-path> has the test in the kernal's place.  PET_DRIVE is c2040 or c4040, the default.
# PET_SHA256 is the start of the image's sha256.  If it is set, no other image is run.
#
# Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

set -e
here=$(cd "$(dirname "$0")" && pwd)
[ $# -eq 1 ] && [ -d "$1" ] || { echo "usage: $0 <rom-path>" >&2; exit 1; }
roms=$(cd "$1" && pwd)
: "${PET_DRIVE:=c4040}"
work="$here/../../build/mame/cable-$PET_DRIVE"
mkdir -p "$work"
work=$(cd "$work" && pwd)
cp "$here/../../build/pet_cable_f000.bin" "$work/image.bin"
sum=$(shasum -a 256 "$work/image.bin" | cut -d' ' -f1)
echo "sha256: pet_cable_f000.bin $sum"
case "$sum" in "$PET_SHA256"*) ;; *) echo "Not run. The image isn't $PET_SHA256"; exit 1 ;; esac
unzip -p "$roms/cbm4032f.zip" 901465-22.ud9 | cmp - "$work/image.bin" || { echo "Not run. The kernal in $roms is another image"; exit 1; }
patch -s -o "$work/one_rom.lua" "$here/../../../cbm-8bit/test/one_rom.lua" "$here/../meter/one_rom_led.patch"
export PET_ONE_ROM="$work/one_rom.lua" PET_IMAGE1="$work/image.bin" PET_LABELS="$here/../../build/cable/labels.txt"
SDL_VIDEODRIVER=dummy nice -n 19 mame cbm4032f -ieee8 "$PET_DRIVE" -rompath "$roms" \
    -video none -sound none -skip_gameinfo -nothrottle -seconds_to_run 90 \
    -cfg_directory "$work/cfg" -nvram_directory "$work/nvram" -snapshot_directory "$work" \
    -autoboot_script "$here/cable_test.lua" 2>&1 | sed -n '/^START/,$p' | grep -v '^Average speed'
