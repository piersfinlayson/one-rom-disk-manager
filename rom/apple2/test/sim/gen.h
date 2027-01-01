/* Makes and checks 16-sector tracks without any 6502 code, so a fault in ours can't hide in both. */
#include "sim.h"
static const u8 NIB[64] = {
    0x96,0x97,0x9A,0x9B,0x9D,0x9E,0x9F,0xA6,0xA7,0xAB,0xAC,0xAD,0xAE,0xAF,0xB2,0xB3,0xB4,0xB5,0xB6,0xB7,0xB9,0xBA,0xBB,0xBC,0xBD,0xBE,0xBF,0xCB,0xCD,0xCE,0xCF,0xD3,
    0xD6,0xD7,0xD9,0xDA,0xDB,0xDC,0xDD,0xDE,0xDF,0xE5,0xE6,0xE7,0xE9,0xEA,0xEB,0xEC,0xED,0xEE,0xEF,0xF2,0xF3,0xF4,0xF5,0xF6,0xF7,0xF9,0xFA,0xFB,0xFC,0xFD,0xFE,0xFF};
#define CELL (4 * 14 / 14.31818)

static double gw; static Track *gt; static double gcell;
static void put(u8 v, int bits) { for (int i = 0; i < bits; i++) { if (i < 8 && v >> (7 - i) & 1 && gw < TURN) gt->p[gt->n++] = gw; gw += gcell; } }
static void four(u8 v) { put(v >> 1 | 0xAA, 8); put(v | 0xAA, 8); }

/* data is 16 sectors of 256, in the order of the numbers in their headers.  `at` is the speed they are written at,
   `gap3` the sync bytes between sectors and `order` the numbers in the order they pass the head. */
static int never_16, syncs_16 = 290;                /* sectors that have a header and only sync bytes, as bits, and how many */
static void make_track(int t, const u8 *data, int vol, double at, int gap3, const int *order) {
    gt = &trk[t]; gt->n = 0; gw = 0; gcell = CELL * at / 300;
    for (int k = 0; k < 16; k++) {
        int s = order ? order[k] : k; const u8 *d = data + s * 256; u8 two[86], last = 0;
        for (int i = 0; i < gap3; i++) put(0xFF, 10);
        put(0xD5, 8); put(0xAA, 8); put(0x96, 8); four(vol); four(t); four(s); four(vol ^ t ^ s); put(0xDE, 8); put(0xAA, 8); put(0xEB, 8);
        if (never_16 >> s & 1) { for (int i = 0; i < syncs_16; i++) put(0xFF, 10); continue; }
        for (int i = 0; i < 6; i++) put(0xFF, 10);
        put(0xD5, 8); put(0xAA, 8); put(0xAD, 8);
        for (int i = 0; i < 86; i++) { int v = 0; for (int j = 0; j < 3; j++) { int y = i + 86 * j; if (y < 256) v |= ((d[y] & 1) << 1 | (d[y] >> 1 & 1)) << 2 * j; } two[i] = v; }
        for (int i = 0; i < 86; i++) { put(NIB[two[i] ^ last], 8); last = two[i]; }
        for (int i = 0; i < 256; i++) { put(NIB[d[i] >> 2 ^ last], 8); last = d[i] >> 2; }
        put(NIB[last], 8); put(0xDE, 8); put(0xAA, 8); put(0xEB, 8);
    }
    while (gw < TURN) put(0xFF, 10);
}

/* Reads a track straight from its flux changes.  Returns the sectors that are right, as bits, and their data. */
static int check_no;                                /* the number expected in the headers, if it isn't t */
static int check_track(int t, u8 *out, int *headers) {
    static u8 bits[200000]; int nb = 0; Track *k = &trk[t]; double c = CELL; int good = 0; if (headers) *headers = 0;
    if (k->n < 100) return 0;
    for (int turn = 0; turn < 2; turn++) for (int i = 0; i < k->n; i++) {
        double d = i + 1 < k->n ? k->p[i + 1] - k->p[i] : k->p[0] + TURN - k->p[i];
        bits[nb++] = 1; int z = (int)floor(d / c + 0.5) - 1; if (z > 12) z = 12; while (z-- > 0) bits[nb++] = 0;
    }
    static u8 by[30000]; int n = 0, v = 0; for (int i = 0; i < nb; i++) { v = v << 1 | bits[i]; if (v & 0x80) { by[n++] = v; v = 0; } }
    static int un[256]; if (!un[0xFF]) { for (int i = 0; i < 256; i++) un[i] = -1; for (int i = 0; i < 64; i++) un[NIB[i]] = i; }
    for (int i = 0; i + 400 < n; i++) if (by[i] == 0xD5 && by[i + 1] == 0xAA && by[i + 2] == 0x96) {
        u8 h[4]; for (int j = 0; j < 4; j++) h[j] = (by[i + 3 + 2 * j] << 1 | 1) & by[i + 4 + 2 * j];
        if (h[0] ^ h[1] ^ h[2] ^ h[3] || h[1] != (check_no ? check_no : t) || h[2] > 15) continue;
        if (headers) *headers |= 1 << h[2];
        /* The data starts up to 13 bytes after the header, as on Apple's disks. */
        int j = i + 11; while (j < i + 25 && !(by[j] == 0xD5 && by[j + 1] == 0xAA && by[j + 2] == 0xAD)) j++;
        if (j == i + 25) continue;
        j += 3; int last = 0, ok = 1, val[343]; for (int q = 0; q < 343; q++) { int u = un[by[j + q]]; if (u < 0) ok = 0; last ^= u; val[q] = last; }
        if (!ok || last) continue;
        for (int y = 0; y < 256; y++) { int w = val[y % 86] >> 2 * (y / 86) & 3; if (out) out[h[2] * 256 + y] = val[86 + y] << 2 | (w & 1) << 1 | w >> 1; }
        good |= 1 << h[2];
    }
    return good;
}

int check_as(int t, int no, u8 *out) { check_no = no; int g = check_track(t, out, 0); check_no = 0; return g; }
