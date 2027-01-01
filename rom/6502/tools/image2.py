#!/usr/bin/env python3
"""Make image 2, and print the bytes each image and the RAM have free.

image2.py image <segments> <ram> <main> <image2> <include> [pages=<n>] <file>...

  Splits <ram>, which ld65 linked, at the segment IMG2CODE.  <segments> is ld65's map.
  <main> is the part this image has.  <image2> is image 2, 8KB, whose code is before page
  <n>, in hex, or 20:

    $0000  0.  One ROM can take a read of this page as a command.
    $0100  What follows $1FFF.  When image 2 is the BASIC half of a 16KB image, these $200
           bytes are at $E000 in place of this, which is then the back channel.
    $0300  "ORDMIMG2"
    $0308  The build, 4 bytes: the CRC-32 of <ram> and of each <file>, the rest of what
           was linked with it.  The two images are used together only if theirs is the same.
    $030C  The length of the code unpacked, 2 bytes
    $030E  Its CRC-32, 4 bytes
    $0312  The code, packed by pack.py.  It can copy from this image's ROMCODE and
           ROMDATA, which come before it in RAM.

  Every number is low byte first.  <include> has the build and the lengths for boot.s.

image2.py free <name> <segments> <end> <image2> <label=segments:segment:end>...

  Prints the bytes free after the last segment before <end> in the image <name>, in
  image 2, and after a segment in RAM.  Numbers are hex.  An <image2> of - is none.

Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
"""

import os
import re
import struct
import sys
import zlib

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import pack                                         # noqa: E402

IMAGE_SIZE = 0x2000
CONTINUED = 0x100
HEADER = 0x300
SIGNATURE = b"ORDMIMG2"


def read(path):
    with open(path, "rb") as f:
        return f.read()


def segments(path):
    """The start and the end of each segment in ld65's map."""
    with open(path) as f:
        text = f.read()
    text = text[text.index("Segment list:"):]
    found = {}
    for line in text.splitlines():
        m = re.match(r"(\w+)\s+([0-9A-F]{6})\s+([0-9A-F]{6})\s+([0-9A-F]{6})\s", line)
        if m:
            found[m[1]] = (int(m[2], 16), int(m[2], 16) + int(m[4], 16))
        elif found and not line.strip():
            break
    return found


def make_image(map_path, ram_path, main_path, image2_path, include_path, *files):
    past = IMAGE_SIZE
    if files and files[0].startswith("pages="):
        past = int(files[0][6:], 16) * 256
        files = files[1:]
    ram = read(ram_path)
    found = segments(map_path)
    at = found["IMG2CODE"][0] - found["CODE"][0]
    main, code = ram[:at], ram[at:]
    build = 0
    for data in [ram] + [read(path) for path in files]:
        build = zlib.crc32(data, build)
    # CODE and RODATA are left out, because some of their bytes change.  So is what is
    # between ROMDATA and IMG2CODE, where a machine can have something else in RAM.
    before = []
    if found["ROMCODE"][0] < found["IMG2CODE"][0]:
        start = found["ROMCODE"][0] - found["CODE"][0]
        end = found["ROMDATA"][1] - found["CODE"][0]
        before = [*ram[start:end], *[None] * (at - end)]
    packed = pack.pack(code, before)
    if pack.unpack(packed, len(code), before) != code:
        sys.exit("image 2 doesn't unpack")
    data = SIGNATURE + struct.pack("<LHL", build, len(code), zlib.crc32(code)) + packed
    # Before page 20 the first page can have code too, at the end.
    room = past - CONTINUED + (CONTINUED if past < IMAGE_SIZE else 0)
    # dm_image2.s reads the next page once it has read the last byte of one, so the last byte
    # of the image has to be free.
    over = len(data) - (room - 1)
    if over > 0:
        sys.exit("%s is %d bytes too long" % (image2_path, over))
    print("Free: %5d bytes for packed code" % -over)
    data = data.ljust(IMAGE_SIZE, b"\0")
    first = data[past - CONTINUED:past] if past < IMAGE_SIZE else bytes(CONTINUED)
    image = first + data[past - HEADER:past - CONTINUED] + data[:past - HEADER]
    image = image.ljust(IMAGE_SIZE, b"\0")
    with open(main_path, "wb") as f:
        f.write(main)
    with open(image2_path, "wb") as f:
        f.write(image)
    with open(include_path, "w") as f:
        f.write("DM_BUILD = $%08X\nDM_MAIN_LENGTH = %d\n" % (build, len(main)))
    print("Packed: %d bytes to %d in image 2" % (len(code), len(packed)))


def free(name, map_path, end, image2_path, *rams):
    end = int(end, 16)
    last = max(e for s, e in segments(map_path).values() if e <= end and s >= end - 0x1FFF)
    print("Free: %5d bytes in %s" % (end - last, name))
    if image2_path != "-":
        image = read(image2_path)
        data = image[HEADER:] + image[CONTINUED:HEADER]
        print("Free: %5d bytes in %s" % (len(data) - len(data.rstrip(b"\0")),
                                         os.path.basename(image2_path)))
    for ram in rams:
        label, place = ram.split("=")
        ram_map, segment, end = place.split(":")
        left = int(end, 16) - segments(ram_map)[segment][1]
        if left < 0:
            sys.exit("%d bytes too little RAM for %s" % (-left, label))
        print("Free: %5d bytes of RAM for %s" % (left, label))


if __name__ == "__main__":
    {"image": make_image, "free": free}[sys.argv[1]](*sys.argv[2:])
