#!/usr/bin/env python3
"""load_file.py <module.json> <slot> <out>: the requests that load a helper, for the run helper of test/cbm-8bit/test/dm_test.lua, as or-dm would send them.
A line has W, the page in the slot and the pages, or S, the first 40 bytes of the header and the part record.  Prints the slots and pages it uses"""
import json, struct, sys, zlib
J = json.load(open(sys.argv[1])); slot = int(sys.argv[2]); size = 32 if J['machine'] == 'vic20' else 64; at = 0
def place(n):                                    # a part in the next slot can't start in the one before it, to keep this simple
    global at
    if at % size + n > size: at += size - at % size
    r = at; at += n; return slot + r // size, r % size
m = bytearray.fromhex(J['module']); out = []; own = place(len(m) // 256); parts = m[15]
m[10:12] = struct.pack('<H', (1 << len(J['parts'])) - 1)
areas = [(1, J['page'], J['total'])] + ([(2, 0xA0, 16)] if J.get('under', J['machine'] == 'c64') else []) + [(0x81, J['zero_page'][0], J['zero_page'][1])]
for i, a in enumerate(areas): m[16 + 3 * i:19 + 3 * i] = bytes(a)
def write(s, p, b):
    for i in range(0, len(b), 512): out.append('W %02x%02x%s' % (s, p + i // 256, b[i:i + 512].hex()))
for i, p in enumerate(J['parts']):
    b = bytes.fromhex(p['data']); s, q = place(len(b) // 256); m[parts + 8 * i:parts + 8 * i + 8] = bytes([s, q, len(b) // 256, p['page']]) + struct.pack('<I', zlib.crc32(b)); write(s, q, b)
write(*own, bytes(m)); out.append('S %s%s' % ((bytes([*own, len(m) // 256, J['page']]) + struct.pack('<I', zlib.crc32(bytes(m)))).hex(), bytes(m[:40]).hex()))
open(sys.argv[3], 'w').write('\n'.join(out) + '\n'); print('slots from', slot, 'pages', at)
