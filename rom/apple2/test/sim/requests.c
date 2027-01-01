/* requests.c - the disk manager on a simulated IIe, or a II or II+, with two Disk II drives in slot 6 and a card with two block drives in
   slot 7, and a client that sends it requests.  The disks are read from their flux changes with gen.h, and not by
   the code that is being tested.
   usage: P6=<341-0028-A> requests <directory of images> <341-0027-A> <part> <seed> [directory for the screens] [machine]
   machine is apple2e, apple2ep for a IIe with a keypad, apple2c for a IIc, or apple2 for a II, which has a language card if
   the seed is odd.  apple2-32 and apple2-16 are a II with less RAM.
   Parts 9 and 10 draw the screens, for screens.py.  Part 12 is what or-dm does, a job at a time.  Part 13 is
   disks from before DOS 3.3, or the 13-sector disk in a .woz file if WOZ has its path,
   or Apple's own code against ours if MUFFIN has the path of that program, without a header. */
#include "gen.h"
#include "thirteen.h"
#include "onerom.h"
static u8 img[9][0x4000], p5[256], block[2][400 * 512], disk_35[1600 * 512], disk[2][35][4096]; static int good, bad, locked, fail_block = -1; static long calls;
static u8 out[1 << 20]; static int out_n, progress; static u8 rsp[70000]; static int rsp_len, rsp_status; static double took; static u16 seq = 1; static const char *what = "";
/* The 16 KB image is at $C100 too: always on a IIc, and on a IIe while its own ROM is switched in. */
static int whole, iic, internal, slot_3;
/* A II with 32 or 16 KB of RAM.  It has no drives on cards, and with 16 KB a READ or a WRITE is one sector. */
static int small, no_cards, most = 16;
static u8 hook(int at) { return rom_read(at + (whole ? 0x1000 : 0)); }
static void sent(u8 b) { out[out_n++] = b; }
/* the slots with a block card, a bit each, and their $CnFE: slot 7 has two drives, and slot 5 one 3.5 inch disk */
static int cards = 1 << 7; static u8 card_fe[8] = {0, 0, 0, 0, 0, 0x87, 0, 0x97};
static u8 key; static double key_up; static int hires, page2;
static int lc_reads, ii, lc_there = 1;        /* a II, and whether it has a language card */
static u8 card(u16 a, int w, u8 v) {
    if (whole && a >= 0xC100 && (iic || internal || a >> 8 == 0xC3 && !slot_3)) return w ? 0 : rom_read(a - 0xC000);
    if (whole && w && (a | 1) == 0xC007) internal = a & 1; if (whole && w && (a | 1) == 0xC00B) slot_3 = a & 1; if (iic && a == 0xC019) return rand();
    if (a == 0xC082) lc_rd = lc_wr = lc_reads = 0; if (a == 0xC08B && !w && lc_there) lc_rd = 1, lc_wr |= lc_reads++ > 0;
    if (a == 0xC000 && !w) return key; if (a == 0xC010) { key &= 0x7F; return now < key_up ? 0x80 : 0; } if (ii && a < 0xC010) return key; if (ii && a < 0xC020) { key &= 0x7F; return key; } if (a == 0xC019) return fmod(now, 16688) < 12480 ? 0x80 : 0;
    if (!ii && w && a >= 0xC002 && a < 0xC006) { if (a < 0xC004) aux_rd = a & 1; else aux_wr = a & 1; } if (a == 0xC050 || a == 0xC057) hires++; if (a == 0xC055) page2 = 1; if (a < 0xC100) return 0; if (a >> 8 == 0xC6) return p5[a & 255];
    if (cards >> (a >> 8 & 15) & 1 && a < 0xC800) switch (a & 255) { case 1: return 0x20; case 3: return 0; case 5: return 3; case 0xFE: return card_fe[a >> 8 & 7]; case 0xFF: return 0x50; default: return 0x60; } return a & 0xFF; }
static void press(u8 k, double for_s) { key = k | 0x80; key_up = now + for_s * 1e6; }
/* the card's code: the ProDOS block call, at $Cn50 */
static void card_code(void) {
    calls++; int slot = PC >> 8 & 7, unit = mem[0x43], b = mem[0x46] | mem[0x47] << 8, at = mem[0x44] | mem[0x45] << 8, d = unit >> 7, size = slot == 5 ? 1600 : 400; u8 *p = (slot == 5 ? disk_35 : block[d]) + b * 512;
    if (lc_rd != lc_there || peek(0xFF58) != 0x60) printf("FAIL a card is called with RAM %d and %02X at FF58\n", lc_rd, peek(0xFF58)), bad++;
    if ((unit & 0x70) != slot << 4 || X != slot << 4) printf("FAIL unit %02X X %02X\n", unit, X), bad++;
    CF = 0; A = 0; if (mem[0x42] == 0) { X = size & 255; Y = size >> 8; }
    else if (mem[0x42] == 3) { if (locked) CF = 1, A = 0x2B; else if (fail_block >= 0) CF = 1, A = 0x27; else memset(p - b * 512, 0, size * 512); }
    else if (b >= size || b == fail_block) CF = 1, A = 0x27; else if (mem[0x42] == 1) memcpy(mem + at, p, 512); else if (locked) CF = 1, A = 0x2B; else memcpy(p, mem + at, 512);
    SP++; int l = mem[0x100 + SP]; SP++; PC = (l | mem[0x100 + SP] << 8) + 1; now += 20000; }
static double stop_at, reset_at, patience = 60e6, save_at; static const char *save_as, *save_dir;
static void save(const char *name) { char f[500]; snprintf(f, sizeof f, "%s/screen-%s.bin", save_dir, name); FILE *o = fopen(f, "wb"); if (!o || fwrite(mem + (small ? 0x400 : 0x4000), 1, small ? 0x400 : 0x2000, o) != (small ? 0x400 : 0x2000)) printf("FAIL %s\n", f), bad++; if (o) fclose(o); }
static int stuck = -1;                  /* the byte that stays in the controller when a drive stops, or -1 for the last one it read */
static void go(void) { if (stop_at && now > stop_at) { if (!no_drive && stuck >= 0) stick(stuck); no_drive = 1; } if (reset_at && now > reset_at) { reset_at = 0; reset_key(); PC = rom_read(rom.size - 4); PC |= rom_read(rom.size - 3) << 8; } if (save_at && now > save_at) save_at = 0, save(save_as); if ((PC & 0xF8FF) == 0xC050 && PC > 0xC100) card_code(); else step_one(); }
static void wait_s(double s) { double end = now + s * 1e6; while (now < end) go(); }
static unsigned c16(const u8 *p, int n) { unsigned c = 0xFFFF; while (n--) { c ^= *p++ << 8; for (int i = 0; i < 8; i++) c = c & 0x8000 ? c << 1 ^ 0x1021 : c << 1; } return c & 0xFFFF; }
static unsigned c32(const u8 *p, int n) { unsigned c = ~0u; while (n--) { c ^= *p++; for (int i = 0; i < 8; i++) c = c & 1 ? c >> 1 ^ 0xEDB88320 : c >> 1; } return ~c; }
/* sends a request and waits for its response.  Returns STATUS, or -1 for none in 60 s */
static int ask(int type, const u8 *pay, int n) {
    static u8 f[70000]; memset(f, 0, 16); f[0] = 0xA5; f[1] = type; f[2] = seq >> 8; f[3] = seq; f[6] = n >> 8; f[7] = n; unsigned h = c16(f, 14); f[14] = h >> 8; f[15] = h; int m = 16; if (n) { memcpy(f + 16, pay, n); unsigned c = c32(pay, n); for (int i = 0; i < 4; i++) f[16 + n + i] = c >> (24 - 8 * i); m += n + 4; }
    int at = out_n; rom_receive(f, m); double t0 = now, end = now + patience; progress = 0; rsp_status = -1;
    while (now < end) { for (int i = 0; i < 500; i++) go();
        while (out_n - at >= 16) { u8 *r = out + at; if (r[0] != 0xA5 || c16(r, 14) != (r[14] << 8 | r[15])) { at++; continue; } int l = r[6] << 8 | r[7], whole = 16 + l + (l ? 4 : 0); if (out_n - at < whole) break;
            if (l) { unsigned c = c32(r + 16, l); if (c != ((unsigned)r[16 + l] << 24 | r[17 + l] << 16 | r[18 + l] << 8 | r[19 + l])) { printf("FAIL PCRC\n"); bad++; } }
            at += whole; if (r[1] == 0xFF) { progress++; continue; } if (r[1] == (type | 0x80) && (r[2] << 8 | r[3]) == seq) { rsp_status = r[4]; rsp_len = l; memcpy(rsp, r + 16, l); took = (now - t0) / 1e6; seq++; out_n = 0; return rsp_status; } } }
    seq++; return -1;
}
/* a READ or a WRITE, a sector at a time if that is the ROM's limit.  The responses are put together as one.  With as_or_dm a whole track is in
   or-dm's order, which is every 9th sector of 16 or 12th of 13.  Then if a sector fails it starts again in order, for DONE. */
static int as_or_dm;
static u8 whole_rsp[4096]; static double whole_took;
static int ask_rw(int type, const u8 *pay, int n) {
    int count = pay[7], t = pay[9], s = pay[13], one = pay[2] == 1 && pay[3] == 0 && pay[0] >> 4 == 6 && count > most && s + count <= 16 && t < 40 && (type == 4 || n == 16 + count * 256); if (!one) return ask(type, pay, n);
    (void)t; double sum = 0; int by = s || !as_or_dm ? 1 : count == 16 ? 9 : count == 13 ? 12 : 1; for (int k = 0; k < count; k++) { int i = k * by % count; static u8 q[272]; memcpy(q, pay, 16); q[7] = 1; q[13] = s + i; if (type == 5) memcpy(q + 16, pay + 16 + i * 256, 256);
        int r = ask(type, q, type == 5 ? 272 : 16); sum += took; if (r && by > 1) { by = 1; k = -1; continue; } if (r) { if (r == 0x22 || r == 0x24 || r == 0x25) rsp[5] = i; took = sum; return r; } if (type == 4) memcpy(whole_rsp + i * 256, rsp, 256); }
    took = sum; if (type == 4) { memcpy(rsp, whole_rsp, count * 256); rsp_len = count * 256; } return 0; }
