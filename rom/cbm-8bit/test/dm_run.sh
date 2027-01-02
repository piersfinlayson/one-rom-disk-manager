#!/bin/sh
# dm_run.sh — runs a disk manager ROM on an emulated C64 or VIC-20 with Commodore
# drives and a fake One ROM.  Each ROM's test/run.sh calls it.
#
# usage: dm_run.sh <arm> <image> <build-dir> <rom-dir>
#
# Image 2 is <image> with image2 in place of image1, except for the combined image, which
# contains its own.
#
# <arm> is one of the cases below.  <rom-dir> holds the ROM files under their
# MAME names.  A run on anything but the real files proves nothing, so there is
# no default.
#
# CBM_RUNS is the runs.  The default is session, drives, sectors, hung, format, order, faults,
# suspend and image2.  patterns, head, bus, errors, power and commands are switched off in
# dm_test.lua, and fail.
#
#   session     The session, frames, bad frames, a request that is too long,
#               retransmission, a full pipe, and One ROM not responding and restarting
#   drives      LIST_DRIVES, IDENTIFY, DRIVE_COMMAND and COPY_TRACK with two drives, and a
#               drive that stops answering
#   sectors     READ, WRITE, and requests that aren't allowed
#   hung        Four drives, one of which stops answering.  hung.3 has three modules that use the
#               bus until their time has run out, and hung.helper the drive code
#   patterns    The test patterns, a drive that was switched off and on, and a C64's border
#   format      FORMAT_TRACK, and tracks 36 to 40
#   head        How often a 1541's head is driven against its stop
#   bus         Wrong bits on the serial bus, both ways
#   order       The order a request's sectors are done in
#   errors      What a request that can't work ends with, and that it doesn't reset the drive
#   power       The drive switched off and on during a request
#   commands    One wrong bit in the commands that send and start the drive helper
#   faults      The drive's errors, PROGRESS during a full format, and a drive that leaves
#               the bus
#   suspend     Suspend mode, resuming, and rebooting into the disk manager and into the
#               machine's own ROM, which it requires
#   image2      Finding image 2, and one that is missing, damaged or from another
#               build
#   sides       A two-sided disk in a 1571
#   display     The C64's screens while a drive is used
#   states      The C64's screens without One ROM, and when it stops answering
#   switch      A VIC-20's image 2 in a slot: a lost SWITCH_SLOT, and resets
#   cartridge   A C64 with an 8 KB cartridge at $8000, and two drives.  cartridge.16 has 16 KB,
#               which is in the BASIC ROM's place too, so the combined image can't find One ROM
#   modules     The requests for modules, without a module
#   unfinished  The computer stops while it sends a command, and starts again
#   reply_reset The computer is reset while the ROM sends a response
#   dead        A drive that stops at 24 places in a READ and a WRITE.  dead.helper has the drive code
#   space       Space pressed during a READ.  space.helper has the drive code
#   room        MAX_DATA as a module is loaded and removed.  room.3F, room.24 and room.40 set
#               the module's first page in a VIC-20's expansion RAM
#   set         WRITE_SET and READ_SET without a module
#   helper      Reads a disk with the drive code in rom/modules/helper.  helper.whole reads all of it
#   helper_stops  The head's steps against its stop, with the drive code
#   helper_1581.<part>  A 1581 with its drive code: bad sectors, a changed disk, a protected
#               disk, power, the computer's reset, and a drive with another rom
#   helper_dos  The drive's own DOS and the drive code, in turn
#   helper_write  Writes a disk with the drive code.  helper_g64 has it as a G64
#   helper_write2  Single writes, a write-protected disk, and a changed disk
#   helper_set  WRITE_SET and READ_SET with the drive code
#   dos_write   Writes a disk with the drive's own DOS.  dos_g64 has it as a G64
#   screens     Saves the C64's screens as pictures, with a drive's activity on them
#   screen      Prints the screen
#   speed.read  The time to read a disk.  speed.read.3 sets the step between sectors, for a
#               ROM that reads one in each request.
#   speed.write The time to write a disk
#               speed.read.short and speed.write.short do tracks 1, 18 and 35
#
# CBM_DRIVE is the drive, from 1540, 1541, 1541ii, 1570, 1571 and 1581.
# CBM_PLACE=basic has image 2 in the BASIC ROM's place, and not in a slot.
# CBM_SNAP=1 saves the snapshots the screen run takes.
# CBM_STOPS is the cases of dead, for example "READ 1.11,WRITE 0.39", with the seconds into the request.
# CBM_SEED is the seed for the random data, 1 by default.
# CBM_SECONDS is the emulated seconds before MAME stops, 20000 by default.
# MAME is the MAME program to run, mame by default.
#
# Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

