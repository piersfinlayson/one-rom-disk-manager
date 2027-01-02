"""faulty.py: puts a fault in the helper that the simulator loads, to show that a test finds it.  FAULT=<name> before any of the tests.
xor: the check of a write has no shift, so an error that repeats can cancel itself.  once: a sector that was right isn't checked again in the next job.
order: the check of a write only counts sync marks.
limit: the loader waits for a bit for ever.  load: it starts what it has received without a check.  id: the disk's ID in a header isn't looked at"""
import re
def crc(b):                                      # as in build.py
    s = [255] * 5; c = 1; a = 255
    for n in range(0, len(b), 5):
        for k in range(5): a ^= b[n + k] ^ s[k]; a = a << 1 | c; c = a >> 8; a &= 255; s[k] = a
    return bytes(s + [c])
def edit(s, edits, n, old, seal=None):           # edits in old, which is in the module or in one of its parts
    new = old
    for x, y in edits: new = re.sub(x, y, new, flags=re.S)
    assert new != old and len(new) == len(old), 'the fault has no place'
    if seal: new = seal(new)
    J = s.J; k = 0
    for o, f in [(J, 'module')] + [(p, 'data') for p in J['parts']]:
        b = bytes.fromhex(o[f]); k += b.count(old); o[f] = b.replace(old, new).hex()
    assert k == n, 'the fault goes in %d places' % k
def core_seal(b):                                # the last six bytes make all of the loader's check 0
    b = bytearray(b); s = [255] * 5; prev = 255; carry = 1
    for i in range(1280):
        if i >= 1274: b[i] = s[i % 5] ^ prev
        v = (b[i] ^ s[i % 5] ^ prev) << 1 | carry; carry = v >> 8; s[i % 5] = prev = v & 255
    return bytes(b)
part_seal = lambda b: b[:-6] + crc(b[:-6])
def put_in(s, name, out):
    f = lambda n: open(out + n, 'rb').read()
    if name == 'xor':
        edit(s, [(rb'(\x55.)\x2A', b'\\1\xEA'), (rb'(\x45[\x6D\x6E])\x2A', b'\\1\xEA')], 1, f('check'), part_seal)
        a, z = s.L['encode_groups'], s.L['encoded']; p = [p for p in s.J['parts'] if p['page'] * 256 <= a < p['page'] * 256 + len(p['data']) // 2 and 'WRIT' in p['name']][0]
        b = bytes.fromhex(p['data']); edit(s, [(rb'(\x45.)\x2A', b'\\1\xEA')], 1, b[a - p['page'] * 256:z - p['page'] * 256])
    elif name == 'once':
        a = s.L['check_all']; x = bytes([0x20, a & 255, a >> 8]); edit(s, [(re.escape(x), b'\xEA\xEA\xEA')], 1, x)
    elif name == 'limit': edit(s, [(rb'\xC6\x87\xF0.', b'\xEA\xEA\xEA\xEA')], 1, f('loader'))
    elif name == 'order': edit(s, [(rb'(\xE5\x65)\xF0.', b'\\1\xEA\xEA')], 1, f('check'), part_seal)
    elif name == 'load': edit(s, [(rb'\xAA\xD0.\x4C', b'\xAA\xEA\xEA\x4C')], 1, f('loader'))
    elif name == 'id':
        edit(s, [(rb'(\xD5\xE9)\xD0.', b'\\1\xEA\xEA')], 1, f('core'), core_seal); edit(s, [(rb'(\xD9\xE9\x00)\xD0.', b'\\1\xEA\xEA')], 1, f('write_1'), part_seal)
    else: raise SystemExit('FAULT=%s isn\'t one of faulty.py\'s' % name)