static void want(int ok, const char *fmt, int a, int b, int c) { if (ok) { good++; return; } bad++; printf("FAIL %s: ", what); printf(fmt, a, b, c); printf(" (status %02X, length %d, PC %04X)\n", rsp_status, rsp_len, PC); }
static void range(u8 *p, int drive, int opt, int size, int count, int track, int sector) { memset(p, 0, 16); p[0] = drive; p[1] = opt; p[2] = size >> 8; p[3] = size; p[7] = count; if (drive >> 4 != 6 && size == 512) { p[14] = track >> 8; p[15] = track; } else { p[9] = track; p[13] = sector; } }
/* or-dm's requests for each of its commands.  Counts the times the head is driven against its stop, and times the longest wait for a response. */
static double longest; static int job_ask(int type, const u8 *q, int n) { wait_s(0.01); int r = type == 4 || type == 5 ? ask_rw(type, q, n) : ask(type, q, n); if (took > longest) longest = took; return r; }
static int read_track(int d, int t) { u8 q[16]; range(q, 0x60 + d, 0, 256, 16, t, 0); int r = job_ask(4, q, 16), lost = 0; if (r != 0x22) return r; for (int s = rsp[5]; s < 16; s++) { range(q, 0x60 + d, 0, 256, 1, t, s); lost += job_ask(4, q, 16) != 0; } return lost ? 0x22 : 0; }
static void job(const char *name, int stops, double from, int k0, int k1) { int n = knocks[0] - k0 > knocks[1] - k1 ? knocks[0] - k0 : knocks[1] - k1; printf("  %-58s %d stop%s  %5.1f s, the longest response %.1f s\n", name, n, n == 1 ? " " : "s", (now - from) / 1e6, longest); if (n > stops) printf("FAIL %s\n", name), bad++; else good++; longest = 0; wait_s(4); }
static Track kept; static int headers_seen; static int on_disk(int d, int t, u8 *data) { if (!d) return check_track(t, data, &headers_seen); kept = trk[t]; trk[t] = trk[80 + t]; int g = check_track(t, data, &headers_seen); trk[t] = kept; return g; }      /* the headers have the track's own number */
static void pattern(const u8 *p, u8 *o, int n) { unsigned x = p[0] << 24 | p[1] << 16 | p[2] << 8 | p[3], m = p[4] << 24 | p[5] << 16 | p[6] << 8 | p[7]; for (int i = 0; i < n; i += 4) { x ^= x << 13; x ^= x >> 17; x ^= x << 5; unsigned l = x ^ m; o[i] = l >> 24; o[i + 1] = l >> 16; o[i + 2] = l >> 8; o[i + 3] = l; } }
static int pick_n(int n) { return rand() % n; }
/* damages one sector: a run of its data without flux changes */
static double hurt_at;
static void hurt(int d, int t, int s) { Track *k = &trk[d * 80 + t]; u8 b[4096]; for (int from = pick_n(k->n), tries = 0; tries < 400; tries++, from = pick_n(k->n)) { Track old = *k; int m = 0; for (int i = 0; i < k->n; i++) if (i < from || i > from + 60) k->p[m++] = k->p[i]; k->n = m; int g = on_disk(d, t, b); if (g == (0xFFFF & ~(1 << s)) && headers_seen == 0xFFFF) { hurt_at = old.p[from]; return; } *k = old; } printf("couldn't damage it\n"); }
/* Joins the machine to files, as ../a2_link.lua does to MAME, so that or-dm can use it.  link.sh starts it.  A2_NO_DATA is
   a track of S6D1 and its sectors that have no data, as bits: 17/8000 is sector 15 of track 17.  A disk can be a
   .woz file, which isn't written to. */
static int file_at(const char *name, int track, int n) {      /* where the sector numbered n in its header is in an image */
    static const u8 dos[16] = {0, 7, 14, 6, 13, 5, 12, 4, 11, 3, 10, 2, 9, 1, 8, 15}, po[16] = {0, 8, 1, 9, 2, 10, 3, 11, 4, 12, 5, 13, 6, 14, 7, 15};
    return (track * 16 + (strstr(name, ".po") ? po : dos)[n]) * 256; }
static void put_file(const char *dir, const char *name, int value) { char a[600], b[600]; snprintf(a, sizeof a, "%s/%s.tmp", dir, name); snprintf(b, sizeof b, "%s/%s", dir, name); FILE *f = fopen(a, "w"); if (f) { fprintf(f, "%d", value); fclose(f); rename(a, b); } }
#include <time.h>
#include <unistd.h>
static double real_now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec / 1e9; }
static int per_track(const char *name) { return strstr(name, ".d13") ? 13 : 16; }
static void link_files(const char *dir, const char **names, int blank) {
    static u8 image[2][143360], b[4096]; char p[600]; const char *gone = getenv("A2_NO_DATA"); int gone_t = -1, gone_m = 0; nib5(); if (gone) sscanf(gone, "%d/%x", &gone_t, &gone_m);
    for (int d = 0; d < 2; d++) for (int t = 0; t < 40; t++) trk[d * 80 + t].n = 0;
    for (int d = 0; d < two_drives; d++) {
        if (d && blank) continue; int per = per_track(names[d]), size = 35 * per * 256; FILE *f = fopen(names[d], "rb");
        if (f && strstr(names[d], ".woz")) { woz = malloc(1 << 22); woz_n = fread(woz, 1, 1 << 22, f); fclose(f); for (int t = 0; t < 40; t++) woz_track(d * 80 + t, t); continue; } if (!f || fread(image[d], 1, size, f) != size) { printf("no %s\n", names[d]); exit(1); } fclose(f);
        for (int t = 0; t < 35; t++) { int never = !d && t == gone_t ? gone_m : 0; if (per == 13) { make_track_13(d * 80 + t, image[d] + t * 13 * 256, 254, 300, never, 30, 10); continue; }
            for (int n = 0; n < 16; n++) memcpy(b + n * 256, image[d] + file_at(names[d], t, n), 256); Track was = trk[t]; never_16 = never; make_track(t, b, 254, 300, 16, 0); never_16 = 0; if (d) { trk[80 + t] = trk[t]; trk[t] = was; } } }
    snprintf(p, sizeof p, "%s/to_rom", dir); FILE *in = fopen(p, "rb"); snprintf(p, sizeof p, "%s/from_rom", dir); FILE *o = fopen(p, "ab"); if (!in || !o) { printf("no files in %s\n", dir); exit(1); }
    printf("LINKED\n"); fflush(stdout); long taken = 0, told = 0; int stops = 0, stop = 0; double r0 = real_now(), n0 = now;
    while (!stop || now < stop_at) { for (int i = 0; i < 3000; i++) if (PC == 0xFFFF) break; else if ((PC & 0xF8FF) == 0xC050 && PC > 0xC100) card_code(); else step_one();
        if (out_n) { fwrite(out, 1, out_n, o); fflush(o); out_n = 0; }
        static u8 got[65536]; clearerr(in); int n = fread(got, 1, sizeof got, in); if (n > 0) { rom_receive(got, n); taken += n; }
        if (taken - rom_waiting() != told) put_file(dir, "to_rom.read", told = taken - rom_waiting());
        if (knocks[0] + knocks[1] != stops) put_file(dir, "stops", stops = knocks[0] + knocks[1]);
        snprintf(p, sizeof p, "%s/stop", dir); if (!stop && !access(p, F_OK)) stop = 1, stop_at = now + 3e6;
        double ahead = (now - n0) / 1e6 / 10 - (real_now() - r0); if (ahead > 0) usleep(ahead * 1e6); }       /* at most 10 times as fast as the machine */
    stop_at = 0;
    for (int d = 0; d < two_drives; d++) { if (d && blank || strstr(names[d], ".woz")) continue; int per = per_track(names[d]); for (int t = 0; t < 35; t++) { if (per == 13) { memset(b, 0xEE, sizeof b); check_track_13(d * 80 + t, t, b, 0); memcpy(image[d] + t * 13 * 256, b, 13 * 256); continue; } int g = on_disk(d, t, b); for (int n = 0; n < 16; n++) if (g >> n & 1) memcpy(image[d] + file_at(names[d], t, n), b + n * 256, 256); else memset(image[d] + file_at(names[d], t, n), 0xEE, 256); }
        FILE *f = fopen(names[d], "wb"); fwrite(image[d], 1, 35 * per * 256, f); fclose(f); }
    printf("%d head stops\n", stops); }
/* Part 13: disks from before DOS 3.3 */
static u8 d13[2][35][13 * 256]; static int none_13[2][35];     /* the data, and the sectors that have none */
static void disk_13(int d, int never) {             /* a new one in drive d.  Each track has other sectors that were never written */
    for (int t = 0; t < 35; t++) { for (int i = 0; i < 13 * 256; i++) d13[d][t][i] = rand(); int n = none_13[d][t] = never ? rand() & 0x1FFF & rand() : 0; for (int s = 0; s < 13; s++) if (n >> s & 1) memset(d13[d][t] + s * 256, 0, 256);
        make_track_13(d * 80 + t, d13[d][t], 100 + d, 300, n, 30, t & 1 ? 10 : 7); }
    for (int t = 35; t < 40; t++) trk[d * 80 + t].n = 0; }
static void disk_16(int d) { for (int t = 0; t < 35; t++) { for (int i = 0; i < 4096; i++) disk[d][t][i] = rand(); Track was = trk[t]; make_track(t, disk[d][t], 200 + d, 300, 16, 0); if (d) trk[80 + t] = trk[t], trk[t] = was; } }
/* A READ.  Returns 0 if it is right.  With a sector that has no data in it, that is NO_DATA with its place in DONE, and then each sector on its own. */
static int read_13(int d, int t, int s, int n) {
    u8 q[16]; range(q, 0x60 + d, 0, 256, n, t, s); int r = ask_rw(4, q, 16), none = none_13[d][t] >> s & (1 << n) - 1, first = 0; if (!none) return r ? r : rsp_len == n * 256 && !memcmp(rsp, d13[d][t] + s * 256, n * 256) ? 0 : -2;
    while (!(none >> first & 1)) first++; if (r != 0x24 || rsp_len != 12 || rsp[5] != first || rsp[8] | rsp[9]) return -3;
    for (int i = 0; i < n; i++) { range(q, 0x60 + d, 0, 256, 1, t, s + i); r = ask(4, q, 16); if (none >> i & 1 ? r != 0x24 || rsp[5] || took > 1.5 : r || memcmp(rsp, d13[d][t] + (s + i) * 256, 256)) return -4; }
    return 0; }
static int right_13(int d, int t, int must) {       /* the sectors in `must` are right on the disk itself */
    static u8 b[13 * 256]; int g = check_track_13(d * 80 + t, t, b, 0); for (int s = 0; s < 13; s++) if (must >> s & 1 && (!(g >> s & 1) || memcmp(b + s * 256, d13[d][t] + s * 256, 256))) return 0; return 1; }
