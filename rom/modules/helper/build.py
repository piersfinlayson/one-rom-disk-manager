#!/usr/bin/env python3
"""build.py <out dir> <c64|vic20> <first page> <labels.txt or -> [NAME=value...]: the helper as or-dm would send it: out/module, its parts and out/module.json.

labels.txt is the ROM's, for the addresses of its tables.  With - they're made up, which is enough for the drive's programs.
A C64's second area, under One ROM, is at $A000."""
import json, os, re, struct, subprocess, sys
H = os.path.dirname(os.path.abspath(__file__)); out, machine, page, labels = sys.argv[1:5]; page = int(page, 0); out = os.path.abspath(out); os.makedirs(out, exist_ok=True)
L = {'table_' + g: 0x1000 + 0x100 * i for i, g in enumerate('base drive bus screen command'.split())} if labels == '-' else {}
for l in [] if labels == '-' else open(labels): p = l.split(); L.setdefault(p[2][1:], int(p[1], 16))
ZP = {'c64': 0x54, 'vic20': 0x58}[machine]
D = dict(SYSTEM={'c64': 1, 'vic20': 2}[machine], PAGE=page, ZERO_PAGE=ZP, UNDER=0xA0, BASE_MINOR=0, DRIVE_MINOR=0, BUS_MINOR=0, SCREEN_MINOR=0, COMMAND_MINOR=0, SUM_1541=0xE1B4, SUM_1571=0x0A00)
for g in 'base drive bus screen command'.split(): D[g.upper() + '_TABLE'] = L['table_' + g]
for a in sys.argv[5:]: k, v = a.split('='); D[k] = int(v, 0)
def run(*a): subprocess.run(a, check=True, cwd=out)
def crc(b):                                 # the 41 bits, as the drive and the computer work them out
    s = [255] * 5; c = 1
    a = 255; i = 0
    for n in range(0, len(b), 5):
        for k in range(5): a ^= b[n + k]; a ^= s[k]; a = a << 1 | c; c = a >> 8; a &= 255; s[k] = a
        a = s[4]
    return bytes(s + [c])
# The drive's parts
for f in ('core', 'read', 'write', 'check'): run('ca65', '-g', '-I', H + '/drive', '-o', f + '.o', H + '/drive/%s.s' % f)
run('ld65', '-C', H + '/drive/drive.cfg', '-o', 'drive', '-m', 'drive.map', '-Ln', 'drive.lab', 'core.o', 'read.o', 'write.o', 'check.o')
start = int(re.search(r'al (\w+) \.start\n', open(out + '/drive.lab').read())[1], 16)
run('ca65', '-D', 'START=%d' % start, '-o', 'loader.o', H + '/drive/loader.s'); run('ld65', '-C', H + '/drive/loader.cfg', '-o', 'loader', 'loader.o')
ld = open(out + '/loader', 'rb').read(); used = len(ld.rstrip(b'\0')) + 0
core = bytearray(open(out + '/drive.core', 'rb').read()); assert len(core) == 1280 and not any(core[-6:])
s = [255] * 5; prev = 255; carry = 1; col = 0   # the last six bytes make all of the loader's check 0
for i, x in enumerate(core):
    if i >= 1274: x = core[i] = s[col] ^ prev
    v = (x ^ s[col] ^ prev) << 1 | carry; carry = v >> 8; s[col] = prev = v & 255; col = (col + 1) % 5
