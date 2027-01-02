#!/bin/sh
# run.sh — runs the Apple II's disk manager in MAME, with a fake One ROM.
#
# usage: run.sh <rom-dir> <disk-ii-dir> [cffa-dir [card35-dir]]
#
# <rom-dir> has the machine's ROM files with the names MAME uses, and <disk-ii-dir> has
# 341-0027-a.p5 and 341-0028-a.rom, the Disk II controller's.  <cffa-dir> has cffa20ee02.bin, the
# CFFA 2.0 card's, for the run hard.  A run on anything but the real files doesn't prove anything, so
# there isn't a default.  <card35-dir> has 341-0438-a.bin, Apple's 3.5" card's, for the runs that end in 35.  With it
# <cffa-dir> can be -.
#
# A2_RUNS is the runs, the functions of runs in a2_test.lua.
#
#   first       The session, both images, IDENTIFY, and reading a disk
#   screens     The three screens, on their own and during a READ
#   write       WRITE, FORMAT_TRACK, COPY_TRACK and the test patterns, with a disk in both drives
#   thirteen    As write, with disks from before DOS 3.3, which have 13 sectors on a track
#               MAME doesn't take their files on apple2c0 and apple2cp
#   hard        A hard disk on a CFFA card in slot 7
#   disk35      3.5" drives on Apple's card in slot 5, or a IIc Plus's own
#   both35      Going from one of them to the other
#   format35    Formatting a disk in one of them
#   suspend35   Starting Apple's own ROM from a 3.5" disk after suspend mode, without a Disk II
#   suspend     Suspend mode, and starting Apple's own ROM after it
#   no_image2, other_image2, damaged_image2, no_one_rom, incompatible
#               The error displayed when it can't start
#
#   link        For run_client.py, which sets A2_LINK, A2_DISK1 and A2_DISK2, and A2_LINK_35 if they are 3.5" disks
#
# A2_VIDEO=1 saves pictures of the screens as build/test/*.png.
#
# A2_MACHINE is the machine: apple2e, the default, apple2ee for an enhanced IIe, apple2p for a II+, apple2ep
#   for a IIe with a keypad, apple2c or apple2c0 for a IIc with a 16KB or a 32KB ROM, or apple2cp for a IIc
#   Plus.  The last four don't require Apple's own system ROM, because One ROM replaces all of it.  So suspend
#   doesn't start it on them, and they have no image 2 to be missing.
# A2_BUILD is the directory with the images, ../build by default.
# A2_LANGUAGE_CARD=1 puts a language card in a II+, and A2_RAM is its RAM, 48K by default, 32K or 16K.
# A2_SHA256 is the images' sha256.  See ran.sh.
# A2_APPLE_ROM is the file of the machine's own ROM, for the IIcs and apple2ep.  One ROM has it in its second slot then,
#   which the machine's 3.5" drives and starting Apple's ROM after suspend mode require.
# A2_SEED is the seed for the random data, 1 by default.
# A2_SECONDS is the emulated seconds before MAME stops, 2000 by default.
# MAME is the MAME program to run, mame by default.
#
# Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

set -e

here=$(cd "$(dirname "$0")" && pwd)
: "${MAME:=mame}"
: "${A2_RUNS:=first}"
: "${A2_MACHINE:=apple2e}"
export A2_MACHINE

[ $# -ge 2 -a $# -le 4 ] || { echo "usage: $0 <rom-dir> <disk-ii-dir> [cffa-dir [card35-dir]]" >&2; exit 1; }
command -v "$MAME" >/dev/null || { echo "$MAME is not installed" >&2; exit 1; }

A2_CBM_TEST=$(cd "$here/../../cbm-8bit/test" && pwd)
build=${A2_BUILD:-$here/../build}
case $A2_MACHINE in
apple2p)
    images="1 2 3 4 5 6 7 8"
    name=apple2_dm_image
    A2_ROM_BASE=0xF800
    A2_MACHINE_NAME="Apple II"
    ;;
apple2ep|apple2c*)
    images=
    name=apple2_dm_combined
    A2_ROM_BASE=0xC000
    A2_MACHINE_NAME="Apple IIc"
    [ $A2_MACHINE != apple2ep ] || A2_MACHINE_NAME="Apple IIe"
    ;;
*)
    images="1 2"
    name=apple2e_dm_image
    A2_ROM_BASE=0xE000
    A2_MACHINE_NAME="Apple IIe"
    ;;
esac
A2_FONT="$build/screens.inc"
export A2_CBM_TEST A2_ROM_BASE A2_MACHINE_NAME A2_FONT
first=$build/$name.bin
[ -z "$images" ] || first=$build/${name}1.bin
[ -f "$first" ] || { echo "$first not found — use make to build it" >&2; exit 1; }

work="$build/test"
mkdir -p "$work/roms/$A2_MACHINE" "$work/roms/a2diskiing" "$work/roms/d2fdc" "$work/roms/own" "$work/roms/a2cffa02" "$work/roms/a2superdrive"
work=$(cd "$work" && pwd)

