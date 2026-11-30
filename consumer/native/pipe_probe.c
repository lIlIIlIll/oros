/*
 * OS pipe probe for the stream lane.
 *
 * A pipe is a stream but not a socket: it has a real EOF on `read`, no
 * `shutdown(2)`, and a write of more than `PIPE_BUF` may be satisfied only
 * partially even on a non-blocking descriptor. This probe checks the endpoints
 * that the one-way stream profiles exist for, and the partial-write case the
 * qualification checklist calls out by name.
 */
#define _GNU_SOURCE

#include "ol_stream.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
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

    for (int i = 0; i < 2000; i++) {
        r = ol_stream_take(engine);
        if (r != NULL) {
            return r;
        }
        usleep(1000);
    }
    return NULL;
}

static void expect(void *engine, void *expected, int want_status, int64_t want_count, const char *what)
{
    void *r = wait_record(engine);

    if (r == NULL) {
        printf("FAIL %s: no completion\n", what);
        failures++;
        return;
    }
    if (r != expected) {
        printf("FAIL %s: completion belongs to another request\n", what);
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

/* Fills the pipe until the kernel refuses, returning the bytes accepted. */
static int64_t fill(int fd)
{
    char block[4096];
    int64_t total = 0;

    memset(block, 'F', sizeof(block));
    for (;;) {
        ssize_t n = write(fd, block, sizeof(block));

        if (n > 0) {
            total += (int64_t)n;
            continue;
        }
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            return total;
        }
        return -1;
    }
}

int main(void)
{
    int fds[2];
    int pipe_buf;
    void *engine;
    void *writer;
    void *reader;
    void *req;
    int64_t filled;
    char drain[8192];

    /* Line-buffered: a probe must show where it stopped even if it is killed. */
    setvbuf(stdout, NULL, _IOLBF, 0);
    ol_stream_trace_set(3);
    pipe_buf = ol_test_pipe_buf();
    check(pipe_buf > 0, "PIPE_BUF is reported by the platform");
    check(ol_test_pipe(fds) == 0, "an OS pipe was created non-blocking");

    engine = ol_stream_engine_new();
    check(engine != NULL, "stream engine started");

    /* ---- Write-only end: WriteSeq, ShutdownWrite, Close, no read side. ---- */
    writer = ol_stream_from_fd(engine, fds[1]);
    check(writer != NULL, "the write end was adopted");

    /*
     * Partial write. The checklist forbids proving this with a request of at
     * most PIPE_BUF, because the kernel satisfies those atomically. So the
     * request must exceed PIPE_BUF and the pipe must accept only part of it.
     */
    /*
     * Fill, then make a small amount of room, then submit a request larger
     * than the room. Reading here is essential: a full non-blocking pipe never
     * reports POLLOUT, so without making room the write would simply wait.
     */
    filled = fill(fds[1]);
    check(filled > 0, "the pipe was filled to capacity");
    {
        /*
         * Linux only satisfies part of an over-sized non-blocking pipe write
         * when the free space reaches PIPE_BUF; with less it returns EAGAIN and
         * writes nothing. Measured: free=1024..2048 with 8192 requested gives
         * EAGAIN, free=4096 gives exactly 4096. So free one PIPE_BUF.
         */
        ssize_t drained = read(fds[0], drain, (size_t)pipe_buf);

            check(drained == pipe_buf, "exactly one PIPE_BUF of room was made free");
    }
    req = ol_stream_request_new(writer, OL_SOP_WRITE, 2 * (int64_t)pipe_buf, 1);
    check(req != NULL, "a write larger than PIPE_BUF was allocated");
    /* Distinguishable from the filler, so the peer's content check is real. */
    memset(ol_stream_request_buffer(req), 'W', (size_t)(2 * (int64_t)pipe_buf));
    check(ol_stream_submit(engine, req) == 0, "the oversized write was submitted");
    {
        void *record = wait_record(engine);
        int64_t count;

        check(record == req, "the partial write completed");
        count = record == NULL ? -1 : ol_stream_request_count(record);
        /*
         * The short amount is the real `write` return: greater than zero and
         * strictly less than the requested size. Both bounds are asserted so a
         * "filled it completely" or "wrote nothing" result fails.
         */
        printf("%s partial write 0 < %lld < %lld (PIPE_BUF=%d)\n",
               (count > 0 && count < 2 * (int64_t)pipe_buf) ? "ok  " : "FAIL", (long long)count,
               (long long)(2 * (int64_t)pipe_buf), pipe_buf);
        if (!(count > 0 && count < 2 * (int64_t)pipe_buf)) {
            failures++;
        }
        /*
         * The pipe still holds the filler ahead of the written bytes. Drain it
         * first, then read exactly the accepted prefix and check its content:
         * a length-only check would also pass on filler.
         */
        {
            /* Everything still queued ahead of the accepted prefix is filler. */
            int64_t filler = filled - pipe_buf;
            int64_t skipped = 0;
            size_t got = 0;
            int matched = 1;
            size_t i;

            /*
             * A pipe read returns whatever is queued, including the written
             * prefix that follows the filler, so the read length must be
             * bounded by what is left to skip. Reading sizeof(drain) here
             * consumes the prefix as well and the content check then sees
             * nothing.
             */
            while (skipped < filler) {
                size_t want = sizeof(drain);
                int64_t left = filler - skipped;

                if ((int64_t)want > left) {
                    want = (size_t)left;
                }
                {
                    ssize_t n = read(fds[0], drain, want);

                    if (n <= 0) {
                        break;
                    }
                    skipped += (int64_t)n;
                }
            }
            if (skipped != filler) {
                printf("FAIL peer could not skip the filler (%lld of %lld)\n",
                       (long long)skipped, (long long)filler);
                failures++;
            }
            /* Now the accepted prefix is at the head of the pipe. */
            while (count > 0 && (int64_t)got < count) {
                ssize_t n = read(fds[0], drain, sizeof(drain));

                if (n <= 0) {
                    break;
                }
                for (i = 0; i < (size_t)n; i++) {
                    if (drain[i] != 'W') {
                        matched = 0;
                    }
                }
                got += (size_t)n;
            }
            printf("%s peer sees the accepted prefix (%zu bytes, content=written)\n",
                   (got == (size_t)count && matched) ? "ok  " : "FAIL", got);
            if (got != (size_t)count || !matched) {
                failures++;
            }
        }
        ol_stream_ack(engine, record);
        ol_stream_request_free(record);
    }

    /* Drain the rest so the half-close test starts from an empty pipe. */
    while (read(fds[0], drain, sizeof(drain)) > 0) {
    }

    /*
     * Half-close on a pipe releases the write end this binding owns. The read
     * end stays open, so EOF appears only after the remaining bytes are read.
     */
    req = ol_stream_request_new(writer, OL_SOP_SHUTDOWN_WRITE, 0, 2);
    ol_stream_submit(engine, req);
    expect(engine, req, 0, 0, "half-close released the owned write end");
    {
        char got;
        ssize_t n = read(fds[0], &got, 1);

        check(n == 0, "the peer reached EOF after the write end was released");
    }

    /*
     * On a pipe the half-close *is* the release of the owned write end: there
     * is no `shutdown(2)` for a pipe, so the descriptor is gone already. A new
     * request on that endpoint must therefore be refused rather than silently
     * reusing or duplicating the release.
     */
    check(ol_stream_released_fd(writer) == (int64_t)fds[1], "the half-close released the owned write descriptor");
    {
        void *again = ol_stream_request_new(writer, OL_SOP_CLOSE, 0, 3);

        printf("%s a request on the released write end is refused (errno=%d)\n",
               again == NULL ? "ok  " : "FAIL", errno);
        if (again != NULL) {
            failures++;
            ol_stream_request_free(again);
        }
    }

    /* ---- Read-only end: ReadSeq, Close, no write side. ---- */
    check(ol_test_pipe(fds) == 0, "a second pipe was created");
    reader = ol_stream_from_fd(engine, fds[0]);
    check(reader != NULL, "the read end was adopted");

    check(write(fds[1], "cd", 2) == 2, "the fixture wrote two bytes into the pipe");
    req = ol_stream_request_new(reader, OL_SOP_READ, 8, 4);
    ol_stream_submit(engine, req);
    expect(engine, req, 0, 2, "the read end received the prefix");

    /* Closing the write end is the only way a pipe reader sees EOF. */
    close(fds[1]);
    req = ol_stream_request_new(reader, OL_SOP_READ, 8, 5);
    ol_stream_submit(engine, req);
    expect(engine, req, 0, 0, "EOF arrives when the last write end closes");

    req = ol_stream_request_new(reader, OL_SOP_CLOSE, 0, 6);
    ol_stream_submit(engine, req);
    expect(engine, req, 0, 0, "closing the read end succeeded");

    check(ol_stream_engine_free(engine) == 0, "engine freed after the queue drained");
    printf("%s\n", failures == 0 ? "PIPE PROBE PASS" : "PIPE PROBE FAIL");
    return failures == 0 ? 0 : 1;
}
