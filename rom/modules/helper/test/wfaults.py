"""wfaults.py <computer> [kinds...]: faults while sectors are written.  After each case the whole disk is compared.
A sector that isn't as it was or as it was sent has to be reported.  Each case is a fork of one simulation.  Prints the failures and a count for each kind"""
import sys, os, random, pickle, collections; A = sys.argv[:]; sys.argv = ['x']; import sim
from sim import Fail, Halt; from multiprocessing import Pool
OK, FAST = [0, 5, 6, 13, 16], [17, 30, 1, 24, 35]
def prep(m, speed=1.0, faults=None, gap=8, wp=1, step=1):
    sim.STEP[0] = step; sim.GAPS[1] = gap; s = sim.ready(m, quiet=True, faults=faults or {}); s.l.sim_disk(speed, 0, 0); s.disk(s.img, faults=faults or {}); s.l.sim_wp(wp); s.idle(1e6); r = s.transfer(17, 0, 4)
    if r[0]: raise Fail('the load: %s' % (r,))
    s.clear(); s.motor = speed; return s
def write(s, t, S, **k):
    N = sim.sectors(t); S = [i for i in S if i < N]; r = random.Random(t); new = {i: r.randbytes(256) for i in S}; s.new, s.S, s.t = new, S, t; buf = 0x1400 if s.vic else 0x5000
    if not hasattr(s, 'real'): s.real = s.host
    def host(a, *x, **y):
        if a == s.L['transfer']: s.put(s.h, buf, b''.join(new[i] for i in S))
        return s.real(a, *x, **y)
    s.host = host
    try: return s.transfer(t, S[0], S[-1] - S[0] + 1, op=1, sset=[i - S[0] for i in S], **k)
    finally: s.host = s.real
def state(s, img=None):                             # of each sector: old, new or bad
    img = img or s.img; o = {i: 'old' for i in range(0)}; bad = []; new = []; t = s.t; tr = s.track(t)
    for u in range(1, 36):
        k = s.track(u) if u != t else tr
        for i in range(sim.sectors(u)):
            d = k[i][1] if i in k and k[i][2] and k[i][0][3] == u else None
            if d == img[u][i]: continue
            if u == t and i in s.new and d == s.new[i]: new.append(i)
            else: bad.append((u, i))
    return new, bad
def judge(s, r, most=99, img=None, pre=()):
    new, bad = state(s, img); bad = [b for b in bad if b not in pre]; rep = [s.S[0] + k for k, v in s.results.items() if v] if not r[0] else None; st = s.stat()
    if st['wbad'] or st['knocks']: raise Fail('wbad or knocks %s' % st)
    if len(bad) > most: raise Fail('%s damaged' % bad)
    if rep is not None:
        for i, v in s.results.items():
            if v == 0 and s.S[0] + i not in new: raise Fail('sector %d reported right and is not, damaged %s' % (s.S[0] + i, bad))
        if bad and not rep: raise Fail('%s damaged and nothing reported' % bad)
    return '%s reported %s damaged %s' % (r[1], rep, bad)
def after(s):                                       # the ROM uses the bus again
    s.at = []; s.idle(3e6); s.host(s.T['bus_init']); x = s.recv(0x6F)
    if x[:2] not in (b'73', b'00'): raise Fail('the DOS answers %r' % x[:20])
def c_gap(s, k): r = write(s, k, range(21) if not s.vic else range(9)); j = judge(s, r); return ('at %d of 1000, gap %d: ' % (s.motor * 1000, sim.GAPS[1])) + ('all right' if 'reported []' in j else 'some reported')
c_speed = c_gap
def c_single(s, k): return judge(s, write(s, k, [k % 17]))
def c_wp(s, k):
    r = write(s, k, OK); g = s.stat()['gates']
    if r[1] != 'WRITE_PROTECTED' or g: raise Fail('%s, %d gates' % (r, g))
    return judge(s, r, 0)
