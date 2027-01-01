/* A GEOS program of records: the main one, one longer than a disk sector and,
** after a gap, one of a few bytes. */

#include <geos.h>

#pragma rodata-name(push, "OVERLAY1")
static const char table[600] = {1, 2, 3};
#pragma rodata-name(pop)

#pragma code-name(push, "OVERLAY3")
void last(void)
{
    EnterDeskTop();
}
#pragma code-name(pop)

void main(void)
{
    DlgBoxOk((char*)table, "");
    last();
}
