/* A 6502 and a Disk II, simulated to the cycle.  See sim.c. */
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef uint8_t u8; typedef uint16_t u16;

#define TURN 200000.0                   /* a turn at 300 rpm, in microseconds.  A place on the disk is 0 to TURN */
#define TRACKS 160
#define MAXP 60000

typedef struct { double p[MAXP]; int n; } Track;    /* the flux changes on a track, in order */

extern u8 mem[65536]; extern u8 A, X, Y, SP; extern u16 PC; extern int CF;
extern Track trk[TRACKS]; extern int headq;         /* head, in quarter tracks */
extern double now, pos, rpm, wobble, jitter, hold;
extern long cyc, misaligned, writes_seen, resets_n; extern int protected_, no_drive, no_disk;
extern double last_write_from, last_write_len; extern long write_gap_min;

extern int real; int real_load(const char *rom);     /* the controller's own ROM, 341-0028-A, in place of the model */
int call(u16 at, long limit);                       /* runs a routine to its RTS.  0 if it ran out of cycles */
void sim_reset(void);
void stick(u8 v);                                   /* v is the last byte in the controller, for a drive that has stopped */
void spin_to(double p);                             /* puts the head at a place on the track */
extern int iie, quarter[160], use_quarter, unknown_ops; extern u8 iie_rom[0x4000], boot_rom[256], sw_text, sw_mix, sw_page2, sw_hires; void iie_reset(void); void iie_run(double until);
extern void (*on_byte)(u8 v, double at);            /* called as each byte is finished, with the controller's own ROM */
extern u8 (*rom_hook)(int at); extern int rom_base, ram_top; extern u8 (*card_hook)(u16 a, int w, u8 v); void step_one(void);      /* for requests.c and start.c */
extern int two_drives, drive_2, no_write; extern void (*after_write)(Track *t);
extern int knocks[2], motor, aux_rd, aux_wr, aux_size, lc_rd, lc_wr; u8 peek(u16 a); void reset_key(void); extern long rom_writes, rom_flips;
