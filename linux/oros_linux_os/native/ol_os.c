#define _GNU_SOURCE
#include "ol_os.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <unistd.h>

_Static_assert(sizeof(ol_os_space_result) == 24 && offsetof(ol_os_space_result, free) == 8 &&
               offsetof(ol_os_space_result, available) == 16, "Unexpected OS adapter ABI");

int32_t ol_os_space(const char *path, ol_os_space_result *result)
{
    if (!path || !result) { return EINVAL; }
    struct statvfs info;
    if (statvfs(path, &info)) { return errno; }
    if (info.f_frsize == 0) { return EOVERFLOW; }
    uint64_t unit = (uint64_t)info.f_frsize;
    if (info.f_blocks > UINT64_MAX / unit || info.f_bfree > UINT64_MAX / unit ||
        info.f_bavail > UINT64_MAX / unit) {
        return EOVERFLOW;
    }
    result->total = (uint64_t)info.f_blocks * unit;
    result->free = (uint64_t)info.f_bfree * unit;
    result->available = (uint64_t)info.f_bavail * unit;
    return 0;
}

int32_t ol_os_try_lock(const char *path, int32_t mode, int32_t *fd)
{
    if (!path || !fd) { return EINVAL; }
    *fd = -1;
    if (mode != 1 && mode != 2) { return EINVAL; }
    int descriptor = open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0600);
    if (descriptor < 0) { return errno; }
    struct stat info;
    if (fstat(descriptor, &info)) {
        int error = errno;
        close(descriptor);
        return error;
    }
    if (!S_ISREG(info.st_mode)) {
        close(descriptor);
        return EINVAL;
    }
    if (flock(descriptor, (mode == 1 ? LOCK_SH : LOCK_EX) | LOCK_NB)) {
        int error = errno;
        int cleanup = close(descriptor) == 0 ? 0 : errno;
        return (error == EWOULDBLOCK || error == EAGAIN) ? cleanup : error;
    }
    *fd = descriptor;
    return 0;
}

int32_t ol_os_lock_close(int32_t fd)
{
    if (fd < 0) { return EBADF; }
    if (close(fd)) { return errno; }
    return 0;
}
