#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/ioctl.h>
#include <unistd.h>

extern char **environ;
static int write_all(int fd, const char *bytes, size_t n) {
    while (n != 0) {
        ssize_t count = write(fd, bytes, n);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) return -1;
        bytes += count;
        n -= (size_t)count;
    }
    return 0;
}

/* Lengths preserve empty strings and literal UTF-8 without shell quoting. */
static int write_frame(const char *value) {
    const size_t length = strlen(value);
    if (length > UINT8_MAX) return -1;
    const unsigned char prefix = (unsigned char)length;
    return write_all(1, (const char *)&prefix, 1) || write_all(1, value, length);
}

static int frame_arguments(int argc, char **argv) {
    for (int i = 0; i < argc; ++i) if (write_frame(argv[i])) return 101;
    unsigned char count = 0;
    while (environ[count] != NULL) {
        if (count == UINT8_MAX) return 102;
        ++count;
    }
    if (write_all(1, (const char *)&count, 1)) return 103;
    if (count == 0) return 127;
    const char *empty = getenv("EMPTY_ENTRY");
    const char *text = getenv("LITERAL_ENTRY");
    if (count != 2 || empty == NULL || text == NULL || write_frame(empty) || write_frame(text)) return 104;
    return 127;
}

static ssize_t read_some(int fd, void *bytes, size_t n) {
    ssize_t count;
    do { count = read(fd, bytes, n); } while (count < 0 && errno == EINTR);
    return count;
}

static int await_release(const char *path) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return -1;
    int result;
    do { result = flock(fd, LOCK_EX); } while (result < 0 && errno == EINTR);
    close(fd);
    return result;
}

static int flood(const char *gate) {
    enum { Total = 131072 };
    if (await_release(gate) != 0) return 61;
    for (int fd = 0; fd < 3; ++fd) {
        int capacity = fcntl(fd, F_GETPIPE_SZ);
        int flags = fcntl(fd, F_GETFL);
        if (capacity < 1 || capacity >= Total || flags < 0 || (flags & O_NONBLOCK)) return 62 + fd;
    }
    char output[4096], errors[4096];
    memset(output, 'O', sizeof(output));
    memset(errors, 'E', sizeof(errors));
    for (size_t i = 0; i < Total / sizeof(output); ++i) {
        if (write_all(STDOUT_FILENO, output, sizeof(output)) || write_all(STDERR_FILENO, errors, sizeof(errors))) {
            return 65;
        }
    }
    uint64_t total = 0;
    for (;;) {
        ssize_t n = read_some(STDIN_FILENO, output, sizeof(output));
        if (n < 0) return 66;
        if (n == 0) break;
        for (ssize_t i = 0; i < n; ++i) {
            if (output[i] != 'I') return 67;
        }
        total += (uint64_t)n;
    }
    return total == Total ? 34 : 68;
}

static int relay(void) {
    char bytes[4096];
    for (;;) {
        ssize_t n = read_some(STDIN_FILENO, bytes, sizeof(bytes));
        if (n < 0 || (n > 0 && write_all(STDOUT_FILENO, bytes, (size_t)n) != 0)) return 71;
        if (n == 0) return 0;
    }
}

static int late_eof(void) {
    if (write_all(STDOUT_FILENO, "pre", 3) != 0) return 74;
    pid_t pid = fork();
    if (pid < 0) return 75;
    if (pid != 0) return 17;
    char byte;
    if (read_some(STDIN_FILENO, &byte, 1) != 1 || byte != '!') _exit(76);
    _exit(write_all(STDOUT_FILENO, "post", 4) == 0 ? 0 : 77);
}

/* No pump is active before the parent's commit hook sees the FIFO byte.
 * Both EAGAINs therefore refer to full, independent kernel pipes. */