# need <dir> <set> <file> <sha1> — stops unless <dir> has the real file, then copies it.
need() {
    [ -f "$1/$3" ] || { echo "$1 is missing: $3" >&2; exit 1; }
    sum=$(shasum "$1/$3" | cut -d ' ' -f 1)
    [ "$sum" = "$4" ] || { echo "$1/$3 is not the file MAME lists" >&2; exit 1; }
    cp "$1/$3" "$work/roms/$2/$3"
}
case $A2_MACHINE in
apple2e)
    need "$1" apple2e 342-0135-b.64  523838c19c79f481fa02df56856da1ec3816d16e
    need "$1" apple2e 342-0132-c.e12 12a2e718f5f4acd69b6c33a45a4a940b1440a481
    # Only MAME's text screen uses the character ROM, so any version of it does.
    cp "$1/342-0133-a.chr" "$work/roms/apple2e/"
    ef=342-0134-a.64
    need "$1" own $ef 8895a4b703f2184b673078f411f4089889b61c54
    ;;
apple2ee)
    need "$1" apple2ee 342-0304-a.e10 3aecc56a26134df51e65e17f33ae80c1f1ac93e6
    need "$1" apple2ee 341-0132-d.e12 8e14e85c645187504ec9d162b3ea614a0c421d32
    need "$1" apple2ee 342-0265-a.chr b2b5d87f52693817fc747df087a4aa1ddcdb1f10
    ef=342-0303-a.e8
    need "$1" own $ef afb09bb96038232dc757d40c0605623cae38088e
    ;;
apple2p)
    need "$1" apple2p 341-0011.d0 0287ebcef2c1ce11dc71be15a99d2d7e0e128b1e
    need "$1" apple2p 341-0012.d8 a75ce5aab6401355bf1ab01b04e4946a424879b5
    need "$1" apple2p 341-0013.e0 8d82a1da63224859bd619005fab62c4714b25dd7
    need "$1" apple2p 341-0014.e8 37501be96d36d041667c15d63e0c1eff2f7dd4e9
    need "$1" apple2p 341-0015.f0 e6bf91ed28464f42b807f798fc6422e5948bf581
    need "$1" apple2p 341-0036.chr f9d312f128c9557d9d6ac03bfad6c3ddf83e5659
    ef=341-0020-00.f8
    need "$1" own $ef a28852ff997b4790e53d8d0352112c4b1a395098
    ;;
apple2ep)
    need "$1" apple2ep 342-0265-a.chr b2b5d87f52693817fc747df087a4aa1ddcdb1f10
    need "$1" apple2ep 341-0132-d.e12 8e14e85c645187504ec9d162b3ea614a0c421d32
    ef=32-0349-b.128
    ;;
apple2c|apple2c0|apple2cp)
    # The same ROM as an enhanced IIe's, with another name in MAME.
    need "$1" own 342-0265-a.chr b2b5d87f52693817fc747df087a4aa1ddcdb1f10
    cp "$work/roms/own/342-0265-a.chr" "$work/roms/$A2_MACHINE/341-0265-a.chr"
    if [ $A2_MACHINE = apple2cp ]; then
        need "$1" apple2cp 341-0132-d.e12 8e14e85c645187504ec9d162b3ea614a0c421d32
        ef=341-0625-a.256
    else
        need "$1" $A2_MACHINE 342-0132-c.e12 12a2e718f5f4acd69b6c33a45a4a940b1440a481
        # MAME's IIc has a sound card in it, and doesn't start without the ROM of its speech chip.  Nothing uses it.
        head -c 512 /dev/zero > "$work/roms/$A2_MACHINE/sc01a.bin"
        ef=a2c.128
        [ $A2_MACHINE = apple2c ] || ef=3420033a.256
    fi
    ;;
*)
    echo "A2_MACHINE is apple2e, apple2ee, apple2p, apple2ep, apple2c, apple2c0 or apple2cp" >&2
    exit 1
    ;;
