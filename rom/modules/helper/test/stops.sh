#!/bin/bash
# stops.sh: the stops, and a wrong bit in a load, on the four computers, one after the other with 4 processes each.  Results in out/stops.*
cd "$(dirname "$0")" || exit 1; rm -f out/stops.*
nice python3 -B holds.py > out/stops.holds 2>&1
for m in ${*:-vic20p vic20n c64p c64n}; do { nice python3 -B stops.py stops $m 4; nice python3 -B stops.py unfinished $m 4; nice python3 -B stops.py load $m 4 400; nice python3 -B stops.py clk $m 4 400; } > out/stops.$m 2>&1; done; touch out/stops.done
