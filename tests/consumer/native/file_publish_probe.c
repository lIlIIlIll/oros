/* Qualification-only translation unit. Interpose on the real file provider,
 * never on the runtime or on the fixture's own filesystem operations. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#ifndef OL_TEST_PROBES
#error "File publication faults must not be linked into the production archive"
#endif

/* Values shared with earlyPublishChecks. Only the synchronous begin call is
 * instrumented. A managed task may migrate between arm and begin. */
enum ol_stage_fault {
    OL_STAGE_ALLOC = 1, OL_DIR_DUP, OL_DIR_STAT, OL_CREATE, OL_FIRST_STAT, OL_STAT_SWAP,
    OL_PIN, OL_PIN_SWAP, OL_FILE_ALLOC, OL_UNLINK, OL_RECOVERY, OL_NAME_LOOKUP,
    OL_RECOVERED_UNLINK, OL_ALL_CLEANUP
};

static atomic_int armed;
static _Thread_local struct {
    int fault;
    int dir, file, pin;
    int hits, recovered, checked, unlinks, closes;
    char name[128];
    struct stat created;
} trace;

static void check_stage(int ok)
{
    if (!ok) {
        fprintf(stderr, "Invalid file publish probe event: case=%d\n", trace.fault);
        abort();
    }
}

void ol_test_arm_stage(int32_t fault)
{
    check_stage(fault >= OL_STAGE_ALLOC && fault <= OL_ALL_CLEANUP);
    check_stage(atomic_exchange(&armed, fault) == 0);
}

static int reject_stage(int error)
{
    trace.hits++;
    errno = error;
    return -1;
}

