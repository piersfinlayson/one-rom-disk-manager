#!/usr/bin/env python3
"""stops.py <stops|unfinished|load|clk|messages|bursts|dos> <vic20p|vic20n|c64p|c64n> [processes] [most]: the drive or the computer stops, or one bit is wrong, in a load and a read.
Each case is a fork of a running simulation, just before the fault.  Prints the failures and a count of how the requests ended"""
import collections, json, os, random, re, sys, time
import sim; from sim import Fail, Halt
ROM_WAIT = 34                                    # s, the ROM's 30, and what has gone before
N_ = 40; P = int(sys.argv[3]) if len(sys.argv) > 3 else 5; MOST = int(sys.argv[4]) if len(sys.argv) > 4 else 10 ** 9
def child(out, name, f):                         # runs f in the fork, and ends it
    try: x = (True, f())
    except Fail as e: x = (False, 'FAIL ' + str(e))
    except Exception as e: x = (False, 'FAIL ' + repr(e))
    os.write(out, (json.dumps([str(name), *x]) + '\n').encode()); os._exit(0)
def again(s, n, what='after it'):                # as or-dm starts again
    s.start(); s.idle(1.5e6); s.rom_id(); s.identify(); sim.i0(s); r = s.transfer(6, n=n); sim.check(r[0] == 0 and not any(s.results.values()), what, r, s.results)
def answers(s):                                  # the DOS's status, or None
    try: x = s.recv(0x6F)
    except Fail: return None
    return x if x[-1:] == b'\r' else None
def atn(s):                                      # a computer that stops in a byte leaves the DOS in it, and the next ATN only ends that.  So twice at most
    s.host(s.T['bus_init']); t = s.now; n = 1
    while answers(s) is None and n < 3: n += 1
    took = (s.now - t) / 1e6; st = s.stat(); sim.check(took < 3 and not st['knocks'] and n < 3, 'the DOS', n, '%.2f s' % took, st); s.tries = n; return took
def begin(m, phase):
    s = sim.ready(m, quiet=True); n = 3 if s.vic else None
    if phase == 'read': s.transfer(18, n=n)
    s.clear(); s.most = 20; return s, n
def ends(s, n, r):
    v = list(s.results.values()); sim.check(s.took < s.most, 'the request takes %.1f s' % s.took); return ('right' if r[0] == 0 and len(v) == (n or 21) and not any(v) else '%d sectors failed' % sum(map(bool, v)) if r[0] == 0 else r[1])
def stops(m, phase, how, out, part):
    s, n = begin(m, phase); s0 = s.now
    r, w = os.pipe()                             # the moments are over the length of the request
    if os.fork() == 0: s.transfer(3, n=n); os.write(w, b'%f' % s.took); os._exit(0)
    T = float(os.read(r, 20)); os.wait(); os.close(r); os.close(w)
    todo = [(i + (0.5 if N_ == 40 else random.Random(i).random())) * T / N_ for i in range(N_)][part[0]::part[1]]
    def at():
        k = todo.pop(0); t0 = s.now - k * 1e6 
        if os.fork() == 0:
            s.at = []; s.case = k
            if how[0] == 'drive': s.off = 1; s.most = ROM_WAIT if phase == 'load' and how[1] == 'hangs' else 20; s.l.sim_off(2 if how[1] == 'hangs' else 1); return
            raise Halt
        os.wait()
        if not todo: os._exit(0)
        s.at = [(s0 + todo[0] * 1e6, at)]
    s.at = [(s0 + todo[0] * 1e6, at)]; s.case = None; track = 3
    def after():
        try: r = s.transfer(track, n=n)
        except Halt:
            if how[1] == 'reset': s.l.sim_host(0, 0, 0)
            s.idle(how[2] * 1e6); took = atn(s); s.idle(1e5); again(s, n); return 'the DOS answers' + (' the second time' if s.tries > 1 else ''), took
        if s.case is None: os._exit(0)
        e = ends(s, n, r); took = s.took; s.off = 0; s.l.sim_off(0); s.reset_drive(); s.recv(0x6F); s.identify(); sim.i0(s); st = s.stat(); r = s.transfer(6, n=n); sim.check(r[0] == 0 and not any(s.results.values()) and not st['knocks'], 'after it', r, s.results, st); return e, took
    class N:
        def __str__(x): return '%s %s %s' % (phase, how, s.case and round(s.case, 7))
    child(out, N(), after)
