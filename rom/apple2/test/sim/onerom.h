#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef uint8_t u8; typedef uint16_t u16;
typedef struct {
    int size, flash_n, booted, booted_known, served, ram_slots, deaf, absent, no_pipes; u8 version[3]; const u8 *flash[32];      /* 0 for a slot of another kind */
    int (*fault)(int g, int c, const u8 *a);        /* before each command: 1 for one that isn't received, 2 to fail it */
    void (*damage)(u8 *image, int flash);           /* after LOAD_SLOT */
    void (*sent)(u8 b);
    long commands, resets, sessions, loads, peeks, unknown, discarded, odd;
} OneRom;
extern OneRom rom;
void rom_start(void); u8 rom_read(int at); void rom_receive(const u8 *p, int n); int rom_waiting(void); int rom_in_session(void); const u8 *rom_image(void); void rom_reset_session(void);
