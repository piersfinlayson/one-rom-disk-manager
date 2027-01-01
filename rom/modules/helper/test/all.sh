#!/bin/bash
# all.sh <name> [computers]: the fault cases, side by side.  Failures and a count for each.  -v's lines go to out/<name>.<computer>.txt
cd "$(dirname "$0")" || exit 1; n=$1; shift; for m in ${*:-vic20p vic20n c64p c64n}; do nice python3 -B sim.py faults $m -v > out/$n.$m.txt 2>&1 < /dev/null & done; wait
for m in ${*:-vic20p vic20n c64p c64n}; do grep -E '^FAIL|pass$|Error' out/$n.$m.txt; done
