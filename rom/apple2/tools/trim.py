#!/usr/bin/env python3
"""Leaves the space after image 1's code out of it, and checks that image 2 doesn't copy from it.

trim.py <map> <main> <include> <image 2>

  <map> is ld65's.  The others are ../../6502/tools/image2.py's, which has everything before image
  2's code as image 1's.  The screen and the CRC tables are there.  Image 2's code can be packed as
  copies of ROMCODE and ROMDATA, but not of them.

Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
"""

import os
import random
import re
import struct
import sys
import zlib

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "6502", "tools"))
import image2                                       # noqa: E402
import pack                                         # noqa: E402

map_path, main_path, include_path, image2_path = sys.argv[1:]
found = image2.segments(map_path)
last = max(end for name, (start, end) in found.items() if name in ("CODE", "RODATA", "ROMCODE", "ROMDATA"))
length = last - found["CODE"][0]
data = image2.read(main_path)
if any(data[length:]):
    sys.exit("There is something after image 1's code")
with open(main_path, "wb") as f:
    f.write(data[:length])
with open(include_path) as f:
    text = f.read()
with open(include_path, "w") as f:
    f.write(re.sub(r"DM_MAIN_LENGTH = \d+", "DM_MAIN_LENGTH = %d" % length, text))

image = image2.read(image2_path)
image = image[image2.HEADER:] + image[image2.CONTINUED:image2.HEADER]
size, crc = struct.unpack_from("<HL", image, len(image2.SIGNATURE) + 4)
known = data[found["ROMCODE"][0] - found["CODE"][0]:found["ROMDATA"][1] - found["CODE"][0]]
unknown = random.Random(size).randbytes(found["IMG2CODE"][0] - found["ROMDATA"][1])
code = pack.unpack(image[len(image2.SIGNATURE) + 10:], size, known + unknown)
if zlib.crc32(bytes(code)) != crc:
    os.remove(image2_path)
    sys.exit("Image 2's code is packed as copies of what isn't there")
