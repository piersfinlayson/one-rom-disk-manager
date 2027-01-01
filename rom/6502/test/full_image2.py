#!/usr/bin/env python3
"""Check that image2.py leaves the last byte of image 2 free.

full_image2.py <segments> <ram>

  The two are image2.py's, from a build of a disk manager.  Packs its code so that it takes
  up all of image 2, which image2.py has to refuse, and then a byte less, which it has to
  accept.

Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
"""

import os
import sys
import tempfile

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "tools"))
import image2                                       # noqa: E402
import pack                                         # noqa: E402

HEADER_LENGTH = len(image2.SIGNATURE) + 10
ROOM = image2.IMAGE_SIZE - image2.CONTINUED - HEADER_LENGTH


def write(tokens, data):
    """pack.pack's output for these tokens."""
    parse, pack.parse = pack.parse, lambda *_: tokens
    try:
        return pack.pack(data)
    finally:
        pack.parse = parse


def packed_to(size, data, before):
    """The data packed to this size, by splitting matches in two."""
    tokens = pack.parse(data, before)
    out = write(tokens, data)
    for i in range(len(tokens) - 1, 0, -1):
        kind, length, offset = tokens[i]
        if len(out) == size:
            break
        if kind == "match" and length >= 4:
            split = tokens[:i] + [(kind, 2, offset), (kind, length - 2, offset)] + tokens[i + 1:]
            longer = write(split, data)
            if len(longer) <= size:
                tokens, out = split, longer
    if len(out) != size:
        sys.exit("full_image2.py: the code packs to %d at most, not %d" % (len(out), size))
    return out


def accepted(size, segments, ram):
    """Whether image2.py makes an image of code packed to this size."""

    class Packer:
        unpack = staticmethod(pack.unpack)

        @staticmethod
        def pack(data, before=()):
            return packed_to(size, data, before)

    image2.pack = Packer
    with tempfile.TemporaryDirectory() as made:
        try:
            image2.make_image(segments, ram, *(os.path.join(made, n) for n in ("main", "2", "inc")))
            return True
        except SystemExit:
            return False


def main(segments, ram):
    for free, wanted in ((0, False), (1, True)):
        got = accepted(ROOM - free, segments, ram)
        print("%s: image 2 with %d bytes free is %s" %
              ("ok" if got == wanted else "FAIL", free, "accepted" if got else "refused"))
        if got != wanted:
            sys.exit(1)


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit("usage: full_image2.py <segments> <ram>")
    main(*sys.argv[1:])
