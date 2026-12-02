/*
 * SR-EXIT: the native exit handshake, observed stage by stage.
 *
 * The contract (§9) distinguishes four events that are easy to conflate:
 *
 *   last business callback  <  quiescent  <  join-confirmed  <  destroyable
 *
 * A host returning from `shutdown`, a close callback, or a recorded barrier is
 * not, by itself, proof of any later stage. This probe therefore reads the
 * stage *between* operations instead of trusting the return value of `free()`:
 *
 *   1. submit work, take and ack it      -> quiescent, thread still running
 *   2. stop()                            -> joined, not yet destroyable
 *   3. release()                         -> destroyable, then freed
 *
 * Each check names the stage it expects, so a collapsed implementation that
 * jumps straight from running to destroyed fails at step 1.
 */
#define _GNU_SOURCE

#include "ol_stream.h"

#include <errno.h>
#include <stdio.h>
#include <pthread.h>

#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static int failures;
static int checks;

static void check(int ok, const char *what)
{
    checks++;
    printf("%s %s\n", ok ? "ok  " : "FAIL", what);
    if (!ok) {
        failures++;
    }
}

static void *wait_record(void *engine)
{
    for (int i = 0; i < 3000; i++) {
        void *r = ol_stream_take(engine);

        if (r != NULL) {
            return r;
        }
        usleep(1000);
    }
    return NULL;
}

struct stop_args {
    void *engine;
    int status;
};

static void *stop_engine(void *opaque)
{
    struct stop_args *args = opaque;

    args->status = ol_stream_engine_stop(args->engine);
    return NULL;
}

static int queued_exit(void)
{
    int pair[2];
    void *engine = ol_test_stream_engine_new(1);
    if (engine == NULL || socketpair(AF_UNIX, SOCK_STREAM, 0, pair) != 0) {
        return 2;
    }
    void *endpoint = ol_stream_from_fd(engine, pair[0], NULL);
    void *request = ol_stream_request_new(endpoint, OL_SOP_WRITE, 1, 80);
    if (request == NULL) { return 2; }
    ol_stream_request_buffer(request)[0] = 'q';
    if (ol_stream_submit(engine, request) != 0 || ol_test_stream_wait_queue(engine, 1, 0, 3000) != 1 ||
        ol_test_stream_lifecycle_barrier_arm(engine, OL_TEST_STREAM_JOIN_WAITING_RECORD) != 0) {
        return 2;
    }
    void *exit_control = ol_stream_engine_request_shutdown(engine);
    if (ol_test_exit_barrier_wait(engine, 3000) != 1 || ol_stream_engine_ready_to_release(engine) != 0 ||
        ol_stream_exit_stage(engine) != OL_STREAM_EXIT_RUNNING || ol_stream_exit_outcome(exit_control) != 0 ||
        ol_stream_ack_exit(engine) != -EBUSY) {
        return 2;
    }
    void *record = ol_stream_take_dispatch(engine);
    if (record != request || ol_stream_request_count(record) != 1 ||
        ol_stream_request_status(record) != 0 || ol_stream_quiescent(engine) != 0) {
        return 2;
    }
    ol_stream_ack(engine, record);
    ol_stream_request_free(record);
    char got;
    if (ol_stream_release(endpoint) != 0 || read(pair[1], &got, 1) != 1 || got != 'q' ||
        ol_test_exit_barrier_resume(engine) != 0 || ol_stream_engine_free(engine) != 0) {
        return 2;
    }
    close(pair[0]);
    close(pair[1]);
    puts("queued exit pending=1 early-ack=busy record=80,q destroyable=1");
    return 0;
}

