/* start.c - starts the disk manager's image 1 on a simulated II with a simulated One ROM, with everything that can go
   wrong before the other images are loaded.
   usage: start <directory of images> <dm_ram.bin> <serve_first, hex> <seed> <part, 1 to 3> <first and last byte of each
   segment, hex>... */
#include <math.h>
#include "onerom.h"
extern u8 mem[65536], SP; extern u16 PC; extern double now; extern long cyc; extern u8 (*rom_hook)(int); extern int rom_base, ram_top; void step_one(void);
static u8 img[9][0x2000], old[9][0x2000], junk[0x2000], ram[0x10000]; static int loaded_at, ram_n, N = 8, bad, good; static const char *dir;
static u8 hook(int at) { return rom_read(at); }
static void row(int r, char *o) { int a = 0x400 + (r % 8) * 0x80 + r / 8 * 40; for (int i = 0; i < 40; i++) o[i] = mem[a + i] & 0x7F; int n = 40; while (n && o[n - 1] == ' ') n--; o[n] = 0; }
static void reset(void) { PC = rom_read(rom.size - 4); PC |= rom_read(rom.size - 3) << 8; SP = 0xFF; }
static int until(double ms) { double end = now + ms * 1000; while (now < end) { if (PC == loaded_at) return 1; step_one(); } return 0; }
static void fresh(void) { for (int i = 0; i < 0xC000; i++) mem[i] = rand(); rom.fault = 0; rom.damage = 0; rom.deaf = rom.absent = rom.no_pipes = 0; rom.booted_known = 1; rom.ram_slots = 2; rom.version[2] = 5; rom.unknown = rom.loads = rom.peeks = 0; ram_top = 0xC000; rom.booted = 0; rom.flash_n = N; for (int i = 0; i < N; i++) rom.flash[i] = img[i + 1]; rom_start(); }
static void want(const char *name, int ok) { ok ? good++ : bad++; if (!ok) { char l[41]; row(12, l); printf("FAIL %s: PC %04X, displays \"%s\", unknown commands %ld\n", name, PC, l, rom.unknown); } }
/* where an address is in dm_ram.bin, which has the memory areas of ../../apple2/dm_ram.cfg one after another */
static int offset(int at) { return at < 0xEE0 ? at - 0x800 : at < 0x1200 ? 0x740 + at - 0xEE0 : at < 0x7300 ? 0xA60 + at - 0x1200 : at < 0x8800 ? 0x4B28 + at - 0x7300 : 0x3008 + at - 0x8800; }
static int from[32], to[32], ranges;    /* the segments that are loaded, from start.sh */
static int all(void) { for (int r = 0; r < ranges; r++) for (int at = from[r]; at < to[r]; at++) if (mem[at] != ram[offset(at)]) return 0; return ranges > 10 && !rom.unknown; }
static void shows(const char *name, const char *text, double ms) { char l[41]; int done = until(ms); row(12, l); want(name, !done && !strcmp(l, text)); }
static int pct; static int faulty(int g, int c, const u8 *a) { return rand() % 1000 < pct ? 1 + (rand() & 1) : 0; }
static int once; static void hurt(u8 *o, int f) { if (once && rand() % 2) { o[20 + rand() % 1200] ^= 1 << rand() % 8; if (once > 0) once--; } }
static void always(u8 *o, int f) { if (f == 4) o[100] ^= 4; }
static const char *NTH[] = {"SECOND", "THIRD", "FOURTH", "FIFTH", "SIXTH", "SEVENTH", "EIGHTH"};
int main(int c, char **v) {
    dir = v[1]; char p[500]; rom.size = 2048; for (int i = 1; i <= 8; i++) { snprintf(p, sizeof p, "%s/apple2_dm_image%d.bin", dir, i); FILE *f = fopen(p, "rb"); if (!f || fread(img[i], 1, rom.size, f) != rom.size) return printf("no %s\n", p), 1; fclose(f); memcpy(old[i], img[i], rom.size); old[i][8] ^= 0x55; }
    FILE *f = fopen(v[2], "rb"); ram_n = fread(ram, 1, sizeof ram, f); fclose(f); loaded_at = strtol(v[3], 0, 16); srand(atoi(v[4])); int part = atoi(v[5]); for (int i = 6; i + 1 < c && ranges < 32; i += 2) { from[ranges] = strtol(v[i], 0, 16); to[ranges++] = strtol(v[i + 1], 0, 16) + 1; } rom_hook = hook; rom_base = 0xF800; for (int i = 0; i < 2048; i++) junk[i] = rand();
    double t0; char l[41];
    fresh(); reset(); t0 = now; int ok = until(5000); row(10, l); want("starts", ok && all() && !strcmp(l, "ONE ROM DISK MANAGER")); printf("starts in %.2f s, %ld slots loaded, %ld pages read, %ld commands\n", (now - t0) / 1e6, rom.loads, rom.peeks, rom.commands);
    if (part == 0 || part == 1) {
    for (int k = 0; k < 40; k++) { fresh(); rom.flash_n = 24; for (int i = 0; i < 24; i++) rom.flash[i] = rand() % 3 ? junk : 0; int at[24]; for (int i = 0; i < 24; i++) at[i] = i; for (int i = 23; i; i--) { int j = rand() % (i + 1), x = at[i]; at[i] = at[j]; at[j] = x; } for (int i = 0; i < 8; i++) rom.flash[at[i]] = img[i + 1]; rom.booted = at[0]; rom.booted_known = rand() % 2; if (rand() % 3 == 0) rom.version[2] = 4; rom_start(); if (rand() % 3 == 0) rom.served = 0xFF; reset(); want("in any slots, in any order, among others", until(20000) && all()); }
    for (int i = 2; i <= 8; i++) { char m[60]; int used = 0; for (int k = 12; k < 2048; k++) used |= img[i][k];
        if (!used) { fresh(); rom.flash[i - 1] = junk; reset(); want("without an image that has only a header", until(9000) && all()); continue; } snprintf(m, sizeof m, "%s DISK MANAGER ROM IMAGE NOT FOUND", NTH[i - 2]); fresh(); rom.flash[i - 1] = junk; reset(); shows("missing", m, 9000); fresh(); rom.flash[i - 1] = 0; reset(); shows("a slot of another kind in its place", m, 9000);
        snprintf(m, sizeof m, "DISK MANAGER %d/8: WRONG VERSION", i); fresh(); rom.flash[i - 1] = old[i]; reset(); shows("from another version", m, 9000);
        fresh(); rom.flash_n = 9; rom.flash[i - 1] = old[i]; rom.flash[8] = img[i]; reset(); want("another version, and the right one later", until(9000) && all()); }
    }
    if (part == 0 || part == 2) {
    fresh(); rom.damage = always; reset(); shows("always damaged", "FIFTH DISK MANAGER ROM IMAGE NOT FOUND", 30000);
    for (int k = 0; k < 60; k++) { fresh(); once = 3; rom.damage = hurt; reset(); want("damaged up to 3 times", until(20000) && all()); }
    for (pct = 5; pct <= 100; pct += pct < 20 ? 5 : 40) for (int k = 0; k < 25; k++) { fresh(); rom.fault = faulty; reset(); int d = 0; for (int s = 0; s < 40 && !d; s++) d = until(1000); want("commands lost or failed", d && all()); }
    }
    if (part == 0 || part == 3) {
    fresh(); rom.absent = 0; rom.deaf = 1; reset(); shows("no plugin", "ONE ROM NOT FOUND", 4000); rom.deaf = 0; want("and then there is one", until(6000) && all());
    fresh(); rom.ram_slots = 1; reset(); shows("one RAM slot", "SECOND DISK MANAGER ROM IMAGE NOT FOUND", 4000);
    for (int k = 0; k < 400; k++) { fresh(); reset(); int n = 1 + rand() % 4; while (n--) { until(rand() % 1500 * 1.0); for (int j = rand() % 400; j; j--) step_one(); reset(); } want("the RESET key at any time", until(6000) && all()); }
    int tops[] = {0x1000, 0x2000, 0x3000}; for (int k = 0; k < 3; k++) { fresh(); ram_top = tops[k]; reset(); shows("too little RAM", "16 KB OF RAM REQUIRED", 500); }
    }
    printf("%d right, %d wrong, broken ENTER_CMD_RESPs: %ld discarded, %ld taken\n", good, bad, rom.discarded, rom.odd); return bad != 0;
}
