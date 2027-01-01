/* sim.c - a 6502 and a Disk II, simulated to the cycle

   Every cycle is a bus access, as it is on a 6502, and the disk moves by that cycle's length.  Each
   65th cycle is longer, as an Apple II's is.

   The track is a list of places where the flux changes.  The controller is modelled by its behaviour,
   and not by its ROM:

     Reading   It has two clocks in a cycle and 8 in a bit.  A flux change is a 1.  A 0 is shifted in 12
               clocks after the last flux change, and then every 8.  A finished byte can be read for `hold`
               microseconds, which is an estimate.
     Writing   A byte loaded into the register is written a bit every 4 cycles, and 0s follow it until
               the next.  Two loads that aren't a multiple of 4 cycles apart, or are under 32, are
               counted in `misaligned`. */
#include "sim.h"

u8 mem[65536], A, X, Y, SP; u16 PC; int CF; static int N, V, D, I, Z;
Track trk[TRACKS]; int headq;
double now, pos, rpm = 300, wobble, jitter, hold = 8;
long cyc, misaligned, writes_seen, resets_n; int protected_, no_drive, no_disk;
double last_write_from, last_write_len; long write_gap_min;

int real_load(const char *n);
int motor; static int q6, q7, phases, next_p;           /* next_p: the next flux change to pass */
static u8 reg, part; static double done_at = -1e9, tz; static double wob_at;
static double wpos, wlen; static long wload; static u8 wbyte; static double newp[MAXP * 2]; static int nn; static int writing;

void stick(u8 v) { reg = v; }
static double uniform(void) { return rand() / (RAND_MAX + 1.0); }
/* With the controller's own ROM, 341-0028-A, its state machine runs in place of the model above: two steps in a
   cycle.  The ROM's address is the state, then no flux change, writing, loading, and bit 7 of the register. */
u8 p6[256]; int real; static u8 seq, last_out, bus, had7; void (*on_byte)(u8 v, double at);
static int lss(int pulse) {                         /* 1 when it writes a flux change */
    u8 op = p6[(seq & 0xE1) | (pulse ? 0 : 0x10) | q7 << 3 | q6 << 2 | reg >> 7 << 1];
    switch (op & 15) { case 8: case 12: break; case 9: reg <<= 1; break; case 13: reg = reg << 1 | 1; break;
        case 10: case 14: reg = reg >> 1 | (protected_ ? 0x80 : 0); break; case 11: case 15: reg = bus; break; default: reg = 0; }
    if (reg >> 7 && !had7 && on_byte) on_byte(reg, now);
    had7 = reg >> 7;
    seq = (op & 0xC0) | (op & 0x20) >> 5 | (op & 0x10) << 1;
    int out = op >> 7, flux = out != last_out; last_out = out; return flux;
}

int quarter[160], use_quarter;                      /* for a WOZ: which of trk[] is under the head at each quarter track, or -1 */
static Track none;
int knocks[2]; static double knock_at[2] = {-1e9, -1e9}, off_at;      /* how often each head is driven against its stop */
int two_drives, drive_2; static int head_1, head_2;      /* the second drive's tracks are trk[80] on */
static Track *track(void) { if (drive_2) { int t = (headq + 2) / 4; return &trk[80 + (t < 79 ? t : 79)]; } if (use_quarter) return quarter[headq] < 0 ? &none : &trk[quarter[headq]]; int t = (headq + 2) / 4; return &trk[t < TRACKS ? t : TRACKS - 1]; }

static void find_next(void) {
    Track *t = track(); int lo = 0, hi = t->n;
    while (lo < hi) { int m = (lo + hi) / 2; if (t->p[m] <= pos) lo = m + 1; else hi = m; }
    next_p = lo;
}
void spin_to(double p) { pos = p; find_next(); reg = part = 0; done_at = -1e9; tz = now + 6; }
void sim_reset(void) { q6 = q7 = writing = 0; reg = part = 0; done_at = -1e9; phases = 0; find_next(); }

static void shift(int b, double at) {
    if (!b && !part) return;                        /* a byte starts with a 1 */
    part = part << 1 | b;
    if (part & 0x80) { reg = part; done_at = at; part = 0; }
}


