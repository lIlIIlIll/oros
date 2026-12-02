#define _GNU_SOURCE
#include "ol_process.h"
#include "ol_native.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static int fixture_gate = -1;
static _Atomic int spawned;
static _Atomic int filled;
static _Atomic int pipe_capacity;
static _Atomic pid_t pids[32];
static _Atomic int hide_original_wait;

/* Test-only observation state. None of it changes provider behaviour: a gate
 * only delays the wrapper's own return, so every interleaving exercised below
 * is one the engine already has to handle. */
static _Atomic pid_t echild_target; /* PID the wrapper really consumes, then lies about */
static _Atomic int wait_reaps;      /* real waitpid calls that returned a PID */

struct pid_gate {
    _Atomic pid_t pid; /* >0: a waitpid for this PID parks before the real call */
    _Atomic int hit;   /* the wait worker reached the park */
    _Atomic int open;  /* the harness released the park */
    _Atomic int done;  /* the worker left the park; the slot is reusable */
};

static struct pid_gate gates[4];
static pthread_mutex_t gate_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t gate_cv = PTHREAD_COND_INITIALIZER;

static _Atomic int gate_timeout; /* a park outlived its deadline: never evidence */

static _Atomic int spawn_park; /* one-shot: park after a real successful spawn */
static _Atomic int spawn_hit;
static _Atomic int spawn_open;

/* Spawn-indexed hooks: the wrapper arms them between the real spawn and its
 * return, so the slot worker always sees the gate before its first waitpid. */
#define AUTO_GATES 4
static _Atomic int auto_gate_index[AUTO_GATES]; /* spawn index, -1 when free */
static _Atomic int echild_index; /* spawn index whose wait really consumes then lies */

static void check(int condition, const char *what) {
    if (!condition) {
        fprintf(stderr, "process probe failed: %s (errno=%d)\n", what, errno);
        exit(1);
    }
}

static void pause_ms(int ms) {
    const struct timespec delay = { .tv_sec = ms / 1000, .tv_nsec = (long)(ms % 1000) * 1000000L };
    nanosleep(&delay, NULL);
}

static void gate_deadline(struct timespec *deadline) {
    clock_gettime(CLOCK_REALTIME, deadline);
    deadline->tv_sec += 5;
}

static struct pid_gate *gate_lookup(pid_t pid) {
    if (pid <= 0) return NULL;
    for (size_t i = 0; i < sizeof(gates) / sizeof(gates[0]); ++i) {
        if (atomic_load(&gates[i].pid) == pid) return &gates[i];
    }
    return NULL;
}

static void gate_arm(int slot, pid_t pid) {
    atomic_store(&gates[slot].hit, 0);
    atomic_store(&gates[slot].open, 0);
    atomic_store(&gates[slot].done, 0);
    atomic_store(&gates[slot].pid, pid);
}

static void gates_clear(void) {
    for (size_t i = 0; i < sizeof(gates) / sizeof(gates[0]); ++i) {
        /* A gate whose worker is still parked belongs to a live assertion; a
         * caller must release and join it rather than wipe it underneath. */
        check(atomic_load(&gates[i].pid) == 0 || atomic_load(&gates[i].done),
              "no gate is wiped while its wait worker is still parked");
        atomic_store(&gates[i].pid, 0);
        atomic_store(&gates[i].hit, 0);
        atomic_store(&gates[i].open, 0);
        atomic_store(&gates[i].done, 0);
    }
    for (int i = 0; i < AUTO_GATES; ++i) {
        atomic_store(&auto_gate_index[i], -1);
    }
    atomic_store(&echild_index, -1);
}

/* Kept apart from gates_clear(): the wrapper reads this after its real wait,
 * so clearing it early would silently drop the injected ECHILD. */
static void echild_reset(void) {
    atomic_store(&echild_target, 0);
}

/* Runs in the wait worker: the PID was observed but not yet reaped. A timeout
 * is a fixture failure, never a release: the flag stays set and the probe
 * refuses PASS, so a slow run can never impersonate the expected order. */
static void gate_park(struct pid_gate *gate) {
    struct timespec deadline;
    gate_deadline(&deadline);
    pthread_mutex_lock(&gate_mu);
    atomic_store(&gate->hit, 1);
    pthread_cond_broadcast(&gate_cv);
    while (!atomic_load(&gate->open)) {
        if (pthread_cond_timedwait(&gate_cv, &gate_mu, &deadline) == ETIMEDOUT) {
            atomic_store(&gate_timeout, 1);
            break;
        }
    }
    atomic_store(&gate->done, 1);
    pthread_cond_broadcast(&gate_cv);
    pthread_mutex_unlock(&gate_mu);
}

static void gate_await(int slot) {
    struct timespec deadline;
    gate_deadline(&deadline);
    pthread_mutex_lock(&gate_mu);
    int timed_out = 0;
    while (!atomic_load(&gates[slot].hit)) {
        if (pthread_cond_timedwait(&gate_cv, &gate_mu, &deadline) == ETIMEDOUT) {
            timed_out = 1;
            break;
        }
    }
    const int hit = atomic_load(&gates[slot].hit);
    pthread_mutex_unlock(&gate_mu);
    check(!timed_out && hit, "wait worker parked before the real waitpid");
}

/* Releases a park and returns only once the worker has left it, so a later
 * gate reuse can never observe a stale `open`. A timeout leaves the failure
 * flag set; it never reports a successful release. */
static void gate_release(int slot) {
    struct timespec deadline;
    gate_deadline(&deadline);
    pthread_mutex_lock(&gate_mu);
    atomic_store(&gates[slot].open, 1);
    pthread_cond_broadcast(&gate_cv);
    while (atomic_load(&gates[slot].pid) != 0 && !atomic_load(&gates[slot].done)) {
        if (pthread_cond_timedwait(&gate_cv, &gate_mu, &deadline) == ETIMEDOUT) {
            atomic_store(&gate_timeout, 1);
            break;
        }
    }
    pthread_mutex_unlock(&gate_mu);
}

/* Runs in the launch executor: the child already exists, success not returned. */
static void spawn_park_wait(void) {
    struct timespec deadline;
    gate_deadline(&deadline);
    pthread_mutex_lock(&gate_mu);
    atomic_store(&spawn_hit, 1);
    pthread_cond_broadcast(&gate_cv);
    while (!atomic_load(&spawn_open)) {
        if (pthread_cond_timedwait(&gate_cv, &gate_mu, &deadline) == ETIMEDOUT) {
            atomic_store(&gate_timeout, 1);
            break;
        }
    }
    pthread_mutex_unlock(&gate_mu);
}

static void spawn_park_await(void) {
    struct timespec deadline;
    gate_deadline(&deadline);
    pthread_mutex_lock(&gate_mu);
    int timed_out = 0;
    while (!atomic_load(&spawn_hit)) {
        if (pthread_cond_timedwait(&gate_cv, &gate_mu, &deadline) == ETIMEDOUT) {
            timed_out = 1;
            break;
        }
    }
    const int hit = atomic_load(&spawn_hit);
    pthread_mutex_unlock(&gate_mu);
    check(!timed_out && hit, "launch executor parked after the real spawn");
}

static void spawn_park_release(void) {
    pthread_mutex_lock(&gate_mu);
    atomic_store(&spawn_open, 1);
    pthread_cond_broadcast(&gate_cv);
    pthread_mutex_unlock(&gate_mu);
}

static void readable(int fd) {
    struct pollfd poll_fd = { .fd = fd, .events = POLLIN };
    int result;
    do { result = poll(&poll_fd, 1, 5000); } while (result < 0 && errno == EINTR);
    check(result == 1 && (poll_fd.revents & POLLIN), "descriptor produced its expected data");
}

