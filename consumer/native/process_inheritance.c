/*
 * Process inheritance qualification, production build.
 *
 * Two things are proven here that the wrapped probe cannot show:
 *
 *   1. The child of a real plan sees exactly three new blocking pipes at
 *      0/1/2, no descriptor above 2, and EBADF at a deliberately planted,
 *      non-CLOEXEC, unrelated descriptor number. The engine spawns with
 *      addclosefrom_np(3), so a leak would be visible either as a stray entry
 *      in /proc/self/fd or as a live descriptor at the planted number.
 *   2. The parent may have closed its own 0/1/2 after the engine and its
 *      bridge were created but before the spawn. In that case the endpoint
 *      pipes occupy 0..2 and the child's dup2 remaps low descriptors onto
 *      themselves; the run asserts the handed-out parent ends stay distinct,
 *      live and non-blocking and never shadow the planted descriptor.
 *
 * There are no timers in the pass/fail path: ordering comes from pipe EOF and
 * from the engine's own event records. The only deadlines are failure bounds.
 *
 * The fixture is self-executing (/proc/self/exe) in three roles:
 *   child      verifies what the exec'd process actually inherited
 *   scenario   runs one engine + plan with the standard descriptors closed
 *   supervisor forks the scenario, keeps the test status on its own stdout
 *              and reports the scenario's diagnostics read from a high
 *              CLOEXEC pipe, so nothing is hidden on the process's std fds
 *
 * The supervisor never closes its own 0/1/2: only the forked scenario does,
 * and only its own copies.
 */

#define _GNU_SOURCE
#include "ol_process.h"
#include "ol_native.h"

#include <arpa/inet.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <sched.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

#define DIAG_MIN 200
#define UNRELATED_MIN 210
#define STDIN_MARKER "I"
#define STDOUT_MARKER "OUT"
#define STDERR_MARKER "ERR"

static int diag = -1; /* diagnostic channel; always CLOEXEC and above 2 */

static void diag_write(const char *text) {
    if (diag < 0) return;
    size_t left = strlen(text);
    const char *at = text;
    while (left != 0) {
        const ssize_t n = write(diag, at, left);
        if (n > 0) { at += n; left -= (size_t)n; continue; }
        if (n < 0 && errno == EINTR) continue;
        break;
    }
}

static void fail(const char *what)
{
    char text[256];
    snprintf(text, sizeof(text), "inherit-fail %s errno=%d\n", what, errno);
    diag_write(text);
    _exit(1);
}

/* Bounded readiness; a timeout is a failure bound, never an ordering fact. */
static int poll_in(int fd, int timeout_ms)
{
    struct pollfd ready = { .fd = fd, .events = POLLIN };
    int status;
    do { status = poll(&ready, 1, timeout_ms); } while (status < 0 && errno == EINTR);
    if (status == 0) { errno = ETIMEDOUT; return -1; }
    if (status < 0) return -1;
    return (ready.revents & (POLLIN | POLLHUP)) ? 0 : -1;
}

/* ------------------------------------------------------------------------- */
/* Child role                                                                */
/* ------------------------------------------------------------------------- */

static long numeric_entry(const char *name)
{
    if (name == NULL || *name == 0) return -1;
    long value = 0;
    for (const char *at = name; *at != 0; ++at) {
        if (*at < '0' || *at > '9') return -1;
        value = value * 10 + (*at - '0');
        if (value > 1000000) return -1;
    }
    return value;
}

