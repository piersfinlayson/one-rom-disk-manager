#!/usr/bin/env python3
"""sim.py <dos|track|disk|faults> <vic20p|vic20n|c64p|c64n> [--rom 03|05|jiffy path] [--tracks 1-35] ...: the helper on the simulated 6502s."""
import argparse, ctypes as C, hashlib, json, math, os, random, re, sys
import faulty
H = os.path.dirname(os.path.abspath(__file__)); ROMS = os.environ.get('DRIVE_ROMS', '') + '/'  # the directory with the drives' ROM files
HZ = dict(vic20p=1108405, vic20n=1022727, c64p=985248, c64n=1022727)
GCR = [10, 11, 18, 19, 14, 15, 22, 23, 9, 25, 26, 27, 13, 29, 30, 21]
SIZE = {21: 7692, 19: 7142, 18: 6666, 17: 6250}
sectors = lambda t: 21 if t < 18 else 19 if t < 25 else 18 if t < 31 else 17
def gcr(b):
    out = b''
    for i in range(0, len(b), 4):
        v = 0
        for x in b[i:i + 4]: v = v << 10 | GCR[x >> 4] << 5 | GCR[x & 15]
        out += v.to_bytes(5, 'big')
    return out
def xor(b):
    x = 0
    for v in b: x ^= v
    return x
STEP = [1]                                   # from a sector to the next one round the track, less than the sectors on any track
GAPS = [9, 8]                                # after a header and after a sector.  The DOS's format leaves 4 at least
def track_bits(t, data, id_, faults):
    if -1 in faults: return b'\x55' * SIZE[sectors(t)]
    out = b''
    for s in ((i * STEP[0]) % sectors(t) for i in range(sectors(t))) if math.gcd(STEP[0], sectors(t)) == 1 else range(sectors(t)):
        f = faults.get(s); i1, i2 = id_
        if f == 'ID': i1 ^= 1
        if f == 'IDs': i1 ^= 1; i2 ^= 1          # with the same checksum
        d = data[s]
        out += b'\xff' * 5 + gcr(bytes([0 if f == 20 else 8, s ^ t ^ i1 ^ i2 ^ (f == 'checksum'), s, t, i2, i1, 15, 15])) + b'\x55' * GAPS[0]
        out += b'\xff' * 5 + gcr(bytes([0 if f == 22 else 7]) + d + bytes([xor(d) ^ (f == 23), 0, 0])) + b'\x55' * GAPS[1]
    return out + b'\x55' * (SIZE[sectors(t)] - len(out))