void (*after_write)(Track *t);                      /* for a test that damages what was written */
int no_write;                                       /* the drive changes nothing when it is written to, and reports no fault */
static void end_write(void) {
    /* What was written replaces everything it passed over.  Only the last turn of it is left.  Both lists are in
       order, so they are merged. */
    Track *t = track(); static double out[MAXP * 2], add[MAXP * 2]; int n = 0, m = 0, k = 0, first = 0, wrap;
    double from = wlen > TURN ? wlen - TURN : 0, len = wlen - from, a = fmod(wpos + from, TURN), b = a + len;
    while (first < nn && newp[first] < from) first++;
    for (wrap = first; wrap < nn && fmod(wpos + from, TURN) + newp[wrap] - from < TURN; wrap++) ;
    for (int i = wrap; i < nn; i++) add[m++] = a + newp[i] - from - TURN;
    for (int i = first; i < wrap; i++) add[m++] = a + newp[i] - from;
    for (int i = 0; i < t->n; i++) {
        double p = t->p[i]; if ((p >= a && p < b) || p < b - TURN) continue;
        while (k < m && add[k] <= p) out[n++] = add[k++];
        out[n++] = p;
    }
    while (k < m) out[n++] = add[k++];
    if (n > MAXP) { fprintf(stderr, "track too long\n"); exit(1); }
    if (!no_write) memcpy(t->p, out, n * sizeof *out), t->n = n;
    last_write_from = wpos; last_write_len = wlen; writing = 0; writes_seen++;
    if (after_write) after_write(t);
    find_next(); reg = part = 0; done_at = -1e9; tz = now + 6;
}

static void tick(void) {
    double dt = 14 / 14.31818 + (cyc % 65 == 64 ? 2 / 14.31818 : 0), t0 = now;
    double speed = rpm / 300 * (1 + wobble * sin(2 * M_PI * now / 200000 * 1.0 + wob_at));
    double p1 = pos + dt * speed; Track *t = track();
    now += dt; cyc++; if (off_at && now > off_at) motor = 0, off_at = 0;
    if (real && motor && !no_drive) {
        for (int k = 0; k < 2; k++) {
            double to = pos + dt * speed / 2; int pulse = 0;
            if (no_disk) pulse = uniform() < dt / 18;
            else if (!writing) for (;;) {
                double np = next_p < t->n ? t->p[next_p] : (t->n ? t->p[0] + TURN : 1e18); if (jitter && np < 1e17) { static double was, off; if (np != was) { was = np; off = (uniform() - .5) * 2 * jitter; } np += off; }
                if (np > to) break;
                pulse = 1; tz = now; if (next_p < t->n) next_p++; else { next_p = 1; pos -= TURN; to -= TURN; }
            }
            if (!pulse && !writing && now - tz > 15 && uniform() < .04) pulse = 1;      /* the drive's amplifier makes up changes when there are none */
            int flux = lss(pulse);
            if (writing) { if (flux) newp[nn++] = wlen; wlen += dt * speed / 2; }
            pos = to; if (pos >= TURN) { pos -= TURN; next_p = 0; }
        }
        return;
    }
    if (writing) {
        long k = cyc - wload;
        if (wload && k >= 0 && k % 4 == 0) { long i = k / 4; if (i < 8 && wbyte >> (7 - i) & 1) newp[nn++] = wlen + dt * speed; }
        wlen += dt * speed;
    } else if (motor && !no_drive) {
        for (;;) {                                  /* flux changes and 0s in the order they happen */
            double np = next_p < t->n ? t->p[next_p] : (t->n ? t->p[0] + TURN : 1e18);
            double at = np <= p1 ? t0 + (np - pos) / speed : 1e18;
            if (no_disk) { at = 1e18; if (uniform() < dt / 9) { at = t0; } }
            if (at < 1e17 && jitter && !no_disk) at += (uniform() - 0.5) * 2 * jitter;
            if (tz <= now && tz <= at) { shift(0, tz); tz += 8 * 14 / 14.31818 / 2; continue; }
            if (at < 1e17) {
                shift(1, at); tz = at + 12 * 14 / 14.31818 / 2;
                if (no_disk) break;
                if (next_p < t->n) next_p++; else { next_p = 1; pos -= TURN; p1 -= TURN; }
                continue;
            }
            break;
        }
    }
    pos = p1; if (pos >= TURN) { pos -= TURN; next_p = 0; }
}

