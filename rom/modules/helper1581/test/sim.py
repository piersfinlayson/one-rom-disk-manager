#!/usr/bin/env python3
"""sim.py <disk|faults|bits|all> [c64p|c64n|vic20p|vic20n]: helper1581 and a 1581 on the simulated 6502s of helper/test/sim.c.

disk    a part of a disk is read and written, and each sector compared
faults  bad sectors, a changed disk, protection, a drive that's switched off, and blocks that are lost
side    a job of the DOS that fails before it has set the side
protected  a protected disk, as VICE has it
bits    one wrong bit at each place on the cable where a line is read, both ways. BITS is the step between them, 1 by default

The drive's DOS isn't here. Loading through it is tested in MAME. FAULT=<name> puts a fault in, and then the test has to fail.
"""
import ctypes as C, hashlib, os, random, re, subprocess, sys, tempfile

HERE = os.path.dirname(os.path.abspath(__file__)); M = os.path.dirname(os.path.dirname(HERE)); OUT = M + "/build/helper1581"
HZ = dict(vic20p=1108405, vic20n=1022727, c64p=985248, c64n=1022727)
PAGES = dict(c64=0x74, vic20=0x24); TABLES = {"BASE": 0x1000, "DRIVE": 0x1100, "BUS": 0x1200, "SCREEN": 0x1300, "COMMAND": 0x1400, "CARD": 0x1500}
POLL, CLOCK, PART, RESULT, COMMAND_, LISTEN, DONE = 0x1000, 0x1003, 0x1006, 0x110C, 0x1109, 0x1200, 0x07FF
# What a test requires: each is (file, the text, its fault)
FAULTS = {
    "ready": ("loading.s", "    bit PORT_IN\n    bne refused\n", "    bit PORT_IN\n"),
    "crc": ("jobs.s", "    ora Z_TMP\n    beq block_right", "    beq block_right\n    beq block_right"),
    "drive_crc": ("drive/program.s", "    cmp TAIL + 5, x\n    bne next_get", "    cmp TAIL + 5, x\n    nop\n    nop"),
    "changed": ("drive/program.s", "changed:\n    lda PORTA\n    asl a\n    lda CHANGED", "changed:\n    sec\n    nop\n    nop\n    lda #0"),
    "changed_write": ("drive/program.s", "    bne is_changed\n    lda BUS", "    nop\n    nop\n    lda BUS"),
    "protected": ("drive/program.s", "    beq is_protected\n    lda HOLES", "    nop\n    nop\n    lda HOLES"),
    "missing": ("drive/program.s", "    beq to_disk\n", "    jmp to_disk\n"),
    "holes": ("drive/program.s", "    ora HOLES\n    sta HOLES", "    lda #0\n    sta HOLES"),
    "compare": ("drive/program.s", "    beq wrote_all\n    lda TRIES", "    jmp wrote_all\n    lda TRIES"),
    "one_side": ("jobs.s", "    lda base_sector\n    bne sides_done", "    lda base_sector\n    jmp sides_done"),
    "ahead": ("jobs.s", "    stx msg + 4\nnot_ahead:", "    nop\n    nop\n    nop\nnot_ahead:"),
    "verify": ("drive/program.s", "    sta VERIFY ", ";"),
    "unwritten": ("drive/program.s", "    lda #0\n    sta UNWRITTEN", "    lda #$80\n    sta UNWRITTEN"),
    "buffer": ("drive/program.s", "    sta BUFFER\n", ""),
    "side": ("drive/program.s", "    jsr SET_SIDE\n", ""),
    "half": ("drive/program.s", "    jsr SET_HALF\n", ""),
    "read_again": ("drive/program.s", "    bcc job_ended\n    sta LEFT", "    rts\n    sta LEFT"),
    "sector_first": ("drive/program.s", "    jsr one_sector\nonce:", "once:"),
    "write_again": ("drive/program.s", "    bne is_changed\n    jsr write_job\n    bcs its_error\n", "    bne is_changed\n    jmp its_error\n"),
    "zeros": ("jobs.s", "    sta (Z_SOURCE), y\n    iny\n    bne zero", "    nop\n    nop\n    iny\n    bne zero"),
}


