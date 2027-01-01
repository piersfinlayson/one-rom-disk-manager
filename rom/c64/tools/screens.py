#!/usr/bin/env python3
"""Make the bitmaps of the C64's screens: the tabs, the state, the logo and the title.

screens.py <font> <title> <logo> <include>

  <font> is the Amiga's font_bar.s, <title> its adm_title.bin, and <logo> the logo.bin of
  the RBCP repo's amiga-boot.  <include> is written for ca65.

A bitmap is a rectangle of 8 by 8 cells, a column of cells at a time from the top, because
that packs smaller than rows.  A cell's 8 bytes are together, as the VIC-II has them.  The text is drawn by the disk manager, from the C64's own
characters, so none of those are here.

Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
"""

import re
import sys

COLS = 40
BLACK, YELLOW, DARK, LIGHT = 0, 7, 11, 15

# The tabs' first pixels, on a column of cells.
TABS = (("Home", 0), ("Drives", 56), ("About", 120))
STATES = ("Not connected", "Connected", "Error", "Suspended")
STATE_END = 319                         # the pixel after the state's last
DOT_DX, DOT_Y, DOT_SIZE = 10, 6, 6

# The logo's pens, and where it and the title are.  The logo's first row and column aren't
# drawn.
PEN_YELLOW, PEN_DARK, PEN_LIGHT = 2, 4, 5
LOGO_W, LOGO_H, LOGO_WORDS = 112, 92, 8
LOGO_X, LOGO_Y = -1, 45
LOGO_HIDDEN = {(107, 73), (107, 75), (108, 75)}     # the Amiga's title covers these
TITLE_W, TITLE_H, TITLE_WORDS = 160, 19, 11
TITLE_X, TITLE_Y = 133, 67

SPRITE_W, SPRITE_H = 24, 21


def fail(text):
    sys.exit("screens.py: " + text)


class Font:
    """The mid and full levels of the Amiga's font.  Its faint level is too much for one colour."""

    def __init__(self, path):
        text = open(path).read()
        self.levels = []
        for level in (2, 3):
            part = text[text.index("font_bar_%d:" % level):]
            if level < 3:
                part = part[:part.index("font_bar_%d:" % (level + 1))]
            self.rows, self.left = map(int, re.search(r"DC\.W\s+(\d+),(\d+)", part).groups())
            widths = [int(v) for line in re.findall(r"DC\.B\s+([\d,]+)", part)
                      for v in line.split(",")]
            self.widths = widths[:96]
            self.levels.append([int(v, 16) for v in re.findall(r"\$([0-9A-Fa-f]{8})", part)])

    def width(self, text):
        return sum(self.widths[ord(c) - 32] for c in text)

    def draw(self, pixels, x, y, text):
        for c in text:
            k = ord(c) - 32
            for level in self.levels:
                for row in range(self.rows):
                    bits = level[k * self.rows + row]
                    pixels.update((x + b - self.left, y + row)
                                  for b in range(32) if bits >> (31 - b) & 1)
            x += self.widths[k]


def planes(path, width, height, words):
    """The pen of each pixel of an Amiga object with 4 bitplanes."""
    data = open(path, "rb").read()
    if len(data) != words * 2 * 4 * height:
        fail("%s isn't %d by %d pixels" % (path, width, height))
    pens = {}
    for y in range(height):
        for x in range(width):
            at = y * words * 8 + x // 8
            pens[x, y] = sum((data[at + p * words * 2] >> (7 - x % 8) & 1) << p
                             for p in range(4))
    return pens


def cells(pixels, col, row, cols, rows):
    out = bytearray()
    for cx in range(col, col + cols):
        for cy in range(row, row + rows):
            for y in range(cy * 8, cy * 8 + 8):
                out.append(sum(128 >> b for b in range(8) if (cx * 8 + b, y) in pixels))
    return bytes(out)


def bounds(pixels):
    xs, ys = [x for x, _ in pixels], [y for _, y in pixels]
    return min(xs), min(ys), max(xs), max(ys)


def two_colours(colours, covered, col, row, cols, rows):
    """A bitmap, a mask of the pixels in it that can be either colour, and its colours.  Each
    cell keeps its two commonest, black first.  The pixels in covered are under a sprite."""
    bitmap, either, matrix = bytearray(), bytearray(), bytearray()
    for cx in range(col, col + cols):
        for cy in range(row, row + rows):
            cell = [colours.get((x, y), BLACK) for y in range(cy * 8, cy * 8 + 8)
                    for x in range(cx * 8, cx * 8 + 8)]
            count = {}
            for y in range(8):
                for x in range(8):
                    if (cx * 8 + x, cy * 8 + y) not in covered:
                        c = cell[y * 8 + x]
                        count[c] = count.get(c, 0) + 1
            best = sorted(count, key=lambda c: -count[c])[:2] or [BLACK]
            back = best[0]
            fore = best[1] if len(best) > 1 else BLACK
            if BLACK in (back, fore) and back != BLACK:
                back, fore = fore, back
            matrix.append(fore << 4 | back)
            for y in range(8):
                bitmap.append(sum(128 >> b for b in range(8)
                                  if cell[y * 8 + b] == fore != back))
                either.append(sum(128 >> b for b in range(8)
                                  if (cx * 8 + b, cy * 8 + y) in covered))
    return bitmap, either, bytes(matrix)