static void replace_stage(void)
{
    int fd = openat(trace.dir, "replacement", O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
    check_stage(fd >= 0 && write(fd, "other", 5) == 5 && close(fd) == 0);
    check_stage(renameat(trace.dir, "replacement", trace.dir, trace.name) == 0);
}

static void *stage_alloc(size_t count, size_t bytes)
{
    int fault = trace.fault;
    if (fault == OL_STAGE_ALLOC || (trace.pin >= 0 &&
        (fault == OL_FILE_ALLOC || fault == OL_UNLINK || fault == OL_ALL_CLEANUP))) {
        reject_stage(ENOMEM);
        return NULL;
    }
    return calloc(count, bytes);
}

static int stage_dup(int fd, int cmd, int arg)
{
    if (!trace.fault) { return fcntl(fd, cmd, arg); }
    check_stage(cmd == F_DUPFD_CLOEXEC && arg == 0);
    if (trace.dir < 0) {
        if (trace.fault == OL_DIR_DUP) { return reject_stage(EMFILE); }
        trace.dir = fcntl(fd, cmd, arg);
        return trace.dir;
    }
    check_stage(fd == trace.file);
    if (trace.fault == OL_PIN_SWAP) { replace_stage(); }
    if (trace.fault == OL_PIN || trace.fault == OL_PIN_SWAP || trace.fault == OL_NAME_LOOKUP) {
        return reject_stage(EMFILE);
    }
    trace.pin = fcntl(fd, cmd, arg);
    return trace.pin;
}

static int stage_create(int dir, const char *name, int flags, mode_t mode)
{
    if (!trace.fault) { return openat(dir, name, flags, mode); }
    check_stage(dir == trace.dir && (flags & O_EXCL) && (flags & O_CREAT) && mode == 0600);
    if (trace.fault == OL_CREATE) { return reject_stage(ENOSPC); }
    size_t bytes = strlen(name) + 1;
    check_stage(bytes <= sizeof(trace.name));
    memcpy(trace.name, name, bytes);
    trace.file = openat(dir, name, flags, mode);
    check_stage(trace.file >= 0 && fstatat(dir, name, &trace.created, AT_SYMLINK_NOFOLLOW) == 0);
    return trace.file;
}

static int stage_stat(int fd, struct stat *info)
{
    if (trace.fault == OL_DIR_STAT && fd == trace.dir) { return reject_stage(EIO); }
    if (trace.fault && fd == trace.file) {
        if (trace.fault == OL_STAT_SWAP) { replace_stage(); }
        if (trace.fault == OL_FIRST_STAT || trace.fault == OL_STAT_SWAP ||
            trace.fault == OL_RECOVERY || trace.fault == OL_RECOVERED_UNLINK) {
            return reject_stage(EIO);
        }
    }
    return fstat(fd, info);
}

static int stage_lookup(int fd, const char *name, struct stat *info, int flags)
{
    if (!trace.fault) { return fstatat(fd, name, info, flags); }
    if (fd == trace.file) {
        check_stage(!name[0] && flags == AT_EMPTY_PATH);
        trace.recovered++;
        if (trace.fault == OL_RECOVERY) { errno = EOVERFLOW; return -1; }
    } else {
        check_stage(fd == trace.dir && !strcmp(trace.name, name) && flags == AT_SYMLINK_NOFOLLOW);
        trace.checked++;
        if (trace.fault == OL_NAME_LOOKUP) { errno = EIO; return -1; }
    }
    return fstatat(fd, name, info, flags);
}

static int stage_unlink(int dir, const char *name, int flags)
{
    if (trace.fault) {
        check_stage(dir == trace.dir && !strcmp(name, trace.name) && trace.checked == 1);
        trace.unlinks++;
        if (trace.fault == OL_UNLINK || trace.fault == OL_RECOVERED_UNLINK || trace.fault == OL_ALL_CLEANUP) {
            errno = EACCES;
            return -1;
        }
    }
    return unlinkat(dir, name, flags);
}

extern int ol_probe_close(int fd);

static int stage_close(int fd)
{
    if (!trace.fault) { return ol_probe_close(fd); }
    int error = fd == trace.pin ? EIO : fd == trace.file ? ENOSPC : EDQUOT;
    check_stage(fd == trace.pin || fd == trace.file || fd == trace.dir);
    check_stage(close(fd) == 0);
    trace.closes++;
    if (trace.fault == OL_ALL_CLEANUP) { errno = error; return -1; }
    return 0;
}

#define calloc stage_alloc
#define fcntl stage_dup
#define openat stage_create
#define fstat stage_stat
#define fstatat stage_lookup
#define unlinkat stage_unlink
#define close stage_close
#define ol_file_stage_begin_v2 ol_test_real_stage_begin
#define ol_file_stage_abort ol_test_real_stage_abort
#include "../../../src/platforms/linux/native/ol_native.c"
#undef ol_file_stage_abort
#undef ol_file_stage_begin_v2
#undef close
#undef unlinkat
#undef fstatat
#undef fstat
#undef openat
#undef fcntl
#undef calloc

_Static_assert(sizeof(struct ol_stage_result) == 2 * sizeof(void *) + 4 * sizeof(int32_t),
    "unexpected file stage result layout");

/* The consumer checks deltas around serialized, throwing callbacks. */
static atomic_int abort_count;

int32_t ol_file_stage_abort(void *handle)
{
    atomic_fetch_add(&abort_count, 1);
    return ol_test_real_stage_abort(handle);
}

int32_t ol_test_stage_aborts(void)
{
    return atomic_load(&abort_count);
}

static void check_stage_name(int dir, int fault)
{
    int swapped = fault == OL_STAT_SWAP || fault == OL_PIN_SWAP;
    int recovery = fault == OL_FIRST_STAT || fault == OL_STAT_SWAP ||
        fault == OL_RECOVERY || fault == OL_RECOVERED_UNLINK;
    check_stage(trace.recovered == recovery);
    check_stage(trace.checked == (fault != OL_RECOVERY));
    check_stage(trace.unlinks == (!swapped && fault != OL_RECOVERY && fault != OL_NAME_LOOKUP));
    struct stat current;
    if (fstatat(dir, trace.name, &current, AT_SYMLINK_NOFOLLOW)) {
        check_stage(errno == ENOENT && (fault == OL_FIRST_STAT || fault == OL_PIN || fault == OL_FILE_ALLOC));
        return;
    }
    int same = trace.created.st_dev == current.st_dev && trace.created.st_ino == current.st_ino;
    check_stage(same == !swapped && current.st_size == (swapped ? 5 : 0));
}

int32_t ol_file_stage_begin_v2(void *lease, const uint8_t *name, int64_t size, struct ol_stage_result *out)
{
    int fault = atomic_exchange(&armed, 0);
    if (!fault) { return ol_test_real_stage_begin(lease, name, size, out); }
    struct ol_directory_file *root = lease;
    /* The fixture serializes calls and does not close the root until after retry. */
    trace.fault = fault;
    trace.dir = trace.file = trace.pin = -1;
    trace.hits = trace.recovered = trace.checked = trace.unlinks = trace.closes = 0;
    check_stage(root->leases == 1);
    int rc = ol_test_real_stage_begin(lease, name, size, out);
    check_stage(rc < 0 && !out->stage && !out->file && trace.hits == 1 && !root->leases);
    /* Count actual closes, not descriptor numbers which may already be reused. */
    check_stage(trace.closes == (trace.dir >= 0) + (trace.file >= 0) + (trace.pin >= 0));
    check_stage((trace.file >= 0) == (fault >= OL_FIRST_STAT));
    if (trace.file >= 0) { check_stage_name(root->file.fd, fault); }
    trace.fault = 0;
    return rc;
}