DEC = {format(c, '05b'): i for i, c in enumerate([10, 11, 18, 19, 14, 15, 22, 23, 9, 25, 26, 27, 13, 29, 30, 21])}
class Fail(Exception): pass
class Halt(Exception): pass
class Sim:
    def __init__(s, m, rom='05', speed=1.0, seed=1, quiet=False):
        s.m = m; s.vic = m.startswith('vic'); s.name = 'vic20' if s.vic else 'c64'; s.r = random.Random(seed)
        s.l = l = C.CDLL(os.environ.get('SIMLIB', H + '/libsim.dylib'))
        for f, a, r in [('sim_write', [C.c_double, C.c_int], None), ('sim_angle', [C.c_double], None), ('sim_get', [C.c_int, C.c_char_p], C.c_int), ('sim_disk', [C.c_double, C.c_double, C.c_double], None), ('sim_run', [C.c_double, C.c_char_p, C.c_int], C.c_int), ('sim_new', [C.c_int, C.c_double, C.c_double], None), ('sim_mem', [C.c_int], C.POINTER(C.c_ubyte)), ('sim_time', [C.c_int], C.c_double),
                        ('sim_add', [C.c_double], None), ('sim_err', [], C.c_char_p), ('sim_logt', [C.c_int], C.c_double), ('sim_track', [C.c_int, C.c_char_p, C.c_int, C.c_int], None), ('sim_tm', [C.c_int], C.POINTER(C.c_ubyte)), ('sim_tt', [C.c_int], C.c_double), ('sim_motor', [C.c_int], C.c_double), ('sim_fm', [C.c_int], C.POINTER(C.c_ubyte))]:
            g = getattr(l, f); g.argtypes = a; g.restype = r
        l.sim_new(int(s.vic), HZ[m], 1e6 * speed); s.h = l.sim_mem(0); s.d = l.sim_mem(1)
        for i in range(2048): s.d[i] = s.r.randrange(256)
        files = dict([('03', ['251968-03.u4']), ('05', ['325302-01.uab4', '901229-05 ae.uab5']), ('01', ['325302-01.uab4', '325303-01.uab5'])]).get(rom) or rom.split(',')
        b = b''.join(open(f if '/' in f else ROMS + f, 'rb').read() for f in files); s.put(s.d, 0x10000 - len(b), b)
        for i in range(0x10000): s.h[i] = 0xAA if i > 1 else [0x2F, 0x27][i]
        s.h[0x9001] = 0x26 if m == 'vic20p' else 0x19; s.h[0xD011] = 0x0B
        o = H + '/out/'; hb = open(o + 'host.%s/host.bin' % s.name, 'rb').read(); s.put(s.h, 0x800, hb)
        s.T = {}
        for x in open(o + 'host.%s/labels.txt' % s.name): p = x.split(); s.T[p[2][1:]] = int(p[1], 16)
        s.J = json.load(open(o + s.name + '/module.json')); s.L = s.J['labels']; s.D = {}
        if 'FAULT' in os.environ: faulty.put_in(s, os.environ['FAULT'], o + s.name + '/')
        for x in open(o + s.name + '/drive.lab'): p = x.split(); s.D[p[2][1:]] = int(p[1], 16)
        if not quiet: print('helper', hashlib.sha256(open(o + s.name + '/module.json', 'rb').read()).hexdigest()[:12], 'drive ROM', hashlib.sha256(b).hexdigest()[:12])
        s.put(s.h, s.J['page'] << 8, bytes.fromhex(s.J['module']))
        s.traps = bytearray(65536); s.done = 0x07FF; s.traps[s.done] = 1
        for n in 't_poll t_clock t_part t_result t_done t_wait t_find t_time'.split(): s.traps[s.T[n]] = 1
        s.tb = bytes(s.traps); s.results = {}; s.parts = []; s.polls = 0; s.stop = None; s.wait_limit = 30; s.left = 30; s.counted = 0; s.missing = set(); s.hook = None; s.at = []; s.brk = None; s.off = 0; s.romknocks = 0; s.find = [(0xB0, t) for t in ((18, 1, 25, 31) if SPEEDS else (18,))] + [(0xC0, 18)]
        l.sim_reset_drive(); s.host(s.T['bus_init'])
    def put(s, m, a, b): C.memmove(C.addressof(m.contents) + a, bytes(b), len(b))
    def get(s, m, a, n): return bytes(m[a:a + n])
    def disk(s, img, id_=b'AB', faults={}):
        s.img = img; s.id = id_
        for h in range(2, 90): s.l.sim_no_track(h)
        for t in range(1, 36):
            b = track_bits(t, img[t], id_, faults.get(t, {})); s.l.sim_track(t * 2, b + b'\0', len(b) * 8, {21: 3, 19: 2, 18: 1, 17: 0}[sectors(t)])
    def track(s, t):                             # {sector: (the header's bytes, its data, right)} as the DOS would read them
        b = C.create_string_buffer(120000); n = s.l.sim_get(t * 2, b); x = b.raw[:n].decode(); x += x[:6000]; o = {}; last = None
        for m in re.finditer('1{10,}', x):
            if m.start() >= n + 5500: break
            y = x[m.end():m.end() + 3250]; v = lambda k: bytes(DEC.get(y[i:i + 5], 0) << 4 | DEC.get(y[i + 5:i + 10], 0) for i in range(0, k * 10, 10) if i + 10 <= len(y))
            h = v(6)
            if len(h) == 6 and h[0] == 8 and h[1] == h[2] ^ h[3] ^ h[4] ^ h[5]: last = h; o.setdefault(h[2], (h, None, False))
            elif len(h) == 6 and h[0] == 7 and last:
                d = v(258)
                if len(d) == 258: o[last[2]] = (last, d[1:257], xor(d[1:257]) == d[257])
                last = None
            else: last = None
        return o
    def compare(s, tracks=range(1, 36), skip=()):   # every sector of the disk with img.  Those that differ, less skip
        bad = []
        for t in tracks:
            o = s.track(t); bad += [(t, i) for i in range(sectors(t)) if (t, i) not in skip and (i not in o or not o[i][2] or o[i][1] != s.img[t][i] or o[i][0][3] != t)]
        return bad
    now = property(lambda s: s.l.sim_time(0))
    def idle(s, us):                             # the computer does something else
        s.l.sim_add(us); e = s.l.sim_run(s.now, s.tb, 0)
        if e < 0: raise Fail(s.l.sim_err().decode())
    def second(s):                               # time_left in dm_drives.s: 1 once the seconds of the last limit have passed, until the next one
        while s.left and s.now - s.counted >= 1e6: s.counted += 1e6; s.left -= 1
        return int(not s.left)
    def limit(s, n): s.left = n; s.counted = s.now     # wait_start
    def ret(s, a=None, x=None, y=None, c=0):
        g = s.l.sim_hget; sp = g(4); pc = (s.h[0x100 + (sp + 1 & 255)] | s.h[0x100 + (sp + 2 & 255)] << 8) + 1; q = s.r.randrange
        s.l.sim_hset(pc, q(256) if a is None else a, q(256) if x is None else x, q(256) if y is None else y, sp + 2 & 255); s.l.sim_carry(c)
    def host(s, a, A=0, X=0, Y=0, limit=60):
        l = s.l; l.sim_hset(a, A, X, Y, 0xED); r = s.done - 1; s.h[0x1EF] = r >> 8; s.h[0x1EE] = r & 255; t0 = s.now; s.waits = 0; s.minsp = 0xED; s.limit(s.wait_limit)
        while 1:
            due = s.at[0][0] if s.at else 1e18; e = l.sim_run(min(due, t0 + limit * 1e6), s.tb, 1)
            if e == 0 and s.at and due <= t0 + limit * 1e6: s.at.pop(0)[1](); continue
            if e == 2: l.sim_dbreak(-1); s.brk(); continue
            if e == 3: s.flip(); continue
            if e < 0: raise Fail(l.sim_err().decode())
            if e == 0: raise Fail('hangs: computer at %04X %s, drive at %04X, lines %d' % (l.sim_hget(0), s.near(l.sim_hget(0)), l.sim_hget(6), l.sim_hget(10)))
            pc = l.sim_hget(0); g = l.sim_hget; T = s.T
            if s.hook: s.hook(pc)
            if pc == s.done:
                if g(4) != 0xEF: raise Fail('stack %02X' % g(4))
                return g(5), g(1)
            s.minsp = min(s.minsp, g(4))
            if pc == T['t_poll']: s.polls += 1; l.sim_add(60); s.ret(c=1 if s.stop and s.now > s.stop else s.second(), a=0x21)
            elif pc == T['t_clock']: v = int(s.now / 1000); l.sim_add(40); s.ret(v & 255, v >> 8 & 255)
            elif pc == T['t_time']: s.limit(s.h[s.block_at + 5]); s.ret()
            elif pc == T['t_wait']: s.waits += 1; l.sim_add(100); s.ret(c=s.second(), a=0x21)
            elif pc == T['t_result']:
                i, x = g(1), g(2)
                if i in s.results: raise Fail('second result for %d' % i)
                s.results[i] = x; l.sim_add(60); s.ret(a=0x20 if x and s.one else 0, c=1 if x and s.one else 0)
            elif pc == T['t_find']:              # head_find in dos_1541.s, with the drive's memory instead of M-W and M-R
                A_, X_ = g(1), g(2); s.found = 0; s.block_at = A_ | X_ << 8; k0 = s.l.sim_stat(2)
                for job, trk in s.find:
                    if s.d[0x22] or s.d[0] & 0x80 or s.off: break
                    s.found = job; s.d[6] = trk; s.d[7] = 0xFF; s.d[0] = job
                    for _ in range(100):
                        s.idle(1e5)
                        if not s.d[0] & 0x80: break
                while s.found == 0xC0 and s.d[0x4A]: s.idle(1e4)    # its steps go on after the job has ended
                s.romknocks += s.l.sim_stat(2) - k0
                if ROM_PHASE and s.d[0x22] and s.found != 0xC0 and not s.d[0x4A]:      # found in dos_1541.s.  M-W runs in the DOS's main code, so not in the middle of its interrupt or of another change of the port
                    for _ in range(200000):
                        if 0xEC00 <= s.l.sim_hget(6) < 0xEC76 and not s.l.sim_hget(11): break
                        s.idle(1)
                    else: raise Fail('the DOS is not in its main loop')
                    s.l.sim_port(s.l.sim_port(-1) & 0xFC | (0 if s.d[0x22] & 1 else 2))
                l.sim_hset(T['found'], A_, X_, 0, -1)
            elif pc == T['t_part']:
                n = g(3); 
                if n in s.missing or n >= len(s.J['parts']): s.ret(a=9, c=1); continue
                p = s.J['parts'][n]; b = bytes.fromhex(p['data']); s.put(s.h, p['page'] << 8, b); s.parts.append(p['name']); l.sim_add(len(b) * 45); s.ret(0, c=0)
            else: raise Fail('t_done called')
    def near(s, a):
        c = [(v, k) for k, v in s.L.items() if v <= a and not k.isupper()]; return '%s+%d' % (max(c)[1], a - max(c)[0]) if c else '?'
    def dnear(s, a):
        c = [(v, k) for k, v in s.D.items() if v <= a and not k.isupper()]; return '%s+%d' % (max(c)[1], a - max(c)[0]) if c else '?'
    def trace(s, host='', drive=''):              # labels, to print with lines()
        s.l.sim_tclear()
        for i, (ls, tab) in enumerate(((host, {**s.T, **s.L}), (drive, s.D))):
            m = s.l.sim_tm(i); C.memset(m, 0, 65536)
            for n in ls.split(): m[int(n, 16) if n not in tab else tab[n]] = 1
    def lines(s, a=0, n=100):
        t0 = None
        for i in range(a, min(a + n, s.l.sim_tn())):
            v = s.l.sim_tv(i); t = s.l.sim_tt(i); t0 = t0 or t; d = v >> 24; print('%12.1f %s %s A=%02X' % (t - t0, '                      drive' if d else 'computer', (s.dnear if d else s.near)(v >> 8 & 0xFFFF), v & 255))
    # what the ROM does
    def start(s): return s.host(s.L['start'])
    def rom_id(s):                               # the first use of a drive after the ROM starts.  The DOS can have the first part of a command, and it adds the next one to that
        if ROM_FILL: s.send(0x6F, b'?' * 255); s.send(0x6F, b'UI+')
        s.send(0x6F, b'UI'); x = s.recv(0x6F); check(x[:3] == b'73,', 'UI', x); return x
    def identify(s, text=b'73,CBM DOS V2.6 1541,00,00', drive=8):
        b = bytearray(92); b[24:64] = text.ljust(40); s.put(s.h, 0x340, b); s.idle(2e4); return s.host(s.L['identify'], 0x40, 3, drive)
    def reset_drive(s, wait=1.2e6): s.l.sim_reset_drive(); s.idle(wait)
    def transfer(s, t, first=0, n=None, op=0, flags=0, timeout=20, sset=None, buf=None):
        n = sectors(t) if n is None else n; b = bytearray(32); b[1] = 32; b[2] = 8; b[3] = op; b[4] = 1; b[9] = n; b[11] = t; b[15] = first; b[18] = flags; b[19] = timeout
        s.buf = buf or (0x1400 if s.vic else 0x5000); b[24] = s.buf & 255; b[25] = s.buf >> 8
        if sset is not None: s.put(s.h, 0x3A0, sum(1 << i for i in sset).to_bytes(4, 'little')); b[22] = 0xA0; b[23] = 3
        s.put(s.h, 0x340, b); s.results = {}; s.one = flags & 1; s.put(s.h, s.buf - 1, b'\x5C' * ((n if sset is None else len(sset)) * 256 + 2)); t0 = s.now
        c, a = s.host(s.L['transfer'], 0x40, 3, 8); s.took = (s.now - t0) / 1e6; s.block = s.get(s.h, 0x340, 32); s.retries = s.block[20]
        k = sorted(sset) if sset is not None else list(range(n)); s.wrong = []
        if s.h[s.buf - 1] != 0x5C or s.h[s.buf + 256 * len(k)] != 0x5C: raise Fail('writes outside the buffer')
        for j, i in enumerate(k):
            d = s.get(s.h, s.buf + 256 * j, 256)
            if op == 0 and s.results.get(i) == 0 and d != s.img[t][first + i]: raise Fail('track %d sector %d is reported as right and is wrong' % (t, first + i))
            if op == 0 and s.results.get(i) == 1 and any(d): raise Fail('no zeros')
        return (0, 'OK') if not c else (a, {v: k for k, v in STATUS.items()}.get(a, a))
    def message(s): n = s.block[21]; a = s.block[30] | s.block[31] << 8; return s.get(s.h, a, n)
    def command(s, text, drive=8, size=60):
        b = bytearray(10 + len(text)); b[1] = size; b[2] = drive; b[5] = 19; b[7] = len(text); b[10:] = text; s.put(s.h, 0x340, b.ljust(64, b'\0')); c, a = s.host(s.L['command'], 0x40, 3, drive)
        b = s.get(s.h, 0x340, 64); return c, a, b[6:6 + b[3]] if not c else b''
    def rom_command(s, text, size=60):
        b = bytearray(10 + len(text)); b[1] = size; b[2] = 8; b[5] = 19; b[7] = len(text); b[10:] = text; s.put(s.h, 0x340, b.ljust(64, b'\0')); c, a = s.host(s.T['table_drive'] + 9, 0x40, 3)
        return c, a, s.get(s.h, 0x346, 40)
    def bus(s, f, A=0, X=0, Y=0): return s.host(s.T['table_bus'] + 3 * 'listen send unlisten talk receive untalk'.split().index(f), A, X, Y)
    def send(s, sec, data):
        s.bus('listen', 8, sec); [s.bus('send', b, int(i == len(data) - 1)) for i, b in enumerate(data)]; return s.bus('unlisten')
    def recv(s, sec, most=300):
        s.bus('talk', 8, sec); out = b''
        while len(out) < most:
            c, a = s.bus('receive'); x = s.l.sim_hget(2)
            if c: raise Fail('receive %02X' % a)
            out += bytes([a])
            if x: break
        s.bus('untalk'); return out
    def stat(s): return dict(zip('hmin hmax knocks steps wrote bad01 dstack wbad gates'.split(), [s.l.sim_stat(i) - (s.romknocks if i == 2 else 0) for i in range(9)]), romknocks=s.romknocks)
    def clear(s): s.l.sim_clear(); s.romknocks = 0