static ssize_t read_pipe(int fd, uint8_t *data, size_t size) {
    for (;;) {
        const ssize_t count = read(fd, data, size);
        if (count >= 0 || (errno != EINTR && errno != EAGAIN)) return count;
        if (errno == EINTR) continue;
        struct pollfd ready = { .fd = fd, .events = POLLIN };
        int status;
        do { status = poll(&ready, 1, 5000); } while (status < 0 && errno == EINTR);
        check(status == 1 && (ready.revents & (POLLIN | POLLHUP)), "real pipe data or EOF");
    }
}

int __real_posix_spawn(pid_t *, const char *, const posix_spawn_file_actions_t *, const posix_spawnattr_t *,
                       char *const [], char *const []);
int __wrap_posix_spawn(pid_t *pid, const char *path, const posix_spawn_file_actions_t *actions,
                       const posix_spawnattr_t *attributes, char *const argv[], char *const envp[]) {
    if (fixture_gate >= 0 && strcmp(argv[1], "relay") == 0) {
        readable(fixture_gate);
        int sizes[2] = { 0, 0 };
        check(read(fixture_gate, sizes, sizeof(sizes)) == (ssize_t)sizeof(sizes), "real pipe pressure record");
        check(sizes[0] > 0 && sizes[0] == sizes[1], "upstream EAGAIN at exact kernel pipe capacity");
        atomic_store(&filled, sizes[0]);
        atomic_store(&pipe_capacity, sizes[1]);
    }
    const int rc = __real_posix_spawn(pid, path, actions, attributes, argv, envp);
    if (rc == 0) {
        const int index = atomic_fetch_add(&spawned, 1);
        check(index < 32, "bounded fixture PID history");
        atomic_store(&pids[index], *pid);
        for (int j = 0; j < AUTO_GATES; ++j) {
            if (atomic_load(&auto_gate_index[j]) == index) {
                gate_arm(j, *pid);
                atomic_store(&auto_gate_index[j], -1);
            }
        }
        if (atomic_load(&echild_index) == index) {
            atomic_store(&echild_target, *pid);
            atomic_store(&echild_index, -1);
        }
        if (atomic_exchange(&spawn_park, 0)) spawn_park_wait();
    }
    return rc;
}

pid_t __real_waitpid(pid_t, int *, int);
pid_t __wrap_waitpid(pid_t pid, int *status, int options) {
    struct pid_gate *gate = gate_lookup(pid);
    if (gate != NULL) gate_park(gate);
    const pid_t reaped = __real_waitpid(pid, status, options);
    if (reaped > 0) atomic_fetch_add(&wait_reaps, 1);
    if (reaped == pid && atomic_exchange(&hide_original_wait, 0)) {
        errno = ECHILD;
        return -1;
    }
    if (pid > 0 && reaped == pid && atomic_exchange(&echild_target, 0) == pid) {
        /* The PID is genuinely consumed by this call; the engine is told the
         * host already reaped it, which is exactly the observed ECHILD case.
         * The target is consumed so no later PID number can inherit it. */
        errno = ECHILD;
        return -1;
    }
    return reaped;
}

/*
 * Physical release witness for the three launch-storage blocks. Only the
 * addresses a prepared plan reported before submission are compared, and only
 * while the window is armed. The count advances after the real free() returns,
 * so clearing a pointer without releasing its block can never satisfy it. A
 * matched block is disarmed immediately, so an address a later allocation
 * reuses is never counted as a second release of this plan.
 */
static _Atomic int free_armed;
static _Atomic uintptr_t free_target[3];
static _Atomic int free_hits;
static _Atomic int free_slot_hits[3];

void __real_free(void *);
void __wrap_free(void *ptr) {
    int matched = -1;
    if (ptr != NULL && atomic_load(&free_armed)) {
        for (int i = 0; i < 3; ++i) {
            const uintptr_t target = atomic_load(&free_target[i]);
            if (target != 0 && target == (uintptr_t)ptr) {
                atomic_store(&free_target[i], 0);
                matched = i;
                break;
            }
        }
    }
    __real_free(ptr);
    if (matched >= 0) {
        atomic_fetch_add(&free_slot_hits[matched], 1);
        atomic_fetch_add(&free_hits, 1);
    }
}

/* Arms the window on a prepared plan and proves all three blocks really exist. */
static void free_watch_arm(void *plan) {
    uintptr_t addresses[3] = { 0, 0, 0 };
    check(ol_test_proc_launch_addresses(plan, addresses) == 3 &&
          addresses[0] != 0 && addresses[1] != 0 && addresses[2] != 0,
          "a prepared plan owns its arena, pointer block and stage metadata");
    atomic_store(&free_hits, 0);
    for (int i = 0; i < 3; ++i) {
        atomic_store(&free_slot_hits[i], 0);
        atomic_store(&free_target[i], addresses[i]);
    }
    atomic_store(&free_armed, 1);
}

/* Every stored block must be released exactly once, through a real free(). */
static int free_watch_released(void) {
    int exact = atomic_load(&free_hits) == 3;
    for (int i = 0; i < 3; ++i) {
        exact = exact && atomic_load(&free_slot_hits[i]) == 1;
    }
    return exact;
}

static void free_watch_exact(const char *what) {
    check(free_watch_released(), what);
}

static void free_watch_disarm(void) {
    atomic_store(&free_armed, 0);
    for (int i = 0; i < 3; ++i) atomic_store(&free_target[i], 0);
}

/*
 * Red control for the witness itself: an implementation that only clears the
 * stored pointers (the accounting-only release) must never satisfy it, while
 * really freeing the same three blocks must. Nothing here touches provider
 * state; the same predicate later judges the engine's actual frees.
 */
static void free_witness_control(void) {
    void *blocks[3];
    for (int i = 0; i < 3; ++i) {
        blocks[i] = malloc(64);
        check(blocks[i] != NULL, "allocate a control block");
    }
    atomic_store(&free_hits, 0);
    for (int i = 0; i < 3; ++i) {
        atomic_store(&free_slot_hits[i], 0);
        atomic_store(&free_target[i], (uintptr_t)blocks[i]);
    }
    atomic_store(&free_armed, 1);
    /* The reverted bug: every field is cleared, no block is released. */
    for (int i = 0; i < 3; ++i) atomic_store(&free_target[i], 0);
    check(!free_watch_released(), "clearing every pointer without a physical free is refused");
    /* The same three addresses, this time through the real free(). */
    for (int i = 0; i < 3; ++i) atomic_store(&free_target[i], (uintptr_t)blocks[i]);
    for (int i = 0; i < 3; ++i) free(blocks[i]);
    check(free_watch_released(), "a real free of each stored block is accepted");
    free_watch_disarm();
    puts("free-witness clear-only-refused=1 physical=3/3");
}

