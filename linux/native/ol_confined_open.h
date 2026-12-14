#ifndef OROS_LINUX_OL_CONFINED_OPEN_H
#define OROS_LINUX_OL_CONFINED_OPEN_H

#include <errno.h>
#include <fcntl.h>
#include <sys/syscall.h>
#include <unistd.h>

#if defined(SYS_openat2)
#include <linux/openat2.h>
#endif

#define OL_ROOTED_PATH_BYTES 4096

/* `end` excludes the caller's final NUL; embedded NUL is invalid. */
static inline int ol_confined_name_valid(const char *name, size_t end, int single_component)
{
    size_t cursor = 0;
    while (cursor < end) {
        size_t start = cursor;
        while (cursor < end && name[cursor] != '/') {
            unsigned char byte = (unsigned char)name[cursor++];
            if (byte < 0x20 || byte == 0x7f || byte == '\\') { return 0; }
        }
        size_t size = cursor - start;
        if (size == 0 || (name[start] == '.' && (size == 1 || (size == 2 && name[start + 1] == '.')))) {
            return 0;
        }
        if (cursor == end) { return 1; }
        if (single_component) { return 0; }
        cursor++;
    }
    return 0;
}

/* One lookup; the caller owns permission to retry and the live directory lease. */
static inline int ol_confined_open_once(int root, const char *name)
{
#if defined(SYS_openat2)
    const struct open_how how = {
        .flags = O_RDONLY | O_CLOEXEC | O_NONBLOCK,
        .resolve = RESOLVE_BENEATH | RESOLVE_NO_SYMLINKS
    };
    return (int)syscall(SYS_openat2, root, name, &how, sizeof(how));
#else
    (void)root;
    (void)name;
    errno = ENOSYS;
    return -1;
#endif
}

#endif