static u8 io(u16 a, int w, u8 v) {
    int s = a & 15;
    if ((a & 0xFFF0) != 0xC0E0) return 0;
    if (s < 8) {
        int ph = s >> 1; if (s & 1) phases |= 1 << ph; else phases &= ~(1 << ph);
        if (writing) return 0;
        for (int d = -2; d <= 2; d += 4) {          /* a magnet next to the head pulls it half a track */
            int p = headq + d < 0 ? 3 : (headq + d) / 2; if (!(phases >> (p & 3) & 1) || phases >> (headq / 2 & 3) & 1) continue;
            if (headq + d < 0) { if (now - knock_at[drive_2] > 700000) knocks[drive_2]++; knock_at[drive_2] = now; break; }      /* its stop */
            headq += d; find_next(); break;
        }
    } else switch (s) {
        case 8: if (writing) end_write();
                if (motor && !off_at) off_at = now + 1e6; break;      /* the motor runs on for a second */
        case 9: motor = 1; off_at = 0; break;
        case 10: if (two_drives && drive_2) { head_2 = headq; headq = head_1; drive_2 = 0; find_next(); } no_drive = two_drives == 2 ? 0 : no_drive; if (two_drives == 1) no_drive = 0; break;
        case 11: if (two_drives == 2 && !drive_2) { head_1 = headq; headq = head_2; drive_2 = 1; find_next(); } else if (two_drives == 1) no_drive = 1; break;      /* 1: there is only the first */
        case 12: q6 = 0; break;
        case 13: q6 = 1; break;
        case 14: q7 = 0; if (writing) end_write(); break;
        case 15: q7 = 1; break;
    }
    if (w) bus = v;
    if (real) {
        if (q7 && !writing) { writing = 1; wpos = pos; wlen = 0; nn = 0; last_out = seq >> 7; }
        if (q7 && q6 && w) { if (wload && writing && nn) { long k = cyc - wload; if (k < 200 && (k % 4 || k < 32)) misaligned++; } wload = cyc; }
        return s & 1 ? 0 : reg;
    }
    if (q7 && q6 && w) {
        if (!writing) { writing = 1; wpos = pos; wlen = 0; nn = 0; wload = 0; }
        else if (wload) { long k = cyc - wload; if (k % 4 || k < 32) misaligned++; if (!write_gap_min || k < write_gap_min) write_gap_min = k; }
        wload = cyc; wbyte = v;
        if (v >> 7) newp[nn++] = wlen;
    }
    if (s & 1) return 0;
    if (q6 && !q7) return protected_ ? 0x80 : 0;
    return now - done_at <= hold ? reg : part;
}

/* The RESET key: the controller's switches all go off, and so does the other RAM */
extern int aux_rd, aux_wr, lc_rd, lc_wr;
void reset_key(void) { io(0xC0E8, 0, 0); if (two_drives) io(0xC0EA, 0, 0); q6 = q7 = 0; phases = 0; aux_rd = aux_wr = lc_rd = lc_wr = 0; SP = rand(); }

/* A whole 64 KB IIe: its ROM, the Disk II's boot ROM in slot 6, bank-switched RAM and the display switches. */
int iie; u8 iie_rom[0x4000], boot_rom[256], lc[0x4000], sw_text = 1, sw_mix, sw_page2, sw_hires; int unknown_ops;
static int lcr, lcw, bank2 = 1, pre, intcx;
static u16 lca(u16 a) { return a >= 0xE000 ? a - 0xE000 + 0x2000 : a - 0xD000 + (bank2 ? 0x1000 : 0); }
static u8 iie_io(u16 a, int w, u8 v) {
    int s = a & 255;
    if (s >= 0xE0 && s < 0xF0) return io(a, w, v);
    if (w && s == 6) intcx = 0;
    if (w && s == 7) intcx = 1;
    if (s >= 0x50 && s < 0x58) { if (s < 0x52) sw_text = s & 1; else if (s < 0x54) sw_mix = s & 1; else if (s < 0x56) sw_page2 = s & 1; else sw_hires = s & 1; }
    if (s >= 0x80 && s < 0x90) { bank2 = !(s & 8); lcr = (s & 3) == 0 || (s & 3) == 3; if (s & 1) { if (!w) { if (pre) lcw = 1; pre = 1; } else pre = 0; } else pre = lcw = 0; }
    switch (s) { case 0x11: return bank2 << 7; case 0x12: return lcr << 7; case 0x15: return intcx << 7; case 0x19: return cyc % 17030 < 12480 ? 0x80 : 0;
        case 0x1A: return sw_text << 7; case 0x1B: return sw_mix << 7; case 0x1C: return sw_page2 << 7; case 0x1D: return sw_hires << 7; }
    return s < 0x10 ? 0 : (s >= 0x20 ? mem[0x2000 + cyc % 0x2000] : 0);
}
static u8 iie_rd(u16 a) {
    if (a < 0xC000) return mem[a];
    if (a >= 0xD000) return lcr ? lc[lca(a)] : iie_rom[a - 0xC000];
    if (a < 0xC100) return iie_io(a, 0, 0);
    if (a >= 0xC600 && a < 0xC700 && !intcx) return boot_rom[a & 255];
    return intcx || a >= 0xC800 || a >> 8 == 0xC3 ? iie_rom[a - 0xC000] : 0xA0;
}
static void iie_wr(u16 a, u8 v) { if (a < 0xC000) mem[a] = v; else if (a >= 0xD000) { if (lcw) lc[lca(a)] = v; } else if (a < 0xC100) iie_io(a, 1, v); }