set -e

CBM_TEST=$(cd "$(dirname "$0")" && pwd)
export CBM_TEST
: "${MAME:=mame}"
: "${CBM_DRIVE:=1541}"
: "${CBM_RUNS:=session drives sectors hung format order faults suspend image2}"

[ $# -eq 4 ] || { echo "usage: $0 <arm> <image> <build-dir> <rom-dir>" >&2; exit 1; }
arm=$1
image=$2
CBM_IMAGE2=${image%image1.bin}image2.bin
[ "$arm" != c64-combined ] || CBM_IMAGE2=
for file in "$image" "$CBM_IMAGE2"; do
    [ -z "$file" ] || [ -f "$file" ] || { echo "$file not found — use make to build it" >&2; exit 1; }
done
CBM_IMAGE=$image
if [ ! -d "$4" ]; then
    echo "$4: not a directory" >&2
    case "$4" in
    "~"*) echo "a leading ~ is not expanded here — use \$HOME or a full path" >&2 ;;
    esac
    exit 1
fi
rom_dir=$(cd "$4" && pwd)
command -v "$MAME" >/dev/null || { echo "$MAME is not installed" >&2; exit 1; }

work="$3/test-$arm"
stage="$work/stage"
rm -rf "$work"
mkdir -p "$stage" "$work/roms"
work=$(cd "$work" && pwd)

need() {
    name=${3:-$1}
    [ -f "$rom_dir/$1" ] || { echo "$rom_dir is missing: $1" >&2; exit 1; }
    sum=$(shasum "$rom_dir/$1" | cut -d ' ' -f 1)
    [ "$sum" = "$2" ] || { echo "$rom_dir/$1 is not the file MAME lists" >&2; exit 1; }
    cp "$rom_dir/$1" "$stage/$name"
}

# stock <file> <sha1> — adds one of the machine's own ROMs to CBM_STOCK, which the
# suspend run reboots into.
stock() {
    [ -f "$rom_dir/$1" ] || { echo "$rom_dir is missing: $1" >&2; exit 1; }
    sum=$(shasum "$rom_dir/$1" | cut -d ' ' -f 1)
    [ "$sum" = "$2" ] || { echo "$rom_dir/$1 is not the file MAME lists" >&2; exit 1; }
    cat "$rom_dir/$1" >> "$work/stock.bin"
}
suspends() { case " $CBM_RUNS " in *" suspend "*) ;; *) return 1 ;; esac; }

exp=
CBM_EXP=
CBM_ROM_BASE=0xE000
case "$arm" in
c64-image1|c64p-image1)
    CBM_TARGET=${arm%-*} ; socket=901227-03.u4
    need 901226-01.u3 79015323128650c742a3694c9429aa91f355905e
    ;;
c64-combined)
    # The C64C has one 16KB ROM for both.  Its PLA is the C64's under another
    # part number.
    CBM_TARGET=c64c ; socket=251913-01.u4 ; CBM_ROM_BASE=0xA000
    ;;
