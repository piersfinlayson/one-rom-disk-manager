#!/usr/bin/env python3
"""Makes a module's files for or-dm from its source.

    module.py <source.s> <directory with module.inc> <directory for the files>

The source is one file for ca65. Comments at its start have what it requires:

    ; REQUIRES SCREEN 1.0          a group, its major and least minor version
    ; RAM_PAGES 7, PET 8           pages of RAM for its code, variables and buffers
    ; UNDER_PAGES 16               pages of RAM under One ROM, from UNDER on
    ; ZERO_PAGE 6                  bytes
    ; VARIABLES 48, VIC20 36       bytes, if it can run from One ROM
    ; ONE_ROM                      it can run from its slot
    ; SYSTEMS C64 VIC20            the systems it's for. All without this line
    ; PART1 PAGE 4 JOBS READ WRITE the segment PART1 runs at the module's page 4,
                                   and is sent for those jobs

The module's own code is the segment CODE, which starts with the header. A part
is in the segment PART1 on, and has `.org (PAGE + 4) * 256` at its start.

Each system's source is assembled with each value one higher, and the bytes that
differ are the ones or-dm changes.

The file, with every number low byte first:

    "MOD" 1, or 2 if it has UNDER_PAGES
    n, then n of: group, major, minor
    RAM_PAGES, ZERO_PAGE, VARIABLES (2), flags (1 is ONE_ROM), number of parts,
    pages of CODE, UNDER_PAGES if the file has it
    for each part: page, pages, jobs
    length of CODE (2)
    CODE, then each part, each filled to whole pages
    n (2), then n of: offset (2), symbol, 1 for a high byte, the low byte added to
    the symbol's address

FILE_CRC in the header is the CRC-32 of the file with those 4 bytes 0.
"""

import os
import re
import struct
import subprocess
import sys
import tempfile
import zlib

SYSTEMS = {"c64": ("C64", 1), "vic20": ("VIC20", 2), "pet": ("PET", 3), "apple2e": ("APPLE2E", 4), "apple2": ("APPLE2", 5)}
GROUPS = ["BASE", "DRIVE", "BUS", "SCREEN", "COMMAND", "CARD"]
JOBS = ["READ", "WRITE", "FORMAT", "TEST", "COPY"]

# The symbols, in the order of or-dm's numbers, with the values or-dm assumes.
SYMBOLS = (["PAGE", "ZERO_PAGE", "VARIABLES"] + [g + "_TABLE" for g in GROUPS] + [g + "_MINOR" for g in GROUPS] + ["UNDER"])
BASE = {"PAGE": 0x70, "ZERO_PAGE": 0x40, "VARIABLES": 0x7000}
BASE.update({g + "_TABLE": 0x1000 + 0x100 * i for i, g in enumerate(GROUPS)})
BASE.update({g + "_MINOR": 0 for g in GROUPS})
BASE["UNDER"] = 0xA0
WORDS = {"VARIABLES"} | {g + "_TABLE" for g in GROUPS}


def comments(source):
    c = {"requires": [], "RAM_PAGES": {}, "UNDER_PAGES": {}, "ZERO_PAGE": {}, "VARIABLES": {}, "one_rom": False, "systems": None, "parts": {}}
    for line in open(source):
        line = line.strip()
        if not line.startswith(";"):
            if line:
                break
            continue
        words = line[1:].replace(",", " , ").split()
        if not words:
            continue
        key = words[0]
        if key == "REQUIRES" and len(words) == 3:
            major, minor = words[2].split(".")
            c["requires"].append((GROUPS.index(words[1]) + 1, int(major), int(minor)))
        elif key in ("RAM_PAGES", "UNDER_PAGES", "ZERO_PAGE", "VARIABLES"):
            for item in " ".join(words[1:]).split(" , "):
                item = item.split()
                c[key][item[0] if len(item) == 2 else None] = int(item[-1])
        elif key == "ONE_ROM" and len(words) == 1:
            c["one_rom"] = True
        elif key == "SYSTEMS":
            c["systems"] = [w for w in words[1:] if w != ","]
        elif re.fullmatch(r"PART[1-8]", key) and words[1:2] == ["PAGE"]:
            c["parts"][int(key[4:])] = (int(words[2]), sum(1 << JOBS.index(j) for j in words[4:]))
    return c


