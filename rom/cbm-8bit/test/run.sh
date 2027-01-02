#!/bin/sh
# run.sh — runs the drive code on an emulated C64 or VIC-20 with 1541 drives.
#
# usage: run.sh <rom-dir>
#
# <rom-dir> holds the C64, VIC-20 and 1541 ROM files under their MAME names.  A
# run on anything but the real files proves nothing, so there is no default.
#
# CBM_TARGET is c64, c64p, vic20 or vic20p.  The default is all of them.
# CBM_RUNS is the runs, from empty, bus, read, write, errors, faults and format.  The default is all of them.
# CBM_TIMES=1 measures times and leaves out the checks.
#
# CBM_DRIVE_BIOS is the 1541's ROM revision as MAME names it, r5 by default.
# CBM_SEED is the seed for the random data, 1 by default.
# CBM_SECONDS is the emulated seconds before MAME stops, 20000 by default.
# MAME is the MAME program to run, mame by default.
#
# Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

set -e

here=$(cd "$(dirname "$0")" && pwd)
build="$here/../build"
lua="$here/drive_test.lua"
export CBM_LIB="$here/cbm.lua"
: "${MAME:=mame}"
: "${CBM_DRIVE_BIOS:=r5}"

if [ $# -ne 1 ]; then
    echo "usage: $0 <rom-dir>" >&2
    exit 1
fi
if [ ! -d "$1" ]; then
    echo "$1: not a directory" >&2
    case "$1" in
    "~"*) echo "a leading ~ is not expanded here — use \$HOME or a full path" >&2 ;;
    esac
    exit 1
fi
rom_dir=$(cd "$1" && pwd)

command -v "$MAME" >/dev/null || { echo "$MAME is not installed" >&2; exit 1; }

# MAME's name for each 1541 ROM revision.
case "$CBM_DRIVE_BIOS" in
r1) dos="901229-01.uab5" ;;
r2) dos="901229-02.uab5" ;;
r3) dos="901229-03.uab5" ;;
r5) dos="901229-05 ae.uab5" ;;
r6) dos="901229-06 aa.uab5" ;;
*) echo "CBM_DRIVE_BIOS must be r1, r2, r3, r5 or r6" >&2; exit 1 ;;
esac

# need <file> <sha1> — stops unless <rom-dir> has the real file, then copies it.
need() {
    [ -f "$rom_dir/$1" ] || { echo "$rom_dir is missing: $1" >&2; exit 1; }
    sum=$(shasum "$rom_dir/$1" | cut -d ' ' -f 1)
    [ "$sum" = "$2" ] || { echo "$rom_dir/$1 is not the file MAME lists" >&2; exit 1; }
    cp "$rom_dir/$1" "$stage/$1"
}

# run <name> <machine options> — one MAME run.  <name> is a function in
# drive_test.lua.  A timing run adds the drive speed, the request and the
# interleave for each track length, separated by dots.
run() {
    name=$1
    shift
    IFS=. read -r CBM_RUN CBM_SPEED CBM_OP CBM_STEPS <<END
$name
END
    export CBM_RUN CBM_SPEED CBM_OP CBM_STEPS
    export CBM_DISKS="$work/disks/$name"
    rm -rf "$CBM_DISKS"
    mkdir -p "$CBM_DISKS"
    # On macOS SDL moves the desktop to a new Space even under -video none.
    # The dummy driver prevents that.  MAME reports a wrong checksum for the
    # kernal, which is the image under test.
    SDL_VIDEODRIVER=dummy TEST_LUA="$lua" \
    "$MAME" "$CBM_TARGET" $exp "$@" -rompath "$work/roms" \
         -video none -sound none -skip_gameinfo -nothrottle \
         -seconds_to_run "${CBM_SECONDS:-20000}" \
         -cfg_directory "$work/cfg/$name" -nvram_directory "$work/nvram/$name" \
         -snapshot_directory "$work" \
         -autoboot_script "$here/../../test/boot.lua" > "$work/$name.log" 2>&1
}

