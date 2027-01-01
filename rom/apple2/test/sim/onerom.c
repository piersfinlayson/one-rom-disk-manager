/* onerom.c - One ROM with the host-control plugin, for the simulated Apple II.  From rom/cbm-8bit/test/one_rom.lua,
   which the C64 and VIC-20 tests use.  Commands are decoded from the addresses of reads of the ROM's window, and responses
   are written to the back channel.  Only the commands the disk manager uses are there.  Any other stops the test. */
#include "onerom.h"
enum { COMPLETE = 0xBB, STATUS_OK = 0xCC };
static const u8 KNOCK[] = {0x21, 0x52, 0x42, 0x43, 0x50, 0x21};
OneRom rom = {.ram_slots = 2, .version = {0, 1, 5}};
static u8 image[0x4000], other[0x4000]; static int other_ok, other_from;
static u8 complete, status_ok; static int cmd_resp, page, bch, bch_size, token, knocked, knock_at, group = -1, command = -1, want, argc; static u8 arg[16];
static u8 inq[1 << 20]; static int in_at, in_n;
void rom_receive(const u8 *p, int n) { memcpy(inq + in_n, p, n); in_n += n; }
int rom_waiting(void) { return in_n - in_at; }
void rom_start(void) { memcpy(image, rom.flash[rom.booted], rom.size); rom.served = rom.booted; cmd_resp = knocked = knock_at = want = 0; group = command = -1; in_at = in_n = 0; other_ok = 0; }
void rom_reset_session(void) { cmd_resp = 0; group = command = -1; want = 0; }
int rom_in_session(void) { return cmd_resp; }
const u8 *rom_image(void) { return image; }
static void fatal(const char *m, int a, int b) { printf("FAIL %s %02X %02X\n", m, a, b); exit(1); }
static void put(int i, int v) { image[bch + i] = v; }
static void data(int i, int v) { put(8 + i, v); }
static void answer(int ok) { token = (token + 1) & 0xFFFF; put(2, token); put(3, token >> 8); put(4, complete); put(5, ok ? status_ok : (u8)~status_ok); }
static int args(int g, int c) {
    static const signed char t[5][10] = {{-1, 9, 0, -1, -1, -1, 9, -1, -1, -1}, {0, -1, -1, 0, -1, 0, 0, 5, 0, 0}, {5, 1, 2, -1, -1, -1, -1, -1, -1, -1}, {-1, -1, -1, -1, -1, -1, -1, -1, -1, -1}, {0, 1, 6, 2, -1, -1, -1, -1, -1, -1}};
    if (g == 0xAA) return c == 0xAA ? 0 : -1; return g < 5 && c < 10 ? t[g][c] : -1; }