class Build:
    def __init__(self, source, include, temp, system, parts):
        self.source, self.include, self.temp, self.system, self.parts = source, include, temp, system, parts
        self.cache = {}
        config = os.path.join(temp, "module.cfg")
        with open(config, "w") as f:
            f.write("MEMORY { M: start = $0000, size = $8000, type = ro; }\nSEGMENTS {\n    CODE: load = M, type = ro;\n")
            for n in parts:
                f.write("    PART%d: load = M, type = ro, align = $100;\n" % n)
            f.write("}\n")
        self.config = config

    def __call__(self, **changed):
        """The sizes of the segments and the bytes, with each symbol in `changed` that much higher."""
        key = tuple(sorted(changed.items()))
        if key not in self.cache:
            out = os.path.join(self.temp, "m")
            defines = ["-D", "SYSTEM=%d" % SYSTEMS[self.system][1]]
            for s in SYMBOLS:
                defines += ["-D", "%s=%d" % (s, (BASE[s] + changed.get(s, 0)) & 0xFFFF)]
            subprocess.run(["ca65", "-I", self.include] + defines + ["-o", out + ".o", self.source], check=True)
            subprocess.run(["ld65", "-C", self.config, "-m", out + ".map", out + ".o", "-o", out + ".bin"], check=True)
            segments = {}
            for name, start, size in re.findall(r"^(\w+)\s+([0-9A-F]{6})\s+[0-9A-F]{6}\s+([0-9A-F]{6})", open(out + ".map").read(), re.M):
                segments[name] = (int(start, 16), int(size, 16))
            self.cache[key] = (segments, open(out + ".bin", "rb").read())
        return self.cache[key]


def relocations(build):
    segments, base = build()

    def differs(symbol, by):
        other_segments, other = build(**{symbol: by})
        if other_segments != segments:
            sys.exit("%s: the length changes with %s" % (build.system, symbol))
        for i, (a, b) in enumerate(zip(base, other)):
            if a != b:
                yield i

    found = []
    for n, symbol in enumerate(SYMBOLS):
        if symbol not in WORDS:
            found += [(i, n, 0, 0) for i in differs(symbol, 1)]
            continue
        high = set(differs(symbol, 0x100))
        found += [(i, n, 0, 0) for i in differs(symbol, 1) if i not in high]
        for i in sorted(high):
            # The high byte goes up by one once the symbol's low byte reaches 256 less what's added to it.
            low, top = 1, 256
            while low < top:
                middle = (low + top) // 2
                if i in set(differs(symbol, middle)):
                    top = middle
                else:
                    low = middle + 1
            found.append((i, n, 1, (256 - low) & 0xFF))
    return sorted(found)


def make(source, include, system, c, temp):
    name = SYSTEMS[system][0]
    pick = lambda key: c[key].get(name, c[key].get(None, 0))
    parts = sorted(c["parts"])
    if parts != list(range(1, len(parts) + 1)):
        sys.exit("parts have to be PART1 on")
    build = Build(source, include, temp, system, parts)
    segments, image = build()
    code_len = segments["CODE"][1]
    pages = lambda size: (size + 255) // 256

    def filled(segment):
        start, size = segments[segment]
        return image[start:start + size].ljust(pages(size) * 256, b"\0")

    body = filled("CODE") + b"".join(filled("PART%d" % n) for n in parts)
    # Offsets in the linked bytes to offsets in the file's image.
    offsets, at = {}, 0
    for segment in ["CODE"] + ["PART%d" % n for n in parts]:
        start, size = segments[segment]
        offsets.update({start + i: at + i for i in range(size)})
        at += pages(size) * 256
    relocs = [(offsets[i], s, high, add) for i, s, high, add in relocations(build)]

    under = pick("UNDER_PAGES")
    head = b"MOD" + bytes([2 if under else 1]) + bytes([len(c["requires"])]) + b"".join(bytes(r) for r in c["requires"])
    head += struct.pack("<BBHBBB", pick("RAM_PAGES"), pick("ZERO_PAGE"), pick("VARIABLES"), c["one_rom"], len(parts), pages(code_len))
    if under:
        head += bytes([under])
    for n in parts:
        head += bytes([c["parts"][n][0], pages(segments["PART%d" % n][1]), c["parts"][n][1]])
    head += struct.pack("<H", code_len)
    tail = struct.pack("<H", len(relocs)) + b"".join(struct.pack("<HBBB", *r) for r in relocs)
    body = bytearray(body)
    body[6:10] = bytes(4)
    body[6:10] = struct.pack("<I", zlib.crc32(head + body + tail))
    return head + bytes(body) + tail, code_len, len(relocs)


def main():
    if len(sys.argv) != 4:
        sys.exit(__doc__)
    source, include, out = sys.argv[1:]
    c = comments(source)
    os.makedirs(out, exist_ok=True)
    for system, (name, _) in SYSTEMS.items():
        if c["systems"] and name not in c["systems"]:
            continue
        with tempfile.TemporaryDirectory() as temp:
            data, code, relocs = make(source, include, system, c, temp)
        with open(os.path.join(out, system + ".bin"), "wb") as f:
            f.write(data)
        print("%s: %d bytes of code, %d bytes changed" % (system, code, relocs))


if __name__ == "__main__":
    main()
