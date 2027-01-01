#!/usr/bin/env python3
"""Check that a module's RAM slot has all the code that the module can reach.

slotcode.py <labels> <map> <ram> <data>

  <labels> and <map> are from ld65 for image 1.  <ram> is what runs from RAM, and <data> what runs in
  place, from $E300.  A slot that a module runs from has only the segments SLOTCODE and SLOTDATA of
  that.  This follows the code from each entry of the module API, through RAM too, and fails if any of
  it uses another address in image 1.

Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
"""

import re
import sys

WINDOW, PLACE, LAST = 0xE000, 0xE300, 0xFFF8        # the back channel and the command page are before PLACE
# What is reached by an address that isn't in an instruction
ALSO = ("call_slot", "bus_waiting", "command", "recover")
# These end what the module does: image 2's code, a module's own, and starting the machine again.  plat.s calls
# draw_message only while image 1's slot is served
ENDS = ("restart", "plat_reboot", "draw_message")

LENGTHS = {}                                        # of each opcode, by its low five bits and exceptions
for op in range(256):
    low, cc = op & 0x1F, op & 3
    if low in (0x0C, 0x0D, 0x0E, 0x19, 0x1C, 0x1D, 0x1E):
        LENGTHS[op] = 3
    elif low in (0x08, 0x0A, 0x18, 0x1A):
        LENGTHS[op] = 1
    else:
        LENGTHS[op] = 2
LENGTHS.update({0x00: 1, 0x20: 3, 0x40: 1, 0x60: 1})
JSR, JMP, JMP_INDIRECT, RTS, RTI = 0x20, 0x4C, 0x6C, 0x60, 0x40
LDA_IMMEDIATE, LDX_IMMEDIATE = 0xA9, 0xA2


def main(labels_path, map_path, ram_path, data_path):
    labels = {m[2]: int(m[1], 16) for m in re.finditer(r"al (\w+) \.(\w+)\n", open(labels_path).read())}
    text = open(map_path).read()
    text = text[text.index("Segment list:"):]
    segments = {m[1]: (int(m[2], 16), int(m[3], 16) + 1) for m in
                re.finditer(r"^(\w+)\s+(\w{6})\s+(\w{6})", text, re.M)}
    memory, have = bytearray(0x10000), [False] * 0x10000
    for path, at in ((ram_path, segments["CODE"][0]), (data_path, PLACE)):
        data = open(path, "rb").read()
        memory[at:at + len(data)] = data
        have[at:at + len(data)] = [True] * len(data)
    end = segments["SLOTDATA"][1]
    code = [segments[n] for n in ("CODE", "IMG2CODE", "SLOTCODE", "ROMCODE")]
    is_code = lambda a: any(s <= a < e for s, e in code)

    missing = [n for n in ALSO + ENDS + ("tables", "tables_end") if n not in labels]
    if missing:
        sys.exit("slotcode.py: there is no %s" % missing[0])
    ends = {labels[n] for n in ENDS} | {labels["image2_page"] - 1}
    table, table_end = labels["tables"], labels["tables_end"]
    todo = [(memory[a + 1] | memory[a + 2] << 8, "entry %d" % ((a - table) // 3))
            for a in range(table, table_end, 3)] + [(labels[n], n) for n in ALSO]
    seen, wrong = set(), {}
    names = sorted((a, n) for n, a in labels.items() if is_code(a))

    def name(a):
        return max((x for x in names if x[0] <= a), default=(0, "?"))[1]

    while todo:
        pc, source = todo.pop()
        before = None
        while pc not in seen and pc not in ends:
            if not have[pc]:
                break
            if pc >= end:
                wrong.setdefault(name(pc), source)
                break
            seen.add(pc)
            op = memory[pc]
            size = LENGTHS[op]
            word = memory[pc + 1] | memory[pc + 2] << 8
            if op & 0x1F == 0x10:                   # a branch
                todo.append((pc + 2 + (memory[pc + 1] ^ 0x80) - 0x80 & 0xFFFF, source))
            elif size == 3 and op != JMP_INDIRECT:
                if op in (JSR, JMP):
                    todo.append((word, name(pc)))
                elif end <= word < LAST and word >= PLACE:
                    wrong.setdefault("$%04X" % word, name(pc))
            if op == LDX_IMMEDIATE and before and before[0] == LDA_IMMEDIATE:
                address = before[1] | memory[pc + 1] << 8       # a routine for command
                if is_code(address) and address in labels.values():
                    todo.append((address, name(pc)))
                elif end <= address < LAST:
                    wrong.setdefault("$%04X" % address, name(pc))
            if op in (JMP, JMP_INDIRECT, RTS, RTI):
                break
            before = (op, memory[pc + 1])
            pc += size
    for what, source in sorted(wrong.items()):
        print("slotcode.py: %s is not in a module's slot, and %s uses it" % (what, source))
    if wrong:
        sys.exit(1)
    start = segments["SLOTCODE"][0]
    print("Free: %5d bytes in a module's slot for the code behind the entries, which is %d bytes" % (
        segments["ROMCODE"][0] - end, end - start))


if __name__ == "__main__":
    main(*sys.argv[1:])
