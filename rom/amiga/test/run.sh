#!/bin/sh
# run.sh — runs the built Disk Manager ROM on an emulated Amiga 600 with a disk
# on its IDE port, against a fake RBCP device whose pipes are joined to a client
# written in Lua.
#
# usage: run.sh <rom-dir>
#
# <rom-dir> has the Amiga ROM files with the file names MAME uses.  MAME doesn't
# start an a600 without the keyboard MCU's ROM, which has to be the real one.
#
# RBCP_TARGET=256 (the default) runs the 27C200 build, 512 the 27C400 build.
# RBCP_HD1=1 adds HD1.
# RBCP_FLOPPY=1 (the default) fits DF1 and DF2 and runs the floppy checks.
# RBCP_FLOPPY=0 leaves DF0 with no disk and the other drives out.
# RBCP_SUSPEND=0 leaves out the suspend mode checks.
# RBCP_HD0_KB and RBCP_HD1_KB are the disks' sizes, each a multiple of 256.
# RBCP_SEED is the seed for the random data.
# RBCP_SECONDS is the emulated seconds before the run stops.
# MAME is the MAME program to run, mame by default.
#
# Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

set -e

here=$(dirname "$0")
build="$here/../build"
roms="$build/mame-roms"
stage="$build/mame-stage"
disks="$build/disks"
lua="$here/rbcp_dev_disk.lua"

: "${MAME:=mame}"
: "${RBCP_TARGET:=256}"
: "${RBCP_HD1:=0}"
: "${RBCP_FLOPPY:=1}"
: "${RBCP_SUSPEND:=1}"
: "${RBCP_HD0_KB:=2048}"
: "${RBCP_HD1_KB:=1024}"

if [ $# -ne 1 ]; then
    echo "usage: $0 <rom-dir>" >&2
    exit 1
fi
rom_dir=$1
if [ ! -d "$rom_dir" ]; then
    echo "$rom_dir: not a directory" >&2
    case "$rom_dir" in
    "~"*) echo "a leading ~ is not expanded here — use \$HOME or a full path" >&2 ;;
    esac
    exit 1
fi

machine=a600
bios=kick204
socket=390979-01.u6                     # 512 KB
kbd=6570-036                            # the keyboard MCU, a real dump

case "$RBCP_TARGET" in
256) bytes=262144 ;;
512) bytes=524288 ;;
*)
    echo "RBCP_TARGET must be 256 or 512" >&2
    exit 1
    ;;
esac

image="$build/amiga_dm.bin"
[ -f "$image" ] || { echo "$image not found — use make to build it" >&2; exit 1; }

# Both sizes have the same file name, so this checks the file's length.
size=$(wc -c < "$image" | tr -d ' ')
if [ "$size" != "$bytes" ]; then
    echo "$image is $size bytes and a $RBCP_TARGET KB build is $bytes" >&2
    echo "use: make ROM_KB=$RBCP_TARGET" >&2
    exit 1
fi

command -v "$MAME" >/dev/null || { echo "$MAME is not installed" >&2; exit 1; }
[ -f "$lua" ] || { echo "no $lua" >&2; exit 1; }

if [ ! -f "$rom_dir/$kbd" ]; then
    echo "$rom_dir is missing: $kbd" >&2
    echo "that is the Amiga keyboard MCU, and no a600 starts without it" >&2
    echo "it comes with a MAME ROM set for the Amiga 500" >&2
    exit 1
fi

rm -rf "$stage" "$disks"
mkdir -p "$stage" "$roms" "$disks"
cp "$rom_dir/$kbd" "$stage/$kbd"

# The A600 socket holds 512 KB.  A 256 KB build goes in twice, so it appears
# at both $F80000 and $FC0000.
if [ "$RBCP_TARGET" = 256 ]; then
    cat "$image" "$image" > "$stage/$socket"
else
    cp "$image" "$stage/$socket"
fi