vic20-*|vic20p-*)
    CBM_TARGET=${arm%-*}
    [ "$CBM_TARGET" = vic20 ] && socket=901486-06.ue12 || socket=901486-07.ue12
    CBM_EXP=${arm#*-}
    [ "$CBM_EXP" = none ] || exp="-exp $CBM_EXP"
    need 901486-01.ue11 587d1e90950675ab6b12d91248a3f0d640d02e8d
    need 901460-03.ud7 4fd85ab6647ee2ac7ba40f729323f2472d35b9b4
    ;;
*) echo "$arm: not an arm dm_run.sh has" >&2; exit 1 ;;
esac
if suspends; then
    [ "$arm" != c64-combined ] || stock 901226-01.u3 79015323128650c742a3694c9429aa91f355905e
    case "$arm" in
    c64-combined|c64*-image1) stock 901227-03.u4 1d503e56df85a62fee696e7618dc5b4e781df1bb ;;
    vic20-*)  stock 901486-06.ue12 06de7ec017a5e78bd6746d89c2ecebb646efeb19 ;;
    vic20p-*) stock 901486-07.ue12 ce0137ed69f003a299f43538fa9eee27898e621e ;;
    esac
fi
CBM_STOCK="$work/stock.bin"
case "$CBM_TARGET" in
c64*)
    need 901225-01.u5 adc7c31e18c7c7413d54802ef2f4193da14711aa
    if [ "$CBM_TARGET" = c64c ]; then
        need 906114-01.u17 efb315f560b6f72444b8f0b2ca4b0ccbcd144a1b 252715-01.u8
    else
        need 906114-01.u17 efb315f560b6f72444b8f0b2ca4b0ccbcd144a1b
    fi
    ;;
esac
case "$CBM_DRIVE" in
1540)
    drive=c1540
    need 325302-01.uab4 8e0547430135ba462525c224e76356bd3d430f11
    need 325303-01.uab5 56dfe79b26f50af4e83fd9604857756d196516b9
    ;;
1541)
    drive=c1541,bios=r5
    need 325302-01.uab4 8e0547430135ba462525c224e76356bd3d430f11
    need "901229-05 ae.uab5" f5d60777440829e46dc91285e662ba072acd2d8b
    ;;
1541ii)
    drive=c1541ii
    need 355640-01.u4 ab16f56989b27d89babe5f89c5a8cb3da71a82f0
    need 251968-03.u4 d3b78c3dbac55f5199f33f3fe0036439811f7fb3
    ;;
1570)
    drive=c1570
    need 315090-01.u2 5fc06dc82ff6840f183bd43a4d9b8a16956b2f56
    ;;
1571)
    drive=c1571,bios=r5
    need 310654-05.u2 f1be619c106641a685f6609e4d43d6fc9eac1e70
    ;;
1581)
    drive=c1581,bios=r2
    need 318045-02.u2 01228eae6f066bd9b7b2b6a7fa3f667e41dad393
    ;;
