#!/usr/bin/env python3
"""Make the PET's images from the disk manager that ld65 linked.

images.py split <map> <labels> <ram> <place> <main> <include> <image>...
  <main> gets the part that image 1 has, which is what is before the first segment of PARTS.
  Each <image> after it gets one of PARTS, 4KB:

    $0000  In image 4 a JMP to the code that has One ROM serve image 1 again
    $0003  "ORDMIMG", then the image's number, "2" to "4"
    $000B  The build, 4 bytes: the CRC-32 of <ram>.  It is the same in every image of a version
    $000F  Where the part goes in RAM, 2 bytes
    $0011  Its length unpacked, 2 bytes
    $0013  Its CRC-32, 4 bytes
    $0017  The part, packed by ../../6502/tools/pack.py

  Image 4 has <place>, code that runs in place, from PLACE to its end.
  Every number is low byte first.  <include> has what image 1's own code uses: the build, the
  length of <main>, where BSS is and the addresses of LABELS.

images.py free <map of image 1> <map> <main> <image>...
  Prints the bytes used and free in each image, and in the RAM of a PET with 16 and 32KB.

Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
"""

import os
import struct
import sys
import zlib

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "6502", "tools"))
import image2                                       # noqa: E402
import pack                                         # noqa: E402

SIZE = 0x1000
MODULE_PAGE_16 = 0x40                               # as in dm_config.s
PLACE = 0x980                                       # as in pet_dm_ram.cfg
HEADER = 23
SIGNATURE = b"ORDMIMG"
# Each image's job, and its segments
FIRST = "Starting, RBCP and Home"
PARTS = [("Requests", "REQ_CODE", "REQ_DATA"),
         ("Drives", "DRV_CODE", "DRV_DATA"),
         ("Screens", "SCR_CODE", "SCR_DATA")]


# What image 1's own code uses in RAM, from ld65's labels
LABELS = ("next_page_ram", "setup")


def split(map_path, labels_path, ram_path, main_path, include_path, *images):
    ram = image2.read(ram_path)
    found = image2.segments(map_path)
    base = found["CODE"][0]
    main = ram[:found[PARTS[0][1]][0] - base]
    build = zlib.crc32(ram)
    with open(labels_path) as labels:
        at_label = {name[1:]: int(address, 16) for _, address, name in (line.split() for line in labels)}
    code_end = found["CODE"][1] - base              # some bytes before it change
    before = [None] * code_end + list(main[code_end:])
    if len(images) != len(PARTS):
        sys.exit("There are %d parts after image 1" % len(PARTS))
    at = base + len(main)
    for number, (path, (name, code, data)) in enumerate(zip(images, PARTS), 2):
        start, end = found[code][0], found[data][1]
        if start != at or found[data][0] != found[code][1]:
            sys.exit("%s isn't in one piece after the part before it" % name)
        at = end
        part = ram[start - base:end - base]
        packed = pack.pack(part, before)
        if bytes(pack.unpack(packed, len(part), before)) != part:
            sys.exit("%s doesn't unpack" % name)
        before += list(part)
        made = (b"\0\0\0" + SIGNATURE + b"%d" % number + struct.pack("<LHHL", build, start, len(part), zlib.crc32(part))
                + packed)
        room = SIZE
        if len(made) >= room:                       # the ROM can't load one that fills all of its slot
            sys.exit("%s is %d bytes too long for image %d" % (name, len(made) - room + 1, number))
        made = made.ljust(room, b"\0")
        with open(path, "wb") as f:
            f.write(made)
    if at != base + len(ram):
        sys.exit("%d bytes aren't in any image" % (base + len(ram) - at))
    with open(main_path, "wb") as f:
        f.write(main)
    with open(include_path, "w") as f:
        f.write("DM_BUILD = $%08X\nDM_MAIN_LENGTH = %d\n" % (build, len(main)))
        f.write("BSS_START = $%04X\nBSS_END = $%04X\n" % (found["FIXED"][0], found["BSS"][1]))
        with open(labels_path) as labels:
            at = {name[1:]: address for _, address, name in (line.split() for line in labels)}
        for name in LABELS:
            f.write("%s = $%s\n" % (name, at[name][-4:]))


def free(rom_map, map_path, main_path, *images):
    rom = image2.segments(rom_map)
    used = [rom["IMAGE"][1] % SIZE - (0x300 - rom["LOWCODE"][1] % SIZE) + sum(rom[n][1] - rom[n][0] for n in ("LAST", "MARK", "VECTORS") if n in rom)]
    long = [len(image2.read(main_path))]
    for path in images:
        data = image2.read(path)
        used.append(len(data.rstrip(b"\0")))
        long.append(struct.unpack_from("<H", data, 17)[0])
    for number, (name, n, u) in enumerate(zip([FIRST] + [p[0] for p in PARTS], long, used), 1):
        print("Image %d: %5d bytes of code, %4d used and %4d free.  %s" % (number, n, u, SIZE - u, name))
    print("All 4:   %5d bytes of code, %d used and %d free" % (sum(long), sum(used), SIZE * len(used) - sum(used)))
    found = image2.segments(map_path)
    print("RAM:     %5d bytes free for code and variables with 16KB, before the modules' RAM" % (
        (MODULE_PAGE_16 - 1) * 256 - found["BUFFER"][1]))


if __name__ == "__main__":
    {"split": split, "free": free}[sys.argv[1]](*sys.argv[2:])
