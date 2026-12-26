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

static int64_t take_settled(void *engine, void *expected, int want_status, int64_t want_count, const char *what)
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
        return -1;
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
    return count;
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

static void no_prefetch_probe(void *engine, void *stream, int peer)
{
    struct ol_test_stream_read_probe before_send = {0};
    struct ol_test_stream_read_probe after_send = {0};
    struct ol_test_stream_read_probe first_idle = {0};
    struct ol_test_stream_read_probe first_read = {0};
    struct ol_test_stream_read_probe after_first = {0};
    struct ol_test_stream_read_probe gap = {0};
    struct ol_test_stream_read_probe second_send = {0};
    struct ol_test_stream_read_probe second_idle = {0};
    struct ol_test_stream_read_probe second_read = {0};
    char first_bytes[2] = {0};
    char second_bytes[2] = {0};
    void *req;
    int wait_status;
    int64_t first_count;
    int64_t second_count;
    int64_t first_idle_rounds;
    int64_t second_idle_rounds;
    int64_t first_no_request_reads;
    int64_t second_no_request_reads;
    int64_t first_no_request_polls;
    int64_t second_no_request_polls;
    int64_t first_read_polls;
    int64_t second_read_polls;

    check(ol_test_stream_read_probe_snapshot(engine, &before_send) == 0,
          "no-prefetch initial probe snapshot");
    check(before_send.read_calls == 0 && before_send.read_poll_rounds == 0,
          "no request starts without a read registration or syscall");
    check(write(peer, "ab", 2) == 2, "peer sent first prefix before a read request");
    check(ol_test_stream_read_probe_snapshot(engine, &after_send) == 0,
          "no-prefetch first-send snapshot");
    wait_status = ol_test_stream_wait_idle_round(engine, after_send.idle_rounds, 1000);
    check(wait_status == 1, "first no-request idle round completed");
    check(ol_test_stream_read_probe_snapshot(engine, &first_idle) == 0,
          "no-prefetch first-idle snapshot");
    first_idle_rounds = first_idle.idle_rounds - after_send.idle_rounds;
    first_no_request_reads = first_idle.read_calls - before_send.read_calls;
    first_no_request_polls = first_idle.read_poll_rounds - before_send.read_poll_rounds;
    check(first_idle_rounds > 0 && first_no_request_reads == 0 && first_no_request_polls == 0,
          "first prefix waits without a read registration or syscall");

    req = ol_stream_request_new(stream, OL_SOP_READ, 2, 100);
    check(req != NULL, "first bounded read request allocated");
    check(ol_stream_request_borrow(req, (uint8_t *)first_bytes) == 0,
          "first bounded read borrows its two-byte destination");
    check(ol_stream_submit(engine, req) == 0, "first bounded read submitted");
    first_count = take_settled(engine, req, 0, 2, "first bounded read reports two bytes");
    check(first_count == 2 && memcmp(first_bytes, "ab", 2) == 0,
          "first generation consumes only the first prefix");
    check(ol_test_stream_read_probe_snapshot(engine, &first_read) == 0,
          "no-prefetch first-read snapshot");
    first_read_polls = first_read.read_poll_rounds - first_idle.read_poll_rounds;
    check(first_read.read_calls == first_idle.read_calls + 1 &&
          first_read.last_read_key == 100 && first_read.last_read_size == 2,
          "first generation performs one two-byte read syscall");
    check(first_read_polls > 0 && first_read.last_poll_key == 100 &&
          first_read.last_poll_size == 2,
          "first generation registers only its two-byte read request");

    check(ol_test_stream_read_probe_snapshot(engine, &after_first) == 0,
          "no-prefetch first-retirement snapshot");
    wait_status = ol_test_stream_wait_idle_round(engine, after_first.idle_rounds, 1000);
    check(wait_status == 1, "idle round follows first read retirement");
    check(ol_test_stream_read_probe_snapshot(engine, &gap) == 0,
          "no-prefetch inter-request snapshot");
    check(gap.read_calls == first_read.read_calls,
          "first read retirement starts a syscall-free interval");

    check(write(peer, "cd", 2) == 2, "peer sent second prefix without a read request");
    check(ol_test_stream_read_probe_snapshot(engine, &second_send) == 0,
          "no-prefetch second-send snapshot");
    wait_status = ol_test_stream_wait_idle_round(engine, second_send.idle_rounds, 1000);
    check(wait_status == 1, "second no-request idle round completed");
    check(ol_test_stream_read_probe_snapshot(engine, &second_idle) == 0,
          "no-prefetch second-idle snapshot");
    second_idle_rounds = second_idle.idle_rounds - second_send.idle_rounds;
    second_no_request_reads = second_idle.read_calls - gap.read_calls;
    second_no_request_polls = second_idle.read_poll_rounds - gap.read_poll_rounds;
    check(second_idle_rounds > 0 && second_no_request_reads == 0 && second_no_request_polls == 0,
          "second prefix waits without a read registration or syscall");

    req = ol_stream_request_new(stream, OL_SOP_READ, 2, 101);
    check(req != NULL, "second bounded read request allocated");
    check(ol_stream_request_borrow(req, (uint8_t *)second_bytes) == 0,
          "second bounded read borrows its two-byte destination");
    check(ol_stream_submit(engine, req) == 0, "second bounded read submitted");
    second_count = take_settled(engine, req, 0, 2, "second bounded read reports two bytes");
    check(second_count == 2 && memcmp(second_bytes, "cd", 2) == 0,
          "second generation consumes only the second prefix");
    check(ol_test_stream_read_probe_snapshot(engine, &second_read) == 0,
          "no-prefetch second-read snapshot");
    second_read_polls = second_read.read_poll_rounds - second_idle.read_poll_rounds;
    check(second_read.read_calls == second_idle.read_calls + 1 &&
          second_read.last_read_key == 101 && second_read.last_read_size == 2,
          "second generation performs one two-byte read syscall");
    check(second_read_polls > 0 && second_read.last_poll_key == 101 &&
          second_read.last_poll_size == 2,
          "second generation registers only its two-byte read request");

    printf("[stream] no-prefetch idle-rounds=%lld,%lld no-request-polls=%lld no-request-reads=%lld "
           "read-1=%lld:%lld:%lld poll-1=%lld:%lld:%lld "
           "read-2=%lld:%lld:%lld poll-2=%lld:%lld:%lld\n",
           (long long)first_idle_rounds, (long long)second_idle_rounds,
           (long long)(first_no_request_polls + second_no_request_polls),
           (long long)(first_no_request_reads + second_no_request_reads),
           (long long)first_read.last_read_key, (long long)first_read.last_read_size,
           (long long)first_count, (long long)first_read.last_poll_key,
           (long long)first_read.last_poll_size, (long long)first_read_polls,
           (long long)second_read.last_read_key, (long long)second_read.last_read_size,
           (long long)second_count, (long long)second_read.last_poll_key,
           (long long)second_read.last_poll_size, (long long)second_read_polls);
}

