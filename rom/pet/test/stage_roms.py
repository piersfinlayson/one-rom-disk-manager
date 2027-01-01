#!/usr/bin/env python3
"""Makes MAME's ROM sets for PETs and their drives from VICE's ROM files.

usage: stage_roms.py [--controllers <dir>] <vice-dir> <rom-path> [<image>]

<vice-dir> is the directory with VICE's PET and DRIVES directories.  Every file is checked
against the SHA1 MAME lists.  <rom-path> gets a zip for each machine and for each drive.  With
<image>, 4KB, it takes the place of each machine's kernal.

A machine or a drive that requires a file <vice-dir> doesn't have is left out, and displayed.

<dir> has 901466-02.bin and 901466-04.bin, the ROMs in the disk controllers of a 2040 and a
4040, which VICE doesn't have.  Without it there is no 2040 or 4040.  gcr_rom makes the
controllers' other ROM.

Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
"""

import hashlib
import os
import sys
import zipfile

K = 1024
BASIC_2 = "PET/basic-2.901465-01-02.bin"
BASIC_4 = "PET/basic-4.901465-23-20-21.bin"
CHARS = "0157a2d55b7ac4eaeb38475889ebeea52e2593db"

# The set, then for each file: MAME's name, VICE's file, the offset in it, the size, and the SHA1.
SETS = {
    "pet2001": [
        ("901447-09.h1", "PET/basic-1.901439-09-05-02-06.bin", 0, 2 * K, "1330580c0614d3556a389da4649488ba04a60908"),
        ("901447-02.h5", "PET/basic-1.901439-09-05-02-06.bin", 2 * K, 2 * K, "70c0f4fa67a70995b168668c957c3fcf2c8641bd"),
        ("901447-03.h2", "PET/basic-1.901439-09-05-02-06.bin", 4 * K, 2 * K, "4bf2c20c51a63d213886957485ebef336bb803d0"),
        ("901447-04.h6", "PET/basic-1.901439-09-05-02-06.bin", 6 * K, 2 * K, "d293972d529023d8fd1f493149e4777b5c253a69"),
        ("901447-05.h3", "PET/edit-1-n.901439-03.bin", 0, 2 * K, "f02f5fb492ba93dbbd390f24c10f7a832dec432a"),
        ("901447-06.h4", "PET/kernal-1.901439-04-07.bin", 0, 2 * K, "960717282878e7de893d87242ddf9d1512be162e"),
        ("901447-07.h7", "PET/kernal-1.901439-04-07.bin", 2 * K, 2 * K, "d440f2510bc52e20c3d6bc8b9ded9cea7f462a9c"),
        ("901447-08.a2", "PET/characters-1.901447-08.bin", 0, 2 * K, "3e067cc621e4beafca2b90cb8f6dba975df2855b"),
    ],
    "pet2001n": [
        ("901465-01.ud6", BASIC_2, 0, 4 * K, "3622111f486d0e137022523657394befa92bde44"),
        ("901465-02.ud7", BASIC_2, 4 * K, 4 * K, "1bc0ebf27c9bb62ad71bca40313e874234cab6ac"),
        ("901447-24.ud8", "PET/edit-2-n.901447-24.bin", 0, 2 * K, "5e5502ce32f5a7e387d65efe058916282041e54b"),
        ("901465-03.ud9", "PET/kernal-2.901465-03.bin", 0, 4 * K, "38742bdf449f629bcba6276ef24d3daeb7da6e84"),
        ("901447-10.uf10", "PET/characters-2.901447-10.bin", 0, 2 * K, CHARS),
    ],
    "cbm8032": [
        ("901465-23.ud10", BASIC_4, 0, 4 * K, "975ee25e28ff302879424587e5fb4ba19f403adc"),
        ("901465-20.ud9", BASIC_4, 4 * K, 4 * K, "242f98298931d21eaacb55fe635e44b7fc192b0a"),
        ("901465-21.ud8", BASIC_4, 8 * K, 4 * K, "1bb236c72c726e8fb029c68f9bfa5ee803faf0a8"),
        ("901474-04.ud7", "PET/edit-4-80-b-50Hz.901474-04.bin", 0, 2 * K,
         "66887061b6c4ebef7d6efb90af9afd5e2c3b08ba"),
        ("901465-22.ud6", "PET/kernal-4.901465-22.bin", 0, 4 * K, "96a0fa56e0c937da92971d9c99d504e44e898806"),
        ("901447-10.ua3", "PET/characters-2.901447-10.bin", 0, 2 * K, CHARS),
    ],
    "cbm4032f": [
        ("901465-23.ud5", BASIC_4, 0, 4 * K, "975ee25e28ff302879424587e5fb4ba19f403adc"),
        ("901465-20.ud6", BASIC_4, 4 * K, 4 * K, "242f98298931d21eaacb55fe635e44b7fc192b0a"),
        ("901465-21.ud7", BASIC_4, 8 * K, 4 * K, "1bb236c72c726e8fb029c68f9bfa5ee803faf0a8"),
        ("901498-01.ud7", "PET/edit-4-40-n-50Hz.901498-01.bin", 0, 2 * K,
         "05af284c914d53a52987b5f602466de75765f650"),
        ("901465-22.ud9", "PET/kernal-4.901465-22.bin", 0, 4 * K, "96a0fa56e0c937da92971d9c99d504e44e898806"),
        ("901447-10.uf10", "PET/characters-2.901447-10.bin", 0, 2 * K, CHARS),
    ],
    "cbm4032b": [
        ("901465-23.ud5", BASIC_4, 0, 4 * K, "975ee25e28ff302879424587e5fb4ba19f403adc"),
        ("901465-20.ud6", BASIC_4, 4 * K, 4 * K, "242f98298931d21eaacb55fe635e44b7fc192b0a"),
        ("901465-21.ud7", BASIC_4, 8 * K, 4 * K, "1bb236c72c726e8fb029c68f9bfa5ee803faf0a8"),
        ("901474-02.ud8", "PET/edit-4-b-noCRTC.901474-02.bin", 0, 2 * K,
         "0ca5c4e8f532f914cb0bf86ea9900f20f0a655ce"),
        ("901465-22.ud9", "PET/kernal-4.901465-22.bin", 0, 4 * K, "96a0fa56e0c937da92971d9c99d504e44e898806"),
        ("901447-10.uf10", "PET/characters-2.901447-10.bin", 0, 2 * K, CHARS),
    ],
    "c2031": [
        ("901484-03.u5f", "DRIVES/dos2031-901484-03+05.bin", 0, 8 * K, "54d608f7f07860f24186749f21c96724dd48bc50"),
        ("901484-05.u5h", "DRIVES/dos2031-901484-03+05.bin", 8 * K, 8 * K, "ec6b75ecfdd4744e5d57979ef6af990444c11ae1"),
    ],
}

