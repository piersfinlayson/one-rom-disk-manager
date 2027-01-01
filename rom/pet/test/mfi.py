#!/usr/bin/env python3
"""Reads the sectors of a 35-track disk in MAME's own format, and compares them with a D64 or D67.

usage: mfi.py <file.mfi> <disk.d64 or .d67>

Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
"""

import struct
import sys
import zlib

GCR = {g: n for n, g in enumerate((0x0A, 0x0B, 0x12, 0x13, 0x0E, 0x0F, 0x16, 0x17, 0x09, 0x19, 0x1A, 0x1B, 0x0D, 0x1D, 0x1E, 0x15))}
TURN = 200_000_000
def speed(t): return 3 if t < 18 else 2 if t < 25 else 1 if t < 31 else 0
CELLS = (50000, 53333, 57142, 61538)
def ungcr(bits, at, n):
    out = bytearray()
    for i in range(n):
        v = bits[at + i * 10:at + i * 10 + 10]
        if len(v) < 10: return None
        hi, lo = GCR.get(int(v[:5], 2)), GCR.get(int(v[5:], 2))
        if hi is None or lo is None: return None
        out.append(hi << 4 | lo)
    return bytes(out)
def tracks(data):
    """The cells of each track that has any, by its number on the disk.  Two entries are a track if there are more than 42."""
    cyl, heads, _, _ = struct.unpack_from('<II4sI', data, 16); res = cyl >> 30; cyl &= 0x3FFFFFFF; assert data[:15] in (b'MAMEFLOPPYIMAGE', b'MESSFLOPPYIMAGE'), data[:16]
    n = (cyl - 1 << res) + 1 if res else cyl; step = 2 if n > 42 else 1
    for i in range(0, n, step):
        at, size, whole, _ = struct.unpack_from('<IIII', data, 32 + 16 * i * heads)
        if whole: yield i // step + 1, struct.unpack('<%dI' % (whole // 4), zlib.decompress(data[at:at + size]))
def sectors(data):
    disk, faults = {}, []
    for t, cells in tracks(data):
        if t > 35: continue
        cell = TURN / CELLS[speed(t)]; bits, last, now = [], 0, 0
        for turn in (0, 1):                       # twice round, for a sector that crosses the index
            now = turn * TURN
            for c in cells:
                now += c & 0x0FFFFFFF
                if c >> 28 == 0:
                    n = max(1, round((now - last) / cell)); bits.append('0' * (n - 1) + '1'); last = now
        bits = ''.join(bits); at, head = 0, None
        while (at := bits.find('1' * 10, at)) >= 0:
            while at < len(bits) and bits[at] == '1': at += 1
            h = ungcr(bits, at, 6)
            if h is None: h = b''
            if h[:1] == b'\x08' and h[1] == h[2] ^ h[3] ^ h[4] ^ h[5]: head = (h[3], h[2])
            elif ungcr(bits, at, 1) == b'\x07' and head:
                d = ungcr(bits, at, 258)
                if d and len(d) == 258:
                    x = 0
                    for b in d[1:257]: x ^= b
                    if x == d[257]: disk[head] = d[1:257]
                    else: faults.append(head)
                head = None
    return disk, faults
def layout(size): return [(t, s) for t in range(1, 36) for s in range((17, 18, 20 if size == 690 * 256 else 19, 21)[speed(t)])]
def same(mfi, want):
    disk, _ = sectors(mfi); return sum(disk.get(k) == want[i * 256:i * 256 + 256] for i, k in enumerate(layout(len(want))))
if __name__ == '__main__':
    m, want = open(sys.argv[1], 'rb').read(), open(sys.argv[2], 'rb').read(); disk, faults = sectors(m)
    print('%d sectors read, %d of %d the same%s' % (len(disk), same(m, want), len(want) // 256, ', wrong checksums: %s' % sorted(set(faults)) if faults else ''))