def unfinished(m, n_, parts):                    # the computer is reset in each byte that it sends to the DOS in a load, but for most of the loader's.  Then the ROM starts again
    s, n = begin(m, 'load'); s.trace('bus_send bus_listen'); ev = []
    def events(): return [(s.l.sim_tt(i), (s.l.sim_tv(i) >> 8 & 0xFFFF) == s.T['bus_send'], s.l.sim_tv(i) & 255) for i in range(s.l.sim_tn())]
    r, w = os.pipe(); t0 = s.now
    if os.fork() == 0:
        s.transfer(18, n=n); at = []; k = 0
        for t, send, a in events(): k = k + 1 if send else 0; at += [t - t0] if send and (k < 16 or k > 255) else []
        os.write(w, json.dumps(at).encode()); os._exit(0)
    os.close(w); b = b''
    while 1:
        x = os.read(r, 65536)
        if not x: break
        b += x
    os.close(r); os.wait(); s.l.sim_tclear(); return [t + d for t in json.loads(b) for d in (150, 900)]
def one_unfinished(m, todo, out):
    s, n = begin(m, 'load'); t0 = s.now
    for k in todo:
        if os.fork():
            os.wait(); continue
        s.at = [(t0 + k, lambda: (_ for _ in ()).throw(Halt))]
        def f():
            try: s.transfer(18, n=n); raise Fail('it ended first')
            except Halt: pass
            s.at = []; s.l.sim_host(0, 0, 0); atn(s); s.idle(1e5); again(s, n); return 'right after it', s.took
        child(out, 'unfinished %.7f' % (k / 1e6), f)
    os._exit(0)
def masks(s, kind):
    d, h = s.l.sim_fm(1), s.l.sim_fm(0); L = open(sim.H + '/out/' + s.name + '/loader', 'rb').read(); D = s.D
    find = lambda b, base, x: [base + i.start() for i in re.finditer(re.escape(x), b)]
    core = open(sim.H + '/out/' + s.name + '/drive.core', 'rb').read(); bits = D['bits'] - 0x200; c = core[bits:bits + 60]
    if kind == 'load': [d.__setitem__(a, 1) for a in find(L, 0x500, bytes.fromhex('AD00184A'))]; return [1]
    if kind == 'clk': [d.__setitem__(a, 1) for a in find(L, 0x500, bytes.fromhex('AD001845')) + find(c, D['bits'], bytes.fromhex('AD00180A'))]; return [4]
    if kind == 'messages': [d.__setitem__(a, 1) for a in find(c, D['bits'], bytes.fromhex('AD00184A'))]; return [1]
    if kind == 'bursts':
        a, z = s.L['timed_five'], s.L['timed_end']; b = s.get(s.h, a, z - a); p = b'\x1f\x91' if s.vic else b'\x00\xdd'; x = [a + i for i in range(len(b) - 2) if b[i] in (0xAD, 0x4D) and b[i + 1:i + 3] == p]; assert len(x) == 20, x
        for i in x: h[i] = 1
        return [1, 2] if s.vic else [0x40, 0x80]
    if kind == 'dos': h[s.T['bus_send']] = 2; h[s.T['a_receive'] + 3] = 2; h[s.T['get'] + 3] = 2; return [1 << i for i in range(8)]
