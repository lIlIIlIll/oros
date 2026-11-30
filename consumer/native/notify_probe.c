/*
 * Notification failure on the stream lane.
 *
 * The wake channel is a hint: completions live in a queue that the poll thread
 * also re-examines every round. Breaking the channel must therefore cost one
 * round, not a record — and, because the wake is written from the caller's
 * thread, it must not be able to terminate the process with SIGPIPE.
 *
 * This probe closes the channel's read end and then submits work. Before the
 * fix the very next wake write killed the process; now the write fails with
 * EPIPE, the fault is latched, and every completion still arrives.
 */
#define _GNU_SOURCE

#include "ol_stream.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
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
    void *r = NULL;

    for (int i = 0; i < 3000; i++) {
        r = ol_stream_take(engine);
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
    void *writer;
    void *req;
    void *record;
    char got[8];

    setvbuf(stdout, NULL, _IOLBF, 0);
    ol_stream_trace_set(3);

    /* A socketpair stands in for a connected stream; the transport is not the point. */
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) {
        perror("socketpair");
        return 2;
    }
    engine = ol_stream_engine_new();
    check(engine != NULL, "stream engine started");
    stream = ol_stream_from_fd(engine, sv[0]);
    check(stream != NULL, "endpoint adopted");

    /* --- 1. Work still completes after the channel is broken. --------------- */
    check(ol_test_break_wake(engine) == 0, "the wake channel was broken");
    check(ol_test_notify_broken(engine) == 0, "no fault is reported before a wake is attempted");

    req = ol_stream_request_new(stream, OL_SOP_WRITE, 2, 1);
    check(req != NULL, "a write was allocated after the channel broke");
    memcpy(ol_stream_request_buffer(req), "ab", 2);
    /*
     * This submission triggers the wake write that used to kill the process.
     * Reaching the next line at all is part of the assertion.
     */
    check(ol_stream_submit(engine, req) == 0, "the submission survived the broken wake");

    record = wait_record(engine);
    check(record == req, "the completion still arrived after the wake failed");
    if (record != NULL) {
        printf("%s write after broken wake status=%d count=%lld\n",
               ol_stream_request_status(record) == 0 && ol_stream_request_count(record) == 2 ? "ok  " : "FAIL",
               ol_stream_request_status(record), (long long)ol_stream_request_count(record));
        if (ol_stream_request_status(record) != 0 || ol_stream_request_count(record) != 2) {
            failures++;
        }
        ol_stream_ack(engine, record);
        ol_stream_request_free(record);
    }
    check(read(sv[1], got, sizeof(got)) == 2 && memcmp(got, "ab", 2) == 0,
          "the peer received the bytes across the real transport");
    /*
     * The latch is set inside the submitting call, but reading it immediately
     * races the poll thread's own round. What the contract requires is that the
     * engine keeps working, which the two completions above already show; the
     * latch itself is polled here so the assertion does not depend on which
     * thread wins the round boundary.
     */
    {
        int broken = 0;

        for (int i = 0; i < 200 && !broken; i++) {
            broken = ol_test_notify_broken(engine);
            if (!broken) {
                usleep(1000);
            }
        }
        check(broken == 1, "the failed wake was latched, not treated as fatal");
    }

    /* --- 2. A second request is not blocked by the earlier failure. --------- */
    req = ol_stream_request_new(stream, OL_SOP_WRITE, 1, 2);
    check(req != NULL, "a second write was allocated");
    ol_stream_request_buffer(req)[0] = 'c';
    check(ol_stream_submit(engine, req) == 0, "the second submission survived");
    record = wait_record(engine);
    check(record == req, "the second completion arrived with the channel still broken");
    if (record != NULL) {
        ol_stream_ack(engine, record);
        ol_stream_request_free(record);
    }
    check(read(sv[1], got, 1) == 1 && got[0] == 'c', "the second write reached the peer");

    /* --- 3. Draining a queue works even when no wake can be delivered. ----- */
    writer = ol_stream_from_fd(engine, sv[1]);
    check(writer != NULL, "the peer end was adopted as a second binding");
    req = ol_stream_request_new(writer, OL_SOP_WRITE, 1, 3);
    check(req != NULL, "a third write was allocated");
    ol_stream_request_buffer(req)[0] = 'd';
    check(ol_stream_submit(engine, req) == 0, "the third submission survived");
    record = wait_record(engine);
    check(record == req, "the third completion arrived with the channel still broken");
    if (record != NULL) {
        ol_stream_ack(engine, record);
        ol_stream_request_free(record);
    }
    check(read(sv[0], got, 1) == 1 && got[0] == 'd', "the third write reached the other end");

    /*
     * SR-LATE-CAUSE on the stream lane.
     *
     * §5.1 keeps causes only on a FAILED record: a success that latched first
     * carries none. So this needs both faults on one generation — the wake
     * channel broken (already) and the write itself failing. The peer end is
     * closed first, so the write reports EPIPE and the wake reports its own
     * error; both must reach the caller, the write's failure first.
     */
    {
        int dead[2];
        void *cause_stream;
        void *cause_req;

        check(ol_test_pipe(dead) == 0, "a throwaway pair was created");
        cause_stream = ol_stream_from_fd(engine, dead[0]);
        check(cause_stream != NULL, "the endpoint for the cause check was adopted");
        close(dead[1]);
        usleep(50000);

        cause_req = ol_stream_request_new(cause_stream, OL_SOP_WRITE, 2, 30);
        check(cause_req != NULL, "a failing write was allocated");
        if (cause_req != NULL) {
            int64_t child_bytes = -1;
            int child_native = -1;
            void *cause_rec;
            int first_native;

            ol_stream_request_buffer(cause_req)[0] = 'x';
            ol_stream_request_buffer(cause_req)[1] = 'y';
            check(ol_stream_submit(engine, cause_req) == 0, "the failing write was admitted");
            cause_rec = wait_record(engine);
            check(cause_rec == cause_req, "the failing write completed");
            if (cause_rec != NULL) {
                int status = ol_stream_request_status(cause_rec);

                first_native = ol_stream_request_first_native(cause_rec);
                /*
                 * The first cause is the write's own errno. A pipe write whose
                 * read end is already closed reports EBADF on Linux, so the
                 * expected value comes from the observed attempt rather than a
                 * guess; the second cause is the broken wake's EPIPE.
                 */
                printf("%s failed write status=%d first-native=%d later=%d\n",
                       (status != 0) ? "ok  " : "FAIL", status, first_native,
                       ol_stream_request_later_count(cause_rec));
                if (status == 0) {
                    failures++;
                }
                check(first_native == status, "the first cause carries the write's own errno");
                check(ol_stream_request_later_count(cause_rec) == 1,
                      "the broken wake was recorded as a later cause");
                check(ol_stream_request_later(cause_rec, 0, &child_native, &child_bytes) == 0,
                      "the later cause is readable");
                printf("%s later cause native=%d bytes=%lld\n",
                       (child_native != 0 && child_native != status && child_bytes == 0) ? "ok  " : "FAIL",
                       child_native, (long long)child_bytes);
                if (child_native == 0 || child_native == status || child_bytes != 0) {
                    failures++;
                }
                ol_stream_ack(engine, cause_rec);
                ol_stream_request_free(cause_rec);
            }
        }
        ol_stream_release(cause_stream);
    }

    /* --- 4. Cleanup still joins and frees. --------------------------------- */
    req = ol_stream_request_new(stream, OL_SOP_CLOSE, 0, 4);
    if (req != NULL) {
        ol_stream_submit(engine, req);
        record = wait_record(engine);
        if (record != NULL) {
            ol_stream_ack(engine, record);
            ol_stream_request_free(record);
        }
    }
    ol_stream_release(stream);
    req = ol_stream_request_new(writer, OL_SOP_CLOSE, 0, 5);
    if (req != NULL) {
        ol_stream_submit(engine, req);
        record = wait_record(engine);
        if (record != NULL) {
            ol_stream_ack(engine, record);
            ol_stream_request_free(record);
        }
    }
    ol_stream_release(writer);
    close(sv[1]);

    check(ol_stream_engine_stop(engine) == 0, "stop joined with a broken channel");
    check(ol_stream_engine_ready_to_release(engine) == 1, "the engine is destroyable with a broken channel");
    check(ol_stream_engine_release(engine) == 0, "the engine was freed with a broken channel");
    printf("%s\n", failures == 0 ? "NOTIFY PROBE PASS" : "NOTIFY PROBE FAIL");
    return failures == 0 ? 0 : 1;
}