/* For the disk manager's own ROM: reads from rom_base up go to rom_hook, and there is RAM up to ram_top. */
u8 (*rom_hook)(int at); int rom_base = 0x10000, ram_top = 0xC000; u16 last_pc; u8 (*card_hook)(u16 a, int w, u8 v);
/* The other bank of $0200 to $BFFF, which has aux_size bytes: 0, or 1 KB at every address, or 64 KB. */
int aux_rd, aux_wr, aux_size; static u8 aux[0x10000];
/* The RAM at the ROM's addresses, and writes there while it is off */
int lc_rd, lc_wr; long rom_writes;
/* Accesses to $C020 to $C02F.  Any of them changes the half of a 32 KB ROM that a IIc reads. */
long rom_flips;
 static u8 lc_ram[0x2000];
static u8 rd(u16 a) { tick(); if ((a & 0xFFF0) == 0xC020) rom_flips++; if (a >= rom_base) return lc_rd ? lc_ram[a & 0x1FFF] : rom_hook(a - rom_base); if (aux_rd && a >= 0x200 && a < 0xC000) return aux_size ? aux[a % aux_size] : 0xA0; if (a >= ram_top && a < 0xC000) return rand(); if (card_hook && a >= 0xC000 && a < 0xD000 && (a & 0xFFF0) != 0xC0E0) return card_hook(a, 0, 0); if (iie) return iie_rd(a); return a >= 0xC000 && a < 0xD000 ? io(a, 0, 0) : mem[a]; }
static void wr(u16 a, u8 v) { tick(); if ((a & 0xFFF0) == 0xC020) rom_flips++; if (a >= rom_base) { if (lc_wr) lc_ram[a & 0x1FFF] = v; else rom_writes++; } if (aux_wr && a >= 0x200 && a < 0xC000) { if (aux_size) aux[a % aux_size] = v; return; } if (a >= rom_base || (a >= ram_top && a < 0xC000)) return; if (card_hook && a >= 0xC000 && a < 0xD000 && (a & 0xFFF0) != 0xC0E0) { card_hook(a, 1, v); return; } if (iie) { iie_wr(a, v); return; } if (a >= 0xC000 && a < 0xD000) io(a, 1, v); else if (a < 0xC000) mem[a] = v; }
u8 peek(u16 a) { long c = cyc; double n = now; u8 v = rd(a); (void)c; (void)n; return v; }
static u8 nz(u8 v) { N = v >> 7; Z = !v; return v; }
static void push(u8 v) { wr(0x100 + SP--, v); }
static u8 pull(void) { return rd(0x100 + ++SP); }