*) echo "CBM_DRIVE must be 1540, 1541, 1541ii, 1570, 1571 or 1581" >&2; exit 1 ;;
esac
cp "$image" "$stage/$socket"
(cd "$stage" && zip -q "$work/roms/$CBM_TARGET.zip" ./*)

# run_client.py starts MAME itself, with these.
if [ "$CBM_RUNS" = stage ]; then
    echo "$CBM_TARGET $CBM_ROM_BASE $drive $CBM_EXP"
    exit 0
fi

if [ "$CBM_PLACE" = basic ]; then
    case "$arm" in vic20*) CBM_IMAGE2=${CBM_IMAGE2%.bin}_x1.bin ;; esac
fi
case "$CBM_TARGET" in
c64*) CBM_CONFIG="$CBM_TEST/../../c64/dm_config.s" ;;
*)    CBM_CONFIG="$CBM_TEST/../../vic20/dm_config.s" ;;
esac
case "$arm" in
c64-combined) CBM_LABELS="$3/combined/labels.txt" ;;
c64*) CBM_LABELS="$3/image1/labels.txt" ;;
*) CBM_LABELS="$work/labels.txt" ; cat "$3/labels.txt" "$3"/labels_screens_E800.txt > "$CBM_LABELS" ;;
esac
CBM_CHARS="$stage/901225-01.u5"
export CBM_LABELS CBM_CHARS
export CBM_TARGET CBM_EXP CBM_ROM_BASE CBM_CONFIG CBM_DRIVE CBM_STOCK CBM_IMAGE CBM_IMAGE2

# The modules the runs load, with the addresses in this ROM
modules="$CBM_TEST/../../modules"
case "$CBM_TARGET" in c64*) system=c64 page=0x74 ;; *) system=vic20 page=0x24 ;; esac
for name in $CBM_RUNS; do
    case "$name" in
    room.*)
        python3 -B "$modules/test/example.py" "$CBM_LABELS" "$3/dm_build.inc" "${name#room.}" "$work/$name.module"
        ;;
    hung.3)
        build=${CBM_LABELS%/*}/dm_build.inc ; [ -f "$build" ] || build="$3/dm_build.inc"
        [ $system = c64 ] && pages="74 75 76" || pages="24 25 26"
        python3 -B "$CBM_TEST/waits.py" $system "$CBM_LABELS" "$build" "$work/$name.module" $pages
        ;;
    helper*|slot|hung.helper|space.helper|dead.helper)
        mkdir -p "$work/$name-helper"
        if [ "$CBM_DRIVE" = 1581 ]; then
            [ $system = c64 ] && page=0x95 || page=0x35
            (cd "$modules" && python3 -B helper1581/build.py build/helper1581 \
                && python3 -B module.py helper1581/helper1581.s . "$work/$name-helper") > "$work/$name-helper.log"
            python3 -B "$modules/helper1581/test/module_json.py" "$work/$name-helper/$system.bin" $system \
                    "$CBM_LABELS" $page "$work/$name-helper/module.json"
        else
            python3 -B "$modules/helper/build.py" "$work/$name-helper" $system $page "$CBM_LABELS" > "$work/$name-helper.log"
        fi
        python3 -B "$modules/helper/test/load_file.py" "$work/$name-helper/module.json" 2 "$work/$name.module" > /dev/null
        ;;
    esac
done

for name in $CBM_RUNS; do
    case "$name" in
    session|image2|states|switch) set -- -iec8 "" -iec9 "" ;;
    drives)         set -- -iec8 "$drive" -iec9 "$drive" ;;
    hung|hung.*)    set -- -iec8 "$drive" -iec9 "$drive" -iec10 "$drive" -iec11 "$drive" ;;
    cartridge|cartridge.16)
        # The cartridge's bytes are all Z.
        size=8192 ; [ "$name" = cartridge ] || size=16384
        head -c $size /dev/zero | tr '\0' Z > "$work/$name.80"
        set -- -iec8 "$drive" -iec9 "$drive" -cart "$work/$name.80"
        ;;
    *)              set -- -iec8 "$drive" -iec9 "" ;;
    esac
    (
        # speed.<read or write>.<step between single sector requests>, and cartridge.<KB>
        IFS=. read -r CBM_RUN CBM_OP CBM_STEP <<END
$name
END
        CBM_DISKS="$work/disks-$name"
        DM_MODULE="$work/$name.module"
        export CBM_RUN CBM_OP CBM_STEP CBM_DISKS DM_MODULE
        mkdir -p "$CBM_DISKS"
        # In a window MAME stops on its ROM checksum warning, and
        # -seconds_to_run under 300 skips that.
        video="-video none -seconds_to_run ${CBM_SECONDS:-20000}"
        [ -z "$CBM_SNAP" ] || video="-video soft -window -nomaximize -seconds_to_run 290"
        # On macOS SDL moves the desktop to a new Space even under -video none.
        # The dummy driver prevents that.
        SDL_VIDEODRIVER=dummy TEST_LUA="$CBM_TEST/dm_test.lua" \
        "$MAME" "$CBM_TARGET" $exp "$@" -rompath "$work/roms" \
             $video -sound none -skip_gameinfo -nothrottle \
             -cfg_directory "$work/cfg-$name" -nvram_directory "$work/nvram-$name" \
             -snapshot_directory "$work" -snapname "$name-%i" \
             -autoboot_script "$CBM_TEST/../../test/boot.lua" > "$work/$name.log" 2>&1
    ) &
done
wait

result=0
for name in $CBM_RUNS; do
    log="$work/$name.log"
    sed -n '/^START/,$p' "$log" | grep -v '^Average speed' || true
    grep -q '^PASS' "$log" || { echo "FAIL the whole log is $log" >&2; result=1; }
done
[ $result = 0 ] && echo "PASS" || echo "FAIL"
exit $result