def c_change(s, ms):
    new = sim.image(8); old = s.img
    def out(): s.l.sim_wp(0)
    def in_(): s.l.sim_wp(1); s.disk(new, b'XY')
    s.at = [(s.now + ms * 1e3 + 1, out), (s.now + ms * 1e3 + 3e5, in_)]; r = write(s, 17, OK); late = bool(s.at) and not r[0]
    for t, f in s.at: s.idle(max(0, t - s.now)); f()
    s.at = []; s.img = new; g = s.stat()['gates']; j = judge(s, r, 0) if not late else 'after the request'
    if not late and r[1] != 'MEDIA_CHANGED': raise Fail('%s' % (r,))
    if s.stat()['gates'] != g: raise Fail('written later')
    return j if late else r[1]
def c_bad(s, k):                                    # s has a disk whose sector 5 of the track has fault k
    r = write(s, 17, OK); j = judge(s, r, pre=[(17, 5)] if k != '23' and k != '22' else ()); res = {s.S[0] + a: b for a, b in s.results.items()}
    if r[0] or (k in ('20', 'ID') and not res[5]) or any(res[i] for i in (0, 13, 16)): raise Fail('%s %s' % (r, res))
    return 'reported %s' % [i for i in res if res[i]]
def c_lost(s, k):                                   # the disk loses 1s of each write, and the same bit more than once
    s.l.sim_lose(*k); r = write(s, 17, OK); s.l.sim_lose(0, 0, 0); new, bad = state(s)
    if not bad: raise Fail('nothing was lost')
    j = judge(s, r)
    if not all(s.results.values()): raise Fail(j)
    return 'all reported'
def c_again(s, t):                                  # a job that is done again writes over what the one before it wrote
    r = write(s, t, range(21) if not s.vic else range(9)); judge(s, r); return 'tried again' if s.retries else 'the first time'
def c_id(s, k):                                     # a format that was stopped: some headers of the track have another ID
    r = write(s, 17, OK); j = judge(s, r, 0); want = [i for i in OK if i in k]; rep = [s.S[0] + i for i, v in s.results.items() if v]
    if r[0] or rep != want: raise Fail('%s, with another ID: %s' % (j, want))
    return 'reported and not written'
def c_order(s, t):                                  # the sectors aren't in order round the track
    r = write(s, t, range(21) if not s.vic else range(9)); j = judge(s, r, 0)
    if r[0] or any(s.results.values()): raise Fail(j)
    return 'all right'
def c_neighbour(s, S):                              # the header of sector 5 was bad before, and it isn't written.  Every sector of the request can be written
    r = write(s, 17, S); j = judge(s, r, 0, pre=[(17, 5)])
    if r[0] or any(s.results.values()): raise Fail('%s %s' % (r, j))
    return 'all right'
def c_stop(s, us):
    s.at = [(s.now + us, lambda: (_ for _ in ()).throw(Halt))]
    try: r = write(s, 17, OK); s.at = []; judge(s, r); return 'ended first'
    except Halt: pass
    s.at = []; s.idle(2e6); s.results = {}; new, bad = state(s); st = s.stat()
    if len(bad) > 1 or (bad and bad[0] not in [(17, i) for i in OK]) or st['wbad']: raise Fail('damaged %s, %s' % (bad, st))
    after(s); return 'stopped, damaged %d' % len(bad)
def c_reset(s, us):
    s.at = [(s.now + us, lambda: s.l.sim_reset_drive())]; r = write(s, 17, OK); s.at = []; new, bad = state(s)
    if r[0] and len(bad) > 1: raise Fail('%s damaged' % bad)
    j = judge(s, r); return r[1] + ', damaged %d' % len(bad)
