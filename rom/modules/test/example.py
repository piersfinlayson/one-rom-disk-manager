#!/usr/bin/env python3
"""example.py <labels.txt> <dm_build.inc> <page> <out>: the requests that load example.s into a VIC-20, for the run room of dm_test.lua.

A line each: MODULE_WRITE, MODULE_START, MODULE_START with a wrong CRC-32, and MODULE_START without pages, which removes it.
<page> is the first page of its RAM, in hex."""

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

labels_path, build_path, page, out = sys.argv[1:]
page = int(page, 16)
labels = {}
for line in open(labels_path):
    _, address, name = line.split()
    labels.setdefault(name[1:], int(address, 16))


def assemble(variables):
    defines = {"SYSTEM": 2, "PAGE": page, "ZERO_PAGE": ZERO_PAGE, "VARIABLES": variables}
    for group in ("BASE", "DRIVE", "SCREEN", "COMMAND", "BUS"):
        defines[group + "_TABLE"] = labels["table_" + group.lower()]
        defines[group + "_MINOR"] = 0
    with tempfile.TemporaryDirectory() as temp:
        o, config, binary = (os.path.join(temp, n) for n in ("m.o", "m.cfg", "m.bin"))
        with open(config, "w") as f:
            f.write("MEMORY { M: start = $0000, size = $2000, type = ro; }\nSEGMENTS { CODE: load = M, type = ro; }\n")
        subprocess.run(["ca65"] + ["-D%s=%d" % d for d in defines.items()] + ["-I", os.path.join(HERE, ".."), "-o", o, os.path.join(HERE, "example.s")], check=True)
        subprocess.run(["ld65", "-C", config, "-o", binary, o], check=True)
        with open(binary, "rb") as f:
            return f.read()


# The variables are after the code.
module = bytearray(assemble(page * 256 + len(assemble(0x3000))))
module[16:19] = bytes([1, page, 1])             # the pages of RAM it has
module += bytes(256 - len(module))
crc = zlib.crc32(bytes(module))
build = struct.pack("<I", int(re.search(r"\$?([0-9A-Fa-f]{8})", open(build_path).read())[1], 16))


def start(crc):
    return build + bytes(4) + bytes([SLOT, 0, 1, page]) + struct.pack("<I", crc) + module[:40]


with open(out, "w") as f:
    for request in (bytes([SLOT, 0, 255, 0, 0, 0, 0, 0]) + module, start(crc), start(crc ^ 1), build + bytes([0, 255, 0, 0]) + bytes(48)):
        f.write(request.hex() + "\n")
