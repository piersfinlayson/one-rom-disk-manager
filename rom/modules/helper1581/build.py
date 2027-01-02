#!/usr/bin/env python3
"""build.py <out dir>: the 1581's loader and program for helper1581.s.

The files are loader, program, and timing_<system>_<pal|ntsc>, which is the program's first page. The last 6 bytes of a
timing page make the loader's check 0 after it, so that any of them fits the program, whose last 6 do the same."""
import os, re, subprocess, sys

H = os.path.dirname(os.path.abspath(__file__)); D = H + "/drive"; out = os.path.abspath(sys.argv[1]); os.makedirs(out, exist_ok=True)
CLOCK = {"c64_pal": 0.985248, "c64_ntsc": 1.022727, "vic20_pal": 1.108405, "vic20_ntsc": 1.022727}   # MHz
GAP = 34                        # cycles from the computer's edge to its first sample, as in cable.s
PAIRS = (0, 18, 33, 48, 66)     # when each two bits of a byte that it receives start.  The first two start 10.5 before their sample
# From the edge to the first two bits that it sends, and the middle of each two after that
SENDS = {"c64": (15, (7, 22, 37, 55, 74)), "vic20": (17, (7, 21, 35, 54, 74))}
SEEN = 5.5                      # cycles until the drive has seen the edge, in the middle
# The bits of a byte in the computer's two lines, CLK and DATA, in the order that they're sent
RECEIVED = {"c64": ((0, 1), (2, 3), (4, 5), (6, 7)), "vic20": ((6, 7), (4, 5), (2, 3), (0, 1))}
SENT = {"c64": ((4, 5), (6, 7), (2, 3), (0, 1)), "vic20": ((0, 4), (1, 5), (2, 6), (3, 7))}
PLACE = ((3, 1), (2, 0), (7, 5), (6, 4))                    # where the drive's loops have them


def run(*a): subprocess.run(a, check=True, cwd=out)


def steps(times): return [round(b) - round(a) for a, b in zip(times, times[1:])]


def check(b, state, seal=False):    # the loader's check after the bytes b.  With seal the last 6 make it 0
    s, prev, carry, col = state
    for i in range(len(b)):
        if seal and i >= len(b) - 6: b[i] = s[col] ^ prev
        v = (b[i] ^ s[col] ^ prev) << 1 | carry; carry = v >> 8; s[col] = prev = v & 255; col = (col + 1) % 5
    assert not seal or not any(s) and not carry
    return s, prev, carry, col


run("ca65", "-g", "-o", "program.o", D + "/program.s")
pages = lambda name: bytearray(open(out + "/drive." + name, "rb").read())
for name, mhz in CLOCK.items():
    f = 2 / mhz; system = name.split("_")[0]; d = {}
    sends = steps([x * f for x in PAIRS]); d["SEND_FIRST"] = round((GAP - 10.5) * f - SEEN)
    first, middles = SENDS[system]
    gets = steps([x * f for x in middles]); d["GET_FIRST"] = round((first + middles[0]) * f - SEEN)
    d.update({"SEND_%d" % i: n for i, n in enumerate(sends)}); d.update({"GET_%d" % i: n for i, n in enumerate(gets)})
    for i in range(4):
        for at, sent, got in zip(PLACE[i], RECEIVED[system][i], SENT[system][i]):
            d["S_%d" % at] = 1 << sent; d["G_%d" % got] = 1 << at
    run("ca65", "-g", *sum((["-D", "%s=%d" % x] for x in d.items()), []), "-o", "timing.o", D + "/timing.s")
    run("ld65", "-C", D + "/drive.cfg", "-o", "drive", "-m", "drive.map", "-Ln", "drive.lab", "timing.o", "program.o")
    low = pages("low"); page = pages("timing"); program = pages("program")
    assert len(low) == 512 and len(program) == 1280 and not any(program[-6:])
    state = check(low, ([255] * 5, 255, 1, 0)); state = check(page, state, True); check(program, state, True)
    open(out + "/timing_" + name, "wb").write(page); open(out + "/low", "wb").write(low); open(out + "/program", "wb").write(program)
    if "quiet" not in os.environ: print(name, d)
labels = {l.split()[2][1:]: int(l.split()[1], 16) for l in open(out + "/drive.lab")}
sizes = dict(re.findall(r"^(\w+) +\w{6} +\w{6} +(\w{6}) ", open(out + "/drive.map").read(), re.M)); print({k: int(v, 16) for k, v in sizes.items()})
run("ca65", "-D", "START=%d" % labels["start"], "-o", "loader.o", D + "/loader.s"); run("ld65", "-C", D + "/loader.cfg", "-o", "loader", "loader.o")
