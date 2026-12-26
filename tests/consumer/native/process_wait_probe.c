/*
 * Native observation/reap qualification for P2-04.
 *
 * Three facts are only visible below the managed adapter, so this probe drives
 * the native ABI directly:
 *
 *   1. waitid(P_PID, ..., WEXITED|WNOWAIT) seals the exit while the separate
 *      waitpid(2) is still parked by the test gate. The exit record is already
 *      takeable, no REAPED record exists, and the observed PID still charges
 *      its slot credit. A sibling PID of the same engine is observed, reaped
 *      and credited independently while that first waitpid stays parked.
 *   2. A waitpid that really consumes the PID and then reports ECHILD is an
 *      ownership failure, never a reap: the sealed exit is not rewritten, a
 *      WAIT_FAILURE replaces the REAPED fact, the poisoned credit is not
 *      returned, admission is fenced and the native manager still joins.
 *   3. A host that reaped the PID before this engine's waitid ran produces the
 *      same ownership failure with no exit at all, so nothing is fabricated
 *      for the missing observation.
 *
 * The gate is the same qualification gate the managed scenarios use
 * (process_wait_gate.c), linked into the instrumented archive; nothing here
 * fakes a status or a reap. Ordering comes from the gate's own predicate, and
 * every deadline is only a failure bound.
 */

#define _GNU_SOURCE
#include "ol_process.h"
#include "ol_native.h"

#include <arpa/inet.h>
#include <errno.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

/* Qualification gate from process_wait_gate.c (test-only archive member). */
int ol_test_wait_gate_arm_any(void);
int ol_test_wait_gate_held(int ms);
int ol_test_wait_gate_release(void);
int ol_test_wait_gate_reaps(void);
int ol_test_wait_gate_retries(void);
int ol_test_wait_gate_lie_echild(void);
int ol_test_wait_gate_steal_before(void);

static void check(int condition, const char *what) {
    if (!condition) {
        fprintf(stderr, "process wait probe failed: %s (errno=%d)\n", what, errno);
        exit(1);
    }
}

static void readable(int fd) {
    struct pollfd poll_fd = { .fd = fd, .events = POLLIN };
    int result;
    do { result = poll(&poll_fd, 1, 5000); } while (result < 0 && errno == EINTR);
    check(result == 1 && (poll_fd.revents & POLLIN), "descriptor produced its expected data");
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

/* One `argv[0]="fixture"`, one literal mode, and the exact arena it charges. */
static void *prepare(void *engine, int64_t key, const char *helper, const char *mode) {
    const size_t path = strlen(helper) + 1;
    const size_t zero = sizeof("fixture");
    const size_t arg = strlen(mode) + 1;
    const int64_t bytes = (int64_t)(path + zero + arg);
    int32_t error = 0;
    void *plan = ol_proc_plan_new(engine, key, 1, bytes, 2, &error);
    check(plan != NULL && error == 0, "reserve one process stage");
    check(ol_proc_stage_prepare(plan, 0, 2, 0) == 0, "prepare argv before spawn");
    check(ol_proc_stage_set(plan, 0, OL_PROC_PATH, 0, (const uint8_t *)helper, (int64_t)strlen(helper)) == 0,
          "copy executable bytes");
    check(ol_proc_stage_set(plan, 0, OL_PROC_ARGUMENT, 0, (const uint8_t *)"fixture", 7) == 0,
          "copy argv[0]");
    check(ol_proc_stage_set(plan, 0, OL_PROC_ARGUMENT, 1, (const uint8_t *)mode, (int64_t)strlen(mode)) == 0,
          "copy literal mode");
    return plan;
}

/* Records of the other live generation, kept so a keyed take never drops one. */
static struct { int64_t r[16][4]; int n; } stash;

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
        check(stash.n < 16, "bounded foreign-record stash");
        memcpy(stash.r[stash.n++], got, sizeof got);
    }
}

