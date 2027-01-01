#!/usr/bin/env python3
"""Make an 800 KB 3.5 inch disk that was never formatted: random bits on every track.

noise35.py <file.woz>

Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
"""

import random
import struct
import sys
import zlib

rng = random.Random(35)
bits = [76142] * 16 + [69930] * 16 + [63559] * 16 + [57143] * 16 + [50847] * 16
info = struct.pack("<BBBBB32sBBBHHHHH", 2, 2, 0, 0, 1, b"noise35.py".ljust(32), 2, 0, 16, 0, 0, (max(bits) + 4095) // 4096, 0, 0).ljust(60, b"\0")
tmap = bytes(range(160))
table, data, at = b"", b"", 3
for t in range(160):
    n = bits[t // 2]
    blocks = (n + 4095) // 4096
    table += struct.pack("<HHI", at, blocks, n)
    data += rng.randbytes(blocks * 512)
    at += blocks
trks = table + data
body = b"INFO" + struct.pack("<I", 60) + info + b"TMAP" + struct.pack("<I", 160) + tmap + b"TRKS" + struct.pack("<I", len(trks)) + trks
with open(sys.argv[1], "wb") as f:
    f.write(b"WOZ2\xff\n\r\n" + struct.pack("<I", zlib.crc32(body)) + body)
