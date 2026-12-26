#define _GNU_SOURCE
#include "oros_http_files.h"
#include "../../../src/platforms/linux/native/ol_native.h"
#include "../../../src/platforms/linux/native/ol_directory_private.h"
#include "file_probe_transport.h"

#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/openat2.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <sys/stat.h>
#include <sys/syscall.h>

static int forced_error;
static unsigned int kernel_lookups;
static unsigned int legacy_lookups;
static int64_t sequence = 1;

enum stage_point { STAGE_UNARMED, STAGE_PROBED_ROOT, STAGE_OWNS_DUPLICATE };
static pthread_mutex_t stage_gate = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t stage_changed = PTHREAD_COND_INITIALIZER;
static enum stage_point stage_reached;
static enum stage_point stage_released;
static int stage_watched;
static const uint8_t published_name[] = "published.bin";
static const uint8_t published_bytes[] = {0x00, 0xfd, 0x0a};

static void pause_stage(enum stage_point point)
{
    pthread_mutex_lock(&stage_gate);
    if (stage_watched) {
        stage_reached = point;
        pthread_cond_broadcast(&stage_changed);
        while (stage_released < point) { pthread_cond_wait(&stage_changed, &stage_gate); }
    }
    pthread_mutex_unlock(&stage_gate);
}

static void await_stage(enum stage_point point)
{
    pthread_mutex_lock(&stage_gate);
    while (stage_reached < point) { pthread_cond_wait(&stage_changed, &stage_gate); }
    pthread_mutex_unlock(&stage_gate);
}

static void release_stage(enum stage_point point)
{
    pthread_mutex_lock(&stage_gate);
    stage_released = point;
    pthread_cond_broadcast(&stage_changed);
    pthread_mutex_unlock(&stage_gate);
}

long __real_syscall(long number, ...);
int __real_openat(int directory, const char *path, int flags, ...);
int __real_fstatat(int directory, const char *name, struct stat *result, int flags);

int __wrap_fstatat(int directory, const char *name, struct stat *result, int flags)
{
    int status = __real_fstatat(directory, name, result, flags);
    int cause = errno;
    pause_stage(STAGE_PROBED_ROOT);
    errno = cause;
    return status;
}

long __wrap_syscall(long number, ...)
{
    va_list args;
    va_start(args, number);
    int root = va_arg(args, int);
    const char *path = va_arg(args, const char *);
    if (number == SYS_renameat2) {
        int destination_dir = va_arg(args, int);
        const char *destination = va_arg(args, const char *);
        unsigned int flags = va_arg(args, unsigned int);
        va_end(args);
        return __real_syscall(number, root, path, destination_dir, destination, flags);
    }
    assert(number == SYS_openat2);
    const struct open_how *how = va_arg(args, const struct open_how *);
    size_t size = va_arg(args, size_t);
    va_end(args);
    assert(size == sizeof(*how));
    assert(how->resolve == (RESOLVE_BENEATH | RESOLVE_NO_SYMLINKS));
    kernel_lookups++;
    if (forced_error != 0) {
        errno = forced_error;
        return -1;
    }
    return __real_syscall(number, root, path, how, size);
}

int __wrap_openat(int directory, const char *path, int flags, ...)
{
    if ((flags & O_CREAT) != 0) {
        va_list args;
        va_start(args, flags);
        int mode = va_arg(args, int);
        va_end(args);
        pause_stage(STAGE_OWNS_DUPLICATE);
        return __real_openat(directory, path, flags, mode);
    }
    legacy_lookups++;
    return __real_openat(directory, path, flags);
}

static void submit_and_take(void *engine, void *record, int status)
{
    assert(record != NULL && ol_request_submit(engine, record) == 0);
    assert(take_record(engine) == record);
    assert(ol_request_status(record) == status);
}

static void recycle(void *engine, void *record)
{
    ol_request_ack(engine, record);
    ol_request_free(record);
}

static void retire(void *engine, void *file)
{
    void *terminal = ol_request_new(file, OL_OP_CLOSE, 0, 0, 0);
    assert(terminal != NULL && ol_request_close_key(terminal, sequence++) == 0);
    submit_and_take(engine, terminal, 0);
    recycle(engine, terminal);
    ol_file_dispose(file);
}