static void retire(void *engine, int wake) {
    ol_proc_stop_admission(engine);
    ol_proc_end_dispatch(engine);
    check(close(wake) == 0, "close managed bridge");
    void *exit = ol_proc_request_shutdown(engine);
    check(exit != NULL, "independent joined confirmation exists");
    const struct timespec pause = { .tv_nsec = 1000000L };
    int outcome;
    while ((outcome = ol_proc_exit_outcome(exit)) == 0) nanosleep(&pause, NULL);
    check(outcome == 1, "the real join completed");
    check(ol_proc_ack_exit(engine) == 0, "acknowledge the join");
    for (int i = 0; i < 5000 && ol_proc_destroyable(engine) == 0; ++i) nanosleep(&pause, NULL);
    check(ol_proc_destroyable(engine) == 1 && ol_proc_destroy(engine) == 0, "confirmed teardown");
}

/*
 * The exit is sealed by waitid(WNOWAIT) while the same PID's waitpid is parked;
 * a second PID of the same engine is fully observed and reaped meanwhile.
 */
static void observer_wait(const char *helper) {
    int32_t error = 0;
    void *engine = ol_proc_new(2, 16384, &error);
    check(engine != NULL && error == 0, "prestart two reaper slots");
    const int wake = bridge(engine);
    int64_t record[4];

    check(ol_test_wait_gate_arm_any() == 0, "arm the next real waitpid");
    void *first = prepare(engine, 70, helper, "wait-eof");
    check(ol_proc_submit(first) == 0, "launch the waited original");
    take_key(engine, wake, 70, record);
    check(record[1] == OL_PROC_LAUNCH && record[2] == 1 && record[3] == 0, "original launched");
    const int first_in = ol_proc_take_fd(first, 0);
    check(first_in >= 3 && close(first_in) == 0, "original exits on its own EOF");

    check(ol_test_wait_gate_held(5000) == 1, "waitid observed the real exit before the reap");
    take_key(engine, wake, 70, record);
    check(record[1] == OL_PROC_EXITED && record[2] == 0 && record[3] == 23,
          "the sealed exit is visible while the reap is parked");
    check(ol_proc_take(engine, record) == 0, "no REAPED fact before the real waitpid ran");
    check(ol_test_wait_gate_reaps() == 0, "the parked waitpid reported no reap");
    check(ol_test_proc_free_pids(engine) == 1, "the observed-but-not-reaped PID still charges its credit");

    void *second = prepare(engine, 71, helper, "wait-eof");
    check(ol_proc_submit(second) == 0, "launch the sibling original");
    take_key(engine, wake, 71, record);
    check(record[1] == OL_PROC_LAUNCH && record[2] == 1, "sibling launched");
    const int second_in = ol_proc_take_fd(second, 0);
    check(second_in >= 3 && close(second_in) == 0, "sibling exits on its own EOF");
    take_key(engine, wake, 71, record);
    check(record[1] == OL_PROC_EXITED && record[3] == 23, "sibling exit observed");
    take_key(engine, wake, 71, record);
    check(record[1] == OL_PROC_REAPED, "sibling reaped while the parked PID stayed parked");
    check(ol_test_proc_free_pids(engine) == 1, "the sibling's credit returned without the parked one");

    check(ol_test_wait_gate_release() == 0, "release the parked waitpid");
    take_key(engine, wake, 70, record);
    check(record[1] == OL_PROC_REAPED, "the parked PID reaped after release");
    check(ol_test_wait_gate_reaps() == 1, "the selected PID was consumed exactly once");
    check(ol_test_proc_free_pids(engine) == 2, "both credits returned after the real reaps");
    check(ol_proc_plan_free(first) == 0 && ol_proc_plan_free(second) == 0, "release both plans");
    retire(engine, wake);
    printf("waitid-gated exit=23 reaped-before=0 sibling-reaped=1 parked-credit=1 released-reaps=1 free=2\n");
}

/*
 * A waitpid that consumes the PID and then reports ECHILD is not a reap: the
 * sealed exit stays, WAIT_FAILURE replaces REAPED, the credit stays charged,
 * admission fences, and the manager still joins.
 */
