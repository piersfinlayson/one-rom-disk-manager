#!/bin/sh
# link.sh — in place of MAME for run.sh's run link, so or-dm uses the simulated machine.
#
# usage: MAME=<this> ../run_client.py ...
#
# run.sh calls it with MAME's arguments.  It uses the machine and -rompath.  A2_LINK, A2_DISK1, A2_DISK2 and
# A2_BLANK are run_client.py's.  A disk's image is written as it ends, with 0xEE in any sector that can't be read.
#
# Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

set -e

here=$(cd "$(dirname "$0")" && pwd)
machine=$1
while [ $# -gt 0 ]; do
    [ "$1" != -rompath ] || roms=$2
    shift
done
case $machine$A2_RAM in
apple2p32K) machine=apple2-32 ;;
apple2p16K) machine=apple2-16 ;;
apple2p*)   machine=apple2 ;;
apple2ee)   machine=apple2e ;;
apple2c*)   machine=apple2c ;;
esac
work=$(dirname "$roms")
cc -O2 -w "$here/requests.c" "$here/onerom.c" "$here/sim.c" -lm -o "$work/sim-link"
P6="$roms/d2fdc/341-0028-a.rom"
export P6
exec nice -n 19 "$work/sim-link" "$work" "$roms/a2diskiing/341-0027-a.p5" 20 1 "" $machine "$A2_LINK" "$A2_DISK1" "$A2_DISK2"
