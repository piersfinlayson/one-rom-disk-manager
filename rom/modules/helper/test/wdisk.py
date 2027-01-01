"""wdisk.py <computer> [speed]: every sector of a disk is written with random data through the helper, then all of it is compared and read back"""
import sys, random; A = sys.argv[:]; sys.argv = ['x']; import sim
m = A[1]; sp = float(A[2]) if len(A) > 2 else 1.0; s = sim.ready(m, speed=sp); s.transfer(18, 0, 4); s.clear(); r = random.Random(3); real = s.host; buf = 0x1400 if s.vic else 0x5000; D = []
def host(a, *k, **j):
    if D and a == s.L['transfer']: s.put(s.h, buf, b''.join(D))
    return real(a, *k, **j)
s.host = host; old = s.img; s.img = {t: [r.randbytes(256) for _ in v] for t, v in old.items()}; s.img[18][0] = old[18][0]; t0 = s.now; tries = bad = 0
for t in range(1, 36):
    N = sim.sectors(t)
    for f in range(0, N, 9 if s.vic else 99):
        n = min(9, N - f) if s.vic else N; D[:] = s.img[t][f:f + n]; x = s.transfer(t, f, n, op=1); tries += s.retries; bad += sum(v != 0 for v in s.results.values())
        if x[0] or len(s.results) != n: print(t, f, x, s.results)
took = (s.now - t0) / 1e6; st = s.stat(); d = s.compare(); D[:] = []; t0 = s.now; wrong = 0
for t in range(1, 36):
    for f in range(0, sim.sectors(t), 3 if s.vic else 99): x = s.transfer(t, f, min(3, sim.sectors(t) - f) if s.vic else None); wrong += x[0] != 0 or any(s.results.values())
print(m, 'speed', sp, 'written in %.1f s' % took, 'retries', tries, 'reported bad', bad, 'sectors that differ', len(d), 'gates', st['gates'], 'wbad', st['wbad'], 'knocks', st['knocks'], '- read back in %.1f s' % ((s.now - t0) / 1e6), 'requests wrong', wrong)