SPEEDS = 'ONE_SPEED' not in os.environ             # head_find with the speed of each zone before it moves the head to the stop, as in rom/.  ONE_SPEED is today's ROM
ROM_PHASE = 'NO_ROM_PHASE' not in os.environ      # head_find sets the stepper's phase for the head's track, as in rom/.  NO_ROM_PHASE is the ROM before
ROM_FILL = 'NO_ROM_FILL' not in os.environ        # drv_unfinished in dm_drives.s.  NO_ROM_FILL is the ROM without it
STATUS = dict(UNSUPPORTED=6, BAD_MODULE=9, MEDIA_CHANGED=0x13, WRITE_PROTECTED=0x14, DRIVE_ERROR=0x20, DRIVE_TIMEOUT=0x21, DRIVE_ABSENT=0x23)
def image(seed=7):
    r = random.Random(seed); d = {t: [r.randbytes(256) for _ in range(sectors(t))] for t in range(1, 36)}; d[18][0] = b'\x12\x01A\0' + d[18][0][4:]; return d
def ready(m, **k):
    f = k.pop('faults', {}); a = k.pop('angle', 0); s = Sim(m, **k); s.disk(image(), faults=f); s.l.sim_angle(a); s.idle(1.5e6); r = s.start(); s.idle(1.5e6)
    if r[0]: raise Fail('START %s' % (r,))
    s.reset_drive(); text = s.recv(0x6F); r = s.identify(text.rstrip(b'\r'))
    if r[0]: raise Fail('IDENTIFY %s' % (r,))
    return s