def flips(m, kind, phase, out, part, count=False):
    s, n = begin(m, phase)
    if kind == 'bursts': s.l.sim_fzero()
    xs = masks(s, kind); s.l.sim_fzero()
    if count: s.transfer(3, n=n); return s.l.sim_fcount()
    todo = part; s.case = None                   # (number, xor), in order
    def flip():
        while todo and todo[0][0] == s.l.sim_fcount() + 1:
            k = todo.pop(0)
            if os.fork() == 0: s.case = k; s.l.sim_flip(-1, k[0], k[1]); return
            os.wait()
        if not todo: os._exit(0)
        s.l.sim_flip(todo[0][0] - 1, -1, 0)
    s.flip = flip; s.l.sim_flip(todo[0][0] - 1, -1, 0)
    def after():
        r = s.transfer(3, n=n)
        if s.case is None: raise Fail('%d cases never came' % len(todo))
        e = ends(s, n, r); took = s.took; st = s.stat(); sim.check(not st['knocks'], st); atn(s); return e, took
    class N:
        def __str__(x): return '%s %s %s' % (kind, phase, s.case)
    child(out, N(), after)
def run(jobs):                                   # P at a time, each a function of the pipe
    rd, wr = os.pipe(); live = 0; jobs = list(jobs); buf = b''; import select
    R = []
    while jobs or live:
        while jobs and live < P:
            j = jobs.pop(0)
            if os.fork() == 0: os.close(rd); j(wr); os._exit(0)
            live += 1
        while select.select([rd], [], [], 0.05)[0]: buf += os.read(rd, 65536)
        while live:
            p, st = os.waitpid(-1, os.WNOHANG)
            if not p: break
            live -= 1
            if st: R.append(['a worker', False, 'FAIL status %d' % st])
    while select.select([rd], [], [], 0.05)[0]: buf += os.read(rd, 65536)
    return R + [json.loads(l) for l in buf.decode().splitlines()]
if __name__ == '__main__':
    kind, m = sys.argv[1:3]; t0 = time.time(); random.seed(1)
    if kind == 'stops':
        HOWS = {'off': ('drive', 'off'), 'stuck': ('drive', 'hangs'), 'reset0': ('computer', 'reset', 0), 'reset3': ('computer', 'reset', 3), 'hangs0': ('computer', 'hangs', 0.2), 'hangs3': ('computer', 'hangs', 3)}
        if MOST < 10 ** 9: N_ = MOST             # random moments
        phases = [x for x in sys.argv[5:] if x in ('load', 'read')] or ['load', 'read']; hows = [x for x in sys.argv[5:] if x in HOWS] or list(HOWS)
        jobs = [lambda o, a=(ph, HOWS[h], i): stops(m, a[0], a[1], o, (a[2], 4)) for ph in phases for h in hows for i in range(4)]; want = N_ * len(phases) * len(hows)
    elif kind == 'unfinished': todo = unfinished(m, 0, 0); want = len(todo); jobs = [lambda o, a=todo[i::P]: one_unfinished(m, a, o) for i in range(P)]
    else:
        ph = 'read' if kind == 'bursts' else 'load'
        r, w = os.pipe()
        if os.fork() == 0: os.write(w, b'%d' % flips(m, kind, ph, 0, 0, True)); os._exit(0)
        N = int(os.read(r, 20)); os.wait(); s = sim.Sim(m, quiet=True); xs = masks(s, kind); todo = [(i, x) for i in range(1, N + 1) for x in xs]; print(m, kind, len(todo), 'bits in the request,', end=' ')
        if len(todo) > MOST: todo = sorted(random.sample(todo, MOST))
        want = len(todo); print(want, 'of them wrong once'); size = max(1, min(60, want // P + 1)); jobs = [lambda o, a=todo[i:i + size]: flips(m, kind, ph, o, a) for i in range(0, want, size)]
    R = run(jobs); bad = [x for x in R if not x[1]]; c = collections.defaultdict(list)
    for name, ok, x in R:
        if ok: c[('' if kind != 'stops' else name.rsplit(' ', 1)[0] + ': ') + x[0]].append(x[1])
    for k in sorted(c): print('  %s %d, %.2f to %.2f s' % (k, len(c[k]), min(c[k]), max(c[k])))
    for x in [b for b in bad if "request takes" not in b[2]][:14] + [b for b in bad if "request takes" in b[2]][:60]: print('  ', x[0], x[2][:230])
    print(m, kind, len(R) - len(bad), 'of', want, 'pass, %d s' % (time.time() - t0)); sys.exit(len(R) != want or bool(bad))
