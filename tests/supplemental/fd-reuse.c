#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <link.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

/* Offsets of the libc close returns in ol_probe_close, as they appeared in the
   Daily PIE this source was reviewed against. They are only the fallback: the
   driver measures the landmarks from the ELF actually under test
   (fd-reuse-landmarks.py) and passes them in OROS_FD_NORMAL_RETURN and
   OROS_FD_FAULT_RETURN, so another build's layout is never assumed. */
enum { NORMAL_RETURN = 0x689ab8, INJECTED_RETURN = 0x689b2f };
enum { MAX_RELEASES = 16 };
static uintptr_t pie_base;
static uintptr_t normal_return = NORMAL_RETURN, injected_return = INJECTED_RETURN;
static int pinned, expect_eio, inject_extra_close, expected, count, physical, errors;
static int (*real_close)(int);
static struct stat targets[2];
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
struct record {
    int fd;
    int installed;
    int duplicate;
    struct stat sentinel;
    char contents[48];
};
static struct record records[MAX_RELEASES];

static int same_file(const struct stat *a, const struct stat *b)
{
    return a->st_dev == b->st_dev && a->st_ino == b->st_ino;
}

static int raw_close(int fd)
{
    return (int)syscall(SYS_close, fd);
}

static int find_pie(struct dl_phdr_info *info, size_t size, void *data)
{
    (void)size;
    (void)data;
    if (info->dlpi_name[0] != '\0') { return 0; }
    pie_base = info->dlpi_addr;
    return 1;
}

__attribute__((constructor)) static void start(void)
{
    const char *a = getenv("OROS_FD_A"), *b = getenv("OROS_FD_B");
    const char *mode = getenv("OROS_FD_SCENARIO");
    if (!a || !b || !mode || stat(a, &targets[0]) || stat(b, &targets[1]) ||
        !S_ISREG(targets[0].st_mode) || !S_ISREG(targets[1].st_mode) ||
        same_file(&targets[0], &targets[1]) || dl_iterate_phdr(find_pie, NULL) != 1 || !pie_base) {
        static const char message[] = "FAIL fd-reuse setup\n";
        (void)write(STDERR_FILENO, message, sizeof(message) - 1);
        _exit(85);
    }
    if (!strcmp(mode, "p1-close-eio")) { expected = 3; expect_eio = 1; }
    else if (!strcmp(mode, "m33")) { expected = 8; }
    else if (!strcmp(mode, "shutdown-final")) { expected = 5; }
    else { _exit(85); }
    inject_extra_close = getenv("OROS_FD_EXTRA_CLOSE") != NULL;
    const char *normal = getenv("OROS_FD_NORMAL_RETURN"), *injected = getenv("OROS_FD_FAULT_RETURN");
    char *end = NULL;
    if (normal && *normal) {
        normal_return = (uintptr_t)strtoul(normal, &end, 16);
        if (!end || *end || !normal_return) { _exit(85); }
    }
    if (injected && *injected) {
        injected_return = (uintptr_t)strtoul(injected, &end, 16);
        if (!end || *end || !injected_return) { _exit(85); }
    }
    if (normal_return == injected_return) { _exit(85); }
    real_close = (int (*)(int))dlsym(RTLD_NEXT, "close");
    if (!real_close) { _exit(85); }
    pinned = 1;
}

int close(int fd)
{
    int incoming = errno;
    if (!pinned) { return raw_close(fd); }
    uintptr_t return_pc = (uintptr_t)__builtin_extract_return_addr(__builtin_return_address(0));
    int faulted = return_pc == pie_base + injected_return;
    pthread_mutex_lock(&lock);
    for (int i = 0; i < count; ++i) {
        if (records[i].installed && records[i].fd == fd) {
            ++records[i].duplicate;
        }
    }
    struct stat before;
    if ((!faulted && return_pc != pie_base + normal_return) || fstat(fd, &before) ||
        (!same_file(&before, &targets[0]) && !same_file(&before, &targets[1]))) {
        pthread_mutex_unlock(&lock);
        errno = incoming;
        return real_close(fd);
    }
    if (count == MAX_RELEASES) { _exit(85); }
    struct record *r = &records[count];
    r->fd = fd;
    int text = snprintf(r->contents, sizeof(r->contents), "independent close sentinel %d", count + 1);
    int seed = memfd_create("oros-close-independent", MFD_CLOEXEC);
    int created = seed >= 0 && text > 0 && (size_t)text < sizeof(r->contents) &&
        pwrite(seed, r->contents, (size_t)text, 0) == text && !fstat(seed, &r->sentinel) &&
        !same_file(&r->sentinel, &before);
    int result = real_close(fd);
    int close_errno = errno;
    int reuse = -1;
    if (result == 0 && created && fcntl(fd, F_GETFD) == -1 && errno == EBADF) {
        /* Never overwrite an fd allocated concurrently by the runtime. */
        reuse = fcntl(seed, F_DUPFD_CLOEXEC, fd);
    }
    r->installed = reuse == fd;
    if (reuse >= 0 && !r->installed) { raw_close(reuse); }
    if (seed >= 0) { raw_close(seed); }
    ++count;
    physical += result == 0;
    if (!r->installed || result != 0 || expect_eio != faulted) { ++errors; }
    dprintf(STDERR_FILENO, "[fd-reuse] release=%d syscall=%s same-number=%s source=%s p1-fault-branch=%d\n", count,
        result == 0 ? "ok" : "failed", r->installed ? "yes" : "no",
        same_file(&before, &targets[0]) ? "a" : "b", faulted);
    if (inject_extra_close && count == 1 && r->installed) {
        /* Model a second real close without incrementing the observer's duplicate counter. */
        if (raw_close(fd) != 0) { _exit(85); }
        dprintf(STDERR_FILENO, "[fd-reuse] negative-control closed original sentinel=1\n");
    }
    pthread_mutex_unlock(&lock);
    errno = result == 0 ? incoming : close_errno;
    return result;
}

__attribute__((destructor)) static void finish(void)
{
    if (!pinned) { return; }
    pthread_mutex_lock(&lock);
    for (int i = 0; i < count; ++i) {
        struct record *r = &records[i];
        struct stat after;
        char buf[sizeof(r->contents)];
        size_t n = strlen(r->contents);
        int inode_ok = r->installed && !fstat(r->fd, &after) && same_file(&after, &r->sentinel);
        int data_ok = inode_ok && pread(r->fd, buf, sizeof(buf), 0) == (ssize_t)n && !memcmp(buf, r->contents, n);
        dprintf(STDERR_FILENO, "[fd-reuse] final=%d original-sentinel-inode=%d original-sentinel-data=%d repeated-close=%d\n",
            i + 1, inode_ok, data_ok, r->duplicate);
        if (!inode_ok || !data_ok || r->duplicate) { ++errors; }
        if (inode_ok) { raw_close(r->fd); }
    }
    dprintf(STDERR_FILENO, "[fd-reuse] landmark normal=+0x%lx fault=+0x%lx\n",
        (unsigned long)normal_return, (unsigned long)injected_return);
    dprintf(STDERR_FILENO, "%s fd-reuse expected=%d physical=%d failures=%d\n",
        (count == expected && physical == expected && !errors) ? "PASS" : "FAIL", expected, physical, errors);
    pthread_mutex_unlock(&lock);
}