/* Apple's own code for 13 sectors, which is in MUFFIN on the DOS 3.3 System Master, against ours in both directions */
static int apple_header(int s) { for (int i = 0; i < 60; i++) { X = 0x60; if (call(0x1A65, 400000) && !CF && mem[0x2D] == s) return 1; } return 0; }
static void apple_13(const char *file) {
    static u8 ours[65536], muffin[8192], q[5000]; FILE *f = fopen(file, "rb"); int n = f ? fread(muffin, 1, sizeof muffin, f) : 0; if (n != 6397) { printf("FAIL %s isn't MUFFIN\n", file); exit(1); } fclose(f);
    int read = 0, wrote = 0; for (int k = 0; k < 12; k++) {
        int t = k * 3, r; none_13[0][t] = 0; what = "our disk for Apple's code"; range(q, 0x60, 0, 256, 13, t, 0); q[16] = 0; q[17] = 254; q[18] = q[19] = 0; r = ask(0x10, q, 20); want(r == 0, "FORMAT %d", r, 0, 0);
        range(q, 0x60, 0, 256, 13, t, 0); for (int i = 0; i < 13 * 256; i++) q[16 + i] = d13[0][t][i] = rand(); if (k > 5) { r = ask_rw(5, q, 16 + 13 * 256); want(r == 0, "WRITE %d", r, 0, 0); } else memset(d13[0][t], 0, 13 * 256);
        memcpy(ours, mem, sizeof mem); u8 a = A, x = X, y = Y, sp = SP; u16 pc = PC; int cf = CF; memcpy(mem + 0x803, muffin, n); peek(0xC0EA); peek(0xC0E9); peek(0xC0EE); peek(0xC0EC); mem[0x3E] = 0; mem[0x3F] = 0x40;
        what = "Apple's code reads our disk"; for (int s = 0; s < 13; s++) { int ok = 0; for (int tries = 0; tries < 3 && !ok; tries++) { if (!apple_header(s)) break; X = 0x60; if (!call(0x19FD, 400000) || CF) continue; X = 0x60; call(0x1AC1, 400000); ok = !memcmp(mem + 0x4000, d13[0][t] + s * 256, 256) && mem[0x2F] == 254 && mem[0x2E] == t; } want(ok, "track %d sector %d", t, s, 0); read += ok; }
        for (int j = 0; j < 4; j++) { int s = rand() % 13; for (int i = 0; i < 256; i++) mem[0x4000 + i] = d13[0][t][s * 256 + i] = rand(); X = 0x60; call(0x1900, 400000); what = "Apple's code finds a header"; want(apple_header(s), "%d", s, 0, 0); X = 0x60; call(0x196A, 400000); wrote++; }
        memcpy(mem, ours, sizeof mem); A = a; X = x; Y = y; SP = sp; PC = pc; CF = cf;
        what = "we read what Apple's code wrote"; r = read_13(0, t, 0, 13); want(r == 0, "track %d: %d", t, r, 0); }
    printf("Apple's code reads %d of our 156 sectors, and we read its %d\n", read, wrote); }