def build(system):
    d = tempfile.mkdtemp(prefix="h1581-"); src = d + "/rom/modules"; subprocess.run(["mkdir", "-p", d + "/rom"], check=True)
    subprocess.run(["rsync", "-a", "--exclude", "build", "--exclude", "test", M + "/", src + "/"], check=True)
    if os.environ.get("FAULT"):
        f, a, b = FAULTS[os.environ["FAULT"]]; p = src + "/helper1581/" + f; t = open(p).read()
        assert t.count(a) >= 1, "the fault's text isn't there"; open(p, "w").write(t.replace(a, b))
    subprocess.run([sys.executable, "-B", src + "/helper1581/build.py", src + "/build/helper1581"], check=True, env=dict(os.environ, quiet="1"), stdout=subprocess.DEVNULL)
    defs = dict(SYSTEM=1 if system == "c64" else 2, PAGE=PAGES[system], ZERO_PAGE=0x54 if system == "c64" else 0x58, VARIABLES=0x7000, UNDER=0xA0)
    for g, a in TABLES.items(): defs[g + "_TABLE"] = a; defs[g + "_MINOR"] = 1
    with open(d + "/m.cfg", "w") as f:
        f.write("MEMORY { " + " ".join("M%d: start = $0000, size = $8000, file = \"%s/m%d\";" % (n, d, n) for n in range(9)) + " }\nSEGMENTS { CODE: load = M0, type = ro; ")
        f.write(" ".join("PART%d: load = M%d, type = ro;" % (n, n) for n in range(1, 9)) + " }\n")
    subprocess.run(["ca65", "-g", "-I", src] + sum((["-D", "%s=%d" % x] for x in defs.items()), []) + ["-o", d + "/m.o", src + "/helper1581/helper1581.s"], check=True)
    subprocess.run(["ld65", "-C", d + "/m.cfg", "-Ln", d + "/m.lab", d + "/m.o"], check=True)
    lab = lambda p: {l.split()[2][1:]: int(l.split()[1], 16) for l in open(p)}
    parts = [open(d + "/m%d" % n, "rb").read() for n in range(9)]; drive = {n: open(src + "/build/helper1581/" + n, "rb").read() for n in ("low", "program", "timing_c64_pal", "timing_c64_ntsc", "timing_vic20_pal", "timing_vic20_ntsc")}
    r = parts, lab(d + "/m.lab"), drive, lab(src + "/build/helper1581/drive.lab"); subprocess.run(["rm", "-rf", d]); return r


class Fail(Exception): pass