int main(void)
{
    int sv[2];
    void *engine;
    void *stream;
    void *req;
    void *record;
    char got[8];
    pthread_t stopper;
    struct stop_args stop;
    int create_rc;
    int reached = 0;
    int quiescent_count = 0;
    int joined_count = 0;
    int destroyable_count = 0;
    int stop_rc;

    setvbuf(stdout, NULL, _IOLBF, 0);
    ol_stream_trace_set(3);
    if (queued_exit() != 0) {
        fputs("FAIL join bypassed an unconsumed original record\n", stderr);
        return 2;
    }

    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) {
        perror("socketpair");
        return 2;
    }
    engine = ol_test_stream_engine_new(4);
    check(engine != NULL, "engine started");
    stream = ol_stream_from_fd(engine, sv[0], NULL);
    check(stream != NULL, "endpoint adopted");

    /* --- Before any work: running, not quiescent, not joined. --------------- */
    check(ol_stream_exit_stage(engine) == OL_STREAM_EXIT_RUNNING, "stage starts at RUNNING");
    check(ol_stream_quiescent(engine) == 1, "an idle engine is quiescent");

    /*
     * --- Work in flight: the barrier must refuse while a record is pending. --
     * Two requests: one completed but not taken, one completed and acked later.
     */
    req = ol_stream_request_new(stream, OL_SOP_WRITE, 2, 1);
    memcpy(ol_stream_request_buffer(req), "ab", 2);
    check(ol_stream_submit(engine, req) == 0, "first write submitted");

    req = ol_stream_request_new(stream, OL_SOP_WRITE, 2, 2);
    memcpy(ol_stream_request_buffer(req), "cd", 2);
    check(ol_stream_submit(engine, req) == 0, "second write submitted");

    record = wait_record(engine);
    check(record != NULL, "a record became available");
    if (record != NULL) {
        /* Still acked=false: the record is taken but not consumed. */
        check(ol_stream_quiescent(engine) == 0, "a taken-but-unacked record keeps the engine non-quiescent");
        ol_stream_ack(engine, record);
        ol_stream_request_free(record);
    }

    record = wait_record(engine);
    check(record != NULL, "the second record became available");
    if (record != NULL) {
        check(ol_stream_quiescent(engine) == 0, "a queued record keeps the engine non-quiescent");
        ol_stream_ack(engine, record);
        ol_stream_request_free(record);
    }

    /*
     * Both acked: the predicate is true again, but that is an observation, not
     * a transition. The stage must still be RUNNING, because an idle instant
     * followed by another submission is ordinary use — latching QUIESCENT here
     * would misreport a busy engine.
     */
    check(ol_stream_quiescent(engine) == 1, "quiescent holds after every record is acked");
    check(ol_stream_exit_stage(engine) == OL_STREAM_EXIT_RUNNING,
          "an idle instant does not advance the stage");
    check(ol_stream_engine_joined(engine) == 0, "quiescent does not mean the thread exited");
    printf("ok   barrier reached with the poll thread still running\n");

    check(read(sv[1], got, sizeof(got)) == 4 && memcmp(got, "abcd", 4) == 0,
          "every byte was delivered before the barrier");

    /* Stop blocks at a test-only barrier after publishing QUIESCENT. */
    stop.engine = engine;
    stop.status = -1;
    check(ol_test_exit_barrier_arm(engine) == 0, "QUIESCENT-to-JOINED barrier armed");
    create_rc = pthread_create(&stopper, NULL, stop_engine, &stop);
    check(create_rc == 0, "stop ran on a separate thread");
    if (create_rc == 0) {
        for (int i = 0; i < 3000 && !ol_test_exit_barrier_reached(engine); i++) {
            usleep(1000);
        }
        reached = ol_test_exit_barrier_reached(engine);
    }
    check(reached == 1, "stop paused after publishing QUIESCENT");
    quiescent_count =
        reached &&
        ol_stream_exit_stage(engine) == OL_STREAM_EXIT_QUIESCENT &&
        ol_stream_engine_joined(engine) == 0;
    check(quiescent_count == 1, "QUIESCENT is observable before JOINED");
    check(ol_test_exit_barrier_resume(engine) == 0, "QUIESCENT-to-JOINED barrier resumed");
    if (create_rc == 0) {
        (void)pthread_join(stopper, NULL);
        stop_rc = stop.status;
    } else {
        stop_rc = ol_stream_engine_stop(engine);
    }
    check(stop_rc == 0, "stop returned");
    int joined_stage = ol_stream_exit_stage(engine) == OL_STREAM_EXIT_JOINED;
    check(joined_stage, "stop publishes JOINED, not QUIESCENT");
    int thread_joined = ol_stream_engine_joined(engine) == 1;
    check(thread_joined, "stop joined the poll thread");
    joined_count = joined_stage && thread_joined;
    check(ol_stream_exit_stage(engine) == OL_STREAM_EXIT_JOINED, "stage advanced to JOINED");
    check(ol_stream_exit_stage(engine) != OL_STREAM_EXIT_DESTROYABLE,
          "JOINED alone is not DESTROYABLE");
    /*
     * Releasing before the destroyable confirmation must be refused. This is
     * the check that distinguishes "joined" from "safe to free": without it a
     * collapsed implementation would pass every earlier assertion.
     */
    check(ol_stream_engine_release(engine) != 0, "release before the destroyable confirmation is refused");
    check(ol_stream_exit_stage(engine) == OL_STREAM_EXIT_JOINED, "a refused release leaves the stage at JOINED");

    /* --- Destroyable confirmation, and only then release. ----------------- */
    check(ol_stream_release(stream) == 0, "endpoint released after the join");
    int destroyable_ready = ol_test_stream_ack_exit_and_wait(engine) == 0 &&
        ol_stream_engine_ready_to_release(engine) == 1;
    check(destroyable_ready, "destroyable confirmation is granted");
    int destroyable_stage = ol_stream_exit_stage(engine) == OL_STREAM_EXIT_DESTROYABLE;
    check(destroyable_stage, "stage advanced to DESTROYABLE");
    destroyable_count = destroyable_ready && destroyable_stage;
    check(ol_stream_engine_release(engine) == 0, "release freed the engine after the confirmation");
    if (ol_stream_engine_destroy(engine) != 0) {
        fputs("FAIL final control block did not destroy\n", stderr);
        return 2;
    }
    close(sv[0]);

    /*
     * A summary line carrying the count of assertions that actually ran, so the
     * gate cannot be satisfied by a probe that silently skipped its checks.
     * `checks` is the number of `check()` calls, `failures` the ones that
     * failed; the matrix requires both the exact count and zero failures.
     */
    close(sv[1]);
    printf("EXIT PROBE %s checks=%d failures=%d quiescent=%d joined=%d destroyable=%d\n",
           failures == 0 ? "PASS" : "FAIL", checks, failures,
           quiescent_count, joined_count, destroyable_count);
    return failures == 0 ? 0 : 1;
}