static int single_capacity(const char *fifo) {
    enum { Capacity = 4096, Input = 2 * Capacity + 1 };
    char data[Capacity];
    for (int fd = 0; fd < 3; ++fd) {
        if (fcntl(fd, F_SETPIPE_SZ, Capacity) != Capacity) return 101;
        if (fd == 0) continue;
        const int flags = fcntl(fd, F_GETFL);
        if (flags < 0 || (flags & O_NONBLOCK) || fcntl(fd, F_SETFL, flags | O_NONBLOCK)) return 102;
        memset(data, fd == 1 ? 'O' : 'E', sizeof(data));
        if (write_all(fd, data, sizeof(data))) return 103;
        ssize_t n;
        do { n = write(fd, "!", 1); } while (n < 0 && errno == EINTR);
        if (n != -1 || errno != EAGAIN || fcntl(fd, F_SETFL, flags)) return 104;
    }
    int signal_fd = open(fifo, O_WRONLY | O_CLOEXEC);
    if (signal_fd < 0 || write_all(signal_fd, "F", 1) || close(signal_fd)) return 105;
    struct pollfd input = { .fd = 0, .events = POLLIN };
    int ready, queued = 0;
    do { ready = poll(&input, 1, -1); } while (ready < 0 && errno == EINTR);
    if (ready != 1 || ioctl(0, FIONREAD, &queued) || queued != Capacity) return 106;
    if (write_all(1, "!", 1) || write_all(2, "?", 1)) return 107;
    int received = 0;
    for (;;) {
        ssize_t n = read_some(0, data, sizeof(data));
        if (n < 0 || n > Input - received) return 108;
        if (n == 0) break;
        for (ssize_t i = 0; i < n; ++i) { if (data[i] != 'I') return 109; }
        received += (int)n;
    }
    return received == Input ? 34 : 110;
}

static int fill_first(const char *gate) {
    const int flags = fcntl(STDOUT_FILENO, F_GETFL);
    const int capacity = fcntl(STDOUT_FILENO, F_GETPIPE_SZ);
    if (flags < 0 || capacity <= 0 || (flags & O_NONBLOCK) ||
        fcntl(STDOUT_FILENO, F_SETFL, flags | O_NONBLOCK) < 0) return 90;
    char bytes[4096];
    memset(bytes, 'Q', sizeof(bytes));
    int filled = 0;
    for (;;) {
        const ssize_t n = write(STDOUT_FILENO, bytes, sizeof(bytes));
        if (n > 0) { filled += (int)n; continue; }
        if (n < 0 && errno == EINTR) continue;
        if (n != -1 || errno != EAGAIN || filled != capacity) return 91;
        break;
    }
    const int control = open(gate, O_WRONLY | O_CLOEXEC);
    if (control < 0) return 92;
    const int record[2] = { filled, capacity };
    const int sent = write_all(control, (const char *)record, sizeof(record));
    close(control);
    if (sent != 0 || fcntl(STDOUT_FILENO, F_SETFL, flags) < 0 ||
        write_all(STDOUT_FILENO, "Z", 1) != 0) return 93;
    return 0;
}

/* Order stderr writes using bytes on real inter-stage data pipes, not timers. */
static int merged_stage(const char *stage, const char *barrier) {
    char token;
    if (!strcmp(stage, "first")) {
        return write_all(2, "A", 1) || write_all(1, "a", 1) ? 105 : 31;
    }
    if (read_some(0, &token, 1) != 1) return 106;
    if (!strcmp(stage, "middle") && token == 'a') {
        char data[4096];
        const int capacity = fcntl(2, F_GETPIPE_SZ);
        int flags = fcntl(2, F_GETFL);
        if (capacity <= 0 || capacity >= 131072 || flags < 0 || fcntl(2, F_SETFL, flags | O_NONBLOCK)) return 108;
        memset(data, 'M', sizeof(data));
        int written = 0;
        for (;;) {
            /* The upstream 'A' occupies the first byte of the first page. */
            size_t n = written == 0 ? sizeof(data) - 1 : sizeof(data);
            ssize_t count = write(2, data, n);
            if (count > 0) { written += (int)count; continue; }
            if (count < 0 && errno == EINTR) continue;
            if (count != -1 || errno != EAGAIN || written + 1 != capacity) return 113;
            break;
        }
        int notify = open(barrier, O_WRONLY | O_CLOEXEC);
        if (notify < 0 || write_all(notify, "F", 1) || close(notify) || fcntl(2, F_SETFL, flags)) return 114;
        while (written < 131072) {
            size_t n = (size_t)(131072 - written);
            if (n > sizeof(data)) n = sizeof(data);
            if (write_all(2, data, n)) return 115;
            written += (int)n;
        }
        return write_all(1, "b", 1) ? 109 : 42;
    }
    return !strcmp(stage, "last") && token == 'b' && !write_all(2, "Z", 1) && !write_all(1, "ok", 2) ? 0 : 110;
}

/* Finishing these writes requires the parent reader to have consumed at
 * least "pre": the kernel cannot hold capacity+3 bytes. The grandchild owns
 * stdout alone, so stopping that read cannot depend on descendant EOF. */