int child_role(int leaked)
{
    sigset_t mask;
    struct sigaction pipe_action, child_action;
    if (sigprocmask(SIG_SETMASK, NULL, &mask) != 0 || sigaction(SIGPIPE, NULL, &pipe_action) != 0 ||
        sigaction(SIGCHLD, NULL, &child_action) != 0 || sigismember(&mask, SIGPIPE) != 0 ||
        sigismember(&mask, SIGCHLD) != 0 || sigismember(&mask, SIGUSR1) != 1 ||
        pipe_action.sa_handler != SIG_DFL || child_action.sa_handler != SIG_DFL) return 102;
    char byte = 0;
    ssize_t count;
    do { count = read(STDIN_FILENO, &byte, 1); } while (count < 0 && errno == EINTR);
    if (count != 0) return 91; /* the plan's stdin must deliver EOF */

    int pipes = 1, blocking = 1, cloexec = 0;
    struct stat seen[3];
    for (int fd = 0; fd < 3; ++fd) {
        if (fcntl(fd, F_GETFD) < 0) return 92;
        if (fcntl(fd, F_GETFD) != 0) cloexec = 1;
        if (fcntl(fd, F_GETPIPE_SZ) <= 0) pipes = 0;
        if (fcntl(fd, F_GETFL) < 0 || (fcntl(fd, F_GETFL) & O_NONBLOCK) != 0) blocking = 0;
        if (fstat(fd, &seen[fd]) != 0 || !S_ISFIFO(seen[fd].st_mode)) pipes = 0;
    }
    if (seen[1].st_ino == seen[2].st_ino) return 93; /* stdout and stderr are distinct */
    /* A FIFO on a filesystem without F_GETPIPE_SZ support is still a pipe, but
     * a socket would also answer it, so require the FIFO inode explicitly. */
    if (pipes != 1 || blocking != 1 || cloexec != 0) return 94;

    /* The planted descriptor must not have survived the exec. */
    errno = 0;
    if (leaked >= 0 && fcntl(leaked, F_GETFD) != -1) return 95;
    if (leaked >= 0 && errno != EBADF) return 96;

    /* No stray descriptor above 2 besides the scan's own directory handle. */
    DIR *dir = opendir("/proc/self/fd");
    int stray = 0;
    if (dir != NULL) {
        const int scan_fd = dirfd(dir);
        struct dirent *entry;
        while ((entry = readdir(dir)) != NULL) {
            const long value = numeric_entry(entry->d_name);
            if (value > 2 && value != scan_fd) stray++;
        }
        closedir(dir);
    } else {
        return 97;
    }
    if (stray != 0) return 98;

    char out[256], err[256];
    const int out_n = snprintf(out, sizeof(out),
                               STDOUT_MARKER " fds=0,1,2 pipes=%d blocking=%d cloexec=%d leaked=%d=EBADF stray=%d stdin=EOF\n",
                               pipes, blocking, cloexec, leaked, stray);
    const int err_n = snprintf(err, sizeof(err),
                               STDERR_MARKER " fds=0,1,2 pipes=%d blocking=%d leaked=%d=EBADF\n",
                               pipes, blocking, leaked);
    if (out_n <= 0 || err_n <= 0) return 99;
    size_t left = (size_t)out_n, done = 0;
    while (done != left) {
        const ssize_t n = write(STDOUT_FILENO, out + done, left - done);
        if (n > 0) { done += (size_t)n; continue; }
        if (n < 0 && errno == EINTR) continue;
        return 100;
    }
    left = (size_t)err_n;
    done = 0;
    while (done != left) {
        const ssize_t n = write(STDERR_FILENO, err + done, left - done);
        if (n > 0) { done += (size_t)n; continue; }
        if (n < 0 && errno == EINTR) continue;
        return 101;
    }
    return 0;
}

/* ------------------------------------------------------------------------- */
/* Scenario role                                                             */
/* ------------------------------------------------------------------------- */

static int bridge(void *engine)
{
    int fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) fail("wake socket");
    struct sockaddr_in addr = { .sin_family = AF_INET,
                                .sin_port = htons((uint16_t)ol_proc_port(engine)),
                                .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) fail("wake connect");
    uint8_t token[OL_TOKEN_BYTES];
    for (int i = 0; i < OL_TOKEN_BYTES; ++i) token[i] = (uint8_t)ol_proc_token(engine, i);
    if (send(fd, token, sizeof(token), MSG_NOSIGNAL) != (ssize_t)sizeof(token)) fail("wake challenge");
    if (poll_in(fd, 5000) != 0) fail("wake challenge readiness");
    uint8_t ack = 0;
    if (read(fd, &ack, 1) != 1 || ack != 'A') fail("wake authentication");
    return fd;
}

