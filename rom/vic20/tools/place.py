#!/usr/bin/env python3
"""Put the VIC-20's screens in image 2, after its packed code.

place.py <image with the packed code> <screens> <address> <image 2>

  <address> is where ld65 linked the screens, in hex.

Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
"""

import sys

packed, screens, address, out = sys.argv[1:]
with open(packed, "rb") as f:
    image = f.read()
with open(screens, "rb") as f:
    code = f.read()
at = int(address, 16) & 0x1FFF
if any(image[at:]):
    sys.exit("place.py: the packed code is %d bytes too long"
             % (len(image[0x300:].rstrip(b"\0")) + 0x300 - at))
if at + len(code) != len(image):
    sys.exit("place.py: the screens don't end where the image does")
with open(out, "wb") as f:
    f.write(image[:at] + code)
