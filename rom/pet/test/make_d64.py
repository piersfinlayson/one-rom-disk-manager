#!/usr/bin/env python3
"""Makes a disk of random sectors, with a header, a block map and an empty directory.

usage: make_d64.py [--dos1] [--seed <n>] [--bad <track>,<sector>]... <file>

<file> is a D64.  With --dos1 it is a D67, which is a 2040's.  With --bad it is a G64, and each
sector --bad has is there with the wrong checksum.  A sector of -1 leaves the track unformatted.
A <file> that ends in .mfi is in MAME's own format, the only one here that MAME always saves
correctly.

Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
"""

import argparse
import random
import struct
import zlib

GCR = (0x0A, 0x0B, 0x12, 0x13, 0x0E, 0x0F, 0x16, 0x17, 0x09, 0x19, 0x1A, 0x1B, 0x0D, 0x1D, 0x1E, 0x15)
ID = b"PT"
# Bytes on a track at each speed.
LENGTHS = (6250, 6666, 7142, 7692)
SLOT = 7928


def speed(track):
    return 3 if track < 18 else 2 if track < 25 else 1 if track < 31 else 0


def gcr(data):
    bits = 0
    for b in data:
        bits = bits << 10 | GCR[b >> 4] << 5 | GCR[b & 15]
    return bits.to_bytes(len(data) * 10 // 8, "big")


def xor(data):
    x = 0
    for b in data:
        x ^= b
    return x


def track(t, disk, sectors_in, bad):
    n, length, out = sectors_in(t), LENGTHS[speed(t)], b""
    for s in range(n):
        head = bytes([s, t, ID[1], ID[0]])
        data = disk[t, s]
        out += (b"\xff" * 5 + gcr(b"\x08" + bytes([xor(head)]) + head + b"\x0f\x0f") + b"\x55" * 9 + b"\xff" * 5
                + gcr(b"\x07" + data + bytes([xor(data) ^ ((t, s) in bad), 0, 0]))
                + b"\x55" * (length // n - 354))
    return out.ljust(length, b"\x55")


def mfi(disk, sectors_in, bad):
    """Each track is the times between its flux changes, with 200,000,000 in a turn of the disk."""
    entries, tracks, at = b"", b"", 32 + 16 * 69
    for half in range(69):
        t = half // 2 + 1
        if half % 2 or (t, -1) in bad:
            entries += bytes(16)
            continue
        bits = "".join(f"{b:08b}" for b in track(t, disk, sectors_in, bad))
        times = [(2 * i + 1) * 100_000_000 // len(bits) for i, bit in enumerate(bits) if bit == "1"]
        cells = struct.pack(f"<{len(times)}I", *(b - a for a, b in zip([0] + times, times)))
        packed = zlib.compress(cells)
        entries += struct.pack("<IIII", at + len(tracks), len(packed), len(cells), 0)
        tracks += packed
    return b"MAMEFLOPPYIMAGE\0" + struct.pack("<II4sI", 69, 1, b"525 ", 0) + entries + tracks


def g64(disk, sectors_in, bad):
    tracks, offsets, speeds = b"", [], []
    for half in range(84):
        t = half // 2 + 1
        if half % 2 or t > 35 or (t, -1) in bad:
            offsets.append(0)
            speeds.append(0)
            continue
        out = track(t, disk, sectors_in, bad)
        offsets.append(12 + 84 * 8 + len(tracks))
        speeds.append(speed(t))
        tracks += len(out).to_bytes(2, "little") + out.ljust(SLOT, b"\0")
    table = b"".join(v.to_bytes(4, "little") for v in offsets + speeds)
    return b"GCR-1541\0" + bytes([84]) + SLOT.to_bytes(2, "little") + table + tracks


def main():
    p = argparse.ArgumentParser(usage=__doc__.split("\n")[2][7:])
    p.add_argument("--dos1", action="store_true")
    p.add_argument("--seed", type=int, default=1)
    p.add_argument("--bad", action="append", default=[])
    p.add_argument("file")
    a = p.parse_args()

    def sectors_in(track):
        return (17, 18, 20 if a.dos1 else 19, 21)[speed(track)]

    r = random.Random(a.seed)
    def free(track):
        used = 3 if track == 18 else 0          # the header and the directory
        bits = (1 << sectors_in(track)) - 1 & ~used
        return bytes([bits.bit_count()]) + bits.to_bytes(3, "little")

    block_map = b"".join(free(t) for t in range(1, 36))
    header = ((b"\x12\x01\x01\0" if a.dos1 else b"\x12\x01A\0") + block_map + b"RANDOM" + b"\xa0" * 12 + ID
              + (b"\x20\x20\x20" if a.dos1 else b"\xa02A") + b"\xa0" * 4).ljust(256, b"\0")
    disk = {(t, s): r.randbytes(256) for t in range(1, 36) for s in range(sectors_in(t))}
    disk[18, 0] = header
    disk[18, 1] = b"\0\xff".ljust(256, b"\0")
    bad = {tuple(map(int, b.split(","))) for b in a.bad}
    with open(a.file, "wb") as f:
        if a.file.endswith(".mfi"):
            f.write(mfi(disk, sectors_in, bad))
        else:
            f.write(g64(disk, sectors_in, bad) if bad else b"".join(disk.values()))


main()