rm -f "$roms/$machine.zip"
(cd "$stage" && zip -q "../mame-roms/$machine.zip" ./*)

# A disk is random sectors from dd.  MAME writes to the .hd copy, and the
# .img stays as it was made, for the test to check reads against.  MAME sets
# a raw image to 16 heads and 32 sectors a track, so a disk is a whole number of
# 256 KB cylinders.
make_disk() {
    kb=$1
    name=$2
    if [ $((kb % 256)) -ne 0 ] || [ "$kb" -lt 256 ]; then
        echo "a disk is a whole number of 256 KB cylinders, not $kb KB" >&2
        exit 1
    fi
    dd if=/dev/urandom of="$disks/$name.img" bs=1024 count="$kb" status=none
    cp "$disks/$name.img" "$disks/$name.hd"
}

make_disk "$RBCP_HD0_KB" hd0
export RBCP_DISK0="$disks/hd0.img" RBCP_EXPECT0="$disks/hd0.expect"
attach="-ata:0 hdd -hard1 $disks/hd0.hd"
if [ "$RBCP_HD1" = 1 ]; then
    make_disk "$RBCP_HD1_KB" hd1
    export RBCP_DISK1="$disks/hd1.img" RBCP_EXPECT1="$disks/hd1.expect"
    attach="$attach -ata:1 hdd -hard2 $disks/hd1.hd"
fi
export RBCP_SUSPEND

# The floppies.  DF0 has a random ADF, which MAME writes back to when the test
# removes it, and which the test checks then.  DF1 has a random ADF MAME
# can't write to, which it reports as write-protected.  DF2 is a drive with no
# disk and DF3 isn't fitted.  The test changes DF0 to alt.adf, then to a
# disk MAME creates unformatted at blank.adf, and puts df2.adf in DF2.
adf_kb=880
export RBCP_FLOPPY
if [ "$RBCP_FLOPPY" = 1 ]; then
    for name in df0 df1 df2 alt; do
        dd if=/dev/urandom of="$disks/$name.adf" bs=1024 count=$adf_kb status=none
    done
    cp "$disks/df1.adf" "$disks/df1.ref"
    chmod 444 "$disks/df1.adf"
    export RBCP_ADF0="$disks/df0.adf" RBCP_ADF1="$disks/df1.adf" RBCP_ADF2="$disks/df2.adf" \
           RBCP_ADF_ALT="$disks/alt.adf" RBCP_ADF_BLANK="$disks/blank.adf"
    attach="$attach -fdc:1 35dd -fdc:2 35dd -flop1 $disks/df0.adf -flop2 $disks/df1.adf"
fi

# -video none can't save a snapshot.  In a window MAME stops at its warning
# about the ROM's checksum and waits for a key.  A -seconds_to_run under 300
# skips that warning, so a run with a snapshot has to finish within it.
#
# The Lua script ends the run.  -seconds_to_run is for when it doesn't.
if [ -n "$RBCP_SNAP" ]; then
    video="-video soft -window -nomaximize -seconds_to_run 290"
else
    video="-video none -seconds_to_run 3600"
fi

# On macOS SDL moves the desktop to a new Space even with -video none.
# SDL_VIDEODRIVER=dummy prevents that, and snapshots still work.
#
# MAME reports a wrong checksum in every run, because the Disk Manager ROM is in
# the Kickstart's place.
log="$build/run.log"
SDL_VIDEODRIVER=dummy TEST_LUA="$lua" \
"$MAME" "$machine" -bios "$bios" -rompath "$roms" $attach \
     $video -sound none -skip_gameinfo \
     -nothrottle -cfg_directory "$build/mame-cfg" -nvram_directory "$build/mame-nvram" \
     -snapshot_directory "$build" \
     -autoboot_script "$here/../../test/boot.lua" > "$log" 2>&1 || true
grep -v "^\[dev\] ENTER_CMD_RESP" "$log" | grep "^\[\|^RESULT\|^FAIL" || true

# Every sector MAME wrote must be the one the test sent, and every other
# sector as dd made it.
result=0
grep -q "^RESULT PASS" "$log" || result=1
for name in hd0 hd1; do
    [ -f "$disks/$name.hd" ] || continue
    if [ ! -f "$disks/$name.expect" ]; then
        echo "[sh]  FAIL the test wrote no $name.expect"
        result=1
    elif cmp -s "$disks/$name.expect" "$disks/$name.hd"; then
        echo "[sh]  the $name disk holds what the test wrote"
    else
        echo "[sh]  FAIL the $name disk differs from what the test wrote"
        cmp "$disks/$name.expect" "$disks/$name.hd" | head -1
        result=1
    fi
done
if [ "$RBCP_FLOPPY" = 1 ]; then
    if cmp -s "$disks/df1.ref" "$disks/df1.adf"; then
        echo "[sh]  the write-protected DF1 ADF is as it was made"
    else
        echo "[sh]  FAIL the write-protected DF1 ADF has changed"
        result=1
    fi
fi
[ $result = 0 ] && echo "PASS" || echo "FAIL — the whole log is $log"
exit $result
