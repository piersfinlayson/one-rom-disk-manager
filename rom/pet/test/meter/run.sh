#!/bin/sh
# run.sh — runs the PET reliability meter in MAME with a fake One ROM.
#
# usage: run.sh <rom-path>
#
# PET_MACHINE is MAME's machine, pet2001n32 by default.  PET_SOCKET is f000, 9000, the
# default, or a000.  With f000 <rom-path> has the meter in the kernal's place.
#
# Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

set -e
here=$(cd "$(dirname "$0")" && pwd)
[ $# -eq 1 ] && [ -d "$1" ] || { echo "usage: $0 <rom-path>" >&2; exit 1; }
roms=$(cd "$1" && pwd)
: "${PET_MACHINE:=pet2001n32}"
: "${PET_SOCKET:=9000}"
work="$here/../../build/mame/meter-$PET_MACHINE"
mkdir -p "$work"
work=$(cd "$work" && pwd)
patch -s -o "$work/one_rom.lua" "$here/../../../cbm-8bit/test/one_rom.lua" "$here/one_rom_led.patch"
export PET_ONE_ROM="$work/one_rom.lua" PET_IMAGE1="$here/../../build/meter/pet_meter_$PET_SOCKET.bin"
export PET_SOCKET="0x$PET_SOCKET"
SDL_VIDEODRIVER=dummy nice -n 19 perl -e 'alarm shift; exec @ARGV' 60 mame "$PET_MACHINE" -ieee8 "" -rompath "$roms" \
    -video none -sound none -skip_gameinfo -nothrottle -seconds_to_run 90 \
    -cfg_directory "$work/cfg" -nvram_directory "$work/nvram" -snapshot_directory "$work" \
    -autoboot_script "$here/meter_test.lua" 2>&1 | sed -n '/^START/,$p' | grep -v '^Average speed'
