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
    check(ol_test_notify_broken(engine) == 1, "the failed wake was latched, not treated as fatal");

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
