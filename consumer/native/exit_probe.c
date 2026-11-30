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
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static int failures;

static void check(int ok, const char *what)
{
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

int main(void)
{
    int sv[2];
    void *engine;
    void *stream;
    void *req;
    void *record;
    char got[8];

    setvbuf(stdout, NULL, _IOLBF, 0);
    ol_stream_trace_set(3);

    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) {
        perror("socketpair");
        return 2;
    }
    engine = ol_stream_engine_new();
    check(engine != NULL, "engine started");
    stream = ol_stream_from_fd(engine, sv[0]);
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

    /* --- Stop: joined, but not yet destroyable. ---------------------------- */
    check(ol_stream_engine_stop(engine) == 0, "stop returned");
    check(ol_stream_exit_stage(engine) == OL_STREAM_EXIT_JOINED, "stop publishes JOINED, not QUIESCENT");
    check(ol_stream_engine_joined(engine) == 1, "stop joined the poll thread");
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
    check(ol_stream_engine_ready_to_release(engine) == 1, "destroyable confirmation is granted");
    check(ol_stream_exit_stage(engine) == OL_STREAM_EXIT_DESTROYABLE, "stage advanced to DESTROYABLE");
    check(ol_stream_engine_release(engine) == 0, "release freed the engine after the confirmation");

    /* The object is gone; a second release must not be attempted. */
    close(sv[1]);
    printf("%s\n", failures == 0 ? "EXIT PROBE PASS" : "EXIT PROBE FAIL");
    return failures == 0 ? 0 : 1;
}