static int64_t open_beneath(void *engine, void *root, void *file, const char *name, int failure)
{
    int64_t size = (int64_t)strlen(name) + 1;
    void *record = ol_request_new(file, OL_OP_OPEN_BENEATH, 64, size, sequence++);
    assert(record != NULL);
    memcpy(ol_request_buffer(record), name, (size_t)size);
    assert(ol_request_rooted_attach(record, root) == 0);
    submit_and_take(engine, record, failure);
    assert(ol_request_count(record) == 0);
    int64_t captured = ol_request_value(record);
    recycle(engine, record);
    return captured;
}

static void exact_nested_file(void *engine, void *root)
{
    static const uint8_t expected[] = {0x00, 0xfd, 0x0a};
    void *file = ol_file_prepare_rooted();
    assert(file != NULL);
    assert(open_beneath(engine, root, file, "nested/report.bin", 0) == sizeof(expected));
    uint8_t bytes[sizeof(expected)] = {0};
    int64_t received = 0;
    while (received != sizeof(bytes)) {
        void *record = ol_request_new(file, OL_OP_READ_SEQ, 0, sizeof(bytes) - received, sequence++);
        submit_and_take(engine, record, 0);
        int64_t n = ol_request_count(record);
        assert(n > 0 && n <= (int64_t)sizeof(bytes) - received);
        memcpy(bytes + received, ol_request_buffer(record), (size_t)n);
        received += n;
        recycle(engine, record);
    }
    assert(memcmp(bytes, expected, sizeof(bytes)) == 0);
    void *eof = ol_request_new(file, OL_OP_READ_SEQ, 0, sizeof(bytes), sequence++);
    submit_and_take(engine, eof, 0);
    assert(ol_request_count(eof) == 0);
    recycle(engine, eof);
    retire(engine, file);
}

static void refused(void *engine, void *root, const char *path, int errno_value, int result)
{
    void *file = ol_file_prepare_rooted();
    assert(file != NULL);
    assert(open_beneath(engine, root, file, path, errno_value) == 0);
    assert(oros_http_files_classify_errno(errno_value) == result);
    void *read = ol_request_new(file, OL_OP_READ_SEQ, 0, 1, sequence++);
    submit_and_take(engine, read, EBADF); /* Nothing was handed out. */
    assert(ol_request_count(read) == 0);
    recycle(engine, read);
    retire(engine, file);
}

static void lookup_failure(void *engine, void *root, int failure)
{
    unsigned int before = kernel_lookups;
    forced_error = failure;
    refused(engine, root, "nested/report.bin", failure, OROS_HTTP_FILES_SYSTEM_FAILURE);
    forced_error = 0;
    assert(kernel_lookups == before + 1 && legacy_lookups == 0);
}

struct stage_result {
    void *root;
    uint64_t handle;
    int64_t cause;
    int32_t status;
};

static void *stage_from_live_lease(void *argument)
{
    struct stage_result *result = argument;
    result->status = oros_http_files_upload_begin(result->root, published_name, sizeof(published_name) - 1,
        sizeof(published_bytes), &result->handle, &result->cause);
    return NULL;
}

static uint64_t stage_with_root_retirement(void *engine, void *root)
{
    struct stage_result result = { .root = root };
    int borrowed_fd = -1;
    assert(ol_directory_lease(root, &borrowed_fd) == 0);
    stage_watched = 1;
    pthread_t staging;
    assert(pthread_create(&staging, NULL, stage_from_live_lease, &result) == 0);
    await_stage(STAGE_PROBED_ROOT);
    void *close_node = ol_request_new(root, OL_OP_CLOSE, 0, 0, 0);
    assert(close_node != NULL && ol_request_close_key(close_node, sequence++) == 0);
    assert(ol_request_submit(engine, close_node) == 0);
    ol_engine_stats stats;
    assert(ol_engine_snapshot(engine, &stats) == 0);
    assert(stats.pending_control == 0 && stats.outstanding_control == 1 &&
           fcntl(borrowed_fd, F_GETFD) >= 0 && ol_directory_lease(root, NULL) == OL_STOP_CLOSED);
    release_stage(STAGE_PROBED_ROOT);
    await_stage(STAGE_OWNS_DUPLICATE);
    assert(take_record(engine) == close_node && ol_request_status(close_node) == 0);
    assert(fcntl(borrowed_fd, F_GETFD) == -1 && errno == EBADF);
    recycle(engine, close_node);
    ol_file_dispose(root);
    release_stage(STAGE_OWNS_DUPLICATE);
    assert(pthread_join(staging, NULL) == 0 && result.status == 0 && result.handle != 0 && result.cause == 0);
    puts("PASS http-files native stage lease: close deferred before duplication, retired before staging creation");
    return result.handle;
}