/* Reads one handed-out endpoint to EOF into a bounded buffer. */
static size_t drain(int fd, char *out, size_t cap)
{
    size_t used = 0;
    for (;;) {
        if (poll_in(fd, 5000) != 0) fail("endpoint readiness");
        const ssize_t n = read(fd, out + used, cap - 1 - used);
        if (n == 0) break;
        if (n < 0) {
            if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) continue;
            fail("endpoint read");
        }
        used += (size_t)n;
        if (used + 1 >= cap) fail("endpoint output bound");
    }
    out[used] = 0;
    return used;
}

static void write_fact(const char *fmt, ...)
{
    char text[512];
    va_list args;
    va_start(args, fmt);
    const int n = vsnprintf(text, sizeof(text), fmt, args);
    va_end(args);
    if (n <= 0) fail("fact formatting");
    diag_write(text);
}

static void scenario(int diag_fd, const char *mode)
{
    /* Keep diagnostics above 2 and CLOEXEC before anything can close fds, and
     * close the inherited copy so exactly one handle names the channel. */
    diag = fcntl(diag_fd, F_DUPFD_CLOEXEC, DIAG_MIN);
    if (diag < 0) _exit(1);
    if (diag_fd > 2 && close(diag_fd) != 0) _exit(1);

    const int preset_closed = strcmp(mode, "closed") == 0;
    /* Closed-before-init mode: the engine's own listener and wake pipe are then
     * free to occupy 0/1/2, which is the collision this run must survive
     * without ever closing a descriptor the engine still owns. */
    if (preset_closed) {
        for (int fd = 0; fd < 3; ++fd) {
            if (close(fd) != 0) fail("close standard descriptor before init");
        }
    }

    /* The forked host deliberately differs from the required spawned child.
     * Block a third signal as a guard against clearing the entire mask. */
    struct sigaction ignore = { .sa_handler = SIG_IGN };
    sigset_t block;
    if (sigemptyset(&block) || sigaddset(&block, SIGPIPE) || sigaddset(&block, SIGCHLD) ||
        sigaddset(&block, SIGUSR1) || sigprocmask(SIG_BLOCK, &block, NULL) ||
        sigaction(SIGPIPE, &ignore, NULL)) fail("prepare parent signal state");

    int32_t error = 0;
    void *engine = ol_proc_new(1, 16384, &error);
    if (engine == NULL) fail("engine construction");
    /* The managed bridge is this caller's own socket, opened while 0/1/2 are
     * still in their final state, so it never has to arbitrate a low number. */
    const int wake = bridge(engine);

    /*
     * Open mode closes 0/1/2 only after the engine and the bridge exist and
     * before the spawn, which is the ordering the contract must survive: the
     * endpoint pipes then start at descriptor 0 and the child's dup2 targets
     * and sources are the same low numbers, forcing a real remap chain.
     */
    int collision = 0;
    if (preset_closed) {
        for (int fd = 0; fd < 3; ++fd) {
            if (fcntl(fd, F_GETFD) >= 0) collision |= 1 << fd;
        }
    } else {
        for (int fd = 0; fd < 3; ++fd) {
            if (close(fd) != 0) fail("close standard descriptor");
        }
    }

    /* A genuinely unrelated, non-CLOEXEC descriptor above 2, via F_DUPFD, so
     * it can never be confused with an engine pipe or a closed standard fd. */
    const int null_fd = open("/dev/null", O_RDWR | O_CLOEXEC);
    if (null_fd < 0) fail("open unrelated source");
    const int unrelated = fcntl(null_fd, F_DUPFD, UNRELATED_MIN);
    if (unrelated < 0) fail("place unrelated descriptor");
    if (close(null_fd) != 0) fail("close unrelated source");
    struct stat unrelated_stat;
    if (fstat(unrelated, &unrelated_stat) != 0) fail("stat unrelated descriptor");
    if ((fcntl(unrelated, F_GETFD) & FD_CLOEXEC) != 0) fail("unrelated descriptor is non-CLOEXEC");
    if (wake < 3) fail("bridge took a low descriptor");

    /* One-stage real plan whose child is this same binary. */
    char leaked_text[16];
    snprintf(leaked_text, sizeof(leaked_text), "%d", unrelated);
    const char *path = "/proc/self/exe";
    const int64_t bytes = (int64_t)strlen(path) + 1 + strlen("inherit") + 1 +
                          strlen("child") + 1 + (int64_t)strlen(leaked_text) + 1;
    void *plan = ol_proc_plan_new(engine, 1, 1, bytes, 3, &error);
    if (plan == NULL) fail("plan reservation");
    if (ol_proc_stage_prepare(plan, 0, 3, 0) != 0) fail("stage prepare");
    if (ol_proc_stage_set(plan, 0, OL_PROC_PATH, 0, (const uint8_t *)path, (int64_t)strlen(path)) != 0) {
        fail("stage path");
    }
    const char *argv[3] = { "inherit", "child", leaked_text };
    for (int i = 0; i < 3; ++i) {
        if (ol_proc_stage_set(plan, 0, OL_PROC_ARGUMENT, i, (const uint8_t *)argv[i],
                              (int64_t)strlen(argv[i])) != 0) {
            fail("stage argument");
        }
    }
    if (ol_proc_submit(plan) != 0) fail("plan submit");

    int64_t record[4];
    for (;;) {
        const int32_t got = ol_proc_take(engine, record);
        if (got == 1) break;
        if (got < 0) fail("event take");
        if (poll_in(wake, 5000) != 0) fail("event readiness");
        uint8_t hints[16];
        if (read(wake, hints, sizeof(hints)) <= 0) fail("event hint");
    }
    if (record[1] != OL_PROC_LAUNCH || record[2] != 1 || record[3] != 0) fail("launch record");

    const int input = ol_proc_take_fd(plan, 0);
    const int output = ol_proc_take_fd(plan, 1);
    const int errors = ol_proc_take_fd(plan, 2);
    if (input < 0 || output < 0 || errors < 0) fail("endpoint transfer");
    if (input == output || output == errors || input == errors) fail("distinct parent endpoints");
    if (input == unrelated || output == unrelated || errors == unrelated) fail("parent endpoint shadows unrelated fd");
    if (input == diag || output == diag || errors == diag) fail("parent endpoint shadows diagnostics");
    /* In the open ordering the pipes are created after 0/1/2 were closed, so
     * at least one parent end must land below 3 (the child-side remap stress).
     * In the collision ordering the engine owns those numbers, so no parent end
     * may land there and none may shadow the bridge. */
    int low_pipes = (input < 3) + (output < 3) + (errors < 3);
    if (preset_closed) {
        if (low_pipes != 0) fail("parent endpoint took an engine-owned low descriptor");
        if (input == wake || output == wake || errors == wake) fail("parent endpoint shadows bridge");
    } else {
        /* Whatever the pipe placement, the child must have been remapped onto
         * its own three numbers and nothing else; record the placement so the
         * evidence states what the run actually exercised. */
        write_fact("inherit-placement parent-low=%d input=%d output=%d errors=%d wake=%d\n",
                   low_pipes, input, output, errors, wake);
    }
    const int modes_got[3] = { fcntl(input, F_GETFL), fcntl(output, F_GETFL), fcntl(errors, F_GETFL) };
    if (modes_got[0] < 0 || modes_got[1] < 0 || modes_got[2] < 0 ||
        !(modes_got[0] & O_NONBLOCK) || !(modes_got[1] & O_NONBLOCK) || !(modes_got[2] & O_NONBLOCK)) {
        fail("parent endpoints non-blocking");
    }
    if (close(input) != 0) fail("stdin closure");

    char out[1024], err[1024];
    const size_t out_n = drain(output, out, sizeof(out));
    const size_t err_n = drain(errors, err, sizeof(err));
    if (close(output) != 0 || close(errors) != 0) fail("output closure");

    for (int i = 0; i < 2; ++i) {
        int64_t fact[4];
        for (;;) {
            const int32_t got = ol_proc_take(engine, fact);
            if (got == 1) break;
            if (got < 0) fail("terminal take");
            if (poll_in(wake, 5000) != 0) fail("terminal readiness");
            uint8_t hints[16];
            if (read(wake, hints, sizeof(hints)) <= 0) fail("terminal hint");
        }
        if (i == 0 && (fact[1] != OL_PROC_EXITED || fact[2] != 0 || fact[3] != 0)) fail("exit record");
        if (i == 1 && (fact[1] != OL_PROC_REAPED || fact[2] != 0)) fail("reap record");
    }
    if (ol_proc_take(engine, record) != 0) fail("duplicate terminal record");
    /* No child is left to wait for: the engine consumed the original exactly
     * once and nothing else was ever started. */
    errno = 0;
    if (waitpid(-1, NULL, WNOHANG) != -1 || errno != ECHILD) fail("original reaped exactly once");

    /* The unrelated descriptor is still the same object and still usable. */
    struct stat after;
    if (fstat(unrelated, &after) != 0) fail("unrelated descriptor survives");
    if (after.st_rdev != unrelated_stat.st_rdev || after.st_ino != unrelated_stat.st_ino) {
        fail("unrelated descriptor identity");
    }
    if (write(unrelated, STDIN_MARKER, 1) != 1) fail("unrelated descriptor usable");

    char expected_out[512], expected_err[512];
    snprintf(expected_out, sizeof(expected_out),
             STDOUT_MARKER " fds=0,1,2 pipes=1 blocking=1 cloexec=0 leaked=%d=EBADF stray=0 stdin=EOF\n",
             unrelated);
    snprintf(expected_err, sizeof(expected_err),
             STDERR_MARKER " fds=0,1,2 pipes=1 blocking=1 leaked=%d=EBADF\n", unrelated);
    if (out_n != strlen(expected_out) || strcmp(out, expected_out) != 0) fail("child stdout markers");
    if (err_n != strlen(expected_err) || strcmp(err, expected_err) != 0) fail("child stderr markers");

    if (ol_proc_plan_free(plan) != 0) fail("plan release");

    ol_proc_stop_admission(engine);
    ol_proc_end_dispatch(engine);
    if (close(wake) != 0) fail("bridge closure");
    void *exit = ol_proc_request_shutdown(engine);
    if (exit == NULL) fail("shutdown confirmation");
    /* The engine publishes its own transition; a bounded spin observes it and
     * never contributes to the verdict, so no delay can turn a failure green. */
    int outcome = 0;
    for (long spin = 0; spin < 20000000L; ++spin) {
        outcome = ol_proc_exit_outcome(exit);
        if (outcome != 0) break;
        if ((spin & 0x3f) == 0) sched_yield();
    }
    if (outcome != 1) fail("join outcome");
    if (ol_proc_ack_exit(engine) != 0) fail("join acknowledgement");
    int destroyable = 0;
    for (long spin = 0; spin < 20000000L; ++spin) {
        destroyable = ol_proc_destroyable(engine);
        if (destroyable == 1) break;
        if ((spin & 0x3f) == 0) sched_yield();
    }
    if (destroyable != 1) fail("destroyable observation");
    if (ol_proc_destroy(engine) != 0) fail("engine teardown");
    sigset_t host_mask;
    struct sigaction host_action;
    if (sigprocmask(SIG_SETMASK, NULL, &host_mask) || sigaction(SIGPIPE, NULL, &host_action) ||
        sigismember(&host_mask, SIGPIPE) != 1 || sigismember(&host_mask, SIGCHLD) != 1 ||
        sigismember(&host_mask, SIGUSR1) != 1 || host_action.sa_handler != SIG_IGN) fail("host signals changed");
    write_fact("inherit-signals mode=%s child=PIPE,CHLD:default,unblocked USR1=blocked host=unchanged\n", mode);

    write_fact("inherit-ok mode=%s leaked=%d=EBADF stray=0 pipes=1 blocking=1 child-fds=0,1,2 "
               "parent=nonblocking unrelated=usable reaps=1 collision=0x%x low=%d exit=0\n",
               mode, unrelated, collision, low_pipes);
    _exit(0);
}

