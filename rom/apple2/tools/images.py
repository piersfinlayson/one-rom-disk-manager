#!/usr/bin/env python3
"""Make the images from the disk manager that ld65 linked, for a II.

images.py split <map> <labels> <ram> <moved ram> <main> <include> <image>...
  <ram> and <moved ram> were linked with the variables and dm_buf $100 apart.  Image 1's part is the segments
  in S1, and goes in <main>.  <include> has the build, where the part goes and its length, for boot.s.  The
  other parts are one after another in the <image>s, in the order of PARTS, and one can be in two of them.  An
  image starts with:

    $00  "ORDMIMG", then the image's number
    $08  The build, 4 bytes: the CRC-32 of <ram>.  It is the same in every image of a version

  In the first <image> a table follows, with where each part in TABLE starts: the byte of the page, and the page.

  A part:

    $00  Where it goes in RAM, 2 bytes
    $02  Its length unpacked, 2 bytes
    $04  Its CRC-32, 4 bytes
    $08  The length of its code, 2 bytes.  After the code is the list of the bytes that depend on where
         the variables are.  ../src/ii/images.s has its form
    $0A  The part, packed by ../../6502/tools/pack.py.  It can be copies of what is before it in RAM

  Every number is low byte first.

images.py free <map of image 1> <map> <main> <image>...
  Prints the bytes used and free in each image, and in the RAM.

Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
"""

import os
import struct
import sys
import zlib
from concurrent.futures import ProcessPoolExecutor

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "6502", "tools"))
import image2                                       # noqa: E402
import pack                                         # noqa: E402

SIZE = 0x800
RAM_START = 0x0800
# The parts in the order they are in the images, and what each has.  All but suspend mode's and the text screens,
# which go in the same place, are in the order they are in RAM, so damaged code that is unpacked past its place
# doesn't change what is loaded.
PARTS = (("S0", "Finding a missing image, CRC-32, and changing addresses"),
         ("SU", "Suspend mode"), ("SM", "Text screens, for less than 48 KB of RAM"), ("S4", "5.25 inch disks"),
         ("S2", "Requests"), ("S3", "Drives"), ("S5", "The screens' text"), ("S6", "What the screens display"),
         ("AP", "The module API, for 32 KB of RAM or more"), ("S7", "Drawing, and the font"), ("S8", "Pictures, and 3.5 inch and hard disks"))
COMMAND_READ = b"\xAD\x00\xFE"                      # lda CONFIG_RBCP_CMD_PAGE * $100
TABLE = ("S0", "SU", "SM", "S4")                    # PART_FIRST, PART_SUSPEND, PART_SMALL and PART_REST
S1 = ("S1_FIRST", "S1_CODE", "CODE", "S1_TEXT")
MOVED = {48: 0, 32: 0, 16: 0x29}                    # pages, as CONFIG_A2_MOVED
ENDS = {48: 0x7200, 32: 0x7200, 16: 0x3A00}         # as CONFIG_A2_BUFFER_ENDS
LEAST = {48: 0x1010, 32: 0x1010, 16: 0x110}         # dm_buf, for a WRITE


# The first segment of each memory area that dm_ram.cfg fills, and the area's size
AREAS = (("S1_FIRST", 0x740), ("SU_CODE", 0x320), ("S4_CODE", 0x2598), ("S7_CODE", 0x1800), ("SM_CODE", 0x320),
         ("AP_CODE", 0x900))


def offsets(map_path):
    """Where each memory area's first segment is in <ram>, which has the areas one after another."""
    found = image2.segments(map_path)
    at, out = 0, {}
    for name, size in AREAS:
        out[name[:2]] = (found[name][0], at)
        at += size
    return found, out