def c_bit(s, k):                                    # one wrong bit at the k[1]th read of the lines, by the drive or the computer
    write(s, 16, OK); s.img[16] = [s.new.get(i, x) for i, x in enumerate(s.img[16])]; s.results = {}; mem = s.d if k[0] else s.h; f = s.l.sim_fm(k[0]); hit = [b'\x00\x18'] if k[0] else ([b'\x1F\x91'] if s.vic else [b'\x00\xDD'])
    for a in (range(0x100, 0x7F0) if k[0] else list(range(0x400, 0xD000))):
        if mem[a] in (0xAD, 0x0D, 0x2C) and bytes(mem[a + 1:a + 3]) in hit: f[a] = 1
    s.l.sim_fzero(); s.l.sim_flip(-1, k[1], k[2]); r = write(s, 17, OK); n = s.l.sim_fcount(); s.l.sim_flip(-1, -1, 0); return judge(s, r) .split(' reported')[0] + (', tried again' if s.retries else '') + ('' if n >= k[1] else ', not reached')
KINDS = dict(
    speed=lambda m: [(dict(speed=v / 1000, gap=g), t) for g in (8, 4) for v in (1005, 1010, 1015, 1020, 1025) for t in (17, 30)],
    gap=lambda m: [(dict(speed=v, gap=g), t) for g in (8, 4) for v in (1.0, .97, 1.03) for t in FAST], single=lambda m: [({}, t) for t in range(1, 36)], wp=lambda m: [(dict(wp=0), t) for t in FAST],
    change=lambda m: [({}, t) for t in range(0, 1300, 25)], bad=lambda m: [(dict(faults={17: {5: x}}), str(x)) for x in (20, 22, 23, 'ID')],
    lost=lambda m: [({}, (first, step, n)) for first in (100, 700, 1501) for step in (8, 40, 80, 168, 336) for n in (1, 2, 3, 4)],
    again=lambda m: [(dict(speed=v, gap=4), t) for v in (1.019, 1.02, 1.021, 1.022, 1.0225, 1.023, 1.024, 1.025, 1.026, 1.03) for t in (17, 24, 30, 35)],
    id=lambda m: [(dict(faults={17: {i: 'IDs' for i in S}}), S) for S in (list(range(21)), list(range(10)), list(range(10, 21)), [5])],
    order=lambda m: [(dict(step=n, speed=v), t) for n in (2, 5) for v in (.97, 1.0, 1.03) for t in (17, 30, 35)],
    neighbour=lambda m: [(dict(speed=v, faults={17: {5: x}}), S) for x in (20, 'checksum', 'ID') for v in (.97, 1.0, 1.03) for S in ([4], [3, 4], [0, 4, 6, 8], [20, 0, 4][1:])],
    stop=lambda m: [({}, 1 + i * 1.35e6 / 480 * 1.0) for i in range(480)], reset=lambda m: [({}, 1 + i * 1.35e6 / 120) for i in range(120)],
    bit=lambda m: [({}, (d, 1 + int(i * i * lim / 14400), x)) for d, lim, xs in ((1, 26000, (1, 4)), (0, 9000, (1, 2) if m[0] == 'v' else (0x40, 0x80))) for x in xs for i in range(120)])
S = {}
def one(j):
    m, kind, kw, k = j; key = repr(kw)
    try:
        if key not in S: S.clear(); S[key] = prep(m, **kw)
    except Fail as e: return j, False, str(e)
    rd, w = os.pipe()
    if os.fork() == 0:
        try: x = (True, globals()['c_' + kind](S[key], k))
        except Exception as e: x = (False, '%s %s' % (type(e).__name__, e))
        os.write(w, pickle.dumps(x)); os._exit(0)
    os.close(w); b = os.read(rd, 65536); os.close(rd); os.wait(); return (j,) + (pickle.loads(b) if b else (False, 'the case ended'))
if __name__ == '__main__':
    m = A[1]
    for kind in A[2:] or KINDS:
        J = [(m, kind, kw, k) for kw, k in KINDS[kind](m)]
        with Pool(2) as p: R = p.map(one, J, max(1, len(J) // 24))
        F = [r for r in R if not r[1]]; c = collections.Counter(r[2][:70] for r in R if r[1]); print(m, kind, len(R) - len(F), 'of', len(R), 'pass;', '; '.join('%d %s' % (v, a) for a, v in c.most_common(8))[:420])
        for r in F[:4]: print('   FAIL', r[0][2:], r[2][:170])
