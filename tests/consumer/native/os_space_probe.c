/* Test-only link interposition. Exercise the real adapter, not a second conversion. */
#include "ol_os.h"
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/statvfs.h>

static struct statvfs fixture;

int __wrap_statvfs(const char *path, struct statvfs *result)
{
    (void)path;
    *result = fixture;
    return 0;
}

static int rejects_without_publishing(void)
{
    ol_os_space_result snapshot = {1, 2, 3};
    return ol_os_space(".", &snapshot) == EOVERFLOW && snapshot.total == 1 &&
           snapshot.free == 2 && snapshot.available == 3;
}

int main(void)
{
    if (!rejects_without_publishing()) { return 1; }
    fixture.f_frsize = 2;
    fixture.f_blocks = UINT64_MAX / 2;
    fixture.f_bfree = 9;
    fixture.f_bavail = 7;
    ol_os_space_result snapshot;
    if (ol_os_space(".", &snapshot) || snapshot.total != UINT64_MAX - 1 ||
        snapshot.free != 18 || snapshot.available != 14) { return 2; }
    fsblkcnt_t *fields[] = {&fixture.f_blocks, &fixture.f_bfree, &fixture.f_bavail};
    for (size_t i = 0; i < sizeof(fields) / sizeof(fields[0]); ++i) {
        fsblkcnt_t saved = *fields[i];
        *fields[i] = UINT64_MAX / 2 + 1;
        if (!rejects_without_publishing()) { return 3; }
        *fields[i] = saved;
    }
    puts("PASS os-space exact=1 overflow=3 zero-unit=1");
    return 0;
}