DOS_1 = "DRIVES/dos2040-901468-06+07.bin"
DOS_2 = "DRIVES/dos4040-901468-14-16.bin"
CONTROLLER_SETS = {
    "c2040": [
        ("901468-06.ul1", DOS_1, 0, 4 * K, "4d9658f2e6ff3276e5c6e224611a66ce44b16fc7"),
        ("901468-07.uh1", DOS_1, 4 * K, 4 * K, "6a51c7954938439ca8342fc295bda050c06e1791"),
        ("901466-01.uk3", "901466-02.bin", 0, K, "d539858f839f96393f218307df7394362a84a26a"),
    ],
    "c4040": [
        ("901468-14.uj1", DOS_2, 0, 4 * K, "ffb992b82ec913ddff7be964d7527aca3e21580c"),
        ("901468-15.ul1", DOS_2, 4 * K, 4 * K, "f702d6917fe8a798740ba4d467b500944ae7b70a"),
        ("901468-16.uh1", DOS_2, 8 * K, 4 * K, "04b918cf4adeee8015b43383d3cea7288a7d0aa8"),
        ("901466-04.uk3", "901466-04.bin", 0, K, "6645fa40b81be1ff7d1384e9b52df06a26ab0bfb"),
    ],
    "c2040_fdc": [
        ("901467.uk6", None, 0, 2 * K, "97df576397608455616331f8e837cb3404363fa2"),
    ],
}

# The GCR code for each value of 4 bits.
GCR = (0x0A, 0x0B, 0x12, 0x13, 0x0E, 0x0F, 0x16, 0x17, 0x09, 0x19, 0x1A, 0x1B, 0x0D, 0x1D, 0x1E, 0x15)


def gcr_rom():
    """901467, which turns a byte into 10 bits of GCR and back.

    Bit 2 of a code is bit 2 of its value, so the ROM doesn't output it.  Address bit 10 is set
    to read a disk, and bits 0 to 9 are then two codes.  Bits 0, 1 and 2 of each half of the
    output are bits 0, 1 and 3 of a value, and bit 3 is set if both codes are GCR.  To write,
    address bits 5 to 8 and 0 to 3 are the values, and bit 4 is set to write a sync mark.
    """
    rom = bytearray(2 * K)
    for i in range(K // 2):
        code = GCR[i >> 5] << 5 | GCR[i & 15] if i >> 5 < 16 else 0
        rom[i] = 0xFF if i & 16 else code >> 2 & 0xC0 | code >> 1 & 0x3C | code & 3
    for high, h in enumerate(GCR):
        for low, l in enumerate(GCR):
            value = high << 4 | low
            rom[K | h << 5 | l] = 0x88 | value >> 1 & 0x44 | value & 0x33
    rom[0x7FD] = 0x20                   # not GCR, and the only one like it that isn't 0
    return bytes(rom)


def main():
    controllers = None
    if sys.argv[1:2] == ["--controllers"] and len(sys.argv) > 2:
        controllers = sys.argv[2]
        del sys.argv[1:3]
    if len(sys.argv) not in (3, 4):
        sys.exit("usage: stage_roms.py [--controllers <dir>] <vice-dir> <rom-path> [<image>]")
    vice, out = sys.argv[1:3]
    image = None
    if len(sys.argv) == 4:
        with open(sys.argv[3], "rb") as f:
            image = f.read()
        if len(image) != 4 * K:
            sys.exit("%s isn't 4KB" % sys.argv[3])
    os.makedirs(out, exist_ok=True)
    if controllers:
        SETS.update(CONTROLLER_SETS)
    for name, files in SETS.items():
        made = os.path.join(out, name + ".zip")
        paths = [os.path.join(vice if "/" in f[1] else controllers, f[1]) for f in files if f[1]]
        missing = [p for p in paths if not os.path.isfile(p)]
        if missing:
            if os.path.exists(made):
                sys.exit("%s is from another run, and %s is missing" % (made, missing[0]))
            print("%s left out: %s is missing" % (name, missing[0]))
            continue
        with zipfile.ZipFile(made, "w") as z:
            for rom, source, at, size, sha1 in files:
                if source is None:
                    data = gcr_rom()
                else:
                    with open(os.path.join(vice if "/" in source else controllers, source), "rb") as f:
                        data = f.read()[at:at + size]
                if hashlib.sha1(data).hexdigest() != sha1:
                    sys.exit("%s in %s is not the file MAME lists" % (rom, source))
                if image and source and source.startswith("PET/kernal"):
                    data = image[at:at + size]
                z.writestr(rom, data)


main()