static u16 ea(int m, int store) {
    u16 a, b; u8 z;
    switch (m) {
    case 1: return PC++;                                                        /* immediate */
    case 2: return rd(PC++);                                                    /* zp */
    case 3: z = rd(PC++); rd(z); return (u8)(z + X);
    case 4: z = rd(PC++); rd(z); return (u8)(z + Y);
    case 5: a = rd(PC++); return a | rd(PC++) << 8;                             /* abs */
    case 6: case 7: a = rd(PC++); a |= rd(PC++) << 8; b = a + (m == 6 ? X : Y);
        if (store || (a ^ b) & 0xFF00) rd((a & 0xFF00) | (b & 0xFF));
        return b;
    case 8: z = rd(PC++); rd(z); z += X; a = rd(z); return a | rd((u8)(z + 1)) << 8;
    case 9: z = rd(PC++); a = rd(z); a |= rd((u8)(z + 1)) << 8; b = a + Y;
        if (store || (a ^ b) & 0xFF00) rd((a & 0xFF00) | (b & 0xFF));
        return b;
    }
    return 0;
}
static void bcd(u8 v, int sub) {
    int r, l, h;
    if (!sub) { l = (A & 15) + (v & 15) + CF; h = (A >> 4) + (v >> 4); if (l > 9) l += 6; if (l > 15) h++; Z = !(u8)(A + v + CF); N = h >> 3 & 1; V = (~(A ^ v) & (A ^ h << 4)) >> 7 & 1; if (h > 9) h += 6; CF = h > 15; A = h << 4 | (l & 15); }
    else { r = A - v - !CF; l = (A & 15) - (v & 15) - !CF; h = (A >> 4) - (v >> 4); if (l < 0) { l -= 6; h--; } if (h < 0) h -= 6; V = ((A ^ v) & (A ^ r)) >> 7 & 1; CF = r >= 0; nz(r); A = h << 4 | (l & 15); }
}
static void adc(u8 v) { int r = A + v + CF; if (D) { bcd(v, 0); return; } V = (~(A ^ v) & (A ^ r)) >> 7 & 1; CF = r >> 8; A = nz(r); }
static void compare(u8 r, u8 v) { CF = r >= v; nz(r - v); }
static u8 rmw(int k, u8 v) {
    int c = CF;
    switch (k) { case 0: CF = v >> 7; return nz(v << 1); case 1: CF = v >> 7; return nz(v << 1 | c); case 2: CF = v & 1; return nz(v >> 1);
                 case 3: CF = v & 1; return nz(v >> 1 | c << 7); case 6: return nz(v - 1); default: return nz(v + 1); }
}
static void branch(int yes) { int8_t o = rd(PC++); if (yes) { u16 t = PC + o; rd(PC); if ((t ^ PC) & 0xFF00) rd((PC & 0xFF00) | (t & 0xFF)); PC = t; } }