# The faults.  Each returns a line, and raises Fail
MODELS = {'20': (20, b'20,READ ERROR'), '22': (22, b'22,READ ERROR'), '23': (23, b'23,READ ERROR'), 'checksum': ('checksum', b'20,READ ERROR'), 'ID': ('ID', b'20,READ ERROR')}
def check(c, *a):
    if not c: raise Fail(' '.join(map(str, a)))
def f_sector(m, kind, t):
    k, text = MODELS[kind]; s = ready(m, quiet=True, faults={t: {1: k}}); r = s.transfer(17 if t != 17 else 16, n=3); s.clear(); n = 3 if s.vic else sectors(t); r = s.transfer(t, n=n)
    check(r[0] == 0 and s.results == {i: int(i == 1) for i in range(n)}, r, s.results, r[0] and (s.recv(0x6F)[:24], bytes(s.d[0x12:0x14]))); took = s.took; st = s.stat()
    r = s.transfer(t, n=n, flags=1); msg = s.message(); check(r[1] == 'DRIVE_ERROR' and msg == text + b',%02d,01' % t, r, msg)
    r = s.transfer(t, n=n, flags=4); one = s.took; check(s.results[1] == 1, r, s.results)
    lo = 2; check(st['knocks'] == 0 and st['hmin'] >= 2 and st['hmax'] <= 70 and not st['wrote'], st); r = s.transfer(t % 35 + 1, n=3 if s.vic else None); check(r[0] == 0 and not any(s.results.values()), r, s.results)
    return '%.2f s, once %.2f s, retries %d, head %d to %d of 2 to 70, %d steps' % (took, one, s.retries, st['hmin'], st['hmax'], st['steps'])