static void test_13(const char *file) {
    static u8 q[5000]; int r, vol; Track kept_13; nib5();
    for (int i = 0; i < 200; i++) { u8 a[256], v[410], b[256]; for (int j = 0; j < 256; j++) a[j] = rand(); values_13(a, v); data_13(v, b); if (memcmp(a, b, 256)) { printf("FAIL the test's own encoder\n"); exit(1); } }
    if (file) {                                     /* a real disk, against what this file reads from it */
        FILE *f = fopen(file, "rb"); if (!f) { printf("FAIL no %s\n", file); exit(1); } woz = malloc(1 << 22); woz_n = fread(woz, 1, 1 << 22, f); fclose(f);
        static u8 b[13 * 256]; int sectors_right = 0, never = 0, other = 0, boots = 0; what = "a real disk"; for (int t = 0; t < 40; t++) trk[t].n = 0; for (int t = 0; t < 35; t++) woz_track(t, t);
        for (int t = 0; t < 35; t++) { memset(b, 0, sizeof b); int g = check_track_13(t, t, b, &vol), h = heads_13; if (!h) { other++; continue; }
            for (int s = 0; s < 13; s++) { if (!(h >> s & 1)) continue; range(q, 0x60, 0, 256, 1, t, s); r = ask(4, q, 16); if (g >> s & 1) { want(r == 0 && !memcmp(rsp, b + s * 256, 256), "track %d sector %d: %d", t, s, r); sectors_right++; }
                else if (r == 0x24) never++; else if (r == 0x25) boots++; else { want(r != 0, "track %d sector %d is read", t, s, 0); other++; } } }
        printf("%s: %d sectors are the same, %d have no data, %d have a 16-sector boot sector, %d are neither, or aren't its tracks\n", strrchr(file, '/') + 1, sectors_right, never, boots, other); return; }
    disk_13(0, 1); disk_13(1, 0); if (getenv("MUFFIN")) { apple_13(getenv("MUFFIN")); return; }
    what = "IDENTIFY with 13 sectors"; q[0] = 0x60; q[1] = q[2] = q[3] = 0; r = ask(3, q, 4); want(r == 0 && rsp[19] == 13 && rsp[88] == 100, "%d sectors, volume %d", rsp[19], rsp[88], 0);
    what = "READ of 13 sectors"; double t0 = 0; for (int t = 0; t < 35; t++) { r = read_13(0, t, 0, 13); want(r == 0, "track %d: %d", t, r, 0); t0 += took; } printf("READ of all 35 tracks of 13 sectors %.1f s, without One ROM's own time\n", t0);
    for (int k = 0; k < 40; k++) { int d = rand() % 2, t = rand() % 35, s = rand() % 13, n = 1 + rand() % (13 - s); r = read_13(d, t, s, n); want(r == 0, "track %d from %d: %d", t, s, r); }
    what = "READ at another speed"; static const double sp[] = {291, 294, 297, 303, 306, 309}; for (int k = 0; k < 6; k++) { rpm = sp[k]; for (int j = 0; j < 4; j++) { int t = rand() % 35; r = read_13(j & 1, t, 0, 13); want(r == 0, "%d rpm, track %d: %d", (int)rpm, t, r); } } rpm = 300;
    what = "READ past sector 12"; range(q, 0x60, 0, 256, 1, 3, 13); r = ask(4, q, 16); want(r == 0x22, "%d", r, 0, 0); if (most > 1) { range(q, 0x61, 0, 256, 16, 3, 0); r = ask(4, q, 16); want(r == 0x22 && rsp[5] == 13, "all 16: %d, DONE %d", r, rsp[5], 0); }
    what = "a damaged sector"; for (int k = 0; k < 12; k++) { int t = rand() % 35, s, g; u8 b[13 * 256]; kept_13 = trk[80 + t]; Track *w = &trk[80 + t];
        do { *w = kept_13; int from = pick_n(w->n), m = 0; for (int i = 0; i < w->n; i++) if (i < from || i > from + 60) w->p[m++] = w->p[i]; w->n = m; g = check_track_13(80 + t, t, b, 0); } while (heads_13 != 0x1FFF || g == 0x1FFF || (g ^ 0x1FFF) & ((g ^ 0x1FFF) - 1));
        for (s = 0; g >> s & 1; s++); range(q, 0x61, 0, 256, 13, t, 0); r = ask_rw(4, q, 16); want(r == 0x22 && rsp[5] == s || r == 0 && !memcmp(rsp, d13[1][t], 13 * 256), "sector %d, DONE %d, status %d", s, rsp[5], r); *w = kept_13; }
    what = "a sector whose data mark is damaged"; make_track_13(80 + 9, d13[1][9], 101, 300, 0, 30, 10); kept_13 = trk[80 + 9]; for (int s = 0; s < 13; s++) for (int cut = 0; cut < 3; cut++) { Track *w = &trk[80 + 9]; *w = kept_13; int m = 0, from = mark_13[s] + cut * 4; for (int i = 0; i < kept_13.n; i++) if (i < from || i > from + 3) w->p[m++] = kept_13.p[i]; w->n = m;
        u8 b[13 * 256]; int g = check_track_13(80 + 9, 9, b, 0); want(g == (0x1FFF & ~(1 << s)) && heads_13 == 0x1FFF, "the damage: %04X", g, 0, 0); range(q, 0x61, 0, 256, 1, 9, s); r = ask(4, q, 16); want(r == 0x22, "sector %d: %d, and its first byte is %02X", s, r, rsp[0]); *w = kept_13; }
    what = "noise, or nothing at all, in place of a sector's data"; for (int k = 0; k < 40; k++) { int s = rand() % 13, m = 0, from = mark_13[s], to = from + 40 + rand() % 1200; Track *w = &trk[80 + 9]; make_track_13(80 + 9, d13[1][9], 101, 300, 0, 30, 10); kept_13 = *w; double a = kept_13.p[from], b = kept_13.p[to];
        for (int i = 0; i < from; i++) w->p[m++] = kept_13.p[i]; if (k & 1) for (double x = a; x < b - 4; x += 4 + rand() % 3 * 4) w->p[m++] = x; for (int i = to; i < kept_13.n; i++) w->p[m++] = kept_13.p[i]; w->n = m; range(q, 0x61, 0, 256, 1, 9, s); r = ask(4, q, 16); want(r == 0x22, "sector %d: %d", s, r, 0); *w = kept_13; }
    what = "a header soon after another one's"; for (int k = 0; k < 24; k++) { int s = k % 13; Track *w = &trk[80 + 9]; syncs_13 = 5 + k * 3; make_track_13(80 + 9, d13[1][9], 101, 300, 1 << s, 30, 10); syncs_13 = 380; none_13[1][9] = 1 << s; r = read_13(1, 9, 0, 13); want(r == 0, "sector %d, %d sync bytes: %d", s, 5 + k * 3, r); none_13[1][9] = 0; *w = kept_13; }
    what = "a sector without data, with $FE in place of sync bytes"; for (int slip = 0; slip < 7; slip++) { fe_13 = slip + 1; syncs_13 = 420; make_track_13(80 + 9, d13[1][9], 101, 300, 0x0A5A, 30, 10); fe_13 = 0; syncs_13 = 380; int wrong = 0; for (int k = 0; k < 40; k++) { int s = rand() % 13; wait_s(rand() % 200 / 1000.0); range(q, 0x61, 0, 256, 1, 9, s); r = ask(4, q, 16); if (0x0A5A >> s & 1 ? r != 0x24 : r || memcmp(rsp, d13[1][9] + s * 256, 256)) wrong++; } want(!wrong, "a slip of %d bits, %d of 40 READs", slip, wrong, 0); } trk[80 + 9] = kept_13;
    what = "a 16-sector boot sector in place of a sector's data"; for (int k = 0; k < 12; k++) { Track *w = &trk[80 + 9]; syncs_13 = 6 + k * 5; boot_16 = 1; make_track_13(80 + 9, d13[1][9], 101, 300, 1 << 10, 20, 10); syncs_13 = 380; boot_16 = 0; for (int s = 0; s < 13; s++) { range(q, 0x61, 0, 256, 1, 9, s); r = ask(4, q, 16); want(s == 10 ? r == 0x25 : r == 0 && !memcmp(rsp, d13[1][9] + s * 256, 256), "sector %d, %d sync bytes: %d", s, 6 + k * 5, r); } *w = kept_13; }
    what = "WRITE of 13 sectors"; misaligned = 0; for (int k = 0; k < 40; k++) { int d = rand() % 2, t = rand() % 35, s = k < 15 ? 0 : rand() % 13, n = k < 15 ? 13 : 1 + rand() % (13 - s); static u8 all[13 * 256]; int before = check_track_13(d * 80 + t, t, all, 0);
        range(q, 0x60 + d, 0, 256, n, t, s); for (int i = 0; i < n * 256; i++) q[16 + i] = d13[d][t][s * 256 + i] = rand(); r = ask_rw(5, q, 16 + n * 256); none_13[d][t] &= ~(((1 << n) - 1) << s); want(r == 0 && right_13(d, t, before | ((1 << n) - 1) << s), "drive %d track %d: %d", d, t, r); }
    want(!misaligned, "%d writes at the wrong time", (int)misaligned, 0, 0); for (int t = 0; t < 35; t++) { r = read_13(0, t, 0, 13); want(r == 0, "track %d after them: %d", t, r, 0); }
    what = "WRITE at another speed"; for (int k = 0; k < 6; k++) { rpm = sp[k]; int t = k * 5; none_13[0][t] = 0; range(q, 0x60, 0, 256, 13, t, 0); for (int i = 0; i < 13 * 256; i++) q[16 + i] = d13[0][t][i] = rand(); r = ask_rw(5, q, 16 + 13 * 256); want(r == 0, "%d rpm: %d", (int)rpm, r, 0); rpm = 300; r = read_13(0, t, 0, 13); want(r == 0, "and back at 300: %d", r, 0, 0); }
    what = "test patterns on sectors without data"; for (int t = 0; t < 35; t += 4) { int n = none_13[0][t]; range(q, 0x60, 2, 256, 13, t, 0); q[16] = 0; q[17] = 8; q[18] = q[19] = 0; memcpy(q + 20, "12345678", 8); r = ask(8, q, 28); want(r == 0 && (rsp[4] | rsp[5] << 8) == n && (rsp[8] | rsp[9] << 8) == (0x1FFF & ~n), "track %d: %d, UNREADABLE %04X", t, r, rsp[4] | rsp[5] << 8); }
    what = "test patterns on 13 sectors"; for (int k = 0; k < 6; k++) { int d = k & 1, t = rand() % 35; u8 sd[8], w[256], b[13 * 256]; for (int i = 0; i < 8; i++) sd[i] = 1 + rand() % 255; none_13[d][t] = 0; range(q, 0x60 + d, 2, 256, 13, t, 0); q[16] = 0; q[17] = 8; q[18] = q[19] = 0; memcpy(q + 20, sd, 8); r = ask(7, q, 28); pattern(sd, w, 256);
        int g = check_track_13(d * 80 + t, t, b, 0), ok = g == 0x1FFF; for (int s = 0; s < 13; s++) ok &= !memcmp(b + s * 256, w, 256), memcpy(d13[d][t] + s * 256, w, 256); want(r == 0 && ok, "WRITE_TEST: %d, %04X", r, g, 0); r = ask(8, q, 28); want(r == 0 && !(rsp[4] | rsp[5] | rsp[8] | rsp[9]), "VERIFY_TEST: %d", r, 0, 0); }
    if (most > 1) { what = "COPY_TRACK of 13 sectors"; for (int k = 0; k < 20; k++) { int d = rand() % 2, t = rand() % 35, t2 = rand() % 35; range(q, 0x60 + d, 0x60 + !d, 256, 13, t, 0); memset(q + 16, 0, 8); q[17] = t2; int n = none_13[d][t]; r = ask(0x11, q, 24); memcpy(d13[!d][t2], d13[d][t], 13 * 256); none_13[!d][t2] = 0; want(r == 0 && right_13(!d, t2, 0x1FFF) && (rsp[4] | rsp[5] << 8) == n, "track %d to %d: %d", t, t2, r); } }
    what = "FORMAT_TRACK, and the drive writes nothing"; { int t = 33; make_track_13(t, d13[0][t], 100, 300, 0x1FFF, 30, 10); no_write = 1; range(q, 0x60, 0, 256, 13, t, 0); q[16] = 0; q[17] = 1; q[18] = q[19] = 0; r = ask(0x10, q, 20); no_write = 0; want(r == 0x22, "%d", r, 0, 0); none_13[0][t] = 0x1FFF; r = read_13(0, t, 0, 13); want(r == 0, "and READ: %d", r, 0, 0); }
    what = "FORMAT_TRACK with 13 sectors"; misaligned = 0; for (int k = 0; k < 12; k++) { int t = k * 3 % 35, d = k & 1; none_13[d][t] = 0; u8 b[13 * 256]; Track *w = &trk[d * 80 + t]; if (k % 3 == 1) { w->n = 0; for (double x = 0; x < TURN; x += 4 + rand() % 12) w->p[w->n++] = x; } if (k % 3 == 2) w->n = 0; rpm = 294 + k;
        range(q, 0x60 + d, 0, 256, 13, t, 0); q[16] = 0; q[17] = 50 + k; q[18] = q[19] = 0; r = ask(0x10, q, 20); rpm = 300; int g = check_track_13(d * 80 + t, t, b, &vol), z = 1; for (int i = 0; i < 13 * 256; i++) z &= !b[i]; memset(d13[d][t], 0, 13 * 256);
        want(r == 0 && g == 0x1FFF && z && vol == 50 + k, "track %d: %d, sectors %04X", t, r, g); int o = 1; for (int i = 1; i < 13; i++) o &= order_13[i] == (order_13[i - 1] + 10) % 13; want(o, "track %d: the order of the sectors", t, 0, 0);
        want(zeros_13 <= 1 || k % 3 == 1, "track %d: %d 0 bits together", t, zeros_13, 0); r = read_13(d, t, 0, 13); want(r == 0, "track %d is read: %d", t, r, 0); }
    want(!misaligned, "%d writes at the wrong time", (int)misaligned, 0, 0);
    what = "FORMAT_TRACK's sectors"; static const int bad_n[][2] = {{12, 0}, {14, 0}, {15, 0}, {13, 1}, {13, 3}, {1, 0}}; for (int i = 0; i < 6; i++) { range(q, 0x60, 0, 256, bad_n[i][0], 3, bad_n[i][1]); q[17] = 1; r = ask(0x10, q, 20); want(r == 3, "%d from %d: %d", bad_n[i][0], bad_n[i][1], r); }
    what = "write-protected, 13 sectors"; protected_ = 1; range(q, 0x60, 0, 256, 13, 3, 0); q[17] = 9; r = ask(0x10, q, 20); want(r == 0x14, "FORMAT %d", r, 0, 0); r = ask_rw(5, q, 16 + 13 * 256); want(r == 0x14, "WRITE %d", r, 0, 0); protected_ = 0;
    what = "a disk of each kind"; disk_16(1); for (int k = 0; k < 12; k++) { int t = rand() % 35; if (k % 3 == 2) { range(q, 0x61, 0, 256, 16, t, 0); for (int i = 0; i < 4096; i++) q[16 + i] = disk[1][t][i] = rand(); r = ask_rw(5, q, 4112); want(r == 0, "WRITE of 16: %d", r, 0, 0); }
        r = read_13(0, t, 0, 13); want(r == 0, "track %d of 13: %d", t, r, 0); range(q, 0x61, 0, 256, 16, t, 0); r = ask_rw(4, q, 16); want(r == 0 && !memcmp(rsp, disk[1][t], 4096), "track %d of 16: %d", t, r, 0); }
    what = "the disk changed for one of the other kind, with the motor on"; int k0 = knocks[0]; for (int k = 0; k < 6; k++) { if (k & 1) disk_13(0, 0); else disk_16(0); int t = rand() % 35, n = k & 1 ? 13 : 16; u8 *w = k & 1 ? d13[0][t] : disk[0][t]; range(q, 0x60, 0, 256, n, t, 0);
        if (k > 2) { for (int i = 0; i < n * 256; i++) q[16 + i] = w[i] = rand(); r = ask_rw(5, q, 16 + n * 256); want(r == 0, "WRITE of %d: %d", n, r, 0); range(q, 0x60, 0, 256, n, t, 0); } r = ask_rw(4, q, 16); want(r == 0 && !memcmp(rsp, w, n * 256), "READ of %d: %d", n, r, 0); }
    want(knocks[0] - k0 <= 0, "%d head stops", knocks[0] - k0, 0, 0);
    what = "an unformatted disk, 13 sectors"; wait_s(4); for (int t = 0; t < 40; t++) trk[t].n = 0; k0 = knocks[0]; longest = 0; for (int t = 0; t < 35; t++) { range(q, 0x60, 0, 256, 13, t, 0); q[16] = 0; q[17] = 254; q[18] = q[19] = 0; r = job_ask(0x10, q, 20); u8 b[13 * 256]; int g = check_track_13(t, t, b, 0); want(r == 0 && g == 0x1FFF, "track %d: %d", t, r, 0); }
    want(knocks[0] - k0 <= 1, "%d head stops", knocks[0] - k0, 0, 0); printf("FORMAT of an unformatted disk, 13 sectors: %d head stops, the longest response %.1f s\n", knocks[0] - k0, longest);
    what = "a sector of 16 without data"; for (int k = 0; k < 6; k++) { int t = k * 4, m = rand() & rand() & 0xFFFF; disk_16(0); never_16 = m; make_track(t, disk[0][t], 200, 300, 16, 0); never_16 = 0; for (int s = 0; s < 16; s++) { range(q, 0x60, 0, 256, 1, t, s); r = ask(4, q, 16); want(m >> s & 1 ? r == 0x24 && !rsp[5] : r == 0 && !memcmp(rsp, disk[0][t] + s * 256, 256), "track %d sector %d: %d", t, s, r); }
        range(q, 0x60, 0, 256, 16, t, 0); r = ask_rw(4, q, 16); int f = 0; while (f < 16 && !(m >> f & 1)) f++; want(m ? r == 0x24 && rsp[5] == f : r == 0, "all of track %d: %d, DONE %d", t, r, rsp[5]); }
    what = "a COUNT that is the other kind's"; disk_16(0); { u8 b[4096]; int t = 12; range(q, 0x60, 0, 256, 13, t, 0); for (int i = 0; i < 13 * 256; i++) q[16 + i] = disk[0][t][i] = rand(); r = ask_rw(5, q, 16 + 13 * 256); want(r == 0 && on_disk(0, t, b) == 0xFFFF && !memcmp(b, disk[0][t], 4096), "13 on a track of 16 is its first 13: %d", r, 0, 0);
        disk_13(0, 0); range(q, 0x60, 0, 256, 16, t, 0); for (int i = 0; i < 4096; i++) q[16 + i] = rand(); r = ask_rw(5, q, 4112); want(r == 0x22, "16 on a track of 13: %d", r, 0, 0); want(check_track_13(t, t, b, 0) == 0x1FFF, "and it still has 13", 0, 0, 0); }
    what = "each kind formatted over the other"; for (int n = 16, j = 0; j < 2; j++, n = 13) { if (n == 16) disk_13(0, 0); else disk_16(0); for (int t = 0; t < 35; t += 5) { range(q, 0x60, 0, 256, n, t, 0); q[16] = 0; q[17] = 7; q[18] = q[19] = 0; r = ask(0x10, q, 20); u8 b[4096]; int g = n == 16 ? on_disk(0, t, b) : check_track_13(t, t, b, 0); want(r == 0 && g == (1 << n) - 1, "%d sectors, track %d: %d", n, t, r); }
        q[0] = 0x60; q[1] = q[2] = q[3] = 0; r = ask(3, q, 4); want(r == 0 && rsp[19] == n && rsp[88] == 7, "IDENTIFY: %d sectors, volume %d", rsp[19], rsp[88], 0); }
}
/* Part 14: another sector's data must never be returned as this one's.  A write that was cut short can leave a header with the next one soon after it. */
static void test_cut(void) {
    static u8 q[16]; int as_other = 0, failed = 0; for (int gap = 0; gap < 60; gap++) for (int k = 0; k < 4; k++) {
        int t = rand() % 35, s = 1 + rand() % 15; for (int i = 0; i < 4096; i++) disk[0][t][i] = rand(); never_16 = 1 << s; syncs_16 = gap; make_track(t, disk[0][t], 200, 300, k & 1 ? 5 : 16, 0); never_16 = 0; syncs_16 = 290;
        for (int one = 0; one < 2; one++) { range(q, 0x60, 0, 256, one ? 1 : 16, t, one ? s : 0); what = "a header soon after another one"; int r = ask_rw(4, q, 16), at = one ? 0 : s; if (r == 0) { for (int o = 0; o < 16; o++) if (o != s && !memcmp(rsp + at * 256, disk[0][t] + o * 256, 256)) as_other++; }
            else failed++; want(r == 0x22 || r == 0x24, "%d sync bytes after the header of sector %d: status %02X", gap, s, r); if (r && !one) want(rsp[5] == s, "DONE is %d and not %d", rsp[5], s, 0); } }
    printf("%d READs had another sector's data, and %d failed as they have to\n", as_other, failed); }