static int held_stdout(const char *gate) {
    int capacity = fcntl(STDOUT_FILENO, F_GETPIPE_SZ);
    if (capacity <= 0 || write_all(STDOUT_FILENO, "pre", 3)) return 120;
    char fill[4096];
    memset(fill, 'M', sizeof(fill));
    while (capacity > 0) {
        size_t n = (size_t)capacity < sizeof(fill) ? (size_t)capacity : sizeof(fill);
        if (write_all(STDOUT_FILENO, fill, n)) return 121;
        capacity -= (int)n;
    }
    pid_t holder = fork();
    if (holder < 0) return 122;
    if (holder == 0) {
        close(STDIN_FILENO);
        close(STDERR_FILENO);
        _exit(await_release(gate) == 0 ? 0 : 123);
    }
    return 17;
}

/* POLLERR on this writing end means all original readers have closed. */
static int wait_for_reader_close(void) {
    struct pollfd end = { .fd = STDOUT_FILENO };
    int ready;
    do { ready = poll(&end, 1, -1); } while (ready < 0 && errno == EINTR);
    return ready == 1 && (end.revents & POLLERR);
}

/* Emit an observable prefix, then let the kernel, not the parent, generate SIGPIPE. */
static int write_after_reader_close(void) {
    const struct sigaction action = { .sa_handler = SIG_DFL };
    sigset_t pipe_signal;
    if (sigemptyset(&pipe_signal) || sigaddset(&pipe_signal, SIGPIPE) ||
        sigaction(SIGPIPE, &action, NULL) || sigprocmask(SIG_UNBLOCK, &pipe_signal, NULL)) return 124;
    const uint32_t pid = (uint32_t)getpid();
    const uint8_t identity[4] = { (uint8_t)(pid >> 24), (uint8_t)(pid >> 16),
                                  (uint8_t)(pid >> 8), (uint8_t)pid };
    if (write_all(STDERR_FILENO, (const char *)identity, sizeof(identity))) return 125;
    if (write_all(STDOUT_FILENO, "pre", 3)) return 125;
    if (!wait_for_reader_close()) return 126;
    (void)write(STDOUT_FILENO, "!", 1);
    return 127; /* The expected signal never returns to user code. */
}

/* Fill both outputs before accepting input: a sequential pump would deadlock. */
static int tool_duplex(void) {
    char bytes[4096];
    memset(bytes, 'D', sizeof(bytes));
    for (int i = 0; i < 64; ++i) {
        if (write_all(1, bytes, sizeof(bytes)) || write_all(2, bytes, sizeof(bytes))) return 101;
    }
    size_t total = 0;
    ssize_t n;
    while ((n = read_some(0, bytes, sizeof(bytes))) > 0) total += (size_t)n;
    return n == 0 && total == 262144 ? 0 : 102;
}

static int tool_descendant(const char *control, int escape) {
    int ready[2];
    if (pipe2(ready, O_CLOEXEC)) return 103;
    pid_t child = fork();
    if (child < 0) return 104;
    if (child == 0) {
        close(ready[0]);
        if (escape && setsid() < 0) _exit(105);
        /* Also bound the escaped fixture if the qualification owner crashes. */
        alarm(10);
        int fd = open(control, O_WRONLY | O_TRUNC | O_CLOEXEC);
        pid_t pid = getpid();
        if (fd < 0 || write_all(fd, (const char *)&pid, sizeof(pid)) || close(fd)) _exit(106);
        if (write_all(ready[1], "R", 1)) _exit(107);
        close(ready[1]);
        for (;;) pause();
    }
    close(ready[1]);
    char mark;
    return read_some(ready[0], &mark, 1) == 1 && mark == 'R' ? 0 : 108;
}