def f_id18(m):                                   # one header of track 18 has another ID, and the DOS takes the disk's ID from the first one that it finds.  A load at each of 76 angles
    s = ready(m, quiet=True, faults={18: {1: 'ID'}}); n = 3 if s.vic else None; bad = []; again_ = 0
    for a in range(76):
        rd, w = os.pipe()
        if os.fork() == 0:
            s.l.sim_angle(a / 76); N = [0]
            def hook(pc): N[0] += pc == s.T['t_find'] and s.get(s.h, s.L['block_'] + 10, 2) == b'I0'
            s.hook = hook
            try: r = s.transfer(5, n=n); x = [r[0] == 0 and not any(s.results.values()) and not s.stat()['knocks'], N[0], r[1], s.get(s.h, s.L['block_'] + 6, 5).decode('latin1'), round(s.took, 1)]
            except Exception as e: x = [False, 0, repr(e)]
            os.write(w, json.dumps(x).encode()); os._exit(0)
        os.close(w); x = json.loads(os.read(rd, 9999)); os.close(rd); os.wait(); again_ += x[1] > 1
        if not x[0]: bad.append([a] + x)
    check(not bad, '%d of 76 angles' % len(bad), bad[:3]); check(again_, 'the DOS never took the wrong ID'); return 'the DOS took the wrong ID at %d of 76 angles' % again_
