#!/usr/bin/env python3
"""one_file.py <vic20|c64> <out dir of build.py> <file>: the helper's four sources as one, for module.py.  Each segment of module.cfg is in CODE or in a part, in
the linker's order, and the variables are addresses.  The drive's programs are bytes in it"""
import os, re, sys
H = os.path.dirname(os.path.abspath(__file__)); machine, bins, out = sys.argv[1:]; vic = machine == 'vic20'
FILES = ('common', 'read_c', 'write_c', 'events', 'loading')
ALL, R, W = 'READ WRITE FORMAT TEST COPY', 'READ WRITE COPY', 'WRITE COPY'     # a write that finds no header is followed by a read
AT = {'vic20': [('CODE', 0, ['COMMON'], ''), ('PART1', 8, ['READING'], R), ('PART2', 8, ['WRITING'], W), ('PART3', 0xC, ['SETUP_R'], R), ('PART4', 0xE, ['DRIVE_R'], R),
                ('PART5', 0x17, ['EVENTS'], ALL), ('PART6', 0xE, ['LOADING', 'LOADED'], ALL), ('PART7', 0xE, ['SETUP_W'], W), ('PART8', 0xE, ['DRIVE_W'], W)],
      'c64': [('CODE', 0, ['COMMON', 'EVENTS', 'VARS'], ''), ('PART1', 0xC, ['READING', 'SETUP_R', 'DRIVE_R'], R), ('PART2', 0xC, ['WRITING', 'SETUP_W', 'DRIVE_W'], W), ('PART3', 0xC, ['LOADING', 'LOADED'], ALL)]}[machine]
VARS = 'PAGE * 256 + $D88'
def whole(name):                                 # a file, with those that it includes from ../cbm
    return re.sub(r'^\.include "(\.\./cbm/.*)"$', lambda m: whole(m[1]), open(os.path.join(H, name)).read(), flags=re.M)
text = {f: whole(f + '.s') for f in FILES}
labels = {f: set(re.findall(r'^([A-Za-z_]\w*)(?::|\s*=)', t, re.M)) for f, t in text.items()}
for f in FILES:
    for n in sorted(labels[f]):
        if sum(n in labels[g] for g in FILES) > 1: text[f] = re.sub(r'(?<![@\w])%s(?!\w)' % n, f + '_' + n, text[f])
seg = {}; before = []
for f in FILES:
    now = None
    for l in text[f].split('\n'):
        m = re.match(r'\s*\.segment "(\w+)"', l)
        if m: now = seg.setdefault(m[1], []); continue
        if re.match(r'\s*\.(import|export|include)\b', l): continue
        if re.match(r'; (REQUIRES|ZERO_PAGE)', l): continue
        m = re.match(r'(.*)\.incbin "(\w+)"', l)
        if m: b = open(os.path.join(bins, m[2]), 'rb').read(); now.append(m[1]); now += ['    .byte ' + ', '.join('$%02X' % x for x in b[i:i + 16]) for i in range(0, len(b), 16)]; continue
        if not l.startswith(';'): (before if now is None else now).append(l)
macros = []                                  # one in a later segment can be used in an earlier one
for x in seg:
    keep, inside = [], False
    for l in seg[x]:
        if re.match(r'\.macro (SENDER|PIECES)', l): inside = True
        (macros if inside else keep).append(l)
        if l.startswith('.endmacro'): inside = False
    seg[x] = keep
inc = whole('helper.inc')
o = ['; The drive helper for a %s, made by one_file.py' % ('VIC-20' if vic else 'C64'), ';', '; REQUIRES BASE 1.0', '; REQUIRES DRIVE 1.1', '; REQUIRES BUS 1.0', '; RAM_PAGES %d' % (28 if vic else 21)] + ([] if vic else ['; UNDER_PAGES 16']) + ['; ZERO_PAGE 21', '; SYSTEMS ' + machine.upper()]
o += ['; %s PAGE %d JOBS %s' % (n, p, j) for n, p, s, j in AT if j]
o += ['', 'SUM_1541 = $E1B4', 'SUM_1571 = $0A00', *('%s_BYTES = %d' % (n.upper(), os.path.getsize(os.path.join(bins, n))) for n in ('read', 'where', 'write_1', 'write_2'))] + [inc] + macros
at = 0; v = []
for l in seg['VARS'] if vic else ():
    m = re.match(r'(\w+):\s*(?:\.res (\w+))?', l)
    if m: v.append('%s = %s + %d' % (m[1], VARS, at)); at += int(m[2]) if m[2] and m[2].isdigit() else 23 if m[2] == 'DRIVES' else 0
    elif l.strip() and not l.strip().startswith(';'): sys.exit('VARS: ' + l)
o += v + before
for n, p, s, j in AT:
    o += ['.segment "%s"' % n, '.org (PAGE + %d) * 256' % p]
    for x in s:
        if x == 'LOADED': o.append('    .res (>(* + 255)) * 256 - *')
        o += seg[x]
open(out, 'w').write('\n'.join(o) + '\n')