# report <name> — prints a run's results.  Fails if a check failed or the run
# didn't finish.
report() {
    log="$work/$1.log"
    sed -n '/^START/,$p' "$log" | grep -v '^Average speed' || true
    grep -q '^PASS' "$log" || { echo "FAIL the whole log is $log" >&2; result=1; }
}

result=0
for CBM_TARGET in ${CBM_TARGET:-c64 c64p vic20 vic20p}; do
    export CBM_TARGET
    case "$CBM_TARGET" in
    c64|c64p) machine=c64 ; socket=901227-03.u4 ; exp= ;;
    vic20)    machine=vic20 ; socket=901486-06.ue12 ; exp="-exp 8k" ;;
    vic20p)   machine=vic20 ; socket=901486-07.ue12 ; exp="-exp 8k" ;;
    *) echo "CBM_TARGET must be c64, c64p, vic20 or vic20p" >&2; exit 1 ;;
    esac
    image="$build/drive_test_$machine.bin"
    [ -f "$image" ] || { echo "$image not found — use make to build it" >&2; exit 1; }

    work="$build/$CBM_TARGET"
    stage="$work/stage"
    export CBM_LABELS="$build/$machine/labels.txt"
    rm -rf "$stage" "$work/roms" "$work/disks"
    mkdir -p "$stage" "$work/roms"
    if [ "$machine" = c64 ]; then
        need 901226-01.u3 79015323128650c742a3694c9429aa91f355905e
        need 901225-01.u5 adc7c31e18c7c7413d54802ef2f4193da14711aa
        need 906114-01.u17 efb315f560b6f72444b8f0b2ca4b0ccbcd144a1b
    else
        need 901486-01.ue11 587d1e90950675ab6b12d91248a3f0d640d02e8d
        need 901460-03.ud7 4fd85ab6647ee2ac7ba40f729323f2472d35b9b4
    fi
    need 325302-01.uab4 8e0547430135ba462525c224e76356bd3d430f11
    case "$CBM_DRIVE_BIOS" in
    r1) need "$dos" 7a1054c6156b51c25410caec0f609efb079d3a77 ;;
    r2) need "$dos" 91321142e226168b1139c30c83896933f317d000 ;;
    r3) need "$dos" 03d17bd745066f1ead801c5183ac1d3af7809744 ;;
    r5) need "$dos" f5d60777440829e46dc91285e662ba072acd2d8b ;;
    r6) need "$dos" c7f94f4f51d6de4cdc21ecbb7e57bb209f0530c0 ;;
    esac
    cp "$image" "$stage/$socket"
    (cd "$stage" && zip -q "$work/roms/$CBM_TARGET.zip" ./*)

    drive="c1541,bios=$CBM_DRIVE_BIOS"
    if [ "$CBM_TIMES" = 1 ]; then
        # The interleaves are the fastest found for each case.
        if [ "$machine" = c64 ]; then
            names="disk.UI+.write.3,3,3,3 disk.UI+.write_buffer.2,3,4,4"
        else
            names="disk.UI+.write.18,17,16,15 disk.UI+.write_buffer.1,2,2,3"
        fi
        names="$names one.UI+ one.UI- disk.UI+.read.6,6,6,6
               disk.UI-.read.17,16,15,15 format_times"
    else
        names=${CBM_RUNS:-empty bus read write errors faults format}
    fi
    for name in $names; do
        case "$name" in
        empty) set -- -iec8 "" -iec9 "" ;;
        bus)   set -- -iec8 "$drive" -iec9 "$drive" ;;
        *)     set -- -iec8 "$drive" -iec9 "" ;;
        esac
        run "$name" "$@" &
    done
    wait
    for name in $names; do report "$name"; done
done
[ $result = 0 ] && echo "PASS" || echo "FAIL"
exit $result
