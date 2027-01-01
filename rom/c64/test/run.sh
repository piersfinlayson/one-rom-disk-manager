#!/bin/sh
# run.sh — runs the C64 disk manager in MAME.  See
# ../../cbm-8bit/test/dm_run.sh.
#
# usage: run.sh <rom-dir>
#
# CBM_TARGET is image1, the default, image1-pal or combined.
#
# Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

set -e

here=$(cd "$(dirname "$0")" && pwd)
: "${CBM_TARGET:=image1}"

[ $# -eq 1 ] || { echo "usage: $0 <rom-dir>" >&2; exit 1; }

case "$CBM_TARGET" in
image1)         arm=c64-image1 ;;
image1-pal)     arm=c64p-image1 ;;
combined)       arm=c64-combined ;;
*) echo "CBM_TARGET must be image1, image1-pal or combined" >&2; exit 1 ;;
esac

exec "$here/../../cbm-8bit/test/dm_run.sh" "$arm" \
     "$here/../build/c64_dm_${CBM_TARGET%-pal}.bin" "$here/../build" "$1"