def part(found, areas, ram, name):
    """Where a part's code goes in RAM, and the code."""
    names = S1 if name == "S1" else (name + "_TEXT", name + "_CODE", name + "_DATA", name + "_ONCE")
    places = [found[n] for n in names if n in found and found[n][1] > found[n][0]]
    start, end = min(p[0] for p in places), max(p[1] for p in places)
    if sum(e - s for s, e in places) != end - start:
        sys.exit("%s isn't in one piece" % name)
    area = "S1" if name == "S0" else name if name in areas else "S4" if name < "S7" else "S7"
    base, at = areas[area]
    return start, ram[at + start - base:at + end - base]


def moved_list(name, code, moved):
    """The list of the bytes that are one more in `moved`."""
    out, last = bytearray(), 0
    for i, (a, b) in enumerate(zip(code, moved)):
        if a != b:
            if (b - a) & 0xFF != 1:
                sys.exit("%s has a byte at %d that can't be moved" % (name, i))
            while i - last > 254:
                out.append(255)
                last += 255
            if i - last <= 0:
                sys.exit("%s has bytes to move at a distance the list can't have" % name)
            out.append(i - last)
            last = i
    return bytes(out) + b"\0"


def before(parts, labels_path, name, start):
    """The bytes in RAM from RAM_START up to `start` when a part is loaded, or None for one that can differ
    between IIs."""
    ram = [None] * 0x10000
    for other in ["S1"] + [n for n, _ in PARTS]:    # suspend mode's part and the text screens can be either
        if other == name:
            break
        if other in ("SU", "SM"):
            continue
        at, code, moved = parts[other]
        for i, (a, b) in enumerate(zip(code, moved)):
            ram[at + i] = a if a == b else None
    if name != "S0":                                # the end of S0 is under one of those
        ram[parts["SU"][0]:parts["S4"][0]] = [None] * (parts["S4"][0] - parts["SU"][0])
    with open(labels_path) as f:
        labels = {l.split()[2]: int(l.split()[1], 16) for l in f}
    link = labels[".plat_link"]                     # serve.s and plat.s change the address in this JMP
    ram[link + 1:link + 3] = [None, None]
    ram[labels[".str_number"]] = None               # early.s changes this
    at, code, _ = parts["S1"]                       # and rbcp_core.s the low byte in each read of the command page
    for i in range(len(code) - 2):
        if code[i:i + 3] == COMMAND_READ:
            ram[at + i + 1] = None
    return ram[RAM_START:start]


def pack_part(job):
    data, known = job
    packed = pack.pack(data, known)
    if bytes(pack.unpack(packed, len(data), known)) != data:
        sys.exit("A part doesn't unpack")
    return packed