class Sim:
    def __init__(s, m, seed=1):
        s.m = m; s.system = m[:-1]; s.r = random.Random(seed); s.l = l = C.CDLL(os.environ.get("SIMLIB", OUT + "/libsim.dylib"))
        B = C.POINTER(C.c_ubyte)
        for f, a, r in [("sim_run", [C.c_double, C.c_char_p, C.c_int], C.c_int), ("sim_new", [C.c_int, C.c_double, C.c_double], None), ("sim_mem", [C.c_int], B), ("sim_time", [C.c_int], C.c_double), ("sim_add", [C.c_double], None),
                        ("sim_err", [], C.c_char_p), ("sim_81", [C.c_char_p], None), ("sim_bad81", [C.c_int], B), ("sim_fm", [C.c_int], B)]: g = getattr(l, f); g.argtypes = a; g.restype = r
        if s.system not in BUILT: BUILT[s.system] = build(s.system)
        s.parts, s.L, drive, s.D = BUILT[s.system]
        l.sim_new(s.system == "vic20", HZ[m], 2e6); s.h = l.sim_mem(0); s.d = l.sim_mem(1)
        s.disk = C.create_string_buffer(s.r.randbytes(819200), 819200); l.sim_81(s.disk); s.was = bytes(s.disk.raw)
        for i in range(0x10000): s.h[i] = 0xAA; s.d[i] = s.r.randrange(256) if i < 0x2000 else 0xFF
        s.put(s.h, PAGES[s.system] << 8, s.parts[0])
        # the DOS: $FF54 does a job, $CBEC waits for a command's end, $CD5A has the number of each error, and the others return
        s.put(s.d, 0xFF54, bytes([0x8D, 0, 0x7F, 0xAD, 1, 0x7F, 0x60])); s.put(s.d, 0xCBF4, bytes([0x8D, 0, 0x60, 0x60])); s.put(s.d, 0xCBEC, bytes([0xAD, 0, 0x60, 0x4A, 0xB0, 0xFA, 0x60])); s.put(s.d, 0xCD5A, bytes([0, 5, 2, 0, 0, 0, 0, 0, 8])); s.put(s.d, 0xCD63, b"\x60"); s.put(s.d, 0xCFC0, bytes.fromhex("f002a9018536ad004029fe05368d004060")); s.put(s.d, 0xCFE3, bytes.fromhex("38e594c92bade00190040902d00229fd8de00160"))
        s.put(s.d, 0xAF24, bytes([0x4C, 0x24, 0xAF])); s.put(s.d, 0xFFFC, bytes([0x24, 0xAF])); s.d[0x77] = 0x28; s.d[0x01E0] = 0xA8
        s.d[0x01F1] = 3; s.d[0x8D] = 0; s.d[0x94] = 1; s.l.sim_dpc(0xAF24); s.traps = bytearray(65536)
        for a in range(0x1000, 0x1600): s.traps[a] = 1
        s.traps[DONE] = 1; s.tb = bytes(s.traps); s.results = {}; s.at = []; s.one = 0
        s.call("start"); s.load_drive(drive); s.h[s.L["has"]] = 0xC8
        for i in range(4): s.idle(20000)
    def load_drive(s, drive):
        s.put(s.d, 0x200, drive["low"]); s.put(s.d, 0x600, drive["timing_%s_%s" % (s.system, "pal" if s.m[-1] == "p" else "ntsc")]); s.put(s.d, 0x700, drive["program"]); s.l.sim_dpc(s.D["start"])
    def put(s, m, a, b): C.memmove(C.addressof(m.contents) + a, bytes(b), len(b))
    def get(s, m, a, n): return bytes(m[a:a + n])
    now = property(lambda s: s.l.sim_time(0))
    def idle(s, us):
        s.l.sim_add(C.c_double(us)); e = s.l.sim_run(s.now, s.tb, 0)
        if e < 0: raise Fail(s.l.sim_err().decode())
    def ret(s, a=0, x=0, c=0):
        g = s.l.sim_hget; sp = g(4); pc = (s.h[0x100 + (sp + 1 & 255)] | s.h[0x100 + (sp + 2 & 255)] << 8) + 1; s.l.sim_hset(pc, a, x, s.r.randrange(256), sp + 2 & 255); s.l.sim_carry(c)
    def call(s, name, A=0, X=0, Y=0, limit=60):
        l = s.l; g = l.sim_hget; l.sim_hset(s.L[name], A, X, Y, 0xED); s.h[0x1EF] = DONE - 1 >> 8; s.h[0x1EE] = DONE - 1 & 255; t0 = s.now
        while 1:
            due = s.at[0][0] if s.at else 1e18; end = t0 + limit * 1e6; e = l.sim_run(min(due, end), s.tb, 1)
            if e == 0 and s.at and due <= end: s.at.pop(0)[1](); continue
            if e < 0: raise Fail(l.sim_err().decode())
            if e == 0: raise Fail("hangs: computer %04X %s, drive %04X %s" % (g(0), s.near(s.L, g(0)), g(6), s.near(s.D, g(6))))
            pc = g(0)
            if pc == DONE:
                if g(4) != 0xEF: raise Fail("stack %02X" % g(4))
                return g(5), g(1)
            if pc == POLL: l.sim_add(C.c_double(60)); s.ret(c=int(s.now > s.stop) if s.stop else 0, a=0x21)
            elif pc == CLOCK: v = int(s.now / 1000); s.ret(v & 255, v >> 8 & 255)
            elif pc == RESULT:
                i, x = g(1), g(2)
                if i in s.results: raise Fail("second result for %d" % i)
                s.results[i] = x; l.sim_add(C.c_double(60)); s.ret(a=0x20 if x and s.one else 0, c=1 if x and s.one else 0)
            elif pc == PART: n = g(3); p = s.parts[n + 1]; s.put(s.h, (PAGES[s.system] + (8 if 2 <= n <= 6 else 5)) << 8, p); l.sim_add(C.c_double(len(p) * 45)); s.ret()
            elif TABLES["BUS"] <= pc < TABLES["BUS"] + 0x12 and s.refuses: s.dos((pc - TABLES["BUS"]) // 3, g(1), g(2))
            elif TABLES["BUS"] <= pc < TABLES["BUS"] + 0x12: s.ret(a=s.dead, c=1)        # no DOS answers
            else: raise Fail("calls %04X" % pc)
    def near(s, T, a): c = [(v, k) for k, v in T.items() if v <= a]; return "%s+%d" % (max(c)[1], a - max(c)[0])
    stop = None; dead = 0x23; refuses = None
    def dos(s, call, a, x):                      # as much of the DOS as a loader uses that refuses.  Once it is over, the DOS turns its fast serial output on for 20 us, which pulls DATA
        last = 0
        if call == 0: s.sa, s.sent = x, b""
        elif call == 1: s.sent += bytes([a])
        elif call == 2 and s.sa == 0x62: s.put(s.d, 0x500, s.sent[255:] + s.sent[:255])
        elif call == 2 and s.sent[:3] == b"M-W": s.put(s.d, s.sent[3] | s.sent[4] << 8, s.sent[6:])
        elif call == 2 and s.sent[:3] == b"M-R": s.reply = s.get(s.d, s.sent[3] | s.sent[4] << 8, s.sent[5] or 256) + b"\r"
        elif call == 2 and s.sent[:2] == b"U3": t = s.now + s.refuses; s.at = [(t, lambda: s.l.sim_ext(0, 1, 0)), (t + 20, lambda: s.l.sim_ext(0, 0, 0))]
        elif call == 4: a, s.reply = s.reply[0], s.reply[1:]; last = int(not s.reply)
        s.l.sim_add(C.c_double(300)); s.ret(a, last)
    def transfer(s, t, first=0, n=40, op=0, flags=0, sset=None, data=None, timeout=20):
        b = bytearray(32); b[1] = 32; b[2] = 8; b[3] = op; b[4] = 1; b[9] = n; b[11] = t; b[15] = first; b[18] = flags; b[19] = timeout; k = sorted(sset) if sset else list(range(n))
        buf = (0x3000 if s.system == "vic20" else 0x4000) + s.r.choice((0, 1, 0x14, 0x80, 0xFF)); b[24] = buf & 255; b[25] = buf >> 8
        if sset: s.put(s.h, 0x3A0, sum(1 << i for i in sset).to_bytes(5, "little")); b[22] = 0xA0; b[23] = 3
        s.put(s.h, 0x340, b); s.results = {}; s.one = flags & 1; s.put(s.h, buf - 1, data and b"\x5C" + data + b"\x5C" or b"\x5C" * (len(k) * 256 + 2)); t0 = s.now
        c, a = s.call("transfer", 0x40, 3, 8); s.took = (s.now - t0) / 1e3; s.retries = s.h[0x340 + 20]; n = s.h[0x340 + 21]; at = s.h[0x340 + 30] | s.h[0x340 + 31] << 8
        s.message = s.get(s.h, at, n).decode("latin1") if c and a == 0x20 else ""
        if s.h[buf - 1] != 0x5C or s.h[buf + 256 * len(k)] != 0x5C: raise Fail("writes outside the buffer")
        s.data = {first + i: s.get(s.h, buf + 256 * j, 256) for j, i in enumerate(k)}; s.ok = [first + i for i in k if s.results.get(i) == 0]; s.failed = [first + i for i in k if s.results.get(i) == 1]
        if op == 0:
            for i in s.ok:
                if s.data[i] != s.sector(t, i): raise Fail("track %d sector %d is reported as right and is wrong" % (t, i))
            for i in s.failed:
                if any(s.data[i]): raise Fail("no zeros")
        return a if c else 0
    def sector(s, t, i, disk=None): at = ((t - 1) * 40 + i) * 256; return (disk or s.disk.raw)[at:at + 256] if disk else s.disk[at:at + 256]
    def write(s, t, first=0, n=40, sset=None, flags=0):
        k = [first + i for i in (sorted(sset) if sset else range(n))]; new = {i: s.r.randbytes(256) for i in k}; before = bytes(s.disk.raw)
        a = s.transfer(t, first, n, 1, flags, sset, b"".join(new.values())); after = bytes(s.disk.raw); s.wrong = [i for i in k if s.sector(t, i, after) != new[i]]
        p = {((t - 1) * 40 + i) for i in k}; s.others = [i for i in range(3200) if i not in p and after[i * 256:i * 256 + 256] != before[i * 256:i * 256 + 256]]
        if any(i in s.wrong for i in s.ok): raise Fail("track %d: sectors %s are reported as written and aren't" % (t, [i for i in s.wrong if i in s.ok]))
        return a


BUILT = {}
def check(ok, what, *more):
    if not ok: raise Fail(what + " " + repr(more))


def disk(m):
    s = Sim(m); r = []; w = []
    for t in (1, 2, 40, 80): a = s.transfer(t); check(a == 0 and len(s.ok) == 40, "read", t, a, s.results, s.retries); check(not s.retries or s.retries == 2, "retries", s.retries); r.append(s.took)
    for t in (3, 79): a = s.write(t); check(a == 0 and not s.wrong and not s.others, "write", t, a, s.wrong, s.others[:5]); w.append(s.took)
    for f, n in ((0, 20), (20, 20), (15, 10), (39, 1), (0, 5)): a = s.transfer(7, f, n); check(a == 0 and len(s.ok) == n, "read", f, n, a)
    for f, n in ((20, 20), (15, 10), (39, 1)): a = s.write(8, f, n); check(a == 0 and not s.wrong and not s.others, "write", f, n, a, s.wrong, s.others[:5])
    a = s.transfer(9, 3, 30, sset={0, 1, 9, 16, 17, 29}); check(a == 0 and len(s.ok) == 6, "set", a); a = s.write(9, 3, 30, {0, 5, 16, 17, 29}); check(a == 0 and not s.wrong and not s.others, "write a set", a, s.wrong, s.others[:5])
    # the next side is read ahead while the PC gets this one, and a changed disk isn't read from the cache
    s = Sim(m); s.transfer(30, 0, 20); s.idle(5e5); j = s.l.sim_jobs81(); a = s.transfer(30, 20, 20); check(a == 0 and s.took < 274 + 20 * 28 - 200, "read ahead", a, s.took); ahead = s.took
    s.idle(5e5); a = s.transfer(50, 5, 3); check(a == 0 and len(s.ok) == 3, "another side than the one read ahead", a)
    s.transfer(60, 0, 20); s.idle(5e5); s.l.sim_out81(); a = s.transfer(60, 20, 20); check(a == 0x13 and not s.ok, "changed after it was read ahead", a)
    s = Sim(m); s.l.sim_bad81(0)[(69 * 40 + 24) // 2] = 5; s.transfer(70, 0, 20); s.idle(5e5); a = s.transfer(70, 20, 20); check(a == 0 and s.failed == [24, 25], "a bad sector after it was read ahead", a, s.failed)
    return "read %.0f ms a track, write %.0f, without the PC.  A side read ahead %.0f" % (sum(r) / len(r), sum(w) / len(w), ahead)


def faults(m):
    s = Sim(m); wrong = []
    def check(ok, *what):
        if not ok: wrong.append(repr(what))
    bad = s.l.sim_bad81(0); spoil = s.l.sim_bad81(1); p = lambda t, sec: ((t - 1) * 40 + sec) // 2
    bad[p(5, 6)] = 5; bad[p(5, 30)] = 2; bad[p(6, 8)] = 5; a = s.transfer(5); check(a == 0 and s.failed == [6, 7, 30, 31] and len(s.ok) == 36, "bad sectors", a, s.failed)
    a = s.transfer(5, flags=1); check(a == 0x20 and s.message == "23,READ ERROR,05,06", "its message", a, s.message); a = s.transfer(5, 20, 20, flags=1); check(s.message == "20,READ ERROR,05,30", "its message", s.message)
    bad[p(7, 12)] = 9; a = s.transfer(7, flags=1); check(a == 0x20 and s.message == "27,READ ERROR,07,12", "a lost byte", a, s.message); bad[p(7, 12)] = 0; a = s.transfer(7); check(a == 0 and len(s.ok) == 40, "after it", a)
    a = s.write(6, 0, 8); check(a == 0 and not s.wrong and not s.others, "a write beside a bad sector", a, s.wrong, s.others); check(bad[p(6, 8)] == 5, "the bad sector was written")
    s.l.sim_wp(0); a = s.write(6, 0, 8); s.l.sim_wp(1); check(a == 0x14 and len(s.wrong) == 8, "protected, beside a bad sector", a)
    a = s.write(6, 9, 1); check(s.failed == [9] or a == 0 and not s.others and not s.wrong, "half of a bad sector", a, s.failed)
    spoil[p(10, 4)] = 1; a = s.write(10); check(a == 0 and not s.wrong, "a sector that's wrong once", a, s.wrong); spoil[p(11, 4)] = 99; a = s.write(11, flags=1); check(a == 0x20 and s.message == "25,WRITE ERROR,11,04", "one that's always wrong", a, s.message)
    spoil[p(11, 4)] = 0
    s.l.sim_wp(0); a = s.write(12); check(a == 0x14 and not s.others and len(s.wrong) == 40, "protected", a); s.l.sim_wp(1)
    s.l.sim_out81(); a = s.transfer(13); check(a == 0x13 and not s.ok, "changed, read", a); a = s.write(13); check(a == 0x13 and len(s.wrong) == 40, "changed, write", a)
    s = Sim(m); s.at = [(s.now + 5e5, s.l.sim_out81)]; a = s.transfer(13); check(a == 0x13, "changed in a read", a); s = Sim(m); s.at = [(s.now + 2e5, s.l.sim_out81)]; a = s.write(13); check(a == 0x13 and len(s.wrong) == 40 and not s.others, "changed in a write", a, s.wrong, s.others[:4])
    s = Sim(m); s.at = [(s.now + 4e5, lambda: s.l.sim_off(1))]; a = s.transfer(14); check(a == 0x21, "switched off", a); check(s.took < 21000, "its time", s.took)
    s = Sim(m); s.at = [(s.now + 2e5, lambda: s.l.sim_off(2))]; a = s.write(14); check(a == 0x21 and len(s.wrong) == 40, "hangs", a)
    s = Sim(m); s.stop = s.now + 4e5; a = s.transfer(15); check(a == 0x21 and s.took < 2600, "stopped", a, s.took); s = Sim(m); s.stop = s.now + 1e5; a = s.write(15); check(a == 0x21 and not s.others and len(s.wrong) in (40, 20), "a stopped write", a, len(s.wrong))
    s.stop = None; s.idle(3e6); a = s.transfer(16); check(a == 0 or a == 0x21, "after it", a)
    for dead in 0x23, 0x21:                     # no DOS to load our program through
        s = Sim(m); s.dead = dead; s.h[s.L["has"]] = 0x40; a = s.write(17); check(a == dead and len(s.wrong) == 40 and not s.results, "a dead drive", a)
    for us in range(18900, 18950, 4):           # a ROM with another sum: the DOS does the request, and soon
        s = Sim(m); s.l.sim_off(1); s.refuses = us; s.h[s.L["has"]] = 0x40
        try: a = s.transfer(18, 0, 20); check(a == 6 and s.took < 1500 and not s.h[s.L["has"]] & 0x40, "another ROM", us, a, s.took)
        except Fail as e: check(False, "another ROM", us, str(e))
    for other, text in (4, b"73,CBM DOS V2.6 1541,00,00"), (0, b"73,SD2IEC V1.0,00,00"):     # another module's drive leaves the bus alone before a load
        s = Sim(m); s.put(s.h, 0x340, bytes(24) + text.ljust(68)); s.h[s.L["has"]] = 0; s.call("identify", 0x40, 3, 8); check(s.h[s.L["has"]] == other, "its mark", text, s.h[s.L["has"]])
        s.h[s.L["drive"]] = 9; s.call("hold_others"); s.idle(2e4); check((s.d[0xED] != 0) == (other != 0), "a hold", text, s.d[0xED])
    if wrong: raise Fail("; ".join(wrong))
    return "ok"


def side(m):
    """a job of the DOS that fails before it has set the side, when another side was used last.  The next try is right, and no other side is read or written"""
    wrong = []; n = 0
    for op in 0, 1:
        for how in 1, 2, 17, 18:                # 17 and 18: twice, so the drive's own routine does the side
            # what was used last, and what fails: another side of the track, both ways, the next track, a far one, and one on the other half of the disk
            for last, now in ((10, 20), (10, 0)), ((10, 0), (10, 20)), ((10, 20), (11, 0)), ((10, 0), (11, 20)), ((10, 20), (60, 0)), ((60, 20), (10, 0)), ((10, 0), (60, 20)):
                for count in 20, 4:             # a whole side, and a part, for which a write reads first
                    s = Sim(m); s.transfer(*last, 4)            # a part, so nothing is read ahead
                    s.l.sim_fail81(how); what = ("write" if op else "read", how, last, now, count)
                    try: a = s.write(*now, count) if op else s.transfer(*now, count)
                    except Fail as e: wrong.append((*what, str(e)[:70])); continue
                    n += 1
                    if not s.l.sim_failed81() and how == 1: wrong.append((*what, "the fault wasn't used"))
                    if how == 17 and last[0] != now[0]:         # the head isn't there, and nothing can be read or written
                        if a or s.ok or op and s.others: wrong.append((*what, "%02X, %d right, %d others" % (a, len(s.ok), len(s.others) if op else 0)))
                        continue
                    if a or len(s.ok) != count: wrong.append((*what, "%02X, %d right" % (a, len(s.ok))))
                    if op and (s.others or s.wrong): wrong.append((*what, "%d wrong, %d others" % (len(s.wrong), len(s.others))))
            # the side that's read ahead fails, and then it or another is used
            for now in (10, 20), (11, 0), (40, 20):
                s = Sim(m); s.l.sim_fail81(0); s.at = [(s.now + 3e5, lambda: s.l.sim_fail81(how))]; s.transfer(10, 0, 20); s.idle(2e6); n += 1
                try: a = s.write(*now, 20) if op else s.transfer(*now, 20)
                except Fail as e: wrong.append(("ahead", op, how, now, str(e)[:70])); continue
                if how > 16: continue
                if a or len(s.ok) != 20 or op and (s.others or s.wrong): wrong.append(("ahead", op, how, now, "%02X" % a, len(s.ok)))
    s = Sim(m); s.write(60, 0, 20); s.l.sim_bad81(0)[(9 * 40 + 24) // 2] = 5; s.write(10, 20, 4); k = s.l.sim_pre81()        # our own write, on the other half of the disk
    if k: wrong.append(("precompensation", k))
    if wrong: raise Fail("%d of %d: %s" % (len(wrong), n, wrong[:4]))
    return "%d jobs that failed first" % n


def protected(m):
    """a protected disk whose bit stays in the status, as in VICE"""
    s = Sim(m); s.l.sim_wp(0); s.l.sim_stick81(1); s.l.sim_bad81(0)[(6 * 40 + 6) // 2] = 5
    for t, f, n in (5, 0, 40), (6, 0, 20), (6, 20, 20), (60, 20, 20), (60, 0, 20), (2, 20, 4), (80, 0, 40): a = s.transfer(t, f, n); check(a == 0 and len(s.ok) == n, "read", t, f, a, len(s.ok))
    a = s.transfer(7, 0, 20); check(a == 0 and s.failed == [6, 7], "a bad sector", a, s.failed)
    a = s.write(8); check(a == 0x14 and not s.others and len(s.wrong) == 40, "write", a); a = s.transfer(8, 0, 20); check(a == 0 and len(s.ok) == 20, "read after it", a)
    return "ok"


def bits(m):
    """a wrong bit at each read of the lines in the two loops that receive, and in the messages"""
    step = int(os.environ.get("BITS", 1)); n = 0; again = 0; shown = {}
    for what, op in ("read", 0), ("write", 1):
        for side, names in (0, ("receive_byte",)), (1, ("get_byte", "bit_")):
            s = Sim(m); tab = s.L if side == 0 else s.D; mem = s.h if side == 0 else s.d
            def reads(s):
                mem = s.h if side == 0 else s.d; port = (0x1F, 0x91) if side == 0 and s.system == "vic20" else (0x00, 0xDD) if side == 0 else (0x01, 0x40); got = []
                for nm in names:
                    a = tab[nm]; got += [x for x in range(a, a + 90) if mem[x] in (0xAD, 0x4D, 0x0D) and (mem[x + 1], mem[x + 2]) == port][:4 if nm != "bit_" else 2]
                return got
            def one(target):
                s = Sim(m); fm = s.l.sim_fm(side)
                for a in reads(s): fm[a] = 1
                s.l.sim_fzero(); s.l.sim_flip(-1, target, (0x01 if s.system == "vic20" else 0x40) if side == 0 and target % 2 else (0x02 if s.system == "vic20" else 0x80) if side == 0 else 0x01 if target % 2 else 0x04)
                a = s.transfer(20, 18, 4) if op == 0 else s.write(20, 18, 4); return s, a
            s, a = one(-1); total = s.l.sim_fcount(); check(a == 0, "without a fault", a)
            for target in range(1, total + 1, step * max(1, total // 400)):
                s, a = one(target); n += 1; check(a == 0 and len(s.ok) == 4 and (op == 0 or not s.wrong and not s.others), "%s, side %d, bit %d" % (what, side, target), a, s.results); again += s.retries > 2
    return "%d wrong bits, every request right, %d with more jobs" % (n, again)


if __name__ == "__main__":
    what = sys.argv[1]; ms = sys.argv[2:] or list(HZ); bad = 0; os.makedirs(OUT, exist_ok=True)
    if "SIMLIB" not in os.environ: lib = OUT + "/libsim.%d" % os.getpid(); subprocess.run(["cc", "-O2", "-w", "-shared", "-fPIC", "-o", lib, M + "/helper/test/sim.c", "-lm"], check=True); os.rename(lib, OUT + "/libsim.dylib")
    for m in ms:
        for f in (disk, faults, side, protected, bits) if what == "all" else (globals()[what],):
            try: print("PASS", m, f.__name__, f(m), flush=True)
            except (Fail, subprocess.CalledProcessError) as e: bad = 1; print("FAIL", m, f.__name__, str(e)[:300], flush=True)
    sys.exit(bad)
