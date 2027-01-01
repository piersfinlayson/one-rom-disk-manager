#!/bin/bash
# build.sh: the simulator, its host for both computers, and the helper with the host's tables, in out/
cd "$(dirname "$0")" || exit 1; R=$PWD/../../../cbm-8bit; mkdir -p out
cc -O2 -shared -fPIC -Wno-everything -o libsim.dylib sim.c || exit 1
cat > out/host.cfg <<'X'
MEMORY { M: start = $0800, size = $0800, type = rw; }
SEGMENTS { CODE: load = M, type = rw; ROMCODE: load = M, type = rw, optional = yes; SLOTCODE: load = M, type = rw, optional = yes; ROMDATA: load = M, type = rw, optional = yes; SLOTDATA: load = M, type = rw, optional = yes; }
X
for m in c64 vic20; do o=out/host.$m; mkdir -p $o
  ca65 -o $o/host.o host.s && ca65 -I $R -I $R/$m -I $R/../$m -o $o/iec.o $R/iec.s && ld65 -C out/host.cfg -Ln $o/labels.txt -o $o/host.bin $o/host.o $o/iec.o || exit 1
  p=0x24; [ $m = c64 ] && p=0x74
  python3 -B ../build.py out/$m $m $p $o/labels.txt || exit 1
done
