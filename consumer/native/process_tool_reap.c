/* Qualification only. Report the actual libc calls of the packaged binary,
 * not a probe-built provider. A gate delays the original waitpid before it
 * consumes a status; no wait is duplicated, replaced or stolen. One small
 * write per frame gives a common event order with the app's stdout, even
 * between writes of a single app line. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <inttypes.h>
#include <limits.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <unistd.h>

static ssize_t (*real_write)(int, const void *, size_t);
static pid_t (*real_waitpid)(pid_t, int *, int);
static int (*real_spawn)(pid_t *, const char *, const posix_spawn_file_actions_t *,
                         const posix_spawnattr_t *, char *const[], char *const[]);
static int gate = -1;
static int count_pipe_writes;

__attribute__((constructor)) static void setup(void) {
    real_waitpid = (pid_t (*)(pid_t, int *, int))dlsym(RTLD_NEXT, "waitpid");
    real_write = (ssize_t (*)(int, const void *, size_t))dlsym(RTLD_NEXT, "write");
    real_spawn = (int (*)(pid_t *, const char *, const posix_spawn_file_actions_t *,
                        const posix_spawnattr_t *, char *const[], char *const[]))dlsym(RTLD_NEXT, "posix_spawn");
    if (real_waitpid == NULL || real_spawn == NULL || real_write == NULL) _exit(125);
    const char *mode = getenv("PROCESS_TOOL_COUNT_PIPE_WRITES");
    count_pipe_writes = mode != NULL && strcmp(mode, "1") == 0;
    const char *text = getenv("PROCESS_TOOL_REAP_GATE_FD");
    if (text != NULL) {
        char *end;
        errno = 0;
        long fd = strtol(text, &end, 10);
        if (errno || *end != '\0' || fd < 3 || fd > INT_MAX) _exit(125);
        gate = (int)fd;
    }
}

static void frame(const char *line, int length, size_t capacity) {
    if (length <= 0 || (size_t)length >= capacity) _exit(125);
    ssize_t n;
    do { n = real_write(STDOUT_FILENO, line, (size_t)length); } while (n < 0 && errno == EINTR);
    if (n != length) _exit(125);
}

static void event(const char *name, pid_t pid, int detail) {
    int saved = errno;
    char line[128];
    int length = snprintf(line, sizeof(line), "\036qual %s caller=%ld pid=%ld detail=%d\037",
                          name, (long)getpid(), (long)pid, detail);
    frame(line, length, sizeof(line));
    errno = saved;
}

int posix_spawn(pid_t *restrict pid, const char *restrict path,
                const posix_spawn_file_actions_t *actions, const posix_spawnattr_t *restrict attrs,
                char *const argv[restrict], char *const env[restrict]) {
    int rc = real_spawn(pid, path, actions, attrs, argv, env);
    event("spawn", rc == 0 ? *pid : 0, rc);
    return rc;
}

/* Observe the owned descriptor before the original write, and keep only its
 * actual positive kernel return or the actual EPIPE (encoded as -1). */
ssize_t write(int fd, const void *bytes, size_t size) {
    if (real_write == NULL) return syscall(SYS_write, fd, bytes, size);
    if (!count_pipe_writes || fd <= STDERR_FILENO) return real_write(fd, bytes, size);
    int saved = errno;
    struct stat st;
    int pipe = fstat(fd, &st) == 0 && S_ISFIFO(st.st_mode);
    errno = saved;
    ssize_t n = real_write(fd, bytes, size);
    if (pipe && (n > 0 || (n == -1 && errno == EPIPE))) {
        saved = errno;
        char line[192];
        int length = snprintf(line, sizeof(line), "\036qual write caller=%ld dev=%ju ino=%ju count=%zd\037",
                              (long)getpid(), (uintmax_t)st.st_dev, (uintmax_t)st.st_ino, n);
        frame(line, length, sizeof(line));
        errno = saved;
    }
    return n;
}

static void await_permit(char expected) {
    int saved = errno;
    char byte;
    ssize_t n;
    do { n = read(gate, &byte, 1); } while (n < 0 && errno == EINTR);
    if (n != 1 || byte != expected) _exit(125);
    errno = saved;
}

/* Leave the app PID alive after shutdown for an independent fd inspection.
 * This marks runtime exit, not the status collected by the driver. */
__attribute__((destructor)) static void hold_exit(void) {
    if (gate < 0) return;
    event("exit-hold", getpid(), 0);
    await_permit('Q');
}

pid_t waitpid(pid_t pid, int *status, int options) {
    if (pid <= 0 || options != 0) return real_waitpid(pid, status, options);
    if (gate >= 0) {
        event("hold", pid, 0);
        await_permit('R');
    }
    int discarded;
    int *actual = status == NULL ? &discarded : status;
    pid_t rc = real_waitpid(pid, actual, options);
    if (rc == pid) event("waitpid", pid, *actual);
    return rc;
}