static void check_retained_root(void *engine, void *root, const char *original, const char *retained)
{
    assert(rename(original, retained) == 0 && mkdir(original, 0700) == 0);
    exact_nested_file(engine, root);
    uint64_t upload = stage_with_root_retirement(engine, root);
    int64_t cause = 0;
    assert(oros_http_files_upload_write(upload, published_bytes, sizeof(published_bytes), &cause) == 0);
    assert(oros_http_files_upload_prepare(upload, &cause) == 0);
    assert(oros_http_files_upload_publish(upload, &cause) == 0);
    char published[4096];
    int length = snprintf(published, sizeof(published), "%s/%s", retained, published_name);
    assert(length > 0 && (size_t)length < sizeof(published));
    int fd = open(published, O_RDONLY | O_CLOEXEC);
    uint8_t actual[sizeof(published_bytes)];
    assert(fd >= 0 && read(fd, actual, sizeof(actual)) == sizeof(actual) &&
           memcmp(actual, published_bytes, sizeof(actual)) == 0 && close(fd) == 0);
    length = snprintf(published, sizeof(published), "%s/%s", original, published_name);
    assert(length > 0 && (size_t)length < sizeof(published));
    assert(access(published, F_OK) == -1 && errno == ENOENT);
    puts("PASS http-files shared root: both acquisitions retained original identity; staged commit after close");
}

static void stop_driver(void *engine, void *wake)
{
    void *ending = ol_engine_stop(engine);
    for (int i = 0; i < 500 && ol_file_exit_outcome(ending) == 0; i++) { usleep(1000); }
    assert(ol_file_exit_outcome(ending) == 1 && ol_file_exit_cause(ending) == 0 && ol_engine_ack_exit(engine) == 0);
    for (int i = 0; i < 500 && ol_engine_exit_stage(engine) != OL_FILE_EXIT_DESTROYABLE; i++) { usleep(1000); }
    assert(ol_engine_free(engine) == 0);
    close((int)(intptr_t)wake - 1);
}

int main(int argc, char **argv)
{
    assert(argc == 3 && oros_http_files_abi_version() == 2);
    void *engine = ol_engine_new_with_file_closes(1, 2);
    assert(engine != NULL);
    void *wake = engine_wake(engine);
    assert(wake != NULL);
    void *root = ol_directory_open_status(argv[1], NULL);
    assert(root != NULL);
    exact_nested_file(engine, root);
    refused(engine, root, "alias/report.bin", ELOOP, OROS_HTTP_FILES_SYMLINK_REJECTED);
    refused(engine, root, "link.bin", ELOOP, OROS_HTTP_FILES_SYMLINK_REJECTED);
    refused(engine, root, "nested/absent.bin", ENOENT, OROS_HTTP_FILES_NOT_FOUND);
    refused(engine, root, "nested/report.bin/child", ENOTDIR, OROS_HTTP_FILES_NOT_FOUND);
    lookup_failure(engine, root, ENOSYS);
    lookup_failure(engine, root, EAGAIN);
    exact_nested_file(engine, root);
    puts("PASS http-files rooted lookup: nested exact, both symlinks refused, missing distinct, no fallback");
    check_retained_root(engine, root, argv[1], argv[2]);
    stop_driver(engine, wake);
    return 0;
}
