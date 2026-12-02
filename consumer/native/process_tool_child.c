#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#ifndef STAGE
#error Compile this fixture once for each stage (STAGE=0 and STAGE=1).
#endif

static int send_bytes(int fd, const void *bytes, size_t size) {
    const char *next = bytes;
    while (size != 0) {
        ssize_t n = write(fd, next, size);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return -1;
        next += n;
        size -= (size_t)n;
    }
    return 0;
}

static ssize_t receive(int fd, void *bytes, size_t size) {
    ssize_t n;
    do { n = read(fd, bytes, size); } while (n < 0 && errno == EINTR);
    return n;
}

static int record(const char *path) {
    return open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
}

/* The lengths and bytes of the real exec argv are recovered via NUL framing. */
static int record_start(int argc, char **argv) {
    int fd = record(STAGE == 0 ? "stage0.argv" : "stage1.argv");
    if (fd < 0) return -1;
    for (int i = 0; i < argc; i++) {
        if (send_bytes(fd, argv[i], strlen(argv[i]) + 1) != 0) return -1;
    }
    if (close(fd) != 0) return -1;
    fd = record(STAGE == 0 ? "stage0.pid" : "stage1.pid");
    if (fd < 0 || dprintf(fd, "%ld\n", (long)getpid()) < 0) return -1;
    return close(fd);
}

static int copy_input(void) {
    int fd = record(STAGE == 0 ? "stage0.stdin" : "stage1.stdin");
    if (fd < 0) return -1;
    char bytes[4096];
    for (;;) {
        ssize_t n = receive(STDIN_FILENO, bytes, sizeof(bytes));
        if (n < 0) return -1;
        if (n == 0) return close(fd);
        if (send_bytes(fd, bytes, (size_t)n) || send_bytes(STDOUT_FILENO, bytes, (size_t)n)) return -1;
    }
}

static int consume_prefix(void) {
    char bytes[8192];
    size_t offset = 0;
    while (offset < sizeof(bytes)) {
        ssize_t n = receive(STDIN_FILENO, bytes + offset, sizeof(bytes) - offset);
        if (n <= 0) return -1;
        offset += (size_t)n;
    }
    int fd = record("stage0.stdin");
    if (fd < 0 || send_bytes(fd, bytes, sizeof(bytes))) return -1;
    return close(fd);
}

/* Larger than a typical pipe: returning the whole count requires a drain past
 * the tiny retained prefixes. Stage 1 writes its stderr only after stage 0's
 * stdout EOF, so the two writers' stderr ordering here is real and defined. */
static int flood(int fd, char byte) {
    char block[4096];
    memset(block, byte, sizeof(block));
    for (int i = 0; i < 32; i++) {
        if (send_bytes(fd, block, sizeof(block))) return -1;
    }
    return 0;
}

/* Together the stages identify stdin, stdout and the shared stderr pipe. */
static int record_pipes(void) {
    int report = record(STAGE == 0 ? "stage0.pipes" : "stage1.pipes");
    if (report < 0) return -1;
    int fds[] = {STAGE == 0 ? STDIN_FILENO : STDOUT_FILENO, STDERR_FILENO};
    for (size_t i = 0; i < sizeof(fds) / sizeof(*fds); i++) {
        struct stat st;
        if (fstat(fds[i], &st) || !S_ISFIFO(st.st_mode) ||
            dprintf(report, "%ju %ju\n", (uintmax_t)st.st_dev, (uintmax_t)st.st_ino) < 0) return -1;
    }
    return close(report);
}

static int after_release(void) {
    int fd = open("child-ready", O_WRONLY | O_CLOEXEC);
    if (fd < 0 || send_bytes(fd, "R", 1) || close(fd)) return -1;
    fd = open("child-gate", O_RDONLY | O_CLOEXEC);
    if (fd < 0) return -1;
    unsigned char marker[32];
    ssize_t n = receive(fd, marker, sizeof(marker));
    if (n <= 0 || close(fd)) return -1;
    fd = record("after-release");
    if (fd < 0 || send_bytes(fd, marker, (size_t)n) || close(fd)) return -1;
    return send_bytes(STDOUT_FILENO, marker, (size_t)n);
}

int main(int argc, char **argv) {
    char mode[32];
    int fd = open("mode", O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 100;
    ssize_t n = receive(fd, mode, sizeof(mode) - 1);
    if (n <= 0 || close(fd)) return 101;
    mode[n] = '\0';
    if (strcmp(mode, "launch") != 0 && record_pipes()) return 112;
    /* Consume two normal capture chunks before closing: a hardcoded first
     * chunk count then cannot pass, and plenty of unread input forces EPIPE. */
    int capacity = 0;
    if (STAGE == 0 && strcmp(mode, "io-failure") == 0) {
        capacity = fcntl(STDIN_FILENO, F_GETPIPE_SZ);
        if (capacity <= 0 || consume_prefix() || close(STDIN_FILENO)) return 102;
    }
    if (record_start(argc, argv)) return 103;
    if (STAGE == 1) {
        if (send_bytes(STDOUT_FILENO, "relay:", 6) || copy_input() ||
            send_bytes(STDERR_FILENO, "relay-err", 9)) return 104;
        return 0;
    }
    if (strcmp(mode, "launch") == 0) return 43;
    if (send_bytes(STDERR_FILENO, "first-err:", 10)) return 105;
    if (capacity > 0) {
        fd = record("stdin-capacity");
        if (fd < 0 || dprintf(fd, "%d\n", capacity) < 0 || close(fd) ||
            send_bytes(STDOUT_FILENO, "io-tail", 7) || flood(STDERR_FILENO, 'E')) return 106;
        return 37;
    }
    if (copy_input()) return 107;
    if (strcmp(mode, "cancel") == 0) return after_release() == 0 ? 23 : 108;
    if (strcmp(mode, "overflow") == 0 || strcmp(mode, "nonzero") == 0 || strcmp(mode, "signal") == 0) {
        if (flood(STDOUT_FILENO, 'O') || flood(STDERR_FILENO, 'E')) return 109;
    }
    if (strcmp(mode, "nonzero") == 0) return 37;
    if (strcmp(mode, "signal") == 0) {
        sigset_t unblocked;
        if (sigemptyset(&unblocked) || sigaddset(&unblocked, SIGTERM) ||
            sigprocmask(SIG_UNBLOCK, &unblocked, NULL) ||
            signal(SIGTERM, SIG_DFL) == SIG_ERR || raise(SIGTERM)) return 110;
        return 111;
    }
    return 0;
}
