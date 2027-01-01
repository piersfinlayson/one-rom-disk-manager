#!/usr/bin/env python3
"""Compress a disk manager for its ROM image.

../unpack.s unpacks it to RAM.  The input files are packed as one.

The packed data are whole bytes, and bytes that are read a bit at a time, high
bit first.  Both come from one stream, in the order the unpacker reads them.  A
number is stored as its bits below the highest, each after a 0, and then a 1.

  Literals     the number of bytes, then the bytes
  Repeat       a length, copied from the last offset back
  Match        the offset less 1: what is above its low 7 bits plus 1 as a number, then
               a byte with those 7 bits, and in bit 0 the first bit of the next number.
               Then the rest of that number, the length less 1.

Literals come first.  After literals, a bit is 0 for a repeat and 1 for a match.
After either, a bit is 0 for literals and 1 for a match.

pack() and unpack() can also take what is in RAM before the data, which a match can
copy from.  It is a list of bytes, and None for each that isn't known.

Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
"""

import argparse
import sys

LITERALS_MAX = 255                      # the longest a number can be
LENGTH_MAX = 255
OFFSET_MAX = 255 << 7                   # so that what is above its low 7 bits fits in a number
KEPT = 8                                # last offsets kept for each position


def number_bits(n):
    return 2 * n.bit_length() - 1


def parse(data, before=()):
    """The cheapest tokens found, as (kind, length, offset)."""
    n = len(data)
    # For each position, after literals and after a match: the cost and the step
    # that led there, for each last offset.
    best = [({}, {}) for _ in range(n + 1)]
    best[0][1][1] = (0, None)
    seen = {}
    start_at, data = len(before), [*before, *data]
    for p in range(start_at - 1):
        seen.setdefault(tuple(data[p:p + 2]), []).append(p - start_at)

    def step(to, state, offset, cost, came):
        old = best[to][state].get(offset)
        if old is None or cost < old[0]:
            best[to][state][offset] = (cost, came)

    for p in range(n):
        for state in best[p]:
            for offset in sorted(state, key=lambda o: state[o][0])[KEPT:]:
                del state[offset]

        matches, longest = [], 1
        # The first token is always literals, so there is no match at 0.
        for q in reversed(seen.get(tuple(data[start_at + p:start_at + p + 2]), []) if p else []):
            if p - q > OFFSET_MAX:
                break
            length = 2
            while p + length < n and length < LENGTH_MAX and \
                    data[start_at + q + length] == data[start_at + p + length]:
                length += 1
            if length > longest:
                matches.append((p - q, length))
                longest = length

        for state in (0, 1):
            for offset, (cost, _) in best[p][state].items():
                if state == 1:
                    for k in range(1, min(LITERALS_MAX, n - p) + 1):
                        step(p + k, 0, offset, cost + 1 + number_bits(k) + 8 * k,
                             (p, state, offset, "literals", k))
                else:
                    k = 0
                    while p + k < n and k < LENGTH_MAX and offset <= p + start_at and \
                            data[start_at + p + k - offset] == data[start_at + p + k]:
                        k += 1
                        step(p + k, 1, offset, cost + 1 + number_bits(k),
                             (p, state, offset, "repeat", k))
                for back, length in matches:
                    start = 8 + number_bits((back - 1 >> 7) + 1)
                    for k in range(2, length + 1):
                        step(p + k, 1, back, cost + start + number_bits(k - 1),
                             (p, state, offset, "match", k))
        seen.setdefault(tuple(data[start_at + p:start_at + p + 2]), []).append(p)

    _, state, offset = min((cost, state, offset) for state in (0, 1)
                           for offset, (cost, _) in best[n][state].items())
    tokens, p = [], n
    while p:
        p, was, last, kind, k = best[p][state][offset][1]
        tokens.append((kind, k, offset))
        state, offset = was, last
    return tokens[::-1]


class Writer:
    def __init__(self):
        self.out, self.at, self.mask = bytearray(), None, 0

    def bit(self, b):
        if not self.mask:
            self.at, self.mask = len(self.out), 0x80
            self.out.append(0)
        if b:
            self.out[self.at] |= self.mask
        self.mask >>= 1

    def bits(self, n):
        """A number, a bit at a time."""
        for i in range(n.bit_length() - 2, -1, -1):
            yield 0
            yield n >> i & 1
        yield 1

    def number(self, n):
        for b in self.bits(n):
            self.bit(b)


def pack(data, before=()):
    w, p = Writer(), 0
    for i, (kind, k, offset) in enumerate(parse(data, before)):
        if i:
            w.bit(kind == "match")
        if kind == "match":
            w.number((offset - 1 >> 7) + 1)
            first, *rest = w.bits(k - 1)
            w.out.append((offset - 1 & 0x7F) << 1 | first)
            for b in rest:
                w.bit(b)
        else:
            w.number(k)
        if kind == "literals":
            w.out += data[p:p + k]
        p += k
    return bytes(w.out)


def unpack(packed, length, before=()):
    """What boot.s does."""
    out, at, bits = list(before), 0, []
    length += len(before)

    def byte():
        nonlocal at
        at += 1
        return packed[at - 1]

    def bit():
        if not bits:
            b = byte()
            bits.extend(b >> i & 1 for i in range(7, -1, -1))
        return bits.pop(0)

    def number(first=None):
        n = 1
        while not (bit() if first is None else first):
            n, first = n << 1 | bit(), None
        return n

    def match():
        high, low = number() - 1, byte()
        return (high << 7) + (low >> 1) + 1, number(low & 1) + 1

    def copy(k):
        for _ in range(k):
            out.append(out[-offset])

    offset, literals = 1, True
    while len(out) < length:
        if literals:
            out.extend(byte() for _ in range(number()))
            literals = False
            if len(out) < length and not bit():
                copy(number())
            elif len(out) < length:
                offset, k = match()
                copy(k)
        elif not bit():
            literals = True
        else:
            offset, k = match()
            copy(k)
    return bytes(out[len(before):])


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("output")
    parser.add_argument("input", nargs="+")
    args = parser.parse_args()
    data = b""
    for path in args.input:
        with open(path, "rb") as f:
            data += f.read()
    packed = pack(data)
    if unpack(packed, len(data)) != data:
        sys.exit("pack.py: the packed data don't unpack")
    with open(args.output, "wb") as f:
        f.write(packed)
    print("Packed: %d bytes to %d" % (len(data), len(packed)))


if __name__ == "__main__":
    main()
