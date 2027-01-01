#!/bin/sh
# run.sh — runs every request on a simulated IIe, II or II+, with Disk II drives that have the
# controller's own ROM.
#
# usage: run.sh <disk-ii-dir> [seed] [machine]
#
# <disk-ii-dir> has 341-0027-a.p5 and 341-0028-a.rom.  sim.c simulates the 6502 and the drives to the cycle,
# and onerom.c One ROM.  screens.py checks each screen.
#
# [machine] is apple2e, the default, apple2ep for a IIe with a keypad, apple2c for a IIc, apple2 for a
# II or II+, or apple2-32 or apple2-16 for one with 32 KB or 16 KB of RAM.
# A2_BUILD is the directory with the images, ../../build by default.  A2_SHA256 is their sha256.  See
# ../ran.sh.
#
# Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

set -e

here=$(cd "$(dirname "$0")" && pwd)
[ $# -ge 1 ] || { echo "usage: $0 <disk-ii-dir> [seed] [machine]" >&2; exit 1; }
machine=${3:-apple2e}
build=${A2_BUILD:-$here/../../build}
out="$build/sim/$machine"
mkdir -p "$out"
cc -O2 -w "$here/requests.c" "$here/onerom.c" "$here/sim.c" -lm -o "$out/requests"
P6="$1/341-0028-a.rom"
export P6
case $machine in
apple2e)          "$here/../ran.sh" "$build/apple2e_dm_image1.bin" "$build/apple2e_dm_image2.bin" ;;
apple2ep|apple2c) "$here/../ran.sh" "$build/apple2_dm_combined.bin" ;;
*)                "$here/../ran.sh" "$build"/apple2_dm_image[1-8].bin ;;
esac || exit 1
for part in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    nice -n 19 "$out/requests" "$build" "$1/341-0027-a.p5" $part "${2:-1}" "$out" $machine > "$out/$part.txt" 2>&1 &
    [ $((part % 4)) != 0 ] || wait          # at most 4 at once
done
wait
cat "$out"/[1-9].txt "$out"/1[012345].txt
python3 -B "$here/screens.py" "$build" $machine
! grep -q "^FAIL" "$out"/[1-9].txt "$out"/1[012345].txt
