#!/bin/bash
# w5.sh: the fault tests of a new build on the four computers, side by side.  Results in out/w5*
cd "$(dirname "$0")" || exit 1; rm -f out/w5.done out/w5[acd].*; n="nice python3 -B"
for m in vic20p vic20n c64p c64n; do $n wfaults.py $m change bad wp single lost again id neighbour order > out/w5c.$m 2>&1 & $n wdisk.py $m > out/w5d.$m 2>&1 & done; wait
for m in vic20p vic20n c64p c64n; do $n wfaults.py $m reset bit > out/w5a.$m 2>&1 & $n wfaults.py $m stop > out/w5s.$m 2>&1 & done; wait; touch out/w5.done