def f_track(m, how, t):
    s = ready(m, quiet=True, faults={t: {-1: 1} if how == 'nosync' else {i: how for i in range(sectors(t))}}); s.transfer(5, n=4 if not s.vic else 3); s.clear(); [s.l.sim_track(h, b'\x55' * 7693, 61536, 3 if t < 18 else 0) for h in (2 * t - 1, 2 * t + 1) if how == 'nosync']; n = 3 if s.vic else sectors(t); r = s.transfer(t, n=n); took = s.took
    check(r[0] == 0 and set(s.results.values()) == {1}, r, s.results); r = s.transfer(t, n=n); again = s.took; r = s.transfer(t, n=n, flags=1); msg = s.message(); st = s.stat()
    check(msg == (b'21' if how == 'nosync' else text_(how)) + b',READ ERROR,%02d,00' % t, msg); check(st['knocks'] == 0 and st['hmin'] >= 2 and st['hmax'] <= 70, st); return '%.2f s, again %.2f s, %s' % (took, again, msg)
text_ = lambda how: b'%d' % how if isinstance(how, int) else b'20'
def f_change(m, when):                          # when: in ms into a request, or before it
    s = ready(m, quiet=True); n = 3 if s.vic else None; s.transfer(18, n=n); new = image(8)
    def out(): s.l.sim_wp(0)
    def in_(): s.l.sim_wp(1); s.disk(new, b'XY')
    if when is None: out(); s.idle(3e5); in_(); s.idle(1e6); r = s.transfer(20, n=n)
    else: old = s.img; s.at = [(s.now + when * 1e3, out), (s.now + when * 1e3 + 3e5, lambda: (in_(), setattr(s, 'img', old)))]; r = s.transfer(20, n=n)
    late = ''
    if r[0] == 0 and s.at: late = 'after the request, '; [s.idle(max(0, t - s.now)) or f() for t, f in s.at]; s.at = []; s.idle(1e5); r = s.transfer(21, n=n)
    check(r[1] == 'MEDIA_CHANGED', r, s.results); took = s.took; [s.idle(max(0, t - s.now)) or f() for t, f in s.at]; s.at = []; s.img = new; s.idle(6e5); r = s.transfer(20, n=n); check(r[1] == 'MEDIA_CHANGED', 'the second', r)
    c = s.command(b'M-R\x1c\0\1'); check(not c[0] and c[2][0], 'M-R of $1C', c); c = s.command(b'M-R\0\x1c\1'); check(not c[0] and c[2][0] & 16, 'M-R of the sensor', c); c = s.command(b'I0'); check(c[2] == b'00, OK,00,00\r', c)
    c = s.command(b'M-R\x12\0\1'); check(c[2] == b'X\r', 'ID', c); r = s.transfer(20, n=n); check(r[0] == 0 and not any(s.results.values()), 'after I0', r, s.results); return late + 'MEDIA_CHANGED in %.2f s' % took
def f_motor(m):
    s = ready(m, quiet=True); s.transfer(18, n=3 if s.vic else None); t = s.now; on = lambda: s.l.sim_hget(9) & 4; check(on(), 'it is off')
    while on() and s.now < t + 2e7: s.idle(1e5)
    check(not on(), 'the motor runs 20 s after a read'); off = (s.now - t) / 1e6; s.idle(3e6); r = s.transfer(3, n=3 if s.vic else None); check(r[0] == 0 and not any(s.results.values()), r); return 'off after %.1f s, and the next request takes %.2f s' % (off, s.took)
def i0(s):                                      # as or-dm sends it: the module first, then the DOS
    c = s.command(b'I0')
    if c[0]: c = s.rom_command(b'I0'); check(c[2][:2] == b'00', 'I0', c)
def f_reload(m, t):                             # the drive is reset with its head at t, and the next load has no I0 before it
    s = ready(m, quiet=True); n = 3 if s.vic else None; s.transfer(t, n=n); s.reset_drive(); s.recv(0x6F); s.identify(); s.clear(); r = s.transfer(t, n=n); check(r[0] == 0 and not any(s.results.values()), r, s.results, s.stat()); st = s.stat(); check(not st['knocks'], st); return '%.2f s, the ROM knocks %d times' % (s.took, st['romknocks'])
def f_first(m, how, t):                         # the load and then a track with every sector bad.  The head is at 18 or, after a reset, at t
    s = ready(m, quiet=True, faults={t: {i: how for i in range(21)}}); n = 3 if s.vic else None; s.d[0x22] = 0; s.clear(); r = s.transfer(t, n=n); st = s.stat()
    check(r[0] == 0 and set(s.results.values()) == {1} and s.took < 20 and not st['knocks'], r, s.results, s.took, st); return '%.2f s' % s.took
