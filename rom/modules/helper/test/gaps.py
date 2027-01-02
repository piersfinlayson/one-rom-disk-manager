"""gaps.py <computer> [speeds...]: table [gaps...], or how many of the good sectors of a request are reported as failed, for each speed, gap and zone.  A sector whose neighbour's header is gone doesn't count"""
import sys; A = sys.argv[:]; sys.argv = ['x']; import wfaults as w, sim
import re, ctypes as C
def short(s, t):                                    # the sectors whose header's sync mark is too short to be seen: clear for less than 14 cycles, one turn of the DOS's loop and of the helper's
    b = C.create_string_buffer(120000); n = s.l.sim_get(t * 2, b); x = b.raw[:n].decode(); x += x[:6000]; cell = {21: 3.25, 19: 3.5, 18: 3.75, 17: 4}[sim.sectors(t)]; o = set()
    for q in re.finditer('1{10,}', x):
        y = x[q.end():q.end() + 60]; h = bytes(sim.DEC.get(y[i:i + 5], 0) << 4 | sim.DEC.get(y[i + 5:i + 10], 0) for i in range(0, 60, 10))
        if len(y) == 60 and h[0] == 8 and h[1] == h[2] ^ h[3] ^ h[4] ^ h[5] and (len(q[0]) - 9) * cell / s.motor < 14: o.add(h[2])
    return o
m = A[1]; tot = 0
if 'table' in A:                                    # the sectors that can't be written, for each gap, speed and zone
    for gap in [int(x) for x in A[3:]] or range(4, 10):
        o = []
        for v in (1.0, 1.01, 1.015, 1.02, 1.025, 1.03):
            n = []
            for t in (17, 24, 30, 35): s = w.prep(m, speed=v, gap=gap); r = w.write(s, t, range(21) if not s.vic else range(9)); w.judge(s, r); n.append(sum(s.results.values()))
            o.append('%s: %s' % (v, '/'.join(map(str, n))))
        print(m, 'gap', gap, 'failed on tracks 17/24/30/35 at', ', '.join(o), flush=True)
    sys.exit()
for gap in (8, 4):
    for v in [float(x) for x in A[2:]] or (.97, .98, .99, 1.0, 1.005, 1.01, 1.015, 1.02, 1.025, 1.03):
        o = []
        for t in (17, 24, 30, 35):
            s = w.prep(m, speed=v, gap=gap); r = w.write(s, t, range(21) if not s.vic else range(9)); k = s.track(t); N = sim.sectors(t); sh = short(s, t); w.judge(s, r)
            gone = [i for i in range(N) if i not in k or k[i][0][3] != t or i in sh]; bad = [i for i, x in s.results.items() if x]; false = [i for i in bad if i not in gone and (i + 1) % N not in gone and k[i][1] == s.new[i]]; tot += len(false)
            o.append('%d/%d/%d+%d %.2f' % (len(false), len(bad), len(gone) - len(sh), len(sh), s.took))
        print(m, 'gap', gap, 'speed', v, 'called bad and good / called bad / headers gone + too short to see, s:', '  '.join(o), flush=True)
print(m, 'good sectors called bad:', tot)
sys.exit(tot > 0)
