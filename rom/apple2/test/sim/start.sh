#!/bin/sh
# start.sh — starts a simulated II with everything that can go wrong before its images are loaded.
#
# usage: start.sh [seed]
#
# A2_BUILD is the directory with the images, ../../build by default.  A2_SHA256 is their sha256.  See
# ../ran.sh.
#
# Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

set -e

here=$(cd "$(dirname "$0")" && pwd)
build=${A2_BUILD:-$here/../../build}
out="$build/sim/start"
mkdir -p "$out"
"$here/../ran.sh" "$build"/apple2_dm_image[1-8].bin || exit 1
cc -O2 -w "$here/start.c" "$here/onerom.c" "$here/sim.c" -lm -o "$out/start"
loaded=$(awk '$3 == ".serve_first" {print $2}' "$build/ii/labels.txt")
# What is loaded with 48 KB of RAM, from ld65's list of segments
segments=$(awk 'NF == 5 && $1 ~ /^(S0_TEXT|S0_CODE|SU_CODE|S[2-8]_(CODE|DATA)|AP_CODE)$/ && length($2) == 6 && !seen[$1]++ {print $2, $3}' "$build/ii/map.txt")
for part in 1 2 3; do
    nice -n 19 "$out/start" "$build" "$build/ii/dm_ram.bin" $loaded "${1:-1}" $part $segments > "$out/$part.txt" 2>&1 &
done
wait
cat "$out"/[123].txt
[ "$(cat "$out"/[123].txt | grep -c ' right, 0 wrong')" = 3 ]
