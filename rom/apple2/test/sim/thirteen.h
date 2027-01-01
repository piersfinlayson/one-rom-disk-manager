/* thirteen.h - disks from before DOS 3.3, with 13 sectors on a track, for requests.c.  Makes and checks tracks without
   any 6502 code, as gen.h does for 16 sectors. */
static u8 NIB5[32];
static void nib5(void) {                            /* disk bytes without two 0 bits together, and not D5 or AA */
    int n = 0; for (int b = 0xAB; b < 0x100; b++) { int ok = b != 0xD5; for (int i = 0; i < 7; i++) if (!(b >> i & 3)) ok = 0; if (ok) NIB5[n++] = b; }
    if (n != 32) printf("%d disk bytes for 5 bits\n", n), exit(1); }

/* The 410 values of a sector, in the order they are on the disk. */
static void values_13(const u8 *d, u8 *v) {
    u8 bottom[154] = {0}, top[256];
    for (int i = 0; i < 255; i++) {
        int g = i / 5, n = i % 5, at = 50 - g; top[n * 51 + at] = d[i] >> 3;
        if (n < 3) bottom[n * 51 + at] |= (d[i] & 7) << 2;
        else for (int k = 0; k < 3; k++) bottom[k * 51 + at] |= (d[i] >> (2 - k) & 1) << (4 - n);
    }
    top[255] = d[255] >> 3; bottom[153] = d[255] & 7;
    for (int i = 0; i < 154; i++) v[i] = bottom[153 - i];
    memcpy(v + 154, top, 256);
}
static void data_13(const u8 *v, u8 *d) {           /* and back */
    for (int i = 0; i < 256; i++) {
        int g = i / 5, n = i % 5, at = 50 - g; if (i == 255) { d[i] = v[154 + 255] << 3 | v[0]; break; }
        int w = 0; if (n < 3) w = v[153 - (n * 51 + at)] >> 2; else for (int k = 0; k < 3; k++) w |= (v[153 - (k * 51 + at)] >> (4 - n) & 1) << (2 - k);
        d[i] = v[154 + n * 51 + at] << 3 | w;
    }
}

/* data is 13 sectors of 256, in the order of their numbers.  A sector with its bit in `never` has a header and then only
   sync bytes, as DOS 3.2 formats it.  `gap3` is the sync bytes between sectors, and `step` from one's number to the next's. */
static int syncs_13 = 380, fe_13;                   /* the sync bytes of a sector in `never`.  With fe_13 they are $FE and 8 bits, as some copies have, and that less 1 is
                                                       how many bits the first is short of, so that they are read as $FD, $FB and so on */
/* Set for a 16-sector boot sector in place of the data of a sector in `never`.  Most disks that programs were sold on have
   one in track 0 sector 10, so that a 16-sector controller can start them. */
static int boot_16;
static void put_16(const u8 *d) {
    u8 two[86], last = 0; put(0xD5, 8); put(0xAA, 8); put(0x96, 8); four(255); four(0); four(0); four(255); put(0xDE, 8); put(0xAA, 8); for (int i = 0; i < 9; i++) put(0xFF, 10); put(0xD5, 8); put(0xAA, 8); put(0xAD, 8);
    for (int i = 0; i < 86; i++) { int v = 0; for (int j = 0; j < 3; j++) { int y = i + 86 * j; if (y < 256) v |= ((d[y] & 1) << 1 | (d[y] >> 1 & 1)) << 2 * j; } two[i] = v; }
    for (int i = 0; i < 86; i++) { put(NIB[two[i] ^ last], 8); last = two[i]; } for (int i = 0; i < 256; i++) { put(NIB[d[i] >> 2 ^ last], 8); last = d[i] >> 2; } put(NIB[last], 8); put(0xDE, 8); put(0xAA, 8); put(0xEB, 8); }