static void echild_after_consume(const char *helper) {
    int32_t error = 0;
    void *engine = ol_proc_new(1, 4096, &error);
    check(engine != NULL && error == 0, "prestart the ownership-fault engine");
    const int wake = bridge(engine);
    int64_t record[4];

    check(ol_test_wait_gate_arm_any() == 0, "arm the next real waitpid");
    check(ol_test_wait_gate_lie_echild() == 0, "arm the consumed-PID ECHILD report");
    void *plan = prepare(engine, 72, helper, "wait-eof");
    check(ol_proc_submit(plan) == 0, "launch the consumed original");
    take_key(engine, wake, 72, record);
    check(record[1] == OL_PROC_LAUNCH && record[2] == 1, "consumed original launched");
    const int input = ol_proc_take_fd(plan, 0);
    check(input >= 3 && close(input) == 0, "original exits on its own EOF");

    check(ol_test_wait_gate_held(5000) == 1, "the real waitpid parked after waitid");
    take_key(engine, wake, 72, record);
    check(record[1] == OL_PROC_EXITED && record[3] == 23, "the sealed exit preceded the fault");
    check(ol_proc_take(engine, record) == 0, "no REAPED before the consuming waitpid ran");
    check(ol_test_wait_gate_release() == 0, "release the consuming waitpid");
    take_key(engine, wake, 72, record);
    check(record[1] == OL_PROC_WAIT_FAILURE && record[2] == 0 && record[3] == ECHILD,
          "the consumed PID reports ECHILD, never REAPED");
    check(ol_test_wait_gate_reaps() == 1, "the wrapper genuinely consumed the PID");
    check(ol_proc_take(engine, record) == 0, "the consumed PID produced no REAPED fact");
    check(ol_test_proc_free_pids(engine) == 0, "a poisoned credit is not returned");
    check(ol_proc_plan_new(engine, 73, 1, 8, 0, &error) == NULL && error == -ESHUTDOWN,
          "an ownership failure fences admission");
    check(ol_proc_plan_free(plan) == 0, "release the retired plan");
    retire(engine, wake);
    printf("echild-consumed exit=23 wait-error=%d reaped=0 poisoned-credit=1 fenced=1\n", ECHILD);
}

/*
 * The owner reaps the PID before the engine's waitid. No exit is ever sealed,
 * so the only report is the ownership failure and the credit stays charged.
 */
static void echild_before_exit(const char *helper) {
    int32_t error = 0;
    void *engine = ol_proc_new(1, 4096, &error);
    check(engine != NULL && error == 0, "prestart the pre-exit fault engine");
    const int wake = bridge(engine);
    int64_t record[4];
    check(ol_test_wait_gate_arm_any() == 0, "arm the next real waitid");
    check(ol_test_wait_gate_steal_before() == 0, "arm the pre-exit ownership theft");
    void *plan = prepare(engine, 74, helper, "wait-eof");
    check(ol_proc_submit(plan) == 0, "launch the stolen original");
    take_key(engine, wake, 74, record);
    check(record[1] == OL_PROC_LAUNCH && record[2] == 1, "stolen original launched");
    const int input = ol_proc_take_fd(plan, 0);
    check(input >= 3 && close(input) == 0, "original exits on its own EOF");
    take_key(engine, wake, 74, record);
    check(record[1] == OL_PROC_WAIT_FAILURE && record[2] == 0 && record[3] == ECHILD,
          "a stolen exit reports only ECHILD");
    check(ol_proc_take(engine, record) == 0, "no exit or reap fact survived the theft");
    check(ol_test_wait_gate_reaps() == 1, "the owner genuinely consumed the PID");
    check(ol_test_proc_free_pids(engine) == 0, "the stolen credit is not returned");
    check(ol_proc_plan_new(engine, 75, 1, 8, 0, &error) == NULL && error == -ESHUTDOWN,
          "a pre-exit ownership failure fences admission");
    check(ol_proc_plan_free(plan) == 0, "release the stolen plan");
    retire(engine, wake);
    check(ol_test_wait_gate_retries() == 0, "the engine never retried the stolen PID before join");
    printf("echild-stolen exit=none wait-error=%d retry=0 fenced=1\n", ECHILD);
}

int main(int argc, char **argv) {
    check(argc == 2, "absolute fixture executable");
    observer_wait(argv[1]);
    stash.n = 0;
    echild_after_consume(argv[1]);
    stash.n = 0;
    echild_before_exit(argv[1]);
    puts("PROCESS WAIT PROBE PASS");
    return 0;
}
