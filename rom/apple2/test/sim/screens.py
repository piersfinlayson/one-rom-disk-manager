#!/usr/bin/env python3
"""Check the screens that requests.c saved.

screens.py <build directory> <machine>

Each is hi-res page 2.  A cell is the character of the ROM's font that is the same, or ? for
none, and a track of the map is the character below for its shape.  On a II with 32 or 16 KB of RAM
it is the text page, in capitals, and a track is in reverse for # and X, . for | and # for =.

Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
"""

import re
import sys

BUILD, MACHINE = sys.argv[1:]
II, SMALL = MACHINE.startswith("apple2-") or MACHINE == "apple2", MACHINE.startswith("apple2-")
NAME = "Apple II:" if II else "Apple IIc:" if MACHINE == "apple2c" else "Apple IIe:"
IMAGE = "2 KB" if II else "8 KB" if MACHINE == "apple2e" else "16 KB"
FOOT = "Space: Next screen    @ 2026 piers.rocks"
IDLE = ("Connected", "Idle")
SHAPES = {bytes([0x03] * 8): "|", bytes([0x1F] * 8): "#",
          bytes([0x1F, 0x1F, 0, 0] * 2): "=", bytes([0x1B, 0x1B, 0x0E, 0x0E, 0x0E, 0x1B, 0x1B, 0]): "X"}

with open(BUILD + "/screens.inc") as f:
    text = f.read().split("font:\n")[1].split("\n\n")[0]
font = bytes(int(b, 16) for b in re.findall(r"\$([0-9A-F]{2})", text))
glyphs = {font[i * 8:i * 8 + 8]: chr(i + 32) if i < 95 else "@" for i in range(96)}
bad = 0


def cell(data, col, line):
    return bytes(data[(y & 7) * 0x400 + (y >> 3 & 7) * 0x80 + (y >> 6) * 0x28 + col] for y in range(line, line + 8))


TRACKS = {0x20: "#", 0x18: "X", 0xAE: "|", 0xA3: "="}


def text_row(data, row):
    at = (row & 7) * 0x80 + (row >> 3) * 0x28
    return data[at:at + 40]


def text(data, row):
    return "".join(chr(c & 0x3F | (0x40 if not c & 0x20 else 0)) for c in text_row(data, row)).rstrip()


def check_text(name, wanted):
    global bad
    with open("%s/sim/%s/screen-%s.bin" % (BUILD, MACHINE, name), "rb") as f:
        data = f.read()
    wanted = {76: None, **wanted, 23: r"SPACE: NEXT SCREEN  \(C\) 2026 PIERS\.ROCKS"}
    for at, want in wanted.items():
        if want is None or at > 84:
            continue
        if at > 23:                                 # both of the map's rows
            got = "".join(TRACKS.get(c, " ") for c in text_row(data, 10)).rstrip()
            if text_row(data, 11) != text_row(data, 10):
                got = "two different rows"
        else:
            got, want = text(data, at), re.sub(r"\\.|[a-z]", lambda m: m[0].upper() if len(m[0]) == 1 else m[0], want)
        if not re.fullmatch(want, got):
            bad += 1
            print("FAIL %s: %s %d has \"%s\", not \"%s\"" % (name, "row" if at < 24 else "line", at, got, want))


def check(name, wanted):
    """wanted is a list of a row, or a line and "map", and what is there."""
    global bad
    if SMALL:
        return check_text(name, wanted)
    with open("%s/sim/%s/screen-%s.bin" % (BUILD, MACHINE, name), "rb") as f:
        data = f.read()
    for at, want in list(wanted.items()) + [(23, FOOT)]:
        if at > 23:
            got = "".join(SHAPES.get(cell(data, c, at), " ") for c in range(40)).rstrip()
        else:
            got = "".join(glyphs.get(cell(data, c, at * 8), "?") for c in range(40)).rstrip()
        if not re.fullmatch(want, got):
            bad += 1
            print("FAIL %s: %s %d has \"%s\", not \"%s\"" % (name, "row" if at < 24 else "line", at, got, want))