assert not any(s) and not carry
open(out + '/core', 'wb').write(core)
part = open(out + '/drive.read', 'rb').read(); size = len(part); part += bytes(-len(part) % 5); part += crc(part); assert len(part) <= 250; open(out + '/read', 'wb').write(part)
D['READ_BYTES'] = len(part)
# The part to write goes over CORE_G, so the part to read sends that again first
def seal(name, b, fives=None): n = len(b); b += bytes((fives * 5 if fives else n + -n % 5) - n); b += crc(b); open(out + '/' + name, 'wb').write(b); return n
sy = {l.split()[2][1:]: int(l.split()[1], 16) for l in open(out + '/drive.lab')}
g = sy['__CORE_G_LOAD__'] - 0x600 + 0x300; assert core[g:g + sy['__CORE_G_SIZE__']] and sy['__CORE_G_SIZE__'] % 5 == 0; seal('where', bytes(core[g:g + sy['__CORE_G_SIZE__']]))
w = open(out + '/drive.write', 'rb').read(); seal('write_1', w[:180]); print('write', 180 + seal('write_2', w[180:]), 'of 350, check', seal('check', open(out + '/drive.check', 'rb').read(), 44), 'of 220, where', sy['__CORE_G_SIZE__'])
D.update(WHERE_BYTES=os.path.getsize(out + '/where'), WRITE_1_BYTES=os.path.getsize(out + '/write_1'), WRITE_2_BYTES=os.path.getsize(out + '/write_2'))
assert 13 not in (D['SUM_1541'] >> 8, D['SUM_1571'] >> 8), 'the DOS takes a carriage return off the end of a command'
# The computer's
A = page * 256
if machine == 'vic20':
    M = [('MODULE', A, 0x800), ('READPT', A + 0x800, 0x400), ('WRITEPT', A + 0x800, 0x400), ('SETUPW', A + 0xE00, 0x200), ('DRIVEPW', A + 0xE00, 0x900), ('SETUPR', A + 0xC00, 0x100), ('LOADPT', A + 0xE00, 0x900), ('DRIVEPR', A + 0xE00, 0x900), ('EVENTPT', A + 0x1700, 0x500)]
    V = (A + 0xD88, 0x78); S = [('COMMON', 'MODULE'), ('READING', 'READPT'), ('WRITING', 'WRITEPT'), ('SETUP_W', 'SETUPW'), ('DRIVE_W', 'DRIVEPW'), ('SETUP_R', 'SETUPR'), ('LOADING', 'LOADPT'), ('LOADED', 'LOADPT'), ('DRIVE_R', 'DRIVEPR'), ('EVENTS', 'EVENTPT')]
    P = ['READPT', 'WRITEPT', 'SETUPR', 'DRIVEPR', 'EVENTPT', 'LOADPT', 'SETUPW', 'DRIVEPW']; total = 28
else:
    M = [('MODULE', A, 0xC00), ('READPT', A + 0xC00, 0x900), ('WRITEPT', A + 0xC00, 0x900), ('LOADPT', A + 0xC00, 0x900)]; V = None
    S = [('COMMON', 'MODULE'), ('EVENTS', 'MODULE'), ('VARS', 'MODULE'), ('READING', 'READPT'), ('SETUP_R', 'READPT'), ('DRIVE_R', 'READPT'), ('WRITING', 'WRITEPT'), ('SETUP_W', 'WRITEPT'), ('DRIVE_W', 'WRITEPT'), ('LOADING', 'LOADPT'), ('LOADED', 'LOADPT')]
    P = ['READPT', 'WRITEPT', 'LOADPT']; total = 0x15
with open(out + '/module.cfg', 'w') as f:
    f.write('MEMORY {\n' + (' VARS: start = $%04X, size = $%04X, type = rw, file = "";\n' % V if V else ''))
    for n, a, z in M: f.write(' %s: start = $%04X, size = $%04X, type = rw, file = "%%O.%s";\n' % (n, a, z, n))
    f.write('}\nSEGMENTS {\n' + (' VARS: load = VARS, type = bss;\n' if V else ''))
    for s_, m in S: f.write(' %s: load = %s, type = rw%s;\n' % (s_, m, ', align = $100' if s_ == 'LOADED' else ''))
    f.write('}\n')
objs = []
for f in ('common', 'read_c', 'write_c', 'events', 'loading'):
    run('ca65', '-g', *sum((['-D', '%s=%d' % x] for x in D.items()), []), '-I', H, '-I', H + '/..', '--bin-include-dir', out, '-l', f + '.lst', '-o', f + '.o', H + '/%s.s' % f); objs.append(f + '.o')
run('ld65', '-C', 'module.cfg', '-o', 'm', '-m', 'm.map', '-Ln', 'm.lab', *objs)
pages = lambda n: (lambda b: b + bytes(-len(b) % 256))(open(out + '/m.' + n, 'rb').read())
J = dict(machine=machine, page=page, total=total, zero_page=[ZP, 21], module=pages('MODULE').hex(), parts=[dict(name=n, page=dict((m, a) for m, a, z in M)[n] >> 8, data=pages(n).hex()) for n in P])
J['labels'] = {l.split()[2][1:]: int(l.split()[1], 16) for l in open(out + '/m.lab')}
json.dump(J, open(out + '/module.json', 'w'))
seg = {m[0]: int(m[1], 16) for m in re.findall(r'^(\w+) +\w{6} +\w{6} +(\w{6}) ', open(out + '/m.map').read(), re.M)}; dseg = {m[0]: int(m[1], 16) for m in re.findall(r'^(\w+) +\w{6} +\w{6} +(\w{6}) ', open(out + '/drive.map').read(), re.M)}
if 'quiet' not in os.environ: print(machine, 'page $%02X' % page, seg, 'variables', seg['VARS']); print('drive', dseg, 'read', size, 'of 351')