def f_noid(m, how):                              # the disk's ID can't be read, or only 18/5 can't
    every = {-1: 1}; F = {'unformatted': {t: every for t in range(1, 36)}, '18nosync': {18: every}, '18allbad': {18: {i: 20 for i in range(19)}}, '18/0': {18: {0: 23}}, '18/5 20': {18: {5: 20}}, '18/5 23': {18: {5: 23}}}[how]
    s = ready(m, quiet=True, faults=F); n = 3 if s.vic else None; s.clear(); r = s.transfer(5, n=n); st = s.stat(); check(s.took < 20 and not st['knocks'], s.took, st); took = s.took; what = r[1]
    if how in ('18/5 20', '18/5 23', '18/0'): check(r[0] == 0 and not any(s.results.values()), r, s.results)
    else: check(r[1] == 'UNSUPPORTED', r, s.results); text = s.recv(0x6F); r = s.transfer(5, n=n); check(r[1] == 'UNSUPPORTED' and s.took < 0.5, 'again', r, s.took); what += ', the DOS then has %s' % text; [s.send(0xF2 + i, b'#') for i in range(2)]; e = s.recv(0x6F); check(e[:2] == b'00' , 'a buffer', e)
    return '%.2f s %s, the ROM knocks %d times' % (took, what, st['romknocks'])
def f_second(m, t, times):                       # the loader isn't right in the drive the first times
    s = ready(m, quiet=True); n = 3 if s.vic else None; s.transfer(t, n=n); s.reset_drive(); s.recv(0x6F); s.identify(); s.clear(); left = [times]; ldr = open(H + '/out/' + s.name + '/loader', 'rb').read()
    def hook(pc):
        if pc == s.T['t_find'] and left[0] and s.get(s.d, 0x0500, 256) == ldr: left[0] -= 1; s.d[0x0580] ^= 4
    s.hook = hook; r = s.transfer(t, n=n); st = s.stat(); s.hook = None; check(not left[0], 'the loader was never there'); check(not st['knocks'] and s.took < 20, st, s.took)
    if times < 3: check(r[0] == 0 and not any(s.results.values()), r, s.results)
    else: check(r[1] == 'UNSUPPORTED', r, s.results); s.recv(0x6F)
    return '%.2f s %s, the ROM knocks %d times' % (s.took, r[1], st['romknocks'])
def f_atn(m, label, count, more):                # the computer stops when the drive is at label, and its next use of the bus is by the ROM's code
    s = ready(m, quiet=True); n = 3 if s.vic else None; s.transfer(18, n=n); left = [count]
    def brk():
        left[0] -= 1
        if left[0] > 0: s.l.sim_dbreak(-1); s.at = [(s.now + 200, lambda: s.l.sim_dbreak(s.D[label]))]; return
        raise Halt
    s.brk = brk
    if label in ('bits', 'part', 'attention'): s.h[s.L['has']] &= 0xFC
    s.l.sim_dbreak(s.D[label])
    try: r = s.transfer(3, n=n); raise Fail('%s never came' % label)
    except Halt: pass
    s.at = []; s.idle(more * 1e3); s.host(s.T['bus_init']); t = s.now; text = s.recv(0x6F); took = (s.now - t) / 1e6; st = s.stat(); check(text.startswith(b'73,') and took < 3 and not st['knocks'], text, took, st); s.idle(1e5)
    s.start(); s.idle(1.5e6); s.recv(0x6F); s.identify(); i0(s); r = s.transfer(3, n=n); check(r[0] == 0 and not any(s.results.values()), 'after it', r, s.results); return 'the DOS answers after %.2f s' % took
def f_refused(m, ms, us):                         # the drive has another ROM, so the loader refuses.  ms after that the DOS pulls DATA for us, as a 1571's fast serial output can.  The DOS then does the job
    s = ready(m); a = open(H + '/out/' + s.name + '/loader', 'rb').read(); at = 0x500 + a.index(b'\x60\x78'); n = []
    def on(): s.l.sim_ext(0, 1, 0); s.at.insert(0, (s.now + us, lambda: s.l.sim_ext(0, 0, 0)))
    def refuse(): n.append(s.now); ms and s.at.append((s.now + ms * 1000, on)); s.at.sort(key=lambda x: x[0]); again()
    def enter(): s.d[0x204] ^= 1; s.brk = refuse; s.l.sim_dbreak(at)      # the sum in U7 is another one than the ROM's
    def again(): s.at.append((s.now + 3e3, arm)); s.at.sort(key=lambda x: x[0])
    def arm(): s.brk = enter; s.l.sim_dbreak(0x515)
    arm(); r = s.transfer(9, n=None if not s.vic else 3); check(r[0] == 6 and not s.results and len(n) == 3, 'status', r, len(n)); check(s.took < 15, 'its time', s.took); return '%.1f s, %d refused' % (s.took, len(n))
def f_hangs(m, off, status):                     # the drive hangs, or is switched off, before the first write
    s = ready(m); s.l.sim_off(off); r = s.transfer(9, n=3 if s.vic else None, op=1); check(r[0] == status, 'status', r); check(not s.results, 'results', s.results); return '%.1f s' % s.took