def repeat(bitmap, either):
    """The bitmap with the pixels in either chosen to repeat as much as they can of what is
    before them, so that it packs smaller."""
    out = []
    while len(out) < len(bitmap):
        at, best = len(out), []
        for start in range(at):
            run = []
            while at + len(run) < len(bitmap):
                k = len(run)
                b = (out[start:] + run)[k] if start + k >= at else out[start + k]
                if (b ^ bitmap[at + k]) & ~either[at + k]:
                    break
                run.append(b)
            if len(run) >= len(best):
                best = run
        out += best if len(best) > 1 else [bitmap[at] & ~either[at]]
    return bytes(out)


def main(font_path, title_path, logo_path, include):
    out = ["; Generated by tools/screens.py.  Edit the generator and run it again, not this file.",
           ""]

    def bytes_of(label, data):
        out.append("%s:" % label)
        for i in range(0, len(data), 16):
            out.append("    .byte " + ", ".join("$%02X" % b for b in data[i:i + 16]))
        out.append("")

    def equate(name, value):
        out.append("%-16s = %d" % (name, value))

    font = Font(font_path)

    pixels = set()
    for name, x in TABS:
        font.draw(pixels, x + 1, 0, name)
    tab_cols = bounds(pixels)[2] // 8 + 1
    equate("TABS_COLS", tab_cols)
    for name, x in TABS:
        equate("TAB_%s" % name.upper(), x // 8)
        equate("TAB_%s_COLS" % name.upper(), (font.width(name) + 9) // 8)

    states = []
    for name in STATES:
        pixels = set()
        x = STATE_END - font.width(name)
        font.draw(pixels, x, 0, name)
        for dy in range(DOT_SIZE):
            for dx in range(DOT_SIZE):
                half = (DOT_SIZE - 1) / 2
                if (dx - half) ** 2 + (dy - half) ** 2 <= 8.5:
                    pixels.add((x - DOT_DX + dx, DOT_Y + dy))
        states.append((name.replace(" ", "_").lower(), pixels, bounds(pixels)[0] // 8))
    first = min(col for _, _, col in states)
    equate("STATE_COL", first)
    out.append("")

    pens = {(x, y): pen for (x, y), pen in planes(logo_path, LOGO_W, LOGO_H, LOGO_WORDS).items()
            if x and y}
    ring = {(x + LOGO_X, y + LOGO_Y) for (x, y), pen in pens.items() if pen == PEN_YELLOW}
    colours = {(x + LOGO_X, y + LOGO_Y): {PEN_DARK: DARK, PEN_LIGHT: LIGHT}[pen]
               for (x, y), pen in pens.items()
               if pen in (PEN_DARK, PEN_LIGHT) and (x + LOGO_X, y + LOGO_Y) not in LOGO_HIDDEN}
    x0, y0, x1, y1 = bounds(ring)
    if x1 - x0 >= 2 * SPRITE_W or y1 - y0 >= 4 * SPRITE_H:
        fail("the logo's ring is bigger than 8 sprites")
    sprites = bytearray(8 * 64)
    for x, y in ring:
        n = (y - y0) // SPRITE_H * 2 + (x - x0) // SPRITE_W
        dx = (x - x0) % SPRITE_W
        sprites[n * 64 + (y - y0) % SPRITE_H * 3 + dx // 8] |= 128 >> dx % 8
    equate("RING_X", x0)
    equate("RING_Y", y0)
    rows = (LOGO_Y + LOGO_H - 1) // 8 - LOGO_Y // 8 + 1
    equate("LOGO_ROW", LOGO_Y // 8)
    equate("LOGO_ROWS", rows)
    equate("LOGO_COLS", LOGO_W // 8)
    logo, either, matrix = two_colours(colours, ring, 0, LOGO_Y // 8,
                               LOGO_W // 8, rows)

    pens = planes(title_path, TITLE_W, TITLE_H, TITLE_WORDS)
    ink = {(x + TITLE_X, y + TITLE_Y) for (x, y), pen in pens.items() if pen}
    x0, y0, x1, y1 = bounds(ink)
    col, row = x0 // 8, y0 // 8
    cols, rows = x1 // 8 - col + 1, y1 // 8 - row + 1
    equate("TITLE_COL", col)
    equate("TITLE_ROW", row)
    equate("TITLE_COLS", cols)
    equate("TITLE_ROWS", rows)
    out.append("")
    title = cells(ink, col, row, cols, rows)

    pixels = set()
    for name, x in TABS:
        font.draw(pixels, x + 1, 0, name)
    def states_of(names):
        for name, pix, _ in states:
            if name in names:
                bytes_of("bm_" + name, cells(pix, first, 0, COLS - first, 2))

    out.append("; What Home displays before a session can be open")
    out.append(".macro SCREENS_HOME")
    # This order packs smallest.
    bytes_of("bm_logo", repeat(logo, either))
    bytes_of("bm_ring", bytes(sprites))
    bytes_of("bm_title", title)
    bytes_of("bm_logo_colours", matrix)
    states_of(("error",))
    states_of(("not_connected",))
    bytes_of("bm_tabs", cells(pixels, 0, 0, tab_cols, 2))
    out.append(".endmacro")
    out.append("")
    out.append(".macro SCREENS_REST")
    states_of(("connected", "suspended"))
    out.append(".endmacro")
    with open(include, "w") as f:
        f.write("\n".join(out) + "\n")


if __name__ == "__main__":
    if len(sys.argv) != 5:
        fail("usage: screens.py <font> <title> <logo> <include>")
    main(*sys.argv[1:])
