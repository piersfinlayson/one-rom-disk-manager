#!/usr/bin/env python3
"""module_json.py <file.bin> <c64|vic20> <labels.txt> <first page> <out.json>: a file of client/modules for a ROM, as
helper/test/load_file.py takes it. It does what relocate in client/src/modules.rs does."""
import json, struct, sys

name, machine, labels, page, out = sys.argv[1:]; page = int(page, 0); b = open(name, "rb").read()
L = {p[2][1:]: int(p[1], 16) for p in map(str.split, open(labels))}
GROUPS = "base drive bus screen command card".split(); ZERO_PAGE = {"c64": 0x54, "vic20": 0x58}[machine]
assert b[:3] == b"MOD"; at = 5; needs = {}
for _ in range(b[4]): needs[b[at]] = b[at + 2]; at += 3
total, zero, _, _, _, n, code = struct.unpack("<7B", b[at:at + 7]); at += 7; under = 0
if b[3] == 2: under = b[at]; at += 1
parts = [b[at + 3 * i:at + 3 * i + 3] for i in range(n)]; at += 3 * n + 2
size = 256 * (code + sum(p[1] for p in parts)); image = bytearray(b[at:at + size]); at += size
n, = struct.unpack("<H", b[at:at + 2]); at += 2
for offset, symbol, high, add in (struct.unpack("<HBBB", b[at + 5 * i:at + 5 * i + 5]) for i in range(n)):
    if symbol == 0: value, base = page, 0x70
    elif symbol == 1: value, base = ZERO_PAGE, 0x40
    elif 3 <= symbol < 9: value, base = L.get("table_" + GROUPS[symbol - 3], 0), 0x1000 + 0x100 * (symbol - 3)
    elif 9 <= symbol < 15: value, base = needs.get(symbol - 8, 0), 0
    elif symbol == 15: value, base = 0xA0, 0xA0
    else: sys.exit("symbol %d" % symbol)
    d = (value >> 8) - (base >> 8) + ((value & 255) + add > 255) if high else value - base
    image[offset] = image[offset] + d & 255
p = [bytes(image[:256 * code])]; i = 256 * code
for x in parts: p.append(bytes(image[i:i + 256 * x[1]])); i += 256 * x[1]
json.dump(dict(machine=machine, page=page, total=total, under=under, zero_page=[ZERO_PAGE, zero], module=p[0].hex(),
               parts=[dict(page=page + x[0], data=d.hex()) for x, d in zip(parts, p[1:])]), open(out, "w"))