def f_other(m, text, has):                       # another module's drive leaves the bus alone before a load.  The 1541 here is in its place
    s = ready(m); s.transfer(9, n=3 if s.vic else None); r = s.identify(text, 9); check(r == (1, 6) and s.h[s.L['has'] + 1] == has, 'mark', r, s.h[s.L['has'] + 1]); s.h[s.L['has']] = has
    if has: s.h[s.L['drive']] = 9; s.host(s.L['hold_others']); s.idle(2e4); check(not s.d[0x0D], 'a hold for a drive that the other module uses')
    s.h[s.L['drive']] = 10; s.host(s.L['hold_others']); s.idle(2e4); check((s.d[0x0D] != 0) == (has != 0), 'hold', s.d[0x0D]); return 'ok'
def cases():
    c = [('sector', k, t) for k in MODELS for t in (1, 18, 35)] + [('track', h, t) for h, t in (('nosync', 1), ('nosync', 35), (20, 9), (22, 9), (23, 35), ('ID', 1))] + [('change', w) for w in (None, 0, 5, 40, 120, 300, 600, 900)] + [('motor',)] + [('id18',)] + [('reload', t) for t in (3, 18, 22, 35)] + [('first', h, t) for h in (20, 22, 23) for t in (1, 9, 35)] + [('noid', h) for h in ('unformatted', '18nosync', '18allbad', '18/0', '18/5 20', '18/5 23')] + [('second', t, k) for t in (3, 18, 35) for k in (1, 2, 3)]
    c += [('other', b'73,COPYRIGHT CBM DOS V10 1581,00,00', 4), ('other', b'73,SD2IEC V1.0,00,00', 0)]
    c += [('refused', 0, 0)] + [('refused', x, 20) for x in (1, 5, 19, 40)]
    c += [('hangs', 2, 0x21), ('hangs', 1, 0x23)]
    return c + [('atn', l, k, w) for l, k in (('wait', 1), ('still', 3), ('bits', 1), ('bit_of', 2), ('part', 1), ('crc', 1), ('crc', 3), ('to_send', 1), ('burst', 1), ('burst', 9), ('snd', 5), ('seeking', 2), ('headers', 1), ('next_header', 2), ('data', 1), ('rest', 1), ('finished', 1)) for w in (0, 30, 200)]
def one(j):
    m, c = j
    try: return c, True, globals()['f_' + c[0]](m, *c[1:])
    except Fail as e: return c, False, str(e)
    except Exception as e: return c, False, repr(e)
if __name__ == '__main__':
    p = argparse.ArgumentParser(); p.add_argument('what'); p.add_argument('m'); p.add_argument('--rom', default='05'); p.add_argument('--tracks', default='1-35'); p.add_argument('-v', action='store_true'); p.add_argument('--only', default='');  p.add_argument('--gap', type=float, default=0); a = p.parse_args()
    if a.what == 'dos':
        s = Sim(a.m, a.rom); s.disk(image()); s.idle(2e6); print('drive at %04X' % s.l.sim_hget(6)); print(s.recv(0x6F)); s.send(0xF2, b'#'); print(s.rom_command(b'U1 2 0 17 5')[2][:16]); print(s.recv(0x6F)); s.send(0x6F, b'B-P 2 0'); d = s.recv(0x62, 256); print('sector right:', d == s.img[17][5]); print(s.stat())
    if a.what == 'track':
        s = ready(a.m, rom=a.rom); s.clear()
        for t in (18, 18, 1, 35): r = s.transfer(t, n=3 if s.vic else None); print(t, r, s.results, 'retries', s.retries, '%.3f s' % s.took, s.parts); s.parts = []
        print(s.stat())
    if a.what == 'disk':
        s = ready(a.m, rom=a.rom); s.clear(); lo, hi = map(int, a.tracks.split('-')); t0 = s.now; bad = tries = right = 0; first = None; rt = []
        for t in range(lo, hi + 1):
            for f in range(0, sectors(t), 3 if s.vic else 99):
                r = s.transfer(t, f, min(3, sectors(t) - f) if s.vic else None); rt.append(s.took); first = first or s.took; tries += s.retries; right += sum(v == 0 for v in s.results.values())
                if r[0]: print('track', t, r)
                s.idle(a.gap * 1000)
        print('%s: %d of %d sectors right, %d retries, %.1f s, the first request %.2f s, longest other %.2f s, %s, stack to %02X' % (a.m, right, sum(map(sectors, range(lo, hi + 1))), tries, (s.now - t0) / 1e6, first, max(rt[1:]), s.stat(), s.minsp))
    if a.what == 'faults':
        from multiprocessing import Pool
        with Pool(4) as p: R = p.map(one, [(a.m, c) for c in cases() if a.only in ' '.join(map(str, c))], 1)
        for c, ok, x in R:
            if not ok or a.v: print('ok  ' if ok else 'FAIL', *c, '-', x[:150])
        print(a.m, sum(r[1] for r in R), 'of', len(R), 'pass'); sys.exit(not all(r[1] for r in R))
    if a.what == 'load':
        s = ready(a.m, rom=a.rom); s.trace('load load_once dos_command its_loader a_page started_it read_job', 'to_track'); s.transfer(18, n=3 if s.vic else None); s.lines()