/* Part 15: every header on a track is from the last format of it.  The first formats of a disk's track 0 can fail, as with
   a weak place on it, and the drive turns at 290 to 310 rpm.  Then a disk in each drive, with the drives at two speeds. */
static int count_headers(int t, int mark) { Track *k = &trk[t]; int found = 0; unsigned v = 0; if (k->n < 100) return 0;
    for (int i = -20; i < k->n; i++) { int j = i < 0 ? i + k->n : i; double d = j + 1 < k->n ? k->p[j + 1] - k->p[j] : k->p[0] + TURN - k->p[j]; int z = (int)floor(d / CELL + 0.5) - 1; v = v << 1 | 1; if (i >= 0 && (v & 0xFFFFFF) == (0xD5AA00 | mark)) found++; while (z-- > 0) { v <<= 1; if (i >= 0 && (v & 0xFFFFFF) == (0xD5AA00 | mark)) found++; } }
    return found; }
static int weak_tries; static double weak_at;
/* Damages a sector's data, at the first place from weak_at on that is in one.  What was written elsewhere stays. */
static void weak(Track *t) {
    static Track was; static u8 b[4096]; int g13 = 0; if (last_write_len < 150000 || weak_tries < 1 || t != &trk[0]) return; weak_tries--; was = *t;
    for (int k = 0; k < 40; k++) {
        double from = fmod(weak_at + k * 600, TURN - 400); int i = 0; while (i < was.n - 2 && !(was.p[i] > from && was.p[i + 1] - was.p[i] > 1.5 * CELL)) i++; *t = was; t->p[i + 1] -= CELL;       /* a 1 in the wrong place, so it reads the same each time */
        int g = count_headers(0, 0x96) ? on_disk(0, 0, b) : check_track_13(0, 0, b, &g13); if (g != (count_headers(0, 0x96) ? 0xFFFF : 0x1FFF)) return;
    }
    *t = was;
}
static void test_weak(void) {
    static u8 q[70000], b[4096]; after_write = weak; nib5();
    for (int k = 0; k < 30; k++) {
        int per = k < 15 ? 16 : 13, tries = k % 15, all = (1 << per) - 1, vol; double t2 = now; while (now < t2 + 6e6) go(); want(!motor, "the motor is off after 6 s", 0, 0, 0);
        rpm = k % 3 ? 290 + rand() % 21 : k % 2 ? 290 : 310; weak_tries = tries; weak_at = rand() % 199000; int failed = 0, extra = 0, less = 0; double least = 1e9; what = "FORMAT_TRACK, a weak place on track 0";
        for (int t = 0; t < 35; t++) {
            range(q, 0x60, 0, 256, per, t, 0); q[16] = 0; q[17] = 254; q[18] = q[19] = 0; int r = ask(0x10, q, 20);
            if (r) { failed = 1; want(r == 0x22 && t == 0, "track %d: status %02X", t, r, 0); weak_tries = 0; r = ask(0x10, q, 20); want(!r, "track %d again: status %02X", t, r, 0); }
            int h = count_headers(t, per == 13 ? 0xB5 : 0x96) + count_headers(t, per == 13 ? 0x96 : 0xB5); extra += h != per; less += last_write_len < TURN; if (last_write_len < least) least = last_write_len;
            int g = per == 13 ? check_track_13(t, t, b, &vol) : on_disk(0, t, b); want(g == all, "track %d: %04X", t, g, 0);
        }
        printf("%d sectors, %2d tries fail, %5.1f rpm: %sthe shortest write is %.1f%% of a turn, %d tracks have an old header\n", per, tries, rpm, failed ? "track 0 fails at first, " : "", least / TURN * 100, extra);
        want(!less, "%d tries fail: %d tracks are written for less than a turn", tries, less, 0); want(!extra, "%d tries fail: %d tracks have an old header", tries, extra, 0);
    }
    after_write = 0;
    static const double speeds[][2] = {{298, 302}, {302, 298}, {290, 310}, {310, 290}}; what = "FORMAT_TRACK, two drives at two speeds";
    for (int k = 0; k < 8; k++) for (int t = 0, per = k & 4 ? 13 : 16; t < 70; t++) {
        /* one drive after the other, or in turn and on different tracks.  The disks are blank, so only the ROM knows where each head is */
        int d = k & 1 ? t & 1 : t / 35, n = k & 1 ? d ? 34 - t / 2 : t / 2 : t % 35, r; if (!t) { double t2 = now; while (now < t2 + 6e6) go(); for (int i = 0; i < 160; i++) trk[i].n = 0; }
        rpm = speeds[k % 4][d]; range(q, 0x60 + d, 0, 256, per, n, 0); q[16] = 0; q[17] = 254; q[18] = q[19] = 0; r = ask(0x10, q, 20);
        int h = count_headers(80 * d + n, per == 13 ? 0xB5 : 0x96) + count_headers(80 * d + n, per == 13 ? 0x96 : 0xB5); u8 b[4096]; int vol, g = per == 13 ? check_track_13(80 * d + n, n, b, &vol) : on_disk(d, n, b); want(!r && h == per && g == (1 << per) - 1 && last_write_len >= TURN, "drive %d, track %d, %d headers", d + 1, n, h);
    }
    rpm = 300;
}