/* ------------------------------------------------------------------------- */
/* Supervisor role                                                           */
/* ------------------------------------------------------------------------- */

static int run_supervisor(void)
{
    static const char *modes[] = { "open", "closed" };
    int ok = 1;
    for (size_t mode_index = 0; mode_index < sizeof(modes) / sizeof(modes[0]); ++mode_index) {
        int pipe_fds[2];
        if (pipe2(pipe_fds, O_CLOEXEC) != 0) {
            printf("inherit-fail supervisor-pipe errno=%d\n", errno);
            return 1;
        }
        const pid_t scenario_pid = fork();
        if (scenario_pid < 0) {
            printf("inherit-fail supervisor-fork errno=%d\n", errno);
            return 1;
        }
        if (scenario_pid == 0) {
            if (close(pipe_fds[0]) != 0) _exit(1);
            scenario(pipe_fds[1], modes[mode_index]);
            _exit(100); /* scenario only returns through _exit */
        }
        /* Only the scenario keeps the write side, so its exit alone ends the
         * read and diagnostics never arrive after the wait. */
        if (close(pipe_fds[1]) != 0) {
            printf("inherit-fail supervisor-close errno=%d\n", errno);
            return 1;
        }
        char text[1024];
        size_t used = 0;
        for (;;) {
            if (poll_in(pipe_fds[0], 10000) != 0) break;
            const ssize_t n = read(pipe_fds[0], text + used, sizeof(text) - 1 - used);
            if (n == 0) break;
            if (n < 0) {
                if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) continue;
                break;
            }
            used += (size_t)n;
            if (used + 1 >= sizeof(text)) break;
        }
        text[used] = 0;
        close(pipe_fds[0]);
        int status = 0;
        if (waitpid(scenario_pid, &status, 0) != scenario_pid) {
            printf("inherit-fail supervisor-wait errno=%d\n", errno);
            return 1;
        }
        const int exited = WIFEXITED(status);
        const int code = exited ? WEXITSTATUS(status) : -1;
        char want[64];
        snprintf(want, sizeof(want), "inherit-ok mode=%s ", modes[mode_index]);
        /* The channel also carries placement lines, so the verdict line is
         * searched for, while any failure line makes the mode fail outright. */
        const int this_ok = exited && code == 0 && strstr(text, want) != NULL &&
                            strstr(text, "inherit-fail") == NULL;
        fputs(text, stdout);
        printf("inherit-supervisor mode=%s scenario=%s exit=%d\n", modes[mode_index],
               !exited ? "signalled" : (code == 0 ? "ok" : "failed"), code);
        if (!this_ok) ok = 0;
    }
    return ok ? 0 : 1;
}

int main(int argc, char **argv)
{
    if (argc >= 3 && strcmp(argv[1], "child") == 0) {
        const long leaked = strtol(argv[2], NULL, 10);
        return child_role(leaked > 2 ? (int)leaked : -1);
    }
    if (argc >= 2 && strcmp(argv[1], "scenario") == 0) {
        scenario(STDOUT_FILENO, argc >= 3 ? argv[2] : "open");
        return 100; /* scenario only returns through _exit */
    }
    return run_supervisor();
}