static void read_shutdown_probe(void *engine)
{
    int pair[2];
    if (ol_test_tcp_pair(pair, 4096) != 0) {
        check(0, "create TCP pair for receive shutdown");
        return;
    }
    void *stream = ol_stream_from_fd_tcp(engine, pair[0], NULL);
    if (stream == NULL) {
        check(0, "adopt TCP pair for receive shutdown");
        close(pair[0]);
        close(pair[1]);
        return;
    }
    const int before = ol_test_stream_shutdown_read_calls();
    void *refused = ol_stream_request_new(stream, OL_SOP_SHUTDOWN_READ, 0, 199);
    check(ol_stream_request_stop(refused, OL_SSTOP_TIMEOUT) == 1 &&
          ol_stream_request_decide(refused, OL_SSTOP_CLOSED, 0) == 0 &&
          ol_stream_request_status(refused) == OL_SSTOP_TIMEOUT &&
          ol_stream_request_read_shutdown_result(refused) == -1,
          "submission refusal preserves earlier timeout without executing shutdown");
    ol_stream_request_free(refused);
    const int points[] = {OL_TEST_READ_SHUTDOWN_BEFORE_CLAIM, OL_TEST_READ_SHUTDOWN_AFTER_CLAIM,
                          OL_TEST_READ_SHUTDOWN_AFTER_SYSCALL};
    const int outcomes[] = {-1, EINTR, 0};
    for (int i = 0; i < 3; ++i) {
        void *req = ol_stream_request_new(stream, OL_SOP_SHUTDOWN_READ, 0, 200 + i);
        check(req != NULL && ol_stream_request_read_shutdown_result(req) == -2,
              "undecided receive shutdown has no execution fact");
        if (i == 1) {
            check(ol_test_stream_fail_next_shutdown_read(pair[0], EINTR) == 0, "inject one interrupted shutdown");
        }
        check(ol_test_stream_read_barrier_arm_point(points[i]) == 0, "arm shutdown race");
        check(ol_stream_submit(engine, req) == 0, "submit receive shutdown");
        check(ol_test_stream_read_barrier_wait(2000) == 1, "poll thread reached shutdown race");
        check(ol_stream_request_stop(req, OL_SSTOP_CANCELLED) == 1, "stop accepted before decision");
        check(ol_test_stream_read_barrier_resume() == 0, "resume shutdown race");
        check(ol_test_stream_wait_queue(engine, 1, 0, 2000) == 1, "shutdown record queued");
        void *record = ol_stream_take(engine);
        check(record == req && record != NULL && ol_stream_request_status(record) == OL_SSTOP_CANCELLED &&
              ol_stream_request_count(record) == 0 && ol_stream_request_value(record) == 0 &&
              ol_stream_request_read_shutdown_result(record) == outcomes[i],
              "zero-progress cancellation preserves the independent shutdown outcome");
        if (record == NULL) { break; }
        if (i == 1) {
            int kind, native;
            int64_t bytes;
            check(ol_stream_request_later_count(record) == 1 &&
                  ol_stream_request_later(record, 0, &kind, &native, &bytes) == 0 &&
                  native == EINTR && bytes == 0, "interrupted shutdown retained as secondary cause");
        }
        ol_stream_ack(engine, record);
        ol_stream_request_free(record);
        check(ol_test_stream_shutdown_read_calls() == before + (i == 2), "only the final retry called SHUT_RD");
    }
    void *read_req = ol_stream_request_new(stream, OL_SOP_READ, 1, 203);
    check(ol_stream_submit(engine, read_req) == 0, "submit read after stopped successful shutdown");
    take_settled(engine, read_req, OL_SSTOP_CLOSED, 0, "receive shutdown is not natural EOF");
    check(ol_stream_release(stream) == 0, "release receive shutdown endpoint after retirement");
    close(pair[0]);
    close(pair[1]);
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
    engine = ol_test_stream_engine_new(4);
    if (engine == NULL) {
        perror("engine");
        return 2;
    }
    stream = ol_stream_from_fd(engine, sv[0], NULL);
    if (stream == NULL) {
        perror("from_fd");
        return 2;
    }
    no_prefetch_probe(engine, stream, sv[1]);
    read_shutdown_probe(engine);
    check(ol_stream_request_new(stream, OL_SOP_SHUTDOWN_READ, 0, 204) == NULL && errno == EINVAL,
          "ordinary stream cannot request TCP receive shutdown");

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
    stream = ol_stream_from_fd(engine, sv[0], NULL);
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
