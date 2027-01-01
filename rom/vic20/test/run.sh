#!/bin/sh
# run.sh — runs the VIC-20 disk manager in MAME.  See
# ../../cbm-8bit/test/dm_run.sh.
#
# usage: run.sh <rom-dir>
#
# CBM_TARGET is pal, the default, or ntsc.
# CBM_EXP is the expansion: 3k, the default, 8k, 16k or none.
#
# Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

set -e

here=$(cd "$(dirname "$0")" && pwd)
: "${CBM_TARGET:=pal}"
: "${CBM_EXP:=3k}"

[ $# -eq 1 ] || { echo "usage: $0 <rom-dir>" >&2; exit 1; }

case "$CBM_TARGET" in
pal)  machine=vic20p ;;
ntsc) machine=vic20 ;;
*) echo "CBM_TARGET must be pal or ntsc" >&2; exit 1 ;;
esac

case "$CBM_EXP" in
3k|8k|16k|none) ;;
*) echo "CBM_EXP must be 3k, 8k, 16k or none" >&2; exit 1 ;;
esac

exec "$here/../../cbm-8bit/test/dm_run.sh" "$machine-$CBM_EXP" \
     "$here/../build/vic20_dm_image1.bin" "$here/../build" "$1"
