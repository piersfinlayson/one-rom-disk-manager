#!/bin/sh
# run.sh — runs the PET disk manager's test image in MAME with a fake One ROM.
#
# usage: run.sh <rom-path> <run>...
#
# <rom-path> is the directory stage_roms.py makes, with image 1 in the kernal's place for
# PET_SOCKET f000.  A run is session, drive, screens, slots, ram, reboot or debug.  With a 2040
# or a 4040 it can be unit, bad or format, which count how often a head is driven against its stop,
# or speed, which is the time for each step between sectors.
#
# PET_MACHINE is MAME's machine, pet2001n32 by default.
# PET_RAM is its RAM, for example 32K, if it can have more than one size.
# PET_SOCKET is f000, 9000, the default, or a000.
# PET_SLOTS is what is in One ROM's flash slots, "1 2 3 4" by default.  A number is that
# image, w and a number that image from another version, o another ROM of the same type and
# x a ROM of another type.
# PET_LINK and PET_LINK_DISKS are for link, which run_client.py runs.  See pet_test.lua.
# PET_VIDEO=soft makes screens take a picture of each screen too.
# PET_KERNAL is the machine's own kernal, for reboot with PET_SOCKET f000.
# PET_DRIVE is c2040 or c4040, the default, for those runs, or c2031 for bad and speed.  The
# other runs have a 2031.
# PET_STEPS is the first and last step speed tries, "1 20" by default.
# PET_LIMIT is the seconds of real time before a run is stopped, 100 by default.
# MAME is the MAME program to run, mame by default.
#
# Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

set -e

here=$(cd "$(dirname "$0")" && pwd)
build="$here/../build"
[ $# -ge 2 ] || { echo "usage: $0 <rom-path> <run>..." >&2; exit 1; }
[ -d "$1" ] || { echo "$1: not a directory" >&2; exit 1; }
roms=$(cd "$1" && pwd)
shift
: "${MAME:=mame}"
: "${PET_MACHINE:=pet2001n32}"
: "${PET_SOCKET:=9000}"
: "${PET_RAM:=}"
: "${PET_VIDEO:=none}"
export PET_VIDEO
: "${PET_LIMIT:=100}"
: "${PET_DRIVE:=c4040}"
: "${PET_STEPS:=1 20}"
export PET_STEPS
: "${PET_LINK:=}"
export PET_LINK
units=$PET_DRIVE
: "${PET_SLOTS:=1 2 3 4}"

work="$build/mame/$PET_MACHINE-$PET_SOCKET"
mkdir -p "$work"
work=$(cd "$work" && pwd)
export PET_ONE_ROM="$here/../../cbm-8bit/test/one_rom.lua" PET_CLIENT="$here/../../cbm-8bit/test/client.lua"
export PET_IMAGE1="$build/pet_dm_${PET_SOCKET}_image1.bin" PET_IMAGE2="$build/pet_dm_${PET_SOCKET}_image2.bin"
export PET_LABELS="$build/$PET_SOCKET/labels.txt" PET_WORK="$work"
export PET_CONFIG="$here/../dm_config.s"
export PET_IMAGE3="$build/pet_dm_${PET_SOCKET}_image3.bin" PET_IMAGE4="$build/pet_dm_${PET_SOCKET}_image4.bin" PET_SLOTS
for file in "$PET_IMAGE1" "$PET_IMAGE2" "$PET_IMAGE3" "$PET_IMAGE4"; do
    [ -f "$file" ] || { echo "$file not found — use make to build it" >&2; exit 1; }
done

pid=
stop() { [ -z "$pid" ] || kill -9 "$pid" 2>/dev/null || true; }
trap stop EXIT
trap 'stop; exit 1' INT TERM HUP

result=0
for PET_RUN in "$@"; do
    export PET_RUN
    log="$work/$PET_RUN.log"
    PET_DISK=
    set -- -ieee8 ""
    if [ "$PET_RUN" = drive ] || [ "$PET_RUN" = debug ] || [ "$PET_RUN" = screens ]; then
        PET_DISK="$work/drive.d64"
        python3 -B "$here/make_d64.py" "$PET_DISK"
        cp "$PET_DISK" "$work/drive-in.d64"
        set -- -ieee8 c2031 -flop1 "$work/drive-in.d64"
    fi
    PET_DRIVE=c2031 PET_DISK2=
    case "$PET_RUN" in modules | unit | bad | format | speed | once | other | lost | half | wrong | link)
        PET_DRIVE=$units
        kind=d64 dos=
        [ "$units" != c2040 ] || { kind=d67; dos=--dos1; }
        PET_DISK="$work/drive.$kind" PET_DISK2="$work/drive2.$kind"
        python3 -B "$here/make_d64.py" $dos "$PET_DISK"
        python3 -B "$here/make_d64.py" $dos --seed 2 "$PET_DISK2"
        python3 -B "$here/make_d64.py" $dos --bad 5,0 --bad 5,3 --bad 5,4 --bad 6,20 "$work/bad.g64"
        cp "$PET_DISK" "$work/drive-in.$kind"
        cp "$PET_DISK2" "$work/drive2-in.$kind"
        if [ -n "$PET_LINK" ]; then             # its disks are written, and MAME can stop when it saves a D64
            kind=mfi
            python3 -B "$here/make_d64.py" $dos "$work/drive-in.mfi"
            python3 -B "$here/make_d64.py" $dos --seed 2 "$work/drive2-in.mfi"
            for n in 1 2; do
                python3 -B "$here/make_d64.py" $dos --seed $n --bad 5,3 "$PET_LINK/bad$n.mfi"
            done
        fi
        set -- -ieee8 "$PET_DRIVE" -flop1 "$work/drive-in.$kind"
        [ "$units" = c2031 ] || set -- "$@" -flop2 "$work/drive2-in.$kind"
        ;;
    esac
    export PET_DRIVE PET_DISK PET_DISK2
    [ -z "$PET_RAM" ] || set -- "$@" -ramsize "$PET_RAM"
    SDL_VIDEODRIVER=dummy TEST_LUA="$here/pet_test.lua" PET_SOCKET="0x$PET_SOCKET" nice -n 19 "$MAME" "$PET_MACHINE" "$@" -rompath "$roms" \
        -video "$PET_VIDEO" -window -nomaximize -sound none -skip_gameinfo -nothrottle -seconds_to_run 100000 \
        -cfg_directory "$work/cfg" -nvram_directory "$work/nvram" -snapshot_directory "$work" \
        -autoboot_script "$here/../../test/boot.lua" > "$log" 2>&1 &
    pid=$!
    waited=0
    while kill -0 "$pid" 2>/dev/null; do
        [ "$waited" -lt "$PET_LIMIT" ] || { echo "stopped after $PET_LIMIT s" >> "$log"; stop; break; }
        sleep 1
        waited=$((waited + 1))
    done
    wait "$pid" 2>/dev/null || true
    pid=
    sed -n '/^START/,$p' "$log" | grep -v '^Average speed' || true
    grep -q '^PASS' "$log" || { echo "FAIL the whole log is $log"; result=1; }
done
exit $result