def split(map_path, labels_path, ram_path, moved_path, main_path, include_path, *images):
    (found, areas), ram, moved = offsets(map_path), image2.read(ram_path), image2.read(moved_path)
    if len(ram) != sum(size for _, size in AREAS):
        sys.exit("AREAS doesn't match dm_ram.cfg")
    build = zlib.crc32(ram)
    start, code = part(found, areas, ram, "S1")
    # early.s has the page the variables start in, and adds the pages they are moved by.
    if sum(a != b for a, b in zip(code, part(found, areas, moved, "S1")[1])) != 1:
        sys.exit("Image 1's code uses a variable that moves")
    with open(main_path, "wb") as f:
        f.write(code)
    with open(include_path, "w") as f:
        f.write("DM_BUILD = $%08X\nDM_MAIN = $%04X\nDM_MAIN_LENGTH = %d\n" % (build, start, len(code)))
    names = [name for name, _ in PARTS]
    parts = {n: part(found, areas, ram, n) + (part(found, areas, moved, n)[1],) for n in ["S1"] + names}
    todo = []
    for name in names:
        start, code, changed = parts[name]
        todo.append((start, len(code), code + moved_list(name, code, changed)))
    if len(todo[0][2]) != todo[0][1] + 1 or len(todo[0][2]) > 255:
        sys.exit("The first part has bytes to move, or is over 254 bytes")
    with ProcessPoolExecutor(4) as pool:
        packed = list(pool.map(pack_part, [(bytes(t[2]), before(parts, labels_path, name, t[0]))
                                           for t, name in zip(todo, names)]))
    out = [bytearray(b"ORDMIMG%d" % n + struct.pack("<L", build)) for n in range(2, len(images) + 2)]
    out[0] += bytes(2 * len(TABLE))
    at, table = 0, []
    for name, (start, length, data), p in zip(names, todo, packed):
        if len(out[at]) == SIZE:
            at += 1
        table += struct.pack("<H", len(out[at])) if name in TABLE else b""
        print("  %s: %5d bytes, %4d of list, %4d packed, at $%04X to $%04X, from image %d $%03X" % (
            name, length, len(data) - length, len(p), start, start + length, at + 2, len(out[at])))
        left = struct.pack("<HHLH", start, len(data), zlib.crc32(data), length) + p
        while left:
            if len(out[at]) == SIZE:
                at += 1
                if at == len(out):
                    sys.exit("The images are %d bytes too small" % len(left))
            room = SIZE - len(out[at])
            out[at] += left[:room]
            left = left[room:]
    if max(table[1::2]) >= SIZE // 0x100:
        sys.exit("A part that is in the table isn't in the first image")
    out[0][12:12 + len(table)] = bytes(table)
    for path, image in zip(images, out):
        with open(path, "wb") as f:
            f.write(image.ljust(SIZE, b"\0"))
    # The parts that go in the same place, and with 16 KB everything after the last common one.
    over = [t[0] + len(t[2]) for t, name in zip(todo, names) if name in ("SU", "SM")]
    limit = found["S4_CODE"][0]
    if found["S0_CODE"][1] > found["SU_CODE"][0]:
        sys.exit("Code in the first part is under suspend mode's")
    if max(over) > limit:
        sys.exit("Suspend mode or the text screens go over image 4's code")
    if found["SU_BSS"][1] > found["S1_FIRST"][1]:
        sys.exit("Suspend mode's variables go over image 1's code")
    for kb in MOVED:
        first, buffer = (found[n][0] - MOVED[kb] * 0x100 for n in ("BSS", "BUFFER"))
        if kb == 16 and first < found["S6_DATA"][1]:
            sys.exit("With 16 KB the variables start %d bytes too low" % (found["S6_DATA"][1] - first))
        if ENDS[kb] - buffer < LEAST[kb]:
            sys.exit("With %d KB dm_buf is %d bytes too small" % (kb, LEAST[kb] - ENDS[kb] + buffer))


def free(rom_map, map_path, main_path, *images):
    rom = image2.segments(rom_map)
    used = [sum(e - s for s, e in rom.values())] + [len(image2.read(p).rstrip(b"\0")) for p in images]
    print("Image 1:       %5d used and %4d free" % (used[0], SIZE - used[0]))
    rest = sum(used[1:])
    print("Images 2 to %d: %5d used and %4d free, in one piece at the end" % (len(used), rest, SIZE * len(images) - rest))
    print("All %d:         %5d used and %4d free" % (len(used), sum(used), SIZE * len(used) - sum(used)))
    found = image2.segments(map_path)
    print("RAM:     %5d bytes free for image 1's code and the first part, and %d for suspend mode" % (
        found["SU_CODE"][0] - found["S0_CODE"][1], found["S4_CODE"][0] - found["SU_CODE"][1]))
    if "BIGBSS" in found:
        print("RAM:     %5d bytes free for the drawing code, with 48 KB" % (0xA000 - found["BIGBSS"][1]))
    print("RAM:     %5d bytes free for modules" % (0x7B00 - found["AP_BSS"][1]))
    for kb in MOVED:
        left = ENDS[kb] - found["BUFFER"][0] + MOVED[kb] * 0x100 - LEAST[kb]
        if kb == 16:
            print("RAM:     %5d bytes free with 16 KB, and %d in dm_buf" % (
                found["BSS"][0] - 0x2900 - found["S6_DATA"][1], left))
        else:
            print("RAM:     %5d bytes free with %d KB" % (left, kb))


if __name__ == "__main__":
    {"split": split, "free": free}[sys.argv[1]](*sys.argv[2:])