static int mark_13[14];                             /* the first flux change of each sector's data mark */
static void make_track_13(int t, const u8 *data, int vol, double at, int never, int gap3, int step) {
    gt = &trk[t]; gt->n = 0; gw = 0; gcell = CELL * at / 300;
    for (int k = 0, s = 0; k < 13; k++, s = (s + step) % 13) {
        const u8 *d = data + s * 256; u8 v[410], last = 0; values_13(d, v);
        for (int i = 0; i < gap3; i++) put(0xFF, 9);
        put(0xD5, 8); put(0xAA, 8); put(0xB5, 8); four(vol); four(t % 80); four(s); four(vol ^ t % 80 ^ s); put(0xDE, 8); put(0xAA, 8); put(0xEB, 8);
        if (never >> s & 1) { put(0xFF, 8); put(0x97, 8); if (fe_13 > 1) put(0xFE << (fe_13 - 1), 9 - fe_13); for (int i = 0; i < syncs_13; i++) if (fe_13) put(0xFE, 8); else put(0xFF, 9); if (boot_16) put_16(d); continue; }
        put(0xFF, 8); for (int i = 0; i < 12; i++) put(0xFF, 9); mark_13[s] = gt->n;
        put(0xD5, 8); put(0xAA, 8); put(0xAD, 8);
        for (int i = 0; i < 410; i++) { put(NIB5[v[i] ^ last], 8); last = v[i]; }
        put(NIB5[last], 8); put(0xDE, 8); put(0xAA, 8); put(0xEB, 8);
    }
    while (gw < TURN - 40) put(0xFF, 9);
}

/* Reads a track straight from its flux changes.  Returns the sectors whose data is right, as bits, and their data. */
static int heads_13, order_13[64], order_n, zeros_13;   /* the headers that are right, in the order they pass the head, and the most 0s together */
static int check_track_13(int t, int no, u8 *o, int *vol) {
    static u8 bits[200000], by[30000]; int nb = 0, n = 0, v = 0, good = 0, un[256]; Track *k = &trk[t]; heads_13 = order_n = zeros_13 = 0;
    if (k->n < 100) return 0;
    for (int turn = 0; turn < 2; turn++) for (int i = 0; i < k->n; i++) {
        double d = i + 1 < k->n ? k->p[i + 1] - k->p[i] : k->p[0] + TURN - k->p[i]; int z = (int)floor(d / CELL + 0.5) - 1;
        if (z > zeros_13) zeros_13 = z; if (z > 12) z = 12; bits[nb++] = 1; while (z-- > 0) bits[nb++] = 0; }
    for (int i = 0; i < nb; i++) { v = v << 1 | bits[i]; if (v & 0x80) { by[n++] = v; v = 0; } }
    for (int i = 0; i < 256; i++) un[i] = -1; for (int i = 0; i < 32; i++) un[NIB5[i]] = i;
    for (int i = 0; i + 520 < n; i++) if (by[i] == 0xD5 && by[i + 1] == 0xAA && by[i + 2] == 0xB5) {
        u8 h[4]; for (int j = 0; j < 4; j++) h[j] = (by[i + 3 + 2 * j] << 1 | 1) & by[i + 4 + 2 * j];
        if (h[0] ^ h[1] ^ h[2] ^ h[3] || h[1] != no || h[2] > 12) continue;
        heads_13 |= 1 << h[2]; if (order_n < 64) order_13[order_n++] = h[2]; if (vol) *vol = h[0];
        /* The data starts up to 18 bytes after the header, as on Apple's disks.  MAME gives up after 20. */
        int j = i + 11; while (j < i + 30 && !(by[j] == 0xD5 && by[j + 1] == 0xAA && by[j + 2] == 0xAD)) j++;
        if (j == i + 30) continue;
        u8 val[410]; int last = 0, ok = 1; j += 3;
        for (int q = 0; q < 411; q++) { int u = un[by[j + q]]; if (u < 0) { ok = 0; break; } last ^= u; if (q < 410) val[q] = last; }
        if (!ok || last) continue;
        if (o) data_13(val, o + h[2] * 256); good |= 1 << h[2];
    }
    return good;
}

/* A track of a WOZ file, or 0 if it doesn't have that one. */
static u8 *woz; static long woz_n;
static int woz_track(int to, int t) {
    long trks = 0, tmap = 0; for (long i = 12; i + 8 <= woz_n;) { u8 *c = woz + i; long l = c[4] | c[5] << 8 | c[6] << 16 | (long)c[7] << 24; if (!memcmp(c, "TRKS", 4)) trks = i + 8; if (!memcmp(c, "TMAP", 4)) tmap = i + 8; i += 8 + l; }
    int x = woz[tmap + t * 4]; if (x == 255) return 0; u8 *raw; long nbits;
    if (woz[3] == '2') { u8 *e = woz + trks + x * 8; raw = woz + (e[0] | e[1] << 8) * 512L; nbits = e[4] | e[5] << 8 | e[6] << 16; } else { u8 *e = woz + trks + x * 6656L; raw = e; nbits = e[6648] | e[6649] << 8; }
    Track *k = &trk[to]; k->n = 0; for (long i = 0; i < nbits; i++) if (raw[i >> 3] >> (7 - (i & 7)) & 1) k->p[k->n++] = i * TURN / nbits;
    return 1;
}