int main(int c, char **v) {
    char p[500]; small = c > 6 && !strcmp(v[6], "apple2-32") ? 32 : c > 6 && !strcmp(v[6], "apple2-16") ? 16 : 0; ii = small || c > 6 && !strcmp(v[6], "apple2"); iic = c > 6 && !strcmp(v[6], "apple2c"); whole = iic || c > 6 && !strcmp(v[6], "apple2ep"); int N = ii ? 8 : whole ? 1 : 2; rom.size = ii ? 2048 : whole ? 16384 : 8192; for (int i = 1; i <= N; i++) { snprintf(p, sizeof p, whole ? "%s/apple2_dm_combined.bin" : "%s/apple2%s_dm_image%d.bin", v[1], ii ? "" : "e", i); FILE *f = fopen(p, "rb"); if (!f || !fread(img[i], 1, rom.size, f)) return printf("no %s\n", p), 1; fclose(f); }
    FILE *f = fopen(v[2], "rb"); if (!f || fread(p5, 1, 256, f) != 256 || !real_load(getenv("P6"))) return 1; fclose(f); int part = atoi(v[3]); srand(atoi(v[4]));
    rom_hook = hook; rom_base = whole ? 0xD000 : 0x10000 - rom.size; no_cards = iic || small; if (iic) cards = 0; if (small) ram_top = small * 1024; if (small == 16) most = 1; card_hook = card; rom.flash_n = N; for (int i = 0; i < N; i++) rom.flash[i] = img[i + 1]; rom.booted_known = 1; rom.sent = sent; rom_start(); two_drives = 2; rpm = 297 + rand() % 7;
    for (int i = 0; i < 0xC000; i++) mem[i] = rand(); for (int d = 0; d < 2; d++) for (int i = 0; i < sizeof block[0]; i++) block[d][i] = rand();
    for (int d = 0; d < 2; d++) for (int t = 0; t < 35; t++) { for (int i = 0; i < 4096; i++) disk[d][t][i] = rand(); make_track(t, disk[d][t], 200 + d, 300, 16, 0); if (d) { Track k = trk[t]; trk[80 + t] = k; } } for (int t = 0; t < 35; t++) make_track(t, disk[0][t], 200, 300, 16, 0);
    save_dir = v[5]; if (ii) lc_there = part == 10 || part != 9 && atoi(v[4]) % 2; if (part == 9 || part == 10) two_drives = 1; aux_size = part == 9 ? 0 : part == 10 ? 1024 : 65536; if (part == 9) cards = 0; if (part == 10 && !no_cards) cards = 1 << 5 | 1 << 7, card_fe[7] = 0x07, memcpy(disk_35, block, sizeof disk_35 < sizeof block ? sizeof disk_35 : sizeof block);
    headq = 40; PC = rom_read(rom.size - 4); PC |= rom_read(rom.size - 3) << 8; double t0 = now; u8 q[5000] = {1, 0}, b[4096], want_b[8192];
    if (part == 20) { const char *names[2] = {v[8], v[9]}; if (c < 10 || !*v[9] && !getenv("A2_BLANK")) two_drives = 1; cards = 0; link_files(v[7], names, getenv("A2_BLANK") != 0); return 0; }
    what = "HELLO"; int r = ask(1, q, 4); want(r == 0 && rsp_len == 20, "%d", r, 0, 0); if (r) return 1; if (part == 1) printf("the first response is %.2f s after a reset\n", (now - t0) / 1e6);
    if (part == 1) {
        what = "LIST_DRIVES"; memset(q, 0, 4); r = ask(0x0B, q, 4); static const u8 h[] = {0x60, 0x61, 0x70, 0x71}; static const char *nm[] = {"S6D1", "S6D2", "S7D1", "S7D2"}; want(r == 0 && rsp_len == (no_cards ? 2 : 4) * 72, "%d entries", rsp_len / 72, 0, 0);
        for (int i = 0; i < 4 && i * 72 < rsp_len; i++) { u8 *e = rsp + i * 72; want(e[0] == 0 && e[1] == 72 && e[2] == h[i] && e[3] == (i < 2 ? 2 : 4) && e[4] == (i < 2 ? 2 : 1) && !memcmp(e + 8, nm[i], 4) && !memcmp(e + 12, "            ", 12) && e[24] == 0xB8 && e[25] == 1 && e[26] == (i < 2 ? most == 1 ? 1 : 3 : 0) && e[40] == 4, "entry %d", i, 0, 0); }
        q[0] = no_cards ? 0x61 : 0x71; r = ask(0x0B, q, 4); want(r == 0 && rsp_len == 72, "from 71: %d", rsp_len, 0, 0);
        what = "IDENTIFY"; q[0] = 0x61; r = ask(3, q, 4); want(r == 0 && rsp_len == 92 && rsp[0] == 2 && rsp[1] == 1 && rsp[2] == 1 && rsp[4] == 4 && rsp[19] == 16 && !memcmp(rsp + 20, "Disk II ", 8) && rsp[88] == 201, "volume %d", rsp[88], 0, 0);
        protected_ = 1; r = ask(3, q, 4); want(r == 0 && rsp[1] == 5, "flags %02X when write-protected", rsp[1], 0, 0); protected_ = 0;
        if (!no_cards) { q[0] = 0x70; r = ask(3, q, 4); want(r == 0 && rsp[0] == 4 && rsp[1] == 3 && rsp[2] == 2 && rsp[14] == 400 >> 8 && rsp[15] == (400 & 255) && !memcmp(rsp + 20, "Hard disk  ", 11), "capacity %d", rsp[14] << 8 | rsp[15], 0, 0); }
        what = "refusals"; struct { int type, drive, opt, size, count, track, sector, len, st; } z[] = {{4, 0x50, 0, 256, 1, 0, 0, 16, 0x10}, {4, 0x60, 0, 512, 1, 0, 0, 16, 3}, {4, 0x60, 0, 256, 0, 0, 0, 16, 3}, {4, 0x60, 0, 256, 17, 0, 0, 16, 3}, {4, 0x60, 0, 256, 1, 40, 0, 16, 0x11}, {4, 0x60, 0, 256, 1, 0, 16, 16, 0x11}, {4, 0x60, 0, 256, 16, 0, 1, 16, 0x11}, {4, 0x60, 0, 256, 1, 0, 0, 12, 3}, {4, 0x70, 0, 256, 1, 0, 0, 16, 3}, {4, 0x70, 0, 512, 9, 0, 0, 16, 3},
            {5, 0x60, 0, 256, 2, 0, 0, 272, 3}, {5, 0x70, 0, 512, 1, 0, 0, 272, 3}, {0x10, 0x70, 0, 512, 16, 0, 0, 20, 6}, {0x10, 0x60, 0, 256, 15, 0, 0, 20, 3}, {0x10, 0x50, 0, 256, 16, 0, 0, 20, 0x10}, {0x11, 0x60, 0x50, 256, 1, 0, 0, 24, 0x10}, {0x11, 0x70, 0x60, 512, 1, 0, 0, 24, 6}, {0x11, 0x60, 0x70, 256, 1, 0, 0, 24, 6}, {0x11, 0x60, 0x61, 256, 1, 40, 0, 24, 0x11}, {0x0F, 0x60, 0, 1, 0, 0, 0, 16, 6}, {7, 0x60, 1, 256, 1, 0, 0, 28, 6}, {7, 0x60, 2, 256, 1, 0, 0, 28, 3}};
        for (int i = 0; i < sizeof z / sizeof *z; i++) { if (no_cards && (z[i].drive == 0x70 || z[i].opt == 0x70)) continue; memset(q, 0, 300); range(q, z[i].drive, z[i].opt, z[i].size, z[i].count, z[i].track, z[i].sector); if (z[i].type == 7) q[17] = 8; long cb = calls; r = ask(z[i].type, q, z[i].len); if (most == 1) { if ((z[i].type == 4 || z[i].type == 5) && z[i].count > 1) z[i].st = 3; if (z[i].type == 0x11) z[i].st = 6; }
            want(r == z[i].st && calls == cb && rsp_len == (z[i].type == 0x11 && most > 1 ? 4 : 0), "case %d: %02X", i, r, 0); if (z[i].type == 0x11 && most > 1) want(rsp[0] == (i == 15 || i == 17), "FAILED %d for case %d", rsp[0], i, 0); }
        if (!no_cards) { what = "DRIVE_COMMAND"; static const u8 f[12] = {0x71, 0, 1, 44, 0, 1, 0, 0, 3}; memset(block[1], 0x55, sizeof block[1]); r = ask(15, f, 12); want(r == 6 && block[1][0] == 0x55, "a card that can't format: %02X", r, 0, 0);
            card_fe[7] |= 8; q[0] = 0x71; r = ask(0x0B, q, 4); want(r == 0 && rsp[25] == 0x81, "a card that can is listed with it: %02X", rsp[25], 0, 0); r = ask(15, f, 12); want(r == 0 && rsp_len == 4 && !memcmp(rsp, "\0\0\0\0", 4) && !block[1][0] && !block[1][sizeof block[1] - 1], "the format: %02X", r, 0, 0);
            locked = 1; r = ask(15, f, 12); want(r == 0x14 && rsp_len == 0, "a write-protected disk: %02X", r, 0, 0); locked = 0; fail_block = 7; r = ask(15, f, 12); want(r == 0x20 && rsp_len == 12 && rsp[2] == 0x27 && rsp[5] == 0, "a bad disk: %02X, %02X", r, rsp[2], 0); fail_block = -1;
            for (int i = 0; i < 5; i++) { u8 g[12]; memcpy(g, f, 12); if (i == 4) g[0] = 0x70; else if (i == 3) g[2] = g[3] = 0; else g[i == 0 ? 8 : i == 1 ? 5 : 0] = i == 2 ? 0x61 : 2; r = ask(15, g, 12); want(r == (i == 2 || i == 4 ? 6 : 3) && !rsp_len, "refusal %d: %02X", i, r, 0); } card_fe[7] &= ~8; }
        what = "a second drive that isn't there"; two_drives = 1; memset(q, 0, 4); rom.served = 0; }
    if (most == 1 && part == 6) { printf("part 6: no COPY_TRACK with 16 KB\n"); return 0; }
    if (part == 2) for (int k = 0; k < 60; k++) { int d = rand() % 2, t = rand() % 35, s = k < 30 ? 0 : rand() % 16, n = k < 30 ? 16 : 1 + rand() % (16 - s); what = "READ"; range(q, 0x60 + d, 0, 256, n, t, s); r = ask_rw(4, q, 16); want(r == 0 && rsp_len == n * 256 && !memcmp(rsp, disk[d][t] + s * 256, n * 256), "track %d, %d sectors from %d", t, n, s); if (k == 5) printf("READ of a track %.2f s\n", took); }
    if (part == 3) for (int k = 0; k < 40; k++) { int d = rand() % 2, t = rand() % 35, s = k < 15 ? 0 : rand() % 16, n = k < 15 ? 16 : 1 + rand() % (16 - s); what = "WRITE"; range(q, 0x60 + d, 0, 256, n, t, s); for (int i = 0; i < n * 256; i++) q[16 + i] = disk[d][t][s * 256 + i] = rand(); r = ask_rw(5, q, 16 + n * 256); int g = on_disk(d, t, b); want(r == 0 && g == 0xFFFF && !memcmp(b, disk[d][t], 4096), "track %d: %04X on the disk", t, g, 0); if (k == 5) printf("WRITE of a track, read back and compared, %.2f s\n", took); }
    if (part == 4) for (int k = 0; k < 25; k++) { int d = rand() % 2, t = rand() % 35, s = rand() % 16; if (on_disk(d, t, b) != 0xFFFF) continue; hurt(d, t, s); int g = on_disk(d, t, b); if (g != (0xFFFF & ~(1 << s))) continue;
        what = "READ with a bad sector"; range(q, 0x60 + d, 0, 256, 16, t, 0); r = ask_rw(4, q, 16); if (r == 0) { int same = !memcmp(rsp, disk[d][t], 4096); static int n = 0; printf("  sector %d of track %d was read, data %s, first damaged place %.0f of %.0f\n", s, t, same ? "right" : "WRONG", hurt_at, TURN); if (same) { good++; continue; } }
        want(r == 0x22 && rsp_len == 12 && rsp[5] == s && rsp[4] == 0 && (rsp[8] << 8 | rsp[9]) == 5, "DONE %d not %d, RETRIES %d", rsp[5], s, rsp[8] << 8 | rsp[9]);
        what = "VERIFY with a bad sector and a different one"; u8 sd[8]; for (int i = 0; i < 8; i++) sd[i] = 1 + rand() % 255; range(q, 0x60 + d, 2, 256, 16, t, 0); q[16] = 0; q[17] = 8; q[18] = q[19] = 0; memcpy(q + 20, sd, 8); r = ask(8, q, 28); int un = rsp[4] | rsp[5] << 8, df = rsp[8] | rsp[9] << 8; want(r == 0 && rsp_len == 12 && un == 1 << s && df == (0xFFFF & ~un), "UNREADABLE %04X DIFFERS %04X, sector %d", un, df, s);
        what = "WRITE_TEST over it"; r = ask(7, q, 28); g = on_disk(d, t, b); pattern(sd, want_b, 256); int un_w = rsp[4] | rsp[5] << 8, ok = 1; for (int i = 0; i < 16; i++) ok &= !(g >> i & 1) || !memcmp(b + i * 256, want_b, 256); /* damage at the end of a header can stop the sector being found */
        want(r == 0 && rsp_len == 8 && un_w == (0xFFFF & ~g) && !(un_w & (un_w - 1)) && ok, "UNWRITTEN is %04X, and %04X is on the disk", un_w, g, 0); if (g == 0xFFFF) { r = ask(8, q, 28); want(r == 0 && !(rsp[4] | rsp[5] | rsp[8] | rsp[9]), "and then VERIFY: %02X", rsp[8], 0, 0); } memcpy(disk[d][t], b, 4096); }
    if (part == 5) { for (int k = 0; k < 20; k++) { int d = rand() % 2, t = rand() % 35; what = "FORMAT_TRACK"; if (k % 2) { trk[d * 80 + t].n = 0; for (double x = 0; x < TURN; x += 4 + rand() % 12) trk[d * 80 + t].p[trk[d * 80 + t].n++] = x; } range(q, 0x60 + d, 0, 256, 16, t, 0); q[16] = 0; q[17] = 1 + rand() % 254; q[18] = q[19] = 0; r = ask(0x10, q, 20); int g = on_disk(d, t, b), z = 0; for (int i = 0; i < 4096; i++) z |= b[i]; want(r == 0 && rsp_len == 4 && g == 0xFFFF && !z, "track %d: %04X", t, g, 0); if (k == 9) printf("FORMAT_TRACK %.2f s\n", took); memset(disk[d][t], 0, 4096); if (g == 0xFFFF) { what = "WRITE after it"; for (int i = 0; i < 4096; i++) q[16 + i] = disk[d][t][i] = rand(); r = ask_rw(5, q, 4112); g = on_disk(d, t, b); want(r == 0 && g == 0xFFFF && !memcmp(b, disk[d][t], 4096), "%04X", g, 0, 0); } }
        what = "write-protected"; protected_ = 1; range(q, 0x60, 0, 256, 16, 3, 0); q[17] = 9; r = ask(0x10, q, 20); want(r == 0x14 && !rsp_len, "FORMAT", 0, 0, 0); r = ask_rw(5, q, 4112); want(r == 0x14 && !rsp_len, "WRITE", 0, 0, 0); protected_ = 0;
        what = "no disk"; trk[4].n = 0; range(q, 0x60, 0, 256, 16, 4, 0); r = ask_rw(4, q, 16); want(r == 0x22 && rsp[5] == 0, "%d", r, 0, 0); printf("READ of an empty track fails in %.2f s\n", took); }
    if (part == 6) for (int k = 0; k < 25; k++) { int d = rand() % 2, t = rand() % 35, t2 = rand() % 35, s = k < 10 ? 0 : rand() % 16, n = k < 10 ? 16 : 1 + rand() % (16 - s), s2 = rand() % (17 - n); what = "COPY_TRACK"; range(q, 0x60 + d, 0x60 + !d, 256, n, t, s); memset(q + 16, 0, 8); q[17] = t2; q[21] = s2; r = ask(0x11, q, 24); memcpy(disk[!d][t2] + s2 * 256, disk[d][t] + s * 256, n * 256); int g = on_disk(!d, t2, b); want(r == 0 && rsp_len == 12 && !(rsp[4] | rsp[5] | rsp[8] | rsp[9]) && g == 0xFFFF && !memcmp(b, disk[!d][t2], 4096), "track %d to %d: %04X", t, t2, g); if (k == 5) printf("COPY_TRACK %.2f s\n", took); }
    if (no_cards && (part == 7 || part == 10)) { printf("part %d: no drives on cards\n", part); return 0; }
    if (part == 7) { for (int k = 0; k < 60; k++) { int d = rand() % 2, n = 1 + rand() % 8, at = rand() % (400 - n); range(q, 0x70 + d, 0, 512, n, at, 0); if (k % 2) { what = "WRITE of blocks"; u8 was[512]; memcpy(was, block[d] + (at + n) * 512, 512); for (int i = 0; i < n * 512; i++) q[16 + i] = rand(); r = ask_rw(5, q, 16 + n * 512); want(r == 0 && !memcmp(block[d] + at * 512, q + 16, n * 512) && !memcmp(was, block[d] + (at + n) * 512, 512), "%d from %d", n, at, 0); } else { what = "READ of blocks"; r = ask_rw(4, q, 16); want(r == 0 && rsp_len == n * 512 && !memcmp(rsp, block[d] + at * 512, n * 512), "%d from %d", n, at, 0); } }
        what = "blocks and test patterns"; for (int k = 0; k < 6; k++) { int n = k < 2 ? 64 : 1 + rand() % 64, at = rand() % (400 - n); u8 sd[8]; for (int i = 0; i < 8; i++) sd[i] = 1 + rand() % 255; range(q, 0x71, 2, 512, n, at, 0); q[16] = 0; q[17] = 8; q[18] = q[19] = 0; memcpy(q + 20, sd, 8); pattern(sd, want_b, 512); r = ask(7, q, 28); int ok = 1; for (int i = 0; i < n; i++) ok &= !memcmp(block[1] + (at + i) * 512, want_b, 512); int B = (n + 31) / 32 * 4; want(r == 0 && ok && rsp_len == 4 + B, "write, %d blocks", n, 0, 0); int x = rand() % n; block[1][(at + x) * 512 + 300] ^= 1; fail_block = n > 3 ? at + (x + 2) % n : -1; r = ask(8, q, 28); ok = r == 0 && rsp_len == 4 + 2 * B; for (int i = 0; i < n && ok; i++) ok = (rsp[4 + i / 8] >> i % 8 & 1) == (at + i == fail_block) && (rsp[4 + B + i / 8] >> i % 8 & 1) == (i == x); want(ok, "verify, %d blocks, %d differs", n, x, 0); fail_block = -1; }
        what = "a write-protected card"; locked = 1; range(q, 0x70, 0, 512, 1, 5, 0); r = ask_rw(5, q, 528); want(r == 0x14, "%d", r, 0, 0); locked = 0; what = "a bad block"; fail_block = 7; range(q, 0x70, 0, 512, 8, 5, 0); r = ask_rw(4, q, 16); want(r == 0x20 && rsp[5] == 2 && rsp[2] == 0x27, "DONE %d, the card's error %02X", rsp[5], rsp[2], 0); fail_block = -1; }
    if (part == 3) { double t1 = 0; as_or_dm = 1; for (int t = 0; t < 35; t++) { range(q, 0x60, 0, 256, 16, t, 0); for (int i = 0; i < 4096; i++) q[16 + i] = disk[0][t][i] = rand(); what = "WRITE of a disk"; r = ask_rw(5, q, 4112); int g = on_disk(0, t, b); want(r == 0 && g == 0xFFFF && !memcmp(b, disk[0][t], 4096), "%d", t, 0, 0); t1 += took; } printf("WRITE of all 35 tracks in order, read back and compared, %.1f s, without One ROM's own time\n", t1); }
    if (part == 2) { double t1 = 0; as_or_dm = 1; for (int t = 0; t < 35; t++) { range(q, 0x60, 0, 256, 16, t, 0); what = "READ of a disk"; r = ask_rw(4, q, 16); want(r == 0 && !memcmp(rsp, disk[0][t], 4096), "%d", t, 0, 0); t1 += took; } printf("READ of all 35 tracks in order %.1f s, without One ROM's own time\n", t1); }
    if (part == 8) {
        what = "head stops"; int k0 = knocks[0], k1 = knocks[1]; for (int k = 0; k < 12; k++) { int d = rand() % 2, t = rand() % 35; range(q, 0x60 + d, 0, 256, 16, t, 0); r = ask_rw(4, q, 16); want(r == 0 && !memcmp(rsp, disk[d][t], 4096), "track %d", t, 0, 0); } want(knocks[0] == k0 && knocks[1] == k1, "%d and %d with good disks", knocks[0] - k0, knocks[1] - k1, 0);
        what = "an unformatted disk"; for (int t = 0; t < 40; t++) trk[t].n = 0; k0 = knocks[0]; double t1 = now; for (int t = 0; t < 35; t++) { range(q, 0x60, 0, 256, 16, t, 0); r = ask_rw(4, q, 16); want(r == 0x22, "track %d: %d", t, r, 0); } want(knocks[0] - k0 <= 1, "%d head stops in 35 tracks", knocks[0] - k0, 0, 0); printf("35 unformatted tracks fail in %.1f s, with %d head stop\n", (now - t1) / 1e6, knocks[0] - k0);
        what = "formatting it"; for (int t = 0; t < 35; t++) { range(q, 0x60, 0, 256, 16, t, 0); q[16] = 0; q[17] = 254; q[18] = q[19] = 0; r = ask(0x10, q, 20); int g = on_disk(0, t, b); want(r == 0 && g == 0xFFFF, "track %d: %04X", t, g, 0); } want(knocks[0] - k0 <= 1, "%d head stops", knocks[0] - k0, 0, 0);
        double t2 = now; while (now < t2 + 6e6) go(); want(!motor, "the motor is off after 6 s", 0, 0, 0);
        what = "the head moved by hand"; headq = 4 * 20; k0 = knocks[0]; range(q, 0x60, 0, 256, 16, 3, 0); r = ask_rw(4, q, 16); want(r == 0 && knocks[0] == k0 && headq == 12, "head at %d, %d stops", headq, knocks[0] - k0, 0); headq = 4 * 20 + 2; r = ask_rw(4, q, 16); want(r == 0 && headq == 12, "from a half track: head at %d, %d stops", headq, knocks[0] - k0, 0);
        what = "a drive that stops"; for (int k = 0; k < 40; k++) { int ty = rand() % 3 == 0 ? 5 : rand() % 2 ? 4 : 0x10; range(q, 0x60, 0, 256, 16, rand() % 35, 0); if (ty == 0x10) q[17] = 1; stop_at = now + rand() % 1500000; r = ask(ty, q, ty == 5 ? 4112 : ty == 4 ? 16 : 20); want(r >= 0, "request %02X answered %d after %d ms", ty, r, took * 1000); stop_at = 0; no_drive = 0; if (r < 0) break; }
        /* Every wait and every search ends, whatever the last byte is, and whatever is on the disk. */
        static const u8 last[] = {0xD5, 0xAA, 0x96, 0xB5, 0xAD, 0xDE, 0xFF, 0x80, 0}, types[] = {3, 4, 5, 7, 8, 0x10};
        #define ANY(ty) range(q, 0x60, ty == 7 || ty == 8 ? 2 : 0, 256, ty == 0x10 ? 16 : most, 5, 0), memset(q + 16, 0, 12), q[16] = 0, q[17] = ty == 0x10 ? 1 : 8, r = ask(ty, q, ty == 3 ? 4 : ty == 4 ? 16 : ty == 5 ? 16 + most * 256 : ty == 0x10 ? 20 : 28)
        what = "a drive that stops with a byte in the controller"; for (int v = 0; v < sizeof last; v++) for (int k = 0; k < sizeof types; k++) { stuck = last[v]; stop_at = now + (k == 5 ? 400000 : rand() % 300000); ANY(types[k]); want(r >= 0, "%02X: request %02X answered %d", last[v], types[k], r); stop_at = 0; stuck = -1; no_drive = 0; wait_s(2); if (r < 0) return 1; }
        what = "a track of one pattern"; static const char *full[] = {"\xD5\xAA", "\xD5", "\xAA", "\xD5\xAA\x96", "\xD5\xAA\xB5", "\xD5\xAA\xAD", "\xD5\xD5\xAA", "\xD5\xAA\xD5\xAA\x96"}; kept = trk[20];
        for (int v = 0; v < sizeof full / sizeof *full; v++) for (int k = 0; k < 5; k++) { gt = &trk[20]; gt->n = 0; gw = 0; gcell = 3.9; for (int i = 0; gw < TURN; i++) put(full[v][i % strlen(full[v])], 8); ANY(types[k]); want(r >= 0, "pattern %d: request %02X answered %d", v, types[k], r); if (r < 0) return 1; }
        trk[20] = kept; wait_s(2);
        range(q, 0x60, 0, 256, 16, 5, 0); r = ask(0x10, (q[16] = 0, q[17] = 5, q), 20); want(r == 0, "and works again: %d", r, 0, 0); }
    if (part == 9 || part == 10) {
        what = "the screens"; want(small ? !page2 : hires >= 2 && page2, "hi-res %d, page 2 %d", hires, page2, 0); wait_s(1); save(part == 9 ? "home" : "home-4");
        press(' ', 0.1); wait_s(1); save(part == 9 ? "drives-0" : "drives-4-0"); press('x', 0.1); wait_s(0.5); press(' ', 2); wait_s(3); save(part == 9 ? "about-0" : "about-4-0"); press(' ', 0.1); wait_s(1); press(' ', 0.1); wait_s(1); }
    if (part == 9) {
        what = "READ for a map"; hurt(0, 9, 5); for (int t = 0; t < 18; t++) { range(q, 0x60, 0, 256, 16, t, 0); wait_s(0.02); if (t == 17) save_as = "drives", save_at = now + 0.1e6; r = ask_rw(4, q, 16); want(r == (t == 9 ? 0x22 : 0), "track %d: %d", t, r, 0);
            if (t == 9) for (int i = rsp[5] + 1; i < 16; i++) { range(q, 0x60, 0, 256, i == rsp[5] + 1 ? 16 - i : 0, t, i); r = ask_rw(4, q, 16); want(r == 0, "the rest: %d", r, 0, 0); break; } }
        save("drives-read"); press(' ', 0.1); wait_s(1); save("about"); wait_s(3); save("about-idle"); press(' ', 0.1); wait_s(1);
        range(q, 0x60, 0, 256, 16, 34, 0); save_as = "home-busy"; save_at = now + 0.3e6; r = ask_rw(4, q, 16); press(' ', 0.1); wait_s(1); range(q, 0x60, 0, 256, 16, 38, 0); q[17] = 1; r = ask(0x10, q, 20); want(r == 0, "track 38: %d", r, 0, 0); save("drives-40"); }
    if (part == 10) {
        what = "a 3.5 inch disk"; memset(q, 0, 4); q[0] = 0x50; r = ask(3, q, 4); want(r == 0 && rsp[14] == 6 && !memcmp(rsp + 20, "3.5 inch disk  ", 15), "%d", r, 0, 0);
        for (int n = 0; n < 1600; n += 8) { wait_s(0.02); range(q, 0x50, 0, 512, 8, n, 0); fail_block = n == 24 * 9 ? n : -1; if (n == 24 * 16 + 22 * 16 + 20 * 2) { save_as = "drives-4"; save_at = now + 0.05e6; } r = ask_rw(4, q, 16); want(r == (n == 24 * 9 ? 0x20 : 0), "block %d: %d", n, r, 0); if (n == 24 * 16 + 22 * 16 + 20 * 2) break; } fail_block = -1;
        wait_s(3); range(q, 0x70, 0, 512, 8, 0, 0); save_as = "drives-hard"; save_at = now + 0.05e6; r = ask_rw(4, q, 16); want(r == 0, "%d", r, 0, 0); }
    if (part == 11) for (int k = 0, k0 = knocks[0], k1 = knocks[1]; k < 30; k++) {
        static const int ty[] = {4, 4, 5, 3, 0x11}; int y = ty[k % 5], t = rand() % 34; what = "RESET during a request"; range(q, 0x60 + (y == 4 && k & 1), y == 0x11 ? 0x61 : 0, 256, 16, y == 5 ? 34 : t, 0); if (y == 5) for (int i = 0; i < 4096; i++) q[16 + i] = i * k; if (y == 0x11) { memset(q + 16, 0, 8); q[17] = 34; }
        if (k == 29) { wait_s(4); what = "RESET while it is idle"; y = 0; } reset_at = now + (rand() % 1200 + 1) * 1e3; patience = reset_at - now + 1e4; int l = y == 5 ? 4112 : y == 3 ? 4 : y == 0x11 ? 24 : 16; if (y) ask(y, q, l); else wait_s(1.3); patience = 60e6; if (reset_at) wait_s((reset_at - now) / 1e6 + 0.01);
        double from = now; memset(q, 0, 4); q[0] = 1; r = ask(1, q, 4); want(r == 0, "HELLO %d", r, 0, 0); if (r) break; if (k == 0) printf("HELLO is answered %.2f s after RESET\n", (now - from) / 1e6); double was = now;
        for (int d = 0; d < 2; d++) { t = rand() % 34; range(q, 0x60 + d, 0, 256, 16, t, 0); r = ask_rw(4, q, 16); want(r == 0 && !memcmp(rsp, disk[d][t], 4096), "then READ of drive %d track %d: %d", d, t, r); }
        want(knocks[0] == k0 && knocks[1] == k1, "%d and %d head stops", knocks[0] - k0, knocks[1] - k1, 0); }
    if (part == 13) test_13(getenv("WOZ"));
    if (part == 14) test_cut();
    if (part == 15) test_weak();
    if (part == 12) { as_or_dm = 1;
        #define JOB(name, stops, ...) { int k0 = knocks[0], k1 = knocks[1]; double from = now; what = name; __VA_ARGS__ job(name, stops, from, k0, k1); }
        #define ALL for (int t = 0; t < 35; t++)
        u8 sd[8] = {1, 2, 3, 4}; static Track blank;
        JOB("read-disk", 0, ALL want(read_track(0, t) == 0, "%d", t, 0, 0);)
        JOB("write-disk --verify", 0, ALL { range(q, 0x60, 0, 256, 16, t, 0); memcpy(q + 16, disk[0][t], 4096); want(job_ask(5, q, 4112) == 0, "%d", t, 0, 0); } ALL want(read_track(0, t) == 0, "%d", t, 0, 0);)
        JOB("test-floppy --passes 1", 0, for (int w = 0; w < 2; w++) ALL { range(q, 0x60, 2, 256, 16, t, 0); q[16] = 0; q[17] = 8; q[18] = q[19] = 0; memcpy(q + 20, sd, 8); want(job_ask(7 + w, q, 28) == 0, "%d", t, 0, 0); })
        JOB("copy-floppy S6D1: S6D2:", 0, ALL if (most == 1) {      /* there is no COPY_TRACK with 16 KB */
                want(read_track(0, t) == 0, "%d", t, 0, 0); range(q, 0x61, 0, 256, 16, t, 0); memcpy(q + 16, disk[0][t], 4096); want(job_ask(5, q, 4112) == 0, "%d", t, 0, 0); } else { range(q, 0x60, 0x61, 256, 16, t, 0); memset(q + 16, 0, 8); q[17] = t; want(job_ask(0x11, q, 24) == 0, "%d", t, 0, 0); })
        JOB("format, a disk that is formatted", 0, ALL { range(q, 0x60, 0, 256, 16, t, 0); q[16] = 0; q[17] = 254; q[18] = q[19] = 0; want(job_ask(0x10, q, 20) == 0, "%d", t, 0, 0); } ALL want(read_track(0, t) == 0, "%d", t, 0, 0);)
        JOB("read-disk, a track with bad sectors", 0, hurt(0, 9, 3); hurt(0, 9, 12); ALL want(read_track(0, t) == (t == 9 ? 0x22 : 0), "%d", t, 0, 0);)
        protected_ = 1; JOB("write-disk, a write-protected disk", 0, range(q, 0x60, 0, 256, 16, 0, 0); want(job_ask(5, q, 4112) == 0x14, "", 0, 0, 0);)
        JOB("format, a write-protected disk", 0, range(q, 0x60, 0, 256, 16, 0, 0); q[17] = 1; want(job_ask(0x10, q, 20) == 0x14, "", 0, 0, 0);) protected_ = 0;
        for (int t = 0; t < 40; t++) trk[80 + t] = trk[t], trk[t] = blank; two_drives = 1;
        JOB("read-disk, a blank disk, 2 tracks", 1, for (int t = 0; t < 2; t++) want(read_track(0, t) == 0x22, "%d", t, 0, 0);)
        no_disk = 1; JOB("read-disk, no disk, 2 tracks", 1, for (int t = 0; t < 2; t++) want(read_track(0, t) == 0x22, "%d", t, 0, 0);)
        JOB("info, no disk", 1, q[0] = 0x60; q[1] = q[2] = q[3] = 0; want(job_ask(3, q, 4) == 0, "", 0, 0, 0);) no_disk = 0;
        JOB("format, a blank disk", 1, ALL { range(q, 0x60, 0, 256, 16, t, 0); q[16] = 0; q[17] = 254; q[18] = q[19] = 0; want(job_ask(0x10, q, 20) == 0, "%d", t, 0, 0); } ALL want(read_track(0, t) == 0, "%d", t, 0, 0);)
        JOB("read-disk, the disk taken out at track 10 and another put in", 1, ALL { if (t == 10) for (int i = 0; i < 40; i++) kept = trk[i], trk[i] = blank; int r = read_track(0, t); if (t == 10) for (int i = 0; i < 40; i++) trk[i] = trk[80 + i]; want(r == (t == 10 ? 0x22 : 0), "%d: %d", t, r, 0); })
        JOB("read-disk, the head moved by hand before it", 0, headq = 4 * 31; ALL want(read_track(0, t) == (t == 9 ? 0x22 : 0), "%d", t, 0, 0);)      /* this disk has the bad sectors */
        JOB("read-disk, the drive's cable off at track 10", 1, for (int t = 0; t < 12; t++) { if (t == 10) no_drive = 1; want(read_track(0, t) == (t >= 9 ? 0x22 : 0), "%d", t, 0, 0); } no_drive = 0;) }
    what = "writes to the ROM"; want(!rom_writes, "%d", (int)rom_writes, 0, 0);
    what = "accesses to $C020 to $C02F"; want(!rom_flips, "%d", (int)rom_flips, 0, 0);
    printf("part %d: %d right, %d wrong\n", part, good, bad); return bad != 0;
}