static void run(int g, int c, const u8 *a) {
    rom.commands++; int f = rom.fault ? rom.fault(g, c, a) : 0; if (f == 1) return; if (f == 2) { if (cmd_resp) answer(0); return; }
    if (g == 0xAA) { cmd_resp = 0; rom.resets++; return; }
    if (g == 0 && c == 1) {                         /* checked as exec_enter_cmd_resp in host_control_main.c does */
        if (cmd_resp) { answer(0); return; }
        int pg = a[0] | a[1] << 8, at = a[2] | a[3] << 8 | a[4] << 16, n = a[5] | a[6] << 8;
        if (a[7] == 0xAA || a[8] == 0xAA || at & 3 || n < 8 || pg * 256 >= rom.size || at + 8 > rom.size) { rom.discarded++; return; }
        if (a[7] != COMPLETE || a[8] != STATUS_OK) rom.odd++;      /* the machine was reset while it was sending this */
        complete = a[7]; status_ok = a[8];
        int whole = a[7] == COMPLETE && a[8] == STATUS_OK;
        if (whole && at < (pg + 1) * 256 && at + n > pg * 256) fatal("the back channel is over the command page", at, pg);
        if (at + n > rom.size) { bch = at; token = image[bch + 2] | image[bch + 3] << 8; answer(0); return; }
        cmd_resp = 1; page = pg; bch = at; bch_size = n; token = image[bch + 2] | image[bch + 3] << 8; rom.sessions++; answer(1); return; }
    if (!cmd_resp) return;                          /* the rest require a session */
    if (g == 0) { if (c == 2) answer(1); cmd_resp = 0; return; }
    if (g == 2 && c == 2) { rom.loads++; if (a[0] == 0) fatal("LOAD_SLOT to the slot it serves", a[0], a[1]); if (a[0] < rom.ram_slots && a[1] < rom.flash_n && rom.flash[a[1]]) { memcpy(other, rom.flash[a[1]], rom.size); other_ok = a[0]; other_from = a[1]; if (rom.damage) rom.damage(other, a[1]); answer(1); } else answer(0); return; }
    if (g == 2 && c == 0) { if (a[4]) fatal("SLOT_POKE to slot", a[4], 0); image[a[1] | a[2] << 8] = a[0]; rom.served = 0xFF; answer(1); return; }
    if (g == 1) switch (c) {
        case 9: if (rom.version[2] < 5) { answer(0); return; } data(0, rom.served); data(1, 0); data(2, 0); data(3, 0); answer(1); return;
        case 8: data(0, rom.booted_known ? rom.booted : 0xFF); data(1, 0); data(2, 0); data(3, 0); answer(1); return;
        case 0: data(0, rom.flash_n); answer(1); return;
        case 3: data(0, rom.ram_slots); data(1, 0); data(2, 0); data(3, 0); answer(1); return;
        case 7: { int n = a[0] ? a[0] : 256, at = a[1] | a[2] << 8 | a[3] << 16; if (a[4] != other_ok || !other_ok || at + n > rom.size || n + 8 > bch_size) { answer(0); return; } for (int i = 0; i < n; i++) data(i, other[at + i]); rom.peeks++; answer(1); return; }
        case 5: for (int i = 0; i < 6; i++) data(i, "0.8.2"[i]); answer(1); return;
        case 6: for (int i = 0; i < 3; i++) data(i, rom.version[i]); data(3, 0); answer(1); return; }
    if (g == 4 && c == 0) { if (rom.no_pipes) { answer(0); return; } data(0, 2); answer(1); return; }
    if (g == 4 && c == 1) { if (a[0] > 1) { answer(0); return; } data(0, 0); data(1, a[0] ? 2 : 1); data(2, 255); data(3, 0); data(4, 1); answer(1); return; }
    if (g == 4 && c == 2) { if (a[4] || a[5] < 1 || a[5] > 4) { answer(0); return; } answer(1); for (int i = 0; i < a[5]; i++) rom.sent(a[i]); return; }
    if (g == 4 && c == 3) { int w = a[0] ? a[0] : 256; if (a[1] != 1 || w + 16 > bch_size) { answer(0); return; } int n = in_n - in_at; if (n > w) n = w; if (n > 512) n = 512; for (int i = 0; i < n; i++) data(8 + i, inq[in_at + i]); in_at += n;
        data(0, n); data(1, n == w ? 2 : 0); int l = in_n - in_at; data(2, l > 255 ? 255 : l); for (int i = 3; i < 8; i++) data(i, 0); answer(1); if (in_at == in_n) in_at = in_n = 0; return; }
    fatal("command", g, c);
}
static void byte_in(u8 b) {
    if (want > 0) { arg[argc++] = b; if (!--want) { int g = group, c = command; group = command = -1; knocked = 0; if (b == 0xAA) { rom.commands++; if (cmd_resp) answer(0); return; } run(g, c, arg); } return; }
    if (group < 0) {
        if (!cmd_resp && !knocked) { if (b == KNOCK[knock_at]) { if (++knock_at == 6) knocked = 1, knock_at = 0; return; } knock_at = b == KNOCK[0]; if (b != 0xAA) return; }
        group = b; return; }
    command = b; argc = 0; int n = args(group, b);
    if (n < 0) { if (cmd_resp) { if (b != 0xAA) rom.unknown++; answer(0); }      /* 0xAA is a RESET sent after part of a command */
        group = command = -1; knocked = 0; return; }
    want = n; if (!n) { int g = group, c = command; group = command = -1; knocked = 0; run(g, c, arg); }
}
u8 rom_read(int at) {
    if (rom.absent) return 0xFF;
    if (!rom.deaf && !(cmd_resp && at >> 8 != page)) byte_in(at);
    return image[at];
}