int main(int argc, char **argv) {
    if (argc < 2) return 80;
    if (strcmp(argv[1], "tool-duplex") == 0) return tool_duplex();
    if (strcmp(argv[1], "tool-park") == 0) { for (;;) pause(); }
    if (strcmp(argv[1], "tool-callback") == 0) {
        if (write_all(1, "abcdef", 6) || !wait_for_reader_close()) return 111;
        /* Do not drain input: only withdrawing the blocked writer can give HUP. */
        struct pollfd input = { .fd = STDIN_FILENO };
        int ready;
        do { ready = poll(&input, 1, -1); } while (ready < 0 && errno == EINTR);
        return ready == 1 && (input.revents & POLLHUP) ? 0 : 112;
    }
    if (strcmp(argv[1], "tool-exact") == 0) return write_all(1, "abcde", 5) || write_all(2, "xyz", 3);
    if (strcmp(argv[1], "tool-error") == 0) return write_all(2, "123456789", 9);
    if (strcmp(argv[1], "tool-limit") == 0) {
        if (signal(SIGTERM, SIG_IGN) == SIG_ERR || write_all(1, "abcdef", 6)) return 109;
        for (;;) pause();
    }
    if (strcmp(argv[1], "tool-args") == 0) {
        return argc == 4 && !*argv[2] && !strcmp(argv[3], ";$HOME *") ? 127 : 110;
    }
    if (argc == 3 && !strcmp(argv[1], "tool-held")) return tool_descendant(argv[2], 0);
    if (argc == 3 && !strcmp(argv[1], "tool-escape")) return tool_descendant(argv[2], 1);
    if (strcmp(argv[1], "write-after-close") == 0) return write_after_reader_close();
    if (strcmp(argv[1], "wait-for-local-close") == 0) {
        char byte;
        return wait_for_reader_close() && read_some(STDIN_FILENO, &byte, 1) == 0 ? 23 : 124;
    }
    if (strcmp(argv[1], "argument-frames") == 0) return frame_arguments(argc, argv);
    if (strcmp(argv[1], "single-capacity") == 0 && argc == 3) return single_capacity(argv[2]);
    if (strcmp(argv[1], "held-stdout") == 0 && argc == 3) return held_stdout(argv[2]);
    if (strcmp(argv[1], "merged") == 0 && argc == 4) return merged_stage(argv[2], argv[3]);
    if (strcmp(argv[1], "break-stdin") == 0) {
        char byte;
        const int capacity = fcntl(0, F_GETPIPE_SZ);
        if (capacity <= 0 || capacity >= 131071 || read_some(0, &byte, 1) != 1 || byte != 'I') return 111;
        if (close(0) || write_all(1, "abc", 3) || write_all(2, "DEFG", 4)) return 112;
        return 37;
    }
    if (strcmp(argv[1], "held-eof") == 0 && argc == 3) {
        /* The parent may finish rolling back while this original PID lives. */
        if (await_release(argv[2])) return 117;
        char byte;
        const char mark = read_some(0, &byte, 1) == 0 ? 'E' : 'D';
        int gate = open(argv[2], O_WRONLY | O_CLOEXEC);
        if (gate < 0 || pwrite(gate, &mark, 1, 0) != 1 || close(gate)) return 118;
        return mark == 'E' ? 23 : 119;
    }
    if (strcmp(argv[1], "budget") == 0 && argc == 3) {
        char byte;
        if (await_release(argv[2]) || read_some(STDIN_FILENO, &byte, 1) != 1 || byte != 'I') return 91;
        if (write_all(STDOUT_FILENO, "abc", 3)) return 92;
        if (write_all(STDERR_FILENO, "DE", 2)) return 93;
        return 46;
    }
    if (strcmp(argv[1], "duplex-byte") == 0) {
        char tag;
        return read_some(0, &tag, 1) == 1 && !write_all(1, &tag, 1) && !write_all(2, &tag, 1) ? 0 : 116;
    }
    if (strcmp(argv[1], "literal") == 0) {
        const char *explicit_value = getenv("OROS_PROCESS_LITERAL");
        if (argc != 4 || strcmp(argv[0], "literal argv zero") != 0 ||
            strcmp(argv[2], "a; $OROS_PROCESS_LITERAL") != 0 || argv[3][0] != '\0' ||
            !explicit_value || strcmp(explicit_value, "v = literal") != 0 || getenv("PATH")) return 81;
        if (write_all(STDOUT_FILENO, "abc", 3) || write_all(STDERR_FILENO, "DEFG", 4)) return 82;
        return 37;
    }
    if (strcmp(argv[1], "relay") == 0) return relay();
    if (strcmp(argv[1], "flood") == 0 && argc == 3) return flood(argv[2]);
    if (strcmp(argv[1], "fill-first") == 0 && argc == 3) return fill_first(argv[2]);
    if (strcmp(argv[1], "late-eof") == 0) return late_eof();
    if (strcmp(argv[1], "write-first") == 0) {
        return write_all(STDOUT_FILENO, "abc", 3) || write_all(STDERR_FILENO, "DE", 2) ? 86 : 0;
    }
    if (strcmp(argv[1], "wait-eof") == 0) {
        char byte;
        return read_some(STDIN_FILENO, &byte, 1) == 0 ? 23 : 83;
    }
    if (strcmp(argv[1], "signal") == 0) { raise(SIGTERM); return 84; }
    return 85;
}