esac
need "$2" a2diskiing 341-0027-a.p5  d4181c9f046aafc3fb326b381baac809d9e38d16
need "$2" d2fdc 341-0028-a.rom bc39fbd5b9a8d2287ac5d0a42e639fc4d3c2f9d4
cp "$2/341-0028-a.rom" "$work/roms/a2diskiing/"         # an older MAME looks for it there
# Copies, so that a change to the tests or a build while this waits or runs doesn't change half of it.
A2_TEST="$work/scripts-$A2_MACHINE"
export A2_TEST
mkdir -p "$A2_TEST"
cp "$here"/*.lua "$A2_TEST/"
# One ROM's socket
for n in $images; do cp "$build/$name$n.bin" "$work/"; done
A2_IMAGES="$work/$name"
if [ -n "$images" ]; then
    cp "$work/${name}1.bin" "$work/roms/$A2_MACHINE/$ef"
    A2_OWN_ROM="$work/roms/own/$ef"
else
    cp "$build/$name.bin" "$work/"
    case $ef in                         # a 32KB socket has two halves.  See a2_rom.lua
    *.256)
        python3 -c 'import sys; b = open(sys.argv[1], "rb").read(); open(sys.argv[2], "wb").write(b + bytes(255 - x for x in b))' \
            "$work/$name.bin" "$work/roms/$A2_MACHINE/$ef"
        A2_HALVES=1
        export A2_HALVES
        ;;
    *)     cp "$work/$name.bin" "$work/roms/$A2_MACHINE/$ef" ;;
    esac
    A2_OWN_ROM=
    if [ -n "$A2_APPLE_ROM" ]; then
        case $ef in
        3420033a.256)   sum=10767e96cc17bad0970afda3a4146564e6272ba1 ;;
        341-0625-a.256) sum=1a27ae26966bbafd825d08ad1a24742d3e33557c ;;
        a2c.128)        sum=1a9b8aca5e32bb702ddb7791daddd60a89655729 ;;
        32-0349-b.128)  sum=b8ea90abe135a0031065e01697c4a3a20d51198b ;;
        esac
        [ "$(shasum "$A2_APPLE_ROM" | cut -d ' ' -f 1)" = $sum ] || { echo "$A2_APPLE_ROM is not the file MAME lists" >&2; exit 1; }
        cp "$A2_APPLE_ROM" "$work/roms/own/$ef"
        A2_OWN_ROM="$work/roms/own/$ef"
        A2_APPLE_ROM=$A2_OWN_ROM
    fi
fi
export A2_IMAGES A2_APPLE_ROM
if [ -n "$images" ]; then
    set_of=
    for n in $images; do set_of="$set_of $name$n.bin"; done
else
    set_of=$name.bin
fi
(cd "$work" && "$here/ran.sh" $set_of) || exit 1
export A2_ONE_ROM="$A2_CBM_TEST/one_rom.lua"
[ $# -eq 2 -o "$3" = - ] || need "$3" a2cffa02 cffa20ee02.bin d600692ed9626668233a22a48236af639410cb7b
[ $# -lt 4 ] || need "$4" a2superdrive 341-0438-a.bin 440c3f84176c7b9f542da0b6ddf4fb13ec326c46
export A2_OWN_ROM A2_LANGUAGE_CARD A2_RAM

video="-video none -seconds_to_run ${A2_SECONDS:-2000}"
# From 300 seconds up, MAME waits for a key at its warning about the image's checksum.
[ -z "$A2_VIDEO" ] || video="-video soft -window -nomaximize -seconds_to_run 290"

result=0
for name in $A2_RUNS; do
    A2_RUN=$name
    A2_DISKS="$work/disks-$name"
    export A2_RUN A2_DISKS
    mkdir -p "$A2_DISKS"
    log="$work/$A2_MACHINE${A2_RAM:+-$A2_RAM}-$name.log"
    case $A2_MACHINE in
    apple2c*) set -- ;;
    *) set -- -sl4 "" ;;                # MAME has a sound card there, which requires another ROM
    esac
    if [ $A2_MACHINE = apple2p ]; then
        card=
        [ -z "$A2_LANGUAGE_CARD" ] || card=lang
        set -- "$@" -sl0 "$card" -ramsize "${A2_RAM:-48K}"
    fi
    [ $name != format35 ] || python3 -B "$here/noise35.py" "$A2_DISKS/blank.woz"
    if [ $name = hard ]; then
        head -c 10485760 /dev/urandom > "$A2_DISKS/hard.hdv"
        set -- "$@" -sl7 cffa202 -hard1 "$A2_DISKS/hard.hdv"
    fi
    A2_SONY=
    case $A2_MACHINE$name${A2_LINK_35:+35} in
    apple2cp*35) A2_SONY=3 ;;           # its own drives
    *35)         A2_SONY=1; set -- "$@" -sl5 superdrive; [ $name != suspend35 ] || set -- "$@" -sl6 "" ;;
    esac
    export A2_SONY
    script=a2_test.lua
    if [ $name = link ]; then
        script=a2_link.lua
        n=1
        [ "$A2_SONY$A2_LINK_35" != 31 ] || n=3
        set -- "$@" -flop$n "$A2_DISK1"
        [ -z "$A2_DISK2" ] || set -- "$@" -flop$((n + 1)) "$A2_DISK2"
    fi
    # On macOS SDL moves the desktop to a new Space even under -video none.  The dummy driver
    # prevents that.  MAME reports a wrong checksum for the image under test.
    SDL_VIDEODRIVER=dummy TEST_LUA="$A2_TEST/$script" \
    "$MAME" $A2_MACHINE "$@" -rompath "$work/roms" \
         $video -sound none -skip_gameinfo -nothrottle \
         -cfg_directory "$work/cfg-$name" -nvram_directory "$work/nvram-$name" \
         -snapshot_directory "$work" \
         -autoboot_script "$here/../../test/boot.lua" > "$log" 2>&1 || true
    [ $name != link ] || exit 0
    sed -n '/^START/,$p' "$log" | grep -a -v '^Average speed' || true
    grep -q '^PASS' "$log" || { echo "FAIL the whole log is $log" >&2; result=1; }
done
[ $result = 0 ] && echo "PASS" || echo "FAIL"
exit $result