static void step(void) {
    u8 op = rd(PC++); u16 a;
    static const int m1[8] = {8, 2, 1, 5, 9, 3, 7, 6}, m2[8] = {1, 2, 0, 5, 0, 3, 0, 6};
    if ((op & 3) == 1) {
        int k = op >> 5, m = m1[op >> 2 & 7];
        if (k == 4) { wr(ea(m, 1), A); return; }
        u8 v = rd(ea(m, 0));
        switch (k) { case 0: A = nz(A | v); break; case 1: A = nz(A & v); break; case 2: A = nz(A ^ v); break; case 3: adc(v); break;
                     case 5: A = nz(v); break; case 6: compare(A, v); break; case 7: if (D) bcd(v, 1); else adc(v ^ 255); break; }
        return;
    }
    if ((op & 3) == 2 && op != 0xA2 && (op & 0x1F) != 0x1A && (op & 0x1F) != 0x12 && (op & 0x1F) != 2) {
        int k = op >> 5, f = op >> 2 & 7, m = m2[f];
        if (f == 2) { if (k < 4) { rd(PC); A = rmw(k, A); return; } rd(PC);
            if (op == 0x8A) A = nz(X); else if (op == 0xAA) X = nz(A); else if (op == 0xCA) X = nz(X - 1); return; }
        if (k == 4) { wr(ea(m == 3 ? 4 : m, 1), X); return; }
        if (k == 5) { X = nz(rd(ea(m == 3 ? 4 : m == 6 ? 7 : m, 0))); return; }
        a = ea(m, 1); u8 v = rd(a); wr(a, v); wr(a, rmw(k, v)); return;
    }
    if (op == 0) { rd(PC++); push(PC >> 8); push(PC); push(N << 7 | V << 6 | 0x30 | D << 3 | I << 2 | Z << 1 | CF); I = 1; a = rd(0xFFFE); PC = a | rd(0xFFFF) << 8; return; }
    if (op == 0x40) { rd(PC); rd(0x100 + SP); u8 p = pull(); N = p >> 7; V = p >> 6 & 1; D = p >> 3 & 1; I = p >> 2 & 1; Z = p >> 1 & 1; CF = p & 1; a = pull(); PC = a | pull() << 8; return; }
    if ((op & 0x1F) == 0x10) { int f[8] = {!N, N, !V, V, !CF, CF, !Z, Z}; branch(f[op >> 5]); return; }
    switch (op) {
    case 0x20: { u8 l = rd(PC++); rd(0x100 + SP); push(PC >> 8); push(PC); PC = l | rd(PC) << 8; return; }
    case 0x60: { rd(PC); rd(0x100 + SP); u8 l = pull(); PC = l | pull() << 8; rd(PC++); return; }
    case 0x4C: a = rd(PC++); PC = a | rd(PC) << 8; return;
    case 0x6C: a = rd(PC++); a |= rd(PC) << 8; PC = rd(a); PC |= rd((a & 0xFF00) | (u8)(a + 1)) << 8; return;
    case 0x08: rd(PC); push(N << 7 | V << 6 | 0x30 | D << 3 | I << 2 | Z << 1 | CF); return;
    case 0x28: { rd(PC); rd(0x100 + SP); u8 p = pull(); N = p >> 7; V = p >> 6 & 1; D = p >> 3 & 1; I = p >> 2 & 1; Z = p >> 1 & 1; CF = p & 1; return; }
    case 0x48: rd(PC); push(A); return;
    case 0x68: rd(PC); rd(0x100 + SP); A = nz(pull()); return;
    case 0xA0: Y = nz(rd(PC++)); return; case 0xA2: X = nz(rd(PC++)); return;
    case 0xA4: Y = nz(rd(ea(2, 0))); return; case 0xB4: Y = nz(rd(ea(3, 0))); return;
    case 0xAC: Y = nz(rd(ea(5, 0))); return; case 0xBC: Y = nz(rd(ea(6, 0))); return;
    case 0x84: wr(ea(2, 1), Y); return; case 0x94: wr(ea(3, 1), Y); return; case 0x8C: wr(ea(5, 1), Y); return;
    case 0xC0: compare(Y, rd(PC++)); return; case 0xC4: compare(Y, rd(ea(2, 0))); return; case 0xCC: compare(Y, rd(ea(5, 0))); return;
    case 0xE0: compare(X, rd(PC++)); return; case 0xE4: compare(X, rd(ea(2, 0))); return; case 0xEC: compare(X, rd(ea(5, 0))); return;
    case 0x24: case 0x2C: { u8 v = rd(ea(op == 0x24 ? 2 : 5, 0)); N = v >> 7; V = v >> 6 & 1; Z = !(v & A); return; }
    }
    rd(PC);
    switch (op) {
    case 0x18: CF = 0; return; case 0x38: CF = 1; return; case 0x58: I = 0; return; case 0x78: I = 1; return;
    case 0xB8: V = 0; return; case 0xD8: D = 0; return; case 0xEA: case 0x1A: return;
    case 0x88: Y = nz(Y - 1); return; case 0xC8: Y = nz(Y + 1); return; case 0xE8: X = nz(X + 1); return;
    case 0xA8: Y = nz(A); return; case 0x98: A = nz(Y); return; case 0xBA: X = nz(SP); return; case 0x9A: SP = X; return;
    }
    if (iie) { unknown_ops++; return; }
    fprintf(stderr, "opcode %02X at %04X\n", op, PC - 1); exit(1);
}
void iie_reset(void) { iie = 1; lcr = lcw = pre = intcx = 0; bank2 = 1; SP = 0xFF; I = 1; PC = iie_rom[0x3FFC] | iie_rom[0x3FFD] << 8; }
void step_one(void) { step(); }
void iie_run(double until) { while (now < until) { if (iie && 0) break; step(); } }

int call(u16 at, long limit) {
    long end = cyc + limit; SP = 0xF0; push(0xFF); push(0xEF); PC = at; wob_at = uniform() * 6.283;
    while (PC != 0xFFF0) { step(); if (cyc > end) return 0; }
    return 1;
}

int real_load(const char *n) { FILE *f = fopen(n, "rb"); if (!f) return 0; real = fread(p6, 1, 256, f) == 256; fclose(f); return real; }
