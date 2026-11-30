/*
 * Standalone probe for the stream lane read/write paths.
 *
 * Not part of the shipping archive: this drives the exported C ABI directly so
 * the probe thread's real behaviour is observable without the managed layer.
 */
#define _GNU_SOURCE

#include "ol_stream.h"

#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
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

static void take_settled(void *engine, void *expected, int want_status, int64_t want_count, const char *what)
{
    void *r = NULL;

    for (int i = 0; i < 400; i++) {
        r = ol_stream_take(engine);
        if (r != NULL) {
            break;
        }
        usleep(1000);
    }
    if (r == NULL) {
        printf("FAIL %s: no completion\n", what);
        failures++;
        return;
    }
    if (r != expected) {
        printf("FAIL %s: completion is not the request we submitted\n", what);
        failures++;
    }
    int status = ol_stream_request_status(r);
    int64_t count = ol_stream_request_count(r);
    printf("%s %s status=%d count=%lld\n", (status == want_status && count == want_count) ? "ok  " : "FAIL",
           what, status, (long long)count);
    if (status != want_status || count != want_count) {
        failures++;
    }
    ol_stream_ack(engine, r);
    ol_stream_request_free(r);
}

/* A socketpair gives a connected TCP-like pair without any listen/connect. */
static int make_pair(int sv[2])
{
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) {
        perror("socketpair");
        return -1;
    }
    for (int i = 0; i < 2; i++) {
        int flags = fcntl(sv[i], F_GETFL, 0);

        if (fcntl(sv[i], F_SETFL, flags | O_NONBLOCK) != 0) {
            perror("fcntl");
            return -1;
        }
    }
    return 0;
}

int main(void)
{
    int sv[2];
    void *engine;
    void *stream;
    void *req;
    char got[8];

    /*
     * A peer that has gone away turns our own write into SIGPIPE. Ignoring it
     * here keeps a wrong result a reported FAIL instead of killing the probe,
     * which would look like a crash rather than a diagnosis.
     */
    signal(SIGPIPE, SIG_IGN);
    ol_stream_trace_set(3);
    if (make_pair(sv) != 0) {
        return 2;
    }
    engine = ol_stream_engine_new();
    if (engine == NULL) {
        perror("engine");
        return 2;
    }
    stream = ol_stream_from_fd(engine, sv[0]);
    if (stream == NULL) {
        perror("from_fd");
        return 2;
    }

    /* 1. A read with no data pending stays undecided rather than reporting EOF. */
    req = ol_stream_request_new(stream, OL_SOP_READ, 2, 1);
    check(req != NULL, "read request allocated");
    check(ol_stream_submit(engine, req) == 0, "read submitted");
    usleep(150000);
    check(ol_stream_pending_done(engine) == 0, "empty socket does not decide a read");
    check(ol_stream_request_status(req) == OL_SSTATUS_NOT_DECIDED, "empty socket request still pending");

    /* 2. Two bytes become a positive prefix and decide the request. */
    check(write(sv[1], "ab", 2) == 2, "peer wrote two bytes");
    take_settled(engine, req, 0, 2, "read prefix of two bytes");

    /* 3. Real EOF: peer closes, a non-empty read succeeds with zero. */
    req = ol_stream_request_new(stream, OL_SOP_READ, 2, 2);
    check(req != NULL, "eof read request allocated");
    check(ol_stream_submit(engine, req) == 0, "eof read submitted");
    close(sv[1]);
    take_settled(engine, req, 0, 0, "real EOF is a successful zero read");

    /* 4. A write carries its real accepted amount. */
    if (make_pair(sv) != 0) {
        return 2;
    }
    stream = ol_stream_from_fd(engine, sv[0]);
    check(stream != NULL, "second endpoint adopted");
    req = ol_stream_request_new(stream, OL_SOP_WRITE, 3, 3);
    check(req != NULL, "write request allocated");
    memcpy(ol_stream_request_buffer(req), "xyz", 3);
    check(ol_stream_submit(engine, req) == 0, "write submitted");
    take_settled(engine, req, 0, 3, "write reports the accepted count");
    check(read(sv[1], got, sizeof(got)) == 3 && memcmp(got, "xyz", 3) == 0, "peer received exactly the written bytes");

    /* 5. A stop that wins before the permit leaves no system call behind. */
    req = ol_stream_request_new(stream, OL_SOP_READ, 4, 4);
    check(req != NULL, "stoppable read allocated");
    check(ol_stream_request_stop(req, OL_SSTOP_CANCELLED) != 0, "stop latched before submission");
    check(ol_stream_submit(engine, req) == 0, "stopped read submitted");
    take_settled(engine, req, OL_SSTOP_CANCELLED, 0, "stop before the permit decides Cancelled(0)");

    /* 6. Half-close ends the write direction only. */
    req = ol_stream_request_new(stream, OL_SOP_SHUTDOWN_WRITE, 0, 5);
    check(req != NULL, "half-close request allocated");
    check(ol_stream_submit(engine, req) == 0, "half-close submitted");
    take_settled(engine, req, 0, 0, "half-close succeeds");
    check(read(sv[1], got, sizeof(got)) == 0, "peer sees EOF after the half-close");
    /* The read direction is still live on this endpoint. */
    req = ol_stream_request_new(stream, OL_SOP_READ, 2, 6);
    check(req != NULL, "read after half-close allocated");
    check(write(sv[1], "cd", 2) == 2, "peer wrote into the still-open read direction");
    check(ol_stream_submit(engine, req) == 0, "read after half-close submitted");
    take_settled(engine, req, 0, 2, "read direction survived the half-close");

    /*
     * 6b. The authority-side decision yields exactly one result. A request
     * refused after the host delegated it must still be settled by the
     * authority; a second decision is rejected rather than overwriting.
     */
    {
        void *pending_req = ol_stream_request_new(stream, OL_SOP_WRITE, 1, 60);

        check(pending_req != NULL, "a request was allocated for the decide path");
        if (pending_req != NULL) {
            check(ol_stream_request_decide(pending_req, OL_SSTOP_CANCELLED, 0) == 0,
                  "the authority decided an unsubmitted request");
            check(ol_stream_request_status(pending_req) == OL_SSTOP_CANCELLED,
                  "the decided status is readable");
            check(ol_stream_request_decide(pending_req, 0, 5) != 0,
                  "a second decision is rejected");
            ol_stream_request_free(pending_req);
        }
    }

    /* 7. Close releases the descriptor exactly once. */
    req = ol_stream_request_new(stream, OL_SOP_CLOSE, 0, 7);
    check(req != NULL, "close request allocated");
    check(ol_stream_submit(engine, req) == 0, "close submitted");
    take_settled(engine, req, 0, 0, "close succeeds");
    check(ol_stream_released_fd(stream) == sv[0], "close released the adopted descriptor");
    close(sv[1]);

    check(ol_stream_engine_free(engine) == 0, "engine freed after the queue drained");
    printf("%s\n", failures == 0 ? "PROBE PASS" : "PROBE FAIL");
    return failures == 0 ? 0 : 1;
}
