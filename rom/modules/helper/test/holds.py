"""holds.py [computers]: a drive on hold for another drive's DOS waits again after LIST, and by itself after a time"""
import sys; A = sys.argv[1:]; sys.argv = ['x']; import sim
from sim import check
HOLD = 0x0D
for m in A or sim.HZ:
    s = sim.ready(m, quiet=True); n = 3 if s.vic else None
    def hold(): s.h[s.L['drive']] = 9; s.host(s.L['hold_others']); s.idle(3e4)
    def lst(): t = s.now; c, a = s.host(s.L['drives'], 0, 0, 8); check(not c, 'LIST'); return (s.now - t) / 1e3
    s.transfer(5, n=n); hold(); check(s.d[HOLD], 'no hold'); took = lst(); check(not s.d[HOLD], 'still on hold after LIST'); r = s.transfer(6, n=n); check(r[0] == 0 and not any(s.results.values()), 'READ after it', r)
    t = s.now; x = s.recv(0x6F); check(x[:3] == b'73,' and s.now - t < 3e6, 'ATN after it', x); gone = lst()
    s.start(); s.idle(1.5e6); s.rom_id(); s.identify(); sim.i0(s); s.transfer(5, n=n); hold(); s.idle(5e6); check(s.d[HOLD], 'the hold has ended after 5 s'); s.idle(8e6); check(not s.d[HOLD], 'still on hold after 13 s')
    print(m, 'pass. LIST takes %.0f ms, and %.0f once the program has gone' % (took, gone))