def rows(first, texts):
    return {first + i: re.escape(t) for i, t in enumerate(texts)}


def about(ram, foot):
    v = lambda a, b: a.ljust(20) + b
    return {**rows(3, [NAME, v("Processor", "6502"), v("RAM", ram), v("Image", IMAGE)]),
            **rows(8, ["Versions:", v("Disk Manager ROM", "0.1.0"), v("Protocol", "1.0"),
                       v("One ROM firmware", "0.8.2"), v("RBCP", "0.1.5")]),
            **rows(14, ["Errors since reset:", v("Bad frames", "0"), v("RBCP resets", "0")]),
            18: "https://onerom.org/u/dm", **foot}


def activity(read, errors):
    return {15: "Activity since reset:", 16: "Read {16}" + read, 17: "Written {13}0 KB", 18: "Errors {14}" + errors}


idle = rows(20, IDLE)
ONE = rows(3, ["S6D1  Disk II", "S6D2  Not detected", "", ""])
if MACHINE == "apple2c":                    # One ROM doesn't have Apple's ROM in the simulator
    ONE = rows(3, ["S5D1  Apple ROM image not found", "S6D1  Disk II", "S6D2  Not detected", ""])
FOUR = rows(3, ["S5D1  3.5 inch disk", "S6D1  Disk II", "S6D2  Not detected", "S7D1  Hard disk"])
RATE = r"\d+\.\d KB/s"
check("home", {11: ".{18}Disk Manager", 14: ".{18}onerom.org/u/dm", **idle})
check("drives-0", {**ONE, 8: "Floppy disk map:", 76: "", **activity("0 KB", "0"), **idle})
RAM = MACHINE[7:] + " KB" if SMALL else "48 KB" if II else "64 KB"
check("about-0", about(RAM, idle))
check("drives", {**ONE, 8: "Floppy disk map: S6D1", 76: "  " + "#" * 9 + "X" + "#" * 7 + "=" + r"\|" * 17,
                 84: "  " + "#" * 9 + "X" + "#" * 7 + "=" + r"\|" * 17, 92: "  " + "#" * 9 + "X" + "#" * 7 + "=" + r"\|" * 17,
                 13: "  0         10        20        30  34", **activity("68 KB" if MACHINE == "apple2-16" else "67 KB", "1"), 20: "Reading S6D1 track 17", 21: RATE})
check("drives-read", {76: "  " + "#" * 9 + "X" + "#" * 8 + r"\|" * 17})
check("about", about(RAM, {20: "Reading S6D1 track 17", 21: RATE}))
check("about-idle", about(RAM, idle))
check("home-busy", {11: ".{18}Disk Manager", 20: "Reading S6D1 track 34"})
check("drives-40", {**ONE, 8: "Floppy disk map: S6D1", 76: r"\|" * 38 + r"#\|", 13: "0         10        20        30      39"})
if MACHINE != "apple2c" and not SMALL:       # which have no drives on cards
    check("home-4", idle)
    check("drives-4-0", {**FOUR, 8: "Floppy disk map:", 76: "", **idle})
    check("about-4-0", about("64 KB", idle))
    check("drives-4", {**FOUR, 8: "Floppy disk map: S5D1", 76: "    " + "#" * 9 + "X" + "#" * 20, 88: "    ####=" + r"\|" * 25,
                       100: "    " + r"\|" * 20, **activity(r"\d+ KB", "1"), 20: "Reading S5D1 track 34", 21: RATE})
    check("drives-hard", {20: "Reading S7D1", 8: "Floppy disk map: S5D1"})
print("the screens on %s: %s" % (MACHINE, "%d wrong" % bad if bad else "all right"))
sys.exit(bad != 0)
