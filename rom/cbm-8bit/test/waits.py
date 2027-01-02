#!/usr/bin/env python3
"""waits.py <c64|vic20> <labels.txt> <dm_build.inc> <out> <page>...: the requests that load waits.s at each page, in hex, for the run hung of dm_test.lua.

A line each: MODULE_WRITE and MODULE_START for each page."""

import os
import re
import struct
import subprocess
import sys
import tempfile
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
ZERO_PAGE = 0x58
SLOT = 2                                        # one that the ROM doesn't use

system, labels_path, build_path, out = sys.argv[1:5]
labels = {}
for line in open(labels_path):
    _, address, name = line.split()
    labels.setdefault(name[1:], int(address, 16))
build = struct.pack("<I", int(re.search(r"\$?([0-9A-Fa-f]{8})", open(build_path).read())[1], 16))


def assemble(page, number):
    defines = {"SYSTEM": {"c64": 1, "vic20": 2}[system], "PAGE": page, "ZERO_PAGE": ZERO_PAGE, "VARIABLES": 0x3000, "NUMBER": number}
    for group in ("BASE", "DRIVE", "SCREEN", "COMMAND", "BUS"):
        defines[group + "_TABLE"] = labels["table_" + group.lower()]
        defines[group + "_MINOR"] = 0
    with tempfile.TemporaryDirectory() as temp:
        o, config, binary = (os.path.join(temp, n) for n in ("m.o", "m.cfg", "m.bin"))
        with open(config, "w") as f:
            f.write("MEMORY { M: start = $0000, size = $2000, type = ro; }\nSEGMENTS { CODE: load = M, type = ro; }\n")
        subprocess.run(["ca65"] + ["-D%s=%d" % d for d in defines.items()]
                       + ["-I", os.path.join(HERE, "..", "..", "modules"), "-o", o, os.path.join(HERE, "waits.s")], check=True)
        subprocess.run(["ld65", "-C", config, "-o", binary, o], check=True)
        with open(binary, "rb") as f:
            return f.read()


with open(out, "w") as f:
    for i, page in enumerate(int(p, 16) for p in sys.argv[5:]):
        module = bytearray(assemble(page, 0xF1 + i))
        module[16:19] = bytes([1, page, 1])     # the page of RAM it has
        module += bytes(256 - len(module))
        start = build + bytes(4) + bytes([SLOT, i, 1, page]) + struct.pack("<I", zlib.crc32(bytes(module))) + module[:40]
        for request in (bytes([SLOT, i, 255, 0, 0, 0, 0, 0]) + module, start):
            f.write(request.hex() + "\n")
