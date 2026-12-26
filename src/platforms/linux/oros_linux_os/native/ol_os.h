#ifndef OROS_OS_NATIVE_H
#define OROS_OS_NATIVE_H

#include <stdint.h>

typedef struct {
    uint64_t total;
    uint64_t free;
    uint64_t available;
} ol_os_space_result;

/* All functions are synchronous libc calls. Return 0 on success or a positive
 * errno value. A successful open writes an owned descriptor; the caller closes
 * it exactly once. Contention returns 0 with *fd set to -1. */
int32_t ol_os_space(const char *path, ol_os_space_result *result);
int32_t ol_os_try_lock(const char *path, int32_t mode, int32_t *fd);
int32_t ol_os_lock_close(int32_t fd);

#endif