static int bridge(void *engine) {
    int fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
    check(fd >= 0, "create authenticated wake client");
    struct sockaddr_in addr = { .sin_family = AF_INET, .sin_port = htons((uint16_t)ol_proc_port(engine)),
                                 .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
    check(connect(fd, (struct sockaddr *)&addr, sizeof(addr)) == 0, "connect process wake client");
    uint8_t token[OL_TOKEN_BYTES];
    for (int i = 0; i < OL_TOKEN_BYTES; ++i) token[i] = (uint8_t)ol_proc_token(engine, i);
    check(send(fd, token, sizeof(token), MSG_NOSIGNAL) == (ssize_t)sizeof(token), "send process challenge");
    readable(fd);
    uint8_t ack = 0;
    check(read(fd, &ack, 1) == 1 && ack == 'A', "authenticated process wake");
    return fd;
}

/* The exact arena bytes `prepare` reserves: every string plus its NUL. */
static int64_t vector_bytes(const char *helper, const char *modes[], int stages, const char *extra,
                            const char *failed_path) {
    int64_t n = 0;
    for (int i = 0; i < stages; ++i) {
        const char *executable = i == stages - 1 && failed_path ? failed_path : helper;
        n += (int64_t)(strlen(executable) + 1 + sizeof("fixture") + strlen(modes[i]) + 1);
        if (i == 0 && extra) n += (int64_t)strlen(extra) + 1;
    }
    return n;
}

/* SUM(argc + envc) over the stages: argv[0] included, paths never counted. */
static int64_t vector_entries(const char *modes[], int stages, const char *extra) {
    (void)modes;
    int64_t n = 0;
    for (int i = 0; i < stages; ++i) {
        n += (i == 0 && extra) ? 3 : 2;
    }
    return n;
}

/* `arena` selects the declared arena: the exact need, or a larger one when a
 * test must actually charge a whole byte budget. */
static void *prepare_sized(void *engine, int64_t key, const char *helper, const char *modes[],
                           int stages, const char *extra, const char *failed_path, int64_t arena) {
    const int64_t n = arena > 0 ? arena : vector_bytes(helper, modes, stages, extra, failed_path);
    const int64_t entries = vector_entries(modes, stages, extra);
    int32_t error = 0;
    void *plan = ol_proc_plan_new(engine, key, stages, n, entries, &error);
    check(plan && error == 0, "reserve the full process pipeline");
    for (int i = 0; i < stages; ++i) {
        const int argc = i == 0 && extra ? 3 : 2;
        check(ol_proc_stage_prepare(plan, i, argc, 0) == 0, "prepare argv/envp before spawn");
        const char *executable = i == stages - 1 && failed_path ? failed_path : helper;
        check(ol_proc_stage_set(plan, i, OL_PROC_PATH, 0, (const uint8_t *)executable,
                                (int64_t)strlen(executable)) == 0, "copy executable bytes");
        const char *argv[] = { "fixture", modes[i], extra };
        for (int j = 0; j < argc; ++j) {
            check(ol_proc_stage_set(plan, i, OL_PROC_ARGUMENT, j, (const uint8_t *)argv[j],
                                    (int64_t)strlen(argv[j])) == 0, "copy literal argument");
        }
    }
    return plan;
}

static void *prepare(void *engine, int64_t key, const char *helper, const char *modes[], int stages,
                     const char *extra, const char *failed_path) {
    return prepare_sized(engine, key, helper, modes, stages, extra, failed_path, 0);
}

static void take(void *engine, int fd, int64_t key, int64_t record[4]) {
    while (ol_proc_take(engine, record) == 0) {
        readable(fd);
        uint8_t hints[16];
        check(read(fd, hints, sizeof(hints)) > 0, "wake consumed original event hint");
    }
    check(record[0] == key, "event belongs to original generation");
}

/* Records of the other live generation, kept so a keyed wait never drops one. */
static struct { int64_t r[32][4]; int n; } stash;

static void take_key(void *engine, int fd, int64_t key, int64_t record[4]) {
    for (;;) {
        for (int i = 0; i < stash.n; ++i) {
            if (stash.r[i][0] == key) {
                memcpy(record, stash.r[i], sizeof stash.r[i]);
                memcpy(stash.r[i], stash.r[stash.n - 1], sizeof stash.r[0]);
                stash.n--;
                return;
            }
        }
        int64_t got[4];
        while (ol_proc_take(engine, got) == 0) {
            readable(fd);
            uint8_t hints[16];
            check(read(fd, hints, sizeof(hints)) > 0, "wake consumed original event hint");
        }
        if (got[0] == key) {
            memcpy(record, got, sizeof got);
            return;
        }
        check(stash.n < 32, "bounded foreign-record stash");
        memcpy(stash.r[stash.n++], got, sizeof got);
    }
}

static void stash_empty(void) {
    check(stash.n == 0, "every stashed record was consumed by its own generation");
}

static void retire(void *engine, int wake) {
    ol_proc_stop_admission(engine);
    ol_proc_end_dispatch(engine);
    check(close(wake) == 0, "close managed bridge");
    void *exit = ol_proc_request_shutdown(engine);
    check(exit != NULL, "independent joined confirmation exists");
    const struct timespec pause = { .tv_nsec = 1000000 };
    int outcome;
    while ((outcome = ol_proc_exit_outcome(exit)) == 0) nanosleep(&pause, NULL);
    check(outcome == 1 && ol_proc_destroyable(engine) == 0, "actual join precedes destruction");
    check(ol_proc_ack_exit(engine) == 0, "acknowledge actual join");
    while (ol_proc_destroyable(engine) == 0) nanosleep(&pause, NULL);
    check(ol_proc_destroy(engine) == 0, "confirmed native teardown");
}

static void backpressure(const char *helper, const char *control) {
    int32_t error = 0;
    check(mkfifo(control, 0600) == 0, "create pipe-capacity marker FIFO");
    fixture_gate = open(control, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    check(fixture_gate >= 0, "own pipe-capacity marker before spawn");
    void *engine = ol_proc_new(2, 16384, &error);
    check(engine && error == 0, "prestart the launcher and reapers");
    const int wake = bridge(engine);
    check(ol_proc_launch_bytes(1, 0, 0) > 0, "one-stage overhead is a real charge");
    const int64_t overhead = ol_proc_launch_bytes(1, 0, 0);
    const int64_t exactly = 16384 - overhead;
    check(ol_proc_launch_bytes(1, exactly, 0) == 16384, "exact one-stage charge fills the quota");
    void *quota = ol_proc_plan_new(engine, 20, 1, exactly, 0, &error);
    check(quota && error == 0, "reserve launch bytes independently of child slots");
    check(ol_proc_plan_new(engine, 19, 1, 8, 0, &error) == NULL && error == -EAGAIN,
          "pending arena bytes refuse with one child slot available");
    check(ol_proc_launch_bytes(1, exactly + 1, 0) > 16384, "one byte more exceeds the whole budget");
    check(ol_proc_plan_new(engine, 19, 1, exactly + 1, 0, &error) == NULL && error == -E2BIG,
          "single oversized argument arena is a limit error, not contention");
    check(ol_proc_plan_free(quota) == 0 && atomic_load(&spawned) == 0, "refund without launching a child");
    puts("launch-bytes=16384 contended=EAGAIN oversize=E2BIG spawned=0");
    const char *modes[] = { "fill-first", "relay" };
    void *plan = prepare(engine, 21, helper, modes, 2, control, NULL);
    const int64_t two_stage = ol_proc_launch_bytes(2, vector_bytes(helper, modes, 2, control, NULL),
                                                  vector_entries(modes, 2, control));
    printf("two-stage-charge=%lld budget=16384\n", (long long)two_stage);
    check(ol_proc_plan_new(engine, 22, 1, 8, 0, &error) == NULL && error == -EAGAIN && atomic_load(&spawned) == 0,
          "full reservation rejected before any spawn");
    check(ol_proc_submit(plan) == 0, "submit original plan");
    int64_t record[4];
    take(engine, wake, 21, record);
    check(record[1] == OL_PROC_LAUNCH && record[2] == 2 && record[3] == 0, "whole launch before child records");
    check(atomic_load(&spawned) == 2 && atomic_load(&filled) == atomic_load(&pipe_capacity) &&
          atomic_load(&filled) > 0, "downstream launched after a real full upstream pipe");
    printf("upstream-eagain=%d capacity=%d downstream-spawn=1\n", atomic_load(&filled), atomic_load(&pipe_capacity));
    check(close(fixture_gate) == 0 && unlink(control) == 0, "retire test gate");
    fixture_gate = -1;
    int input = ol_proc_take_fd(plan, 0), output = ol_proc_take_fd(plan, 1), errors = ol_proc_take_fd(plan, 2);
    check(input >= 3 && output >= 3 && errors >= 3 && ol_proc_take_fd(plan, 0) < 0, "transfer each parent end once");
    const int modes_got[3] = { fcntl(input, F_GETFL), fcntl(output, F_GETFL), fcntl(errors, F_GETFL) };
    check(modes_got[0] >= 0 && modes_got[1] >= 0 && modes_got[2] >= 0 &&
          (modes_got[0] & O_NONBLOCK) && (modes_got[1] & O_NONBLOCK) && (modes_got[2] & O_NONBLOCK),
          "every handed-out parent endpoint is already non-blocking");
    check(close(input) == 0, "parent input retirement");
    int count = 0;
    uint8_t bytes[4096];
    for (;;) {
        const ssize_t n = read_pipe(output, bytes, sizeof(bytes));
        check(n >= 0, "relay output read");
        if (n == 0) break;
        for (ssize_t i = 0; i < n; ++i, ++count) {
            check(bytes[i] == (count < atomic_load(&filled) ? 'Q' : 'Z'), "exact downstream bytes");
        }
    }
    check(count == atomic_load(&filled) + 1 && read_pipe(errors, bytes, 1) == 0, "complete relay and real EOF");
    check(close(output) == 0 && close(errors) == 0, "parent outputs retire once");
    unsigned seen_exit = 0, seen_reap = 0;
    for (int i = 0; i < 4; ++i) {
        take(engine, wake, 21, record);
        check(record[2] >= 0 && record[2] <= 1 && record[3] == 0, "real child status");
        const unsigned bit = 1u << record[2];
        if (record[1] == OL_PROC_EXITED) {
            check((seen_exit & bit) == 0, "exit is observed once");
            seen_exit |= bit;
        } else {
            check(record[1] == OL_PROC_REAPED && (seen_exit & bit) && !(seen_reap & bit), "exit precedes each reap");
            errno = 0;
            const pid_t pid = atomic_load(&pids[record[2]]);
            check(__real_waitpid(pid, NULL, WNOHANG) == -1 && errno == ECHILD, "original PID already reaped");
            seen_reap |= bit;
        }
    }
    check(seen_exit == 3 && seen_reap == 3 && ol_proc_plan_free(plan) == 0, "full retire returned original plan");
    const char *one[] = { "wait-eof" };
    void *again = prepare(engine, 22, helper, one, 1, NULL, NULL);
    check(ol_proc_plan_free(again) == 0 && atomic_load(&spawned) == 2, "reuse before spawn and rollback no new PID");
    printf("relay=%d exact=1 eof=0 waits=2 reaps=2 reused=1\n", count);

    const char *partial_modes[] = { "wait-eof", "relay" };
    void *partial = prepare(engine, 23, helper, partial_modes, 2, NULL, "/proc/self/fd/oros-process-no-such");
    check(ol_proc_submit(partial) == 0, "submit partial-launch fixture");
    take(engine, wake, 23, record);
    check(record[1] == OL_PROC_LAUNCH && record[2] == 1 && record[3] == ENOENT &&
          ol_proc_take_fd(partial, 0) < 0, "partial launch reports the missing stage without a parent endpoint");
    take(engine, wake, 23, record);
    check(record[1] == OL_PROC_EXITED && record[2] == 0 && record[3] == 23, "started child exited at stdin EOF");
    take(engine, wake, 23, record);
    check(record[1] == OL_PROC_REAPED && record[2] == 0 && record[3] == 0 &&
          ol_proc_plan_free(partial) == 0, "only the actually started child reaped");
    check(atomic_load(&spawned) == 3, "missing executable did not start a process");
    printf("partial-launch=%d started=1 original-exit=23 reaps=1\n", ENOENT);

    const char *early_modes[] = { "write-first" };
    void *early = prepare(engine, 24, helper, early_modes, 1, NULL, NULL);
    check(ol_proc_submit(early) == 0, "launch early-exit output fixture");
    take(engine, wake, 24, record);
    check(record[1] == OL_PROC_LAUNCH && record[2] == 1 && record[3] == 0, "early launch succeeded");
    take(engine, wake, 24, record);
    check(record[1] == OL_PROC_EXITED && record[2] == 0 && record[3] == 0, "early exit was observed");
    take(engine, wake, 24, record);
    check(record[1] == OL_PROC_REAPED && record[2] == 0, "early original PID reaped");
    output = ol_proc_take_fd(early, 1);
    errors = ol_proc_take_fd(early, 2);
    check(output >= 3 && errors >= 3, "reaping does not revoke unclaimed output descriptors");
    const ssize_t out_count = read(output, bytes, sizeof(bytes));
    check(out_count == 3 && memcmp(bytes, "abc", 3) == 0 && read(output, bytes, 1) == 0, "early stdout prefix and EOF");
    const ssize_t err_count = read(errors, bytes, sizeof(bytes));
    check(err_count == 2 && memcmp(bytes, "DE", 2) == 0 && read(errors, bytes, 1) == 0, "early stderr prefix and EOF");
    check(close(output) == 0 && close(errors) == 0 && ol_proc_plan_free(early) == 0, "explicit plan release");
    printf("early-reap=1 output-after-reap=%zd,%zd eof=0\n", out_count, err_count);
    retire(engine, wake);
}

/*
 * Stage claim: park the launch executor after its first real spawn but before
 * it returns success, fence admission, then release.
 *
 * While the first child exists and its success is not yet returned, no later
 * stage can be claimed. The launch record must report exactly one started child
 * with the stop class (-ECANCELED), the started child must still be reaped by
 * exactly one real waitpid, and no second spawn may appear.
 */
static void stage_claim(const char *helper) {
    int32_t error = 0;
    void *engine = ol_proc_new(2, 65536, &error);
    check(engine && error == 0, "create stage-claim engine");
    const int wake = bridge(engine);
    const char *modes[] = { "wait-eof", "relay" };
    void *plan = prepare(engine, 130, helper, modes, 2, NULL, NULL);
    const int base_spawn = atomic_load(&spawned);
    const int base_reaps = atomic_load(&wait_reaps);
    atomic_store(&spawn_hit, 0);
    atomic_store(&spawn_open, 0);
    atomic_store(&spawn_park, 1);
    check(ol_proc_submit(plan) == 0, "submit two-stage plan for the stage claim");
    spawn_park_await();
    check(atomic_load(&spawned) == base_spawn + 1, "exactly one real spawn before success returns");
    ol_proc_stop_admission(engine);
    check(ol_proc_plan_new(engine, 131, 1, 8, 0, &error) == NULL && error == -ESHUTDOWN,
          "admission fenced under the in-flight stage claim");
    spawn_park_release();
    int64_t record[4];
    take(engine, wake, 130, record);
    check(record[1] == OL_PROC_LAUNCH && record[2] == 1 && record[3] == -ECANCELED,
          "launch reports started1 and the stop class, not errno");
    check(atomic_load(&spawned) == base_spawn + 1, "no second stage spawned after the fence");
    check(ol_proc_take_fd(plan, 0) < 0 && ol_proc_take_fd(plan, 1) < 0,
          "a stopped plan publishes no endpoint");
    take(engine, wake, 130, record);
    check(record[1] == OL_PROC_EXITED && record[2] == 0 && record[3] == 23,
          "started child really exited at EOF");
    take(engine, wake, 130, record);
    check(record[1] == OL_PROC_REAPED && record[2] == 0 && record[3] == 0, "started child reaped");
    check(ol_proc_take(engine, record) == 0, "no fact for the never-started stage");
    check(ol_proc_plan_free(plan) == 0, "release the stopped plan");
    check(atomic_load(&wait_reaps) == base_reaps + 1, "exactly one real waitpid for the one started child");
    printf("stage-claim started=1 detail=-ECANCELED spawns=1 reaps=1\n");
    retire(engine, wake);
}

/*
 * Launch bytes with the exact charge: a filler owns the whole budget, leaving
 * one unused PID slot. The filler is rolled back, a real one-stage launch is
 * parked after its spawn but before classification (bytes still charged), and
 * the same full budget is then refused. After the launch record is taken the
 * child is still alive with its real waitpid gated, yet the whole budget is
 * available again, so the refund happened at classification and not at the
 * reap. Every extra reservation is rolled back and spawns nothing.
 *
 * The same classification must also physically return the three launch-storage
 * blocks, not only their accounting: the arena, pointer block and stage
 * metadata recorded before submission are matched against real free() calls
 * while the original child's waitpid is still gated.
 */
static void launch_bytes(const char *helper) {
    int32_t error = 0;
    const int64_t capacity = 4096;
    void *engine = ol_proc_new(2, capacity, &error);
    check(engine && error == 0, "create launch-byte engine");
    const int wake = bridge(engine);
    const char *one[] = { "wait-eof" };
    const int64_t entries = vector_entries(one, 1, NULL);
    const int64_t full = capacity - ol_proc_launch_bytes(1, 0, entries);
    check(ol_proc_launch_bytes(1, full, entries) == capacity, "the filler charge is exactly the budget");
    const int spawn_base = atomic_load(&spawned);
    void *filler = ol_proc_plan_new(engine, 140, 1, full, entries, &error);
    check(filler && error == 0, "fill the byte quota, leaving one unused PID slot");
    check(ol_proc_plan_new(engine, 141, 1, 1, 0, &error) == NULL && error == -EAGAIN,
          "the filled quota refuses while a child slot is still free");
    check(ol_proc_plan_free(filler) == 0 && atomic_load(&spawned) == spawn_base,
          "rollback refunds the filler without spawning");
    gates_clear();
    const int spawn_index = atomic_load(&spawned);
    atomic_store(&auto_gate_index[0], spawn_index);
    atomic_store(&spawn_hit, 0);
    atomic_store(&spawn_open, 0);
    atomic_store(&spawn_park, 1);
    void *plan = prepare_sized(engine, 142, helper, one, 1, NULL, NULL, full);
    const int base_reaps = atomic_load(&wait_reaps);
    free_watch_arm(plan);
    check(ol_test_proc_launch_addresses(plan, NULL) == 3,
          "a NULL address array still counts the three owned launch-storage blocks");
    check(ol_proc_submit(plan) == 0, "submit the quota launch");
    spawn_park_await();
    check(ol_test_proc_launch_addresses(plan, NULL) == 3, "the in-flight launch still owns all three blocks");
    check(ol_proc_plan_new(engine, 143, 1, full, entries, &error) == NULL && error == -EAGAIN,
          "an in-flight launch still owns its whole arena charge");
    spawn_park_release();
    int64_t record[4];
    take(engine, wake, 142, record);
    check(record[1] == OL_PROC_LAUNCH && record[2] == 1 && record[3] == 0, "launch classified");
    uintptr_t cleared[3] = { 1, 1, 1 };
    check(ol_test_proc_launch_addresses(plan, cleared) == 0 &&
          cleared[0] == 0 && cleared[1] == 0 && cleared[2] == 0,
          "classification cleared the arena, pointer block and stage metadata");
    free_watch_exact("classification released each of the three blocks exactly once");
    free_watch_disarm();
    check(atomic_load(&spawned) == spawn_index + 1, "the witness window frees only launch storage");
    const int input = ol_proc_take_fd(plan, 0);
    check(input >= 3 && close(input) == 0, "the quota child exits on its own EOF");
    gate_await(0);
    check(atomic_load(&wait_reaps) == base_reaps, "no wait has reaped the quota child yet");
    void *again = ol_proc_plan_new(engine, 144, 1, full, entries, &error);
    check(again && error == 0, "classification refunded the whole budget before the reap");
    check(ol_proc_plan_free(again) == 0 && atomic_load(&spawned) == spawn_index + 1,
          "the repeated full-budget reservation spawns nothing");
    gate_release(0);
    gates_clear();
    take(engine, wake, 142, record);
    check(record[1] == OL_PROC_EXITED && record[2] == 0 && record[3] == 23, "quota child exited at EOF");
    take(engine, wake, 142, record);
    check(record[1] == OL_PROC_REAPED && record[2] == 0, "quota child reaped");
    check(ol_proc_plan_free(plan) == 0, "release the quota plan");
    check(atomic_load(&wait_reaps) == base_reaps + 1, "one real waitpid consumed the quota child");
    printf("launch-byte-reuse=1 in-flight=EAGAIN refunded-at-classification=1 freed=3/3 reaps=1\n");
    retire(engine, wake);
}

/*
 * Partial launch: two declared stages whose last executable is missing. Stage 0
 * really runs; stage 1 can never start. Classification must immediately return
 * the never-started stage's sole slot and physically free all three launch
 * blocks, while the started child still exists and its own waitpid is gated.
 * The returned slot admits exactly one fresh one-stage successor, which runs to
 * completion without the original being reaped; a second one-stage plan must
 * not also pass through that one slot.
 */
static void partial_release(const char *helper) {
    int32_t error = 0;
    void *engine = ol_proc_new(2, 65536, &error);
    check(engine && error == 0, "create partial-release engine");
    const int wake = bridge(engine);
    const char *partial_modes[] = { "wait-eof", "relay" };
    const char *one[] = { "wait-eof" };
    const int base_spawn = atomic_load(&spawned);
    const int base_reaps = atomic_load(&wait_reaps);
    gates_clear();
    atomic_store(&auto_gate_index[0], base_spawn);
    void *partial = prepare(engine, 180, helper, partial_modes, 2, NULL,
                            "/proc/self/fd/oros-process-no-such");
    free_watch_arm(partial);
    check(ol_test_proc_launch_addresses(partial, NULL) == 3,
          "both stages own the whole launch storage before submission");
    check(ol_proc_submit(partial) == 0, "submit the two-stage partial launch");
    int64_t record[4];
    take(engine, wake, 180, record);
    check(record[1] == OL_PROC_LAUNCH && record[2] == 1 && record[3] == ENOENT,
          "classification reports one started stage and the missing executable");
    check(ol_proc_take_fd(partial, 0) < 0, "a failed partial launch publishes no endpoint");
    uintptr_t cleared[3] = { 1, 1, 1 };
    check(ol_test_proc_launch_addresses(partial, cleared) == 0 &&
          cleared[0] == 0 && cleared[1] == 0 && cleared[2] == 0,
          "classification cleared the arena, pointer block and stage metadata");
    free_watch_exact("classification physically released each of the three blocks exactly once");
    free_watch_disarm();
    puts("partial-release blocks-before=3 blocks-after=0 freed=3/3");
    take_key(engine, wake, 180, record);
    check(record[1] == OL_PROC_EXITED && record[2] == 0 && record[3] == 23,
          "the retained original child exited at its own EOF");
    gate_await(0);
    check(atomic_load(&wait_reaps) == base_reaps, "the original PID is observed but not reaped");
    check(ol_test_proc_free_pids(engine) == 1,
          "the never-started stage's slot returned at classification");
    void *successor = prepare(engine, 181, helper, one, 1, NULL, NULL);
    check(ol_test_proc_free_pids(engine) == 0, "the successor took the returned slot");
    check(ol_proc_plan_new(engine, 182, 1, 8, 0, &error) == NULL && error == -EAGAIN,
          "the single returned slot admits only one racing successor");
    check(ol_proc_submit(successor) == 0, "submit the successor while the original stays unreaped");
    take_key(engine, wake, 181, record);
    check(record[1] == OL_PROC_LAUNCH && record[2] == 1 && record[3] == 0, "successor launched");
    const int input = ol_proc_take_fd(successor, 0);
    check(input >= 3 && close(input) == 0, "the successor exits on its own EOF");
    take_key(engine, wake, 181, record);
    check(record[1] == OL_PROC_EXITED && record[2] == 0 && record[3] == 23, "successor exit fact");
    take_key(engine, wake, 181, record);
    check(record[1] == OL_PROC_REAPED && record[2] == 0, "successor reaped to completion");
    check(atomic_load(&wait_reaps) == base_reaps + 1 && atomic_load(&spawned) == base_spawn + 2,
          "only the successor's real wait ran while the original was unreaped");
    stash_empty();
    puts("partial-slot-reuse=1 held=1 successor=1 racing=EAGAIN");
    gate_release(0);
    gates_clear();
    take_key(engine, wake, 180, record);
    check(record[1] == OL_PROC_REAPED && record[2] == 0, "the original PID was reaped only after release");
    check(ol_proc_plan_free(successor) == 0 && ol_proc_plan_free(partial) == 0, "release both plans");
    check(atomic_load(&wait_reaps) == base_reaps + 2, "each started child was reaped exactly once");
    puts("partial-retire original-exit=23 reaps=2 unowned=0");
    retire(engine, wake);
}

/*
 * Vector split: two stages share one declared entry budget. The first
 * preparation consumes the declared entries and the arena, so the second
 * cannot also take the full budget; the refused preparation spawns nothing.
 */
static void vector_split(const char *helper) {
    (void)helper;
    int32_t error = 0;
    void *engine = ol_proc_new(2, 4096, &error);
    check(engine && error == 0, "create vector-split engine");
    const int wake = bridge(engine);
    const int base_spawn = atomic_load(&spawned);
    void *plan = ol_proc_plan_new(engine, 170, 2, 64, 64, &error);
    check(plan && error == 0, "reserve one shared vector budget for two stages");
    check(ol_proc_stage_prepare(plan, 0, 64, 0) == 0, "the first stage takes the declared entries");
    check(ol_proc_stage_prepare(plan, 1, 1, 0) == -E2BIG,
          "the second stage cannot take the same budget twice");
    check(ol_proc_plan_free(plan) == 0 && atomic_load(&spawned) == base_spawn,
          "a refused preparation spawns nothing");
    printf("vector-split stages=2 shared=64 second=E2BIG spawns=0\n");
    retire(engine, wake);
}

/*
 * Admission priority: a charge above the whole budget is a definite over-limit
 * and must answer -E2BIG even when every PID slot, plan handle and record is
 * already occupied, so saturation never disguises a permanent refusal as
 * -EAGAIN contention. The same holds after the occupiers genuinely retire. A
 * well-formed plan that merely fits the remaining budget still answers
 * -EAGAIN, and a declaration with more entries than bytes stays -EINVAL, so
 * neither contention nor malformed input is swept into the over-limit answer.
 */
static void admission_priority(const char *helper) {
    int32_t error = 0;
    const int64_t capacity = 4096;
    const int max_children = 2;
    void *engine = ol_proc_new(max_children, capacity, &error);
    check(engine && error == 0, "create admission-priority engine");
    const int wake = bridge(engine);
    const char *modes[] = { "wait-eof" };
    const int base_spawn = atomic_load(&spawned);
    /* Well-formed shapes: entries never exceed the arena they index. */
    const int64_t fits = ol_proc_launch_bytes(1, 64, 2);
    const int64_t over = ol_proc_launch_bytes(1, capacity, 2);
    check(fits > 0 && fits < capacity, "a small stage charge fits the budget");
    check(over > capacity, "a whole-arena bundle exceeds the budget through its own overhead");
    check(ol_proc_plan_new(engine, 187, 1, 64, capacity, &error) == NULL && error == -EINVAL,
          "more declared entries than bytes is malformed, not a capacity answer");
    /* Saturate through the public path: two running children plus both live
     * plan handles and the record store the two generations consume. */
    void *a = prepare(engine, 180, helper, modes, 1, NULL, NULL);
    void *b = prepare(engine, 181, helper, modes, 1, NULL, NULL);
    int64_t record[4];
    check(ol_proc_submit(a) == 0 && ol_proc_submit(b) == 0, "submit both child-slot owners");
    take_key(engine, wake, 180, record);
    check(record[1] == OL_PROC_LAUNCH, "first owner launched");
    take_key(engine, wake, 181, record);
    check(record[1] == OL_PROC_LAUNCH, "second owner launched");
    check(ol_proc_plan_new(engine, 182, 3, 64, 2, &error) == NULL && error == -E2BIG,
          "more stages than child slots is a definite over-limit");
    check(ol_proc_plan_new(engine, 183, 1, capacity, 2, &error) == NULL && error == -E2BIG,
          "the well-formed over-limit answers -E2BIG while every slot is occupied");
    check(ol_proc_plan_new(engine, 184, 1, 64, 2, &error) == NULL && error == -EAGAIN,
          "a fitting well-formed charge under saturation still answers -EAGAIN");
    check(ol_proc_plan_new(engine, 188, 1, 64, capacity, &error) == NULL && error == -EINVAL,
          "malformed stays -EINVAL even when saturated");
    check(atomic_load(&spawned) == base_spawn + 2, "no refusal spawns a child");
    /* Genuine retirement: close both stdins, take every fact, free the plans. */
    for (int i = 0; i < 2; ++i) {
        void *plan = i == 0 ? a : b;
        const int64_t key = i == 0 ? 180 : 181;
        const int input = ol_proc_take_fd(plan, 0);
        check(input >= 3 && close(input) == 0, "owner exits on its own EOF");
        take_key(engine, wake, key, record);
        check(record[1] == OL_PROC_EXITED && record[3] == 23, "owner exit fact");
        take_key(engine, wake, key, record);
        check(record[1] == OL_PROC_REAPED, "owner reaped");
        check(ol_proc_plan_free(plan) == 0, "owner plan released");
    }
    stash_empty();
    check(ol_proc_plan_new(engine, 185, 1, capacity, 2, &error) == NULL && error == -E2BIG,
          "after genuine handle and record retirement the over-limit is still -E2BIG");
    void *admitted = ol_proc_plan_new(engine, 186, 1, 64, 2, &error);
    check(admitted && error == 0, "a fitting reservation is admitted after retirement");
    check(ol_proc_plan_free(admitted) == 0, "roll back the admission probe plan");
    printf("admission-priority saturated=E2BIG fitting=EAGAIN retired=E2BIG malformed=EINVAL\n");
    retire(engine, wake);
}

/*
 * PID credit: two siblings are gated before their real waitpid. Only the first
 * wait is released and its REAPED record is never taken, so any credit that
 * appears must come from the real reap, not from the dispatcher. One-slot
 * admission must then succeed while a two-slot plan still fails.
 */
static void pid_credit(const char *helper) {
    int32_t error = 0;
    void *engine = ol_proc_new(2, 65536, &error);
    check(engine && error == 0, "create PID-credit engine");
    const int wake = bridge(engine);
    const char *one[] = { "wait-eof" };
    const int base_spawn = atomic_load(&spawned);
    const int base_reaps = atomic_load(&wait_reaps);
    gates_clear();
    atomic_store(&auto_gate_index[0], base_spawn);
    atomic_store(&auto_gate_index[1], base_spawn + 1);
    void *first = prepare(engine, 150, helper, one, 1, NULL, NULL);
    void *second = prepare(engine, 151, helper, one, 1, NULL, NULL);
    int64_t record[4];
    check(ol_proc_submit(first) == 0 && ol_proc_submit(second) == 0, "launch both siblings");
    take_key(engine, wake, 150, record);
    check(record[1] == OL_PROC_LAUNCH, "first sibling launched");
    take_key(engine, wake, 151, record);
    check(record[1] == OL_PROC_LAUNCH, "second sibling launched");
    const int first_in = ol_proc_take_fd(first, 0);
    check(first_in >= 3 && close(first_in) == 0, "the first sibling exits on its own EOF");
    gate_await(0);
    gate_release(0);
    void *third = NULL;
    for (int i = 0; i < 2000 && third == NULL; ++i) {
        pause_ms(2);
        int32_t err = 0;
        third = ol_proc_plan_new(engine, 152, 1, 8, 0, &err);
        if (third == NULL) check(err == -EAGAIN, "only contention may refuse the retry");
    }
    check(third != NULL, "one-slot admission succeeds on the reaped credit");
    check(atomic_load(&wait_reaps) == base_reaps + 1 && stash.n == 0,
          "the credit returned from the real reap before any record was taken");
    check(ol_proc_plan_new(engine, 153, 2, 8, 0, &error) == NULL && error == -EAGAIN,
          "a two-slot plan still refuses with one credit free");
    check(ol_proc_plan_free(third) == 0 && atomic_load(&spawned) == base_spawn + 2,
          "roll back the unsubmitted reservation without spawning");
    const int second_in = ol_proc_take_fd(second, 0);
    check(second_in >= 3 && close(second_in) == 0, "the second sibling exits on its own EOF");
    gate_await(1);
    gate_release(1);
    gates_clear();
    take_key(engine, wake, 150, record);
    check(record[1] == OL_PROC_EXITED && record[3] == 23, "first sibling exit fact");
    take_key(engine, wake, 150, record);
    check(record[1] == OL_PROC_REAPED, "first sibling reaped");
    take_key(engine, wake, 151, record);
    check(record[1] == OL_PROC_EXITED && record[3] == 23, "second sibling exit fact");
    take_key(engine, wake, 151, record);
    check(record[1] == OL_PROC_REAPED, "second sibling reaped");
    stash_empty();
    check(ol_proc_plan_free(first) == 0 && ol_proc_plan_free(second) == 0, "release both siblings");
    check(atomic_load(&wait_reaps) == base_reaps + 2, "both real waitpids consumed their PIDs");
    printf("pid-credit gated=2 released=1 one-slot=admitted two-slot=EAGAIN\n");
    retire(engine, wake);
}

static void record_credit(void) {
    int32_t error = 0;
    void *engine = ol_proc_new(2, 65536, &error);
    check(engine && !error, "create two-PID record pressure engine");
    int wake = bridge(engine);
    const char *args[] = { "ignored", "ignored" };
    const int reaps = atomic_load(&wait_reaps);
    void *plans[3];
    /* Each pair leaves one LAUNCH and four wait facts in the dispatcher.
     * No take, spawn refusal or time delay can stand in for a returned PID. */
    for (int g = 0; g < 2; ++g) {
        plans[g] = prepare(engine, 200 + g, "/bin/true", args, 2, NULL, NULL);
        check(ol_proc_submit(plans[g]) == 0, "submit both original PIDs");
        while (ol_test_proc_free_pids(engine) != 2) pause_ms(1);
        check(atomic_load(&wait_reaps) == reaps + 2 * (g + 1), "each slot returned after its real waitpid");
    }
    const int64_t pipes = ol_test_proc_pipe_calls(), spawns = ol_test_proc_spawn_calls();
    const int64_t bytes = vector_bytes("/bin/false", args, 1, NULL, NULL);
    check(ol_proc_plan_new(engine, 202, 1, bytes, 2, &error) == NULL && error == -EAGAIN,
          "two free PIDs but only two of twelve record credits remain");
    check(ol_test_proc_pipe_calls() == pipes && ol_test_proc_spawn_calls() == spawns,
          "a record refusal creates no pipe and attempts no child");
    int64_t record[4];
    take(engine, wake, 200, record);
    check(record[1] == OL_PROC_LAUNCH && record[2] == 2 && record[3] == 0, "ack exactly one original record");
    plans[2] = prepare(engine, 202, "/bin/false", args, 1, NULL, NULL);
    check(ol_proc_submit(plans[2]) == 0, "one ack alone admits the identical one-stage request");
    unsigned exited[3] = {0}, reaped[3] = {0}, launched = 1;
    for (int n = 0; n < 12; ++n) {
        int found;
        while ((found = ol_proc_take(engine, record)) == 0) {
            readable(wake);
            char hints[32];
            check(read(wake, hints, sizeof(hints)) > 0, "read queue wake");
        }
        check(found == 1 && record[0] >= 200 && record[0] <= 202, "retained original generation");
        int g = (int)(record[0] - 200), stages = g == 2 ? 1 : 2;
        if (record[1] == OL_PROC_LAUNCH) {
            check(!(launched & (1u << g)) && record[2] == stages && record[3] == 0, "one actual launch per generation");
            launched |= 1u << g;
        } else {
            check((launched & (1u << g)) && record[2] >= 0 && record[2] < stages, "original stage identity");
            unsigned bit = 1u << record[2];
            if (record[1] == OL_PROC_EXITED) {
                check(!(exited[g] & bit) && record[3] == (g == 2), "new exit never overwrites an older exit");
                exited[g] |= bit;
            } else {
                check(record[1] == OL_PROC_REAPED && (exited[g] & bit) && !(reaped[g] & bit) && !record[3],
                      "one reap after each ordered exit");
                reaped[g] |= bit;
            }
        }
    }
    check(launched == 7 && reaped[0] == 3 && reaped[1] == 3 && reaped[2] == 1 &&
          atomic_load(&wait_reaps) == reaps + 5, "all five original PIDs consumed exactly once");
    for (int g = 0; g < 3; ++g) check(!ol_proc_plan_free(plans[g]), "reclaim an acknowledged generation");
    retire(engine, wake);
    puts("record-credit pids-free=2 queued=10 refusal=EAGAIN pipe2=0 spawn=0 taken=1 successor=admitted exits=0,0/0,0/1 reaps=5");
}

/*
 * ECHILD: the wrapper really consumes the target PID and then reports ECHILD,
 * exactly as a host that reaped the child would. The observed exit must be
 * preserved, no REAPED fact may appear, admission must stay fenced, and the
 * healthy sibling must remain outstanding until its own wait and join finish.
 */
static void consumed_then_echild(const char *helper) {
    int32_t error = 0;
    void *engine = ol_proc_new(2, 65536, &error);
    check(engine && error == 0, "create consumed-ECHILD engine");
    const int wake = bridge(engine);
    const char *modes[] = { "wait-eof" };
    const int base_spawn = atomic_load(&spawned);
    const int base_reaps = atomic_load(&wait_reaps);
    echild_reset();
    gates_clear();
    atomic_store(&auto_gate_index[0], base_spawn);
    atomic_store(&echild_index, base_spawn);
    void *broken = prepare(engine, 160, helper, modes, 1, NULL, NULL);
    void *healthy = prepare(engine, 161, helper, modes, 1, NULL, NULL);
    int64_t record[4];
    check(ol_proc_submit(broken) == 0, "launch the consumed target");
    take_key(engine, wake, 160, record);
    check(record[1] == OL_PROC_LAUNCH && record[2] == 1 && record[3] == 0, "consumed target launched");
    check(ol_proc_submit(healthy) == 0, "launch the healthy sibling");
    take_key(engine, wake, 161, record);
    check(record[1] == OL_PROC_LAUNCH, "healthy sibling launched");
    const int broken_in = ol_proc_take_fd(broken, 0);
    check(broken_in >= 3 && close(broken_in) == 0, "the target exits on its own EOF");
    gate_await(0);
    check(atomic_load(&wait_reaps) == base_reaps, "the wrapper has not reaped the target yet");
    check(ol_proc_plan_new(engine, 162, 1, 8, 0, &error) == NULL && error == -EAGAIN,
          "the healthy outstanding sibling still holds its credit");
    gate_release(0);
    gates_clear();
    take_key(engine, wake, 160, record);
    check(record[1] == OL_PROC_EXITED && record[2] == 0 && record[3] == 23, "observed exit preserved");
    take_key(engine, wake, 160, record);
    check(record[1] == OL_PROC_WAIT_FAILURE && record[2] == 0 && record[3] == ECHILD,
          "the consumed PID reports the observed ECHILD");
    check(atomic_load(&wait_reaps) == base_reaps + 1, "the wrapper really consumed the target PID");
    check(ol_proc_plan_new(engine, 163, 1, 8, 0, &error) == NULL && error == -ESHUTDOWN,
          "an ownership failure fences admission");
    const int healthy_in = ol_proc_take_fd(healthy, 0);
    check(healthy_in >= 3 && close(healthy_in) == 0, "the healthy sibling finishes on its own EOF");
    take_key(engine, wake, 161, record);
    check(record[1] == OL_PROC_EXITED && record[2] == 0 && record[3] == 23, "healthy sibling exit fact");
    take_key(engine, wake, 161, record);
    check(record[1] == OL_PROC_REAPED && record[2] == 0, "healthy sibling reaped");
    stash_empty();
    check(ol_proc_take(engine, record) == 0, "no REAPED fact for the consumed PID");
    check(ol_proc_plan_free(broken) == 0 && ol_proc_plan_free(healthy) == 0, "release both plans");
    /* The join must be the real one: a poisoned slot never blocks it, and the
     * healthy sibling's wait and reap had already completed before this ack. */
    void *exit_confirmation = ol_proc_request_shutdown(engine);
    check(exit_confirmation != NULL, "independent joined confirmation exists");
    check(close(wake) == 0, "close managed bridge before teardown");
    const struct timespec pause = { .tv_nsec = 1000000L };
    int outcome = 0;
    for (int i = 0; i < 5000 && (outcome = ol_proc_exit_outcome(exit_confirmation)) == 0; ++i) nanosleep(&pause, NULL);
    check(outcome == 1, "real join completed with a poisoned slot");
    check(ol_proc_ack_exit(engine) == 0, "acknowledge the join after the healthy reap");
    for (int i = 0; i < 5000 && ol_proc_destroyable(engine) == 0; ++i) nanosleep(&pause, NULL);
    check(ol_proc_destroyable(engine) == 1 && ol_proc_destroy(engine) == 0, "confirmed teardown");
    printf("consumed-echild exit=23 wait-error=%d reaped=0 sibling=joined\n", ECHILD);
}

/* Each global SIGCHLD policy runs in its own process before the main probe
 * starts any threads. Nothing changes the policy of the parent or its peers. */
static void refused_wait_policy(const char *helper, int ignored) {
    const pid_t fixture = fork();
    check(fixture >= 0, "start isolated SIGCHLD policy fixture");
    if (fixture == 0) {
        int32_t error = 0;
        void *engine = ol_proc_new(1, 4096, &error);
        check(engine && error == 0, "create isolated wait policy engine");
        const int wake = bridge(engine);
        const char *modes[] = { "wait-eof" };
        void *plan = prepare(engine, 90, helper, modes, 1, NULL, NULL);
        struct sigaction policy = { .sa_handler = ignored ? SIG_IGN : SIG_DFL,
                                    .sa_flags = ignored ? 0 : SA_NOCLDWAIT };
        sigemptyset(&policy.sa_mask);
        check(sigaction(SIGCHLD, &policy, NULL) == 0, "set isolated wait policy");
        const int64_t pipes = ol_test_proc_pipe_calls(), spawns = ol_test_proc_spawn_calls();
        const int status = ol_proc_submit(plan);
        const int64_t opened = ol_test_proc_pipe_calls() - pipes, launched = ol_test_proc_spawn_calls() - spawns;
        check(status == -EPERM && opened == 0 && launched == 0, "reject wait policy before pipe2 and spawn");
        check(ol_proc_plan_free(plan) == 0, "refused plan releases its reservation");
        retire(engine, wake);
        printf("wait-policy=%s submit=%d pipe2=%lld spawn=%lld\n", ignored ? "SIG_IGN" : "SA_NOCLDWAIT",
               status, (long long)opened, (long long)launched);
        fflush(stdout);
        _exit(0);
    }
    int status;
    pid_t waited;
    do { waited = __real_waitpid(fixture, &status, 0); } while (waited < 0 && errno == EINTR);
    check(waited == fixture && WIFEXITED(status) && WEXITSTATUS(status) == 0, "isolated wait policy fixture passed");
}

static void unexpected_wait(const char *helper) {
    int32_t error = 0;
    void *engine = ol_proc_new(1, 4096, &error);
    check(engine && error == 0, "create new original wait fixture engine");
    const int wake = bridge(engine);
    const char *modes[] = { "wait-eof" };
    void *plan = prepare(engine, 91, helper, modes, 1, NULL, NULL);
    atomic_store(&hide_original_wait, 1);
    check(ol_proc_submit(plan) == 0, "launch original wait fixture");
    int64_t record[4];
    take(engine, wake, 91, record);
    check(record[1] == OL_PROC_LAUNCH && record[2] == 1 && record[3] == 0, "wait fixture launched");
    const int input = ol_proc_take_fd(plan, 0);
    check(input >= 3 && close(input) == 0, "wait fixture exits on original EOF");
    take(engine, wake, 91, record);
    check(record[1] == OL_PROC_EXITED && record[2] == 0 && record[3] == 23, "waitid returned a real status");
    take(engine, wake, 91, record);
    check(record[1] == OL_PROC_WAIT_FAILURE && record[2] == 0 && record[3] == ECHILD,
          "unexpected ECHILD reports original failure, not REAPED");
    check(ol_proc_take(engine, record) == 0 && ol_proc_plan_free(plan) == 0, "no synthetic retirement event");
    printf("exit-before-echild exited=23 wait-error=%lld reaped=0\n", (long long)record[3]);
    retire(engine, wake);
}

static void disconnected_notification(const char *helper) {
    int32_t error = 0;
    void *engine = ol_proc_new(1, 4096, &error);
    check(engine && error == 0, "create notification failure fixture");
    const int wake = bridge(engine);
    const char *modes[] = { "wait-eof" };
    void *plan = prepare(engine, 101, helper, modes, 1, NULL, NULL);
    check(ol_proc_submit(plan) == 0, "launch child awaiting EOF independently of notification");
    int64_t record[4];
    take(engine, wake, 101, record);
    check(record[1] == OL_PROC_LAUNCH && record[2] == 1 && record[3] == 0, "notification fixture launched");
    const int input = ol_proc_take_fd(plan, 0);
    check(input >= 3, "retain child's stdin through notification failure");
    check(shutdown(wake, SHUT_WR) == 0, "real peer disconnect while original child is still held");
    uint8_t hints[64];
    ssize_t bytes;
    do { bytes = read(wake, hints, sizeof(hints)); } while (bytes > 0 || (bytes < 0 && errno == EINTR));
    check(bytes == 0, "native notifier closed its actual write side");
    const int fault = ol_proc_take_fault(engine);
    check(fault == -EPIPE && ol_proc_take_fault(engine) == 0, "report exact notification failure once");
    check(ol_proc_plan_new(engine, 102, 1, 8, 0, &error) == NULL && error == -ESHUTDOWN,
          "notification failure refuses additional plans before any exec");
    check(ol_proc_take(engine, record) == 0 && close(input) == 0, "exit was genuinely pending until EOF");
    const struct timespec pause = { .tv_nsec = 1000000 };
    while (ol_proc_take(engine, record) == 0) nanosleep(&pause, NULL);
    check(record[0] == 101 && record[1] == OL_PROC_EXITED && record[2] == 0 && record[3] == 23,
          "original exit retained despite notification failure");
    while (ol_proc_take(engine, record) == 0) nanosleep(&pause, NULL);
    check(record[0] == 101 && record[1] == OL_PROC_REAPED && record[2] == 0 && ol_proc_plan_free(plan) == 0,
          "original PID reaped and retired despite notification failure");
    printf("notify-error=%d refused=1 original-exit=23 reaped=1\n", -fault);
    retire(engine, wake);
}

int main(int argc, char **argv) {
    check(argc == 3, "absolute child executable and new fixture FIFO");
    gates_clear();
    echild_reset();
    refused_wait_policy(argv[1], 1);
    refused_wait_policy(argv[1], 0);
    /* After the forked policy fixtures: no unflushed parent line is inherited. */
    free_witness_control();
    backpressure(argv[1], argv[2]);
    stage_claim(argv[1]);
    launch_bytes(argv[1]);
    partial_release(argv[1]);
    vector_split(argv[1]);
    admission_priority(argv[1]);
    pid_credit(argv[1]);
    record_credit();
    consumed_then_echild(argv[1]);
    unexpected_wait(argv[1]);
    disconnected_notification(argv[1]);
    check(atomic_load(&gate_timeout) == 0, "no test gate reached its timeout");
    puts("PROCESS PROBE PASS");
    return 0;
}
