/*
 * Notification failure on the stream lane.
 *
 * The wake channel is a hint: completions live in a queue that the poll thread
 * also re-examines every round. Breaking the channel must therefore cost one
 * round, not a record — and, because the wake is written from the caller's
 * thread, it must not be able to terminate the process with SIGPIPE.
 *
 * This probe disconnects the command-channel writer and then submits work.
 * The expected EBADF is latched, and the dispatcher can still take each result.
 */
#define _GNU_SOURCE

#include "ol_stream.h"
#include "ol_native.h"

#include <errno.h>
#include <poll.h>
#include <stdatomic.h>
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
    if (ol_test_stream_wait_queue(engine, 1, 0, 3000) != 1) {
        return NULL;
    }
    return ol_stream_take(engine);
}

static int coalesced_wake(void)
{
    int sv[2], peer[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0 ||
        socketpair(AF_UNIX, SOCK_STREAM, 0, peer) != 0) {
        perror("socketpair");
        return 2;
    }
    void *engine = ol_test_stream_engine_new(3);
    if (engine == NULL) {
        return 2;
    }
    void *stream = ol_stream_from_fd(engine, sv[0], NULL);
    void *other = ol_stream_from_fd(engine, peer[0], NULL);
    if (stream == NULL || other == NULL) {
        return 2;
    }
    void *held = ol_stream_request_new(stream, OL_SOP_READ, 1, 40);
    void *writes[2] = {ol_stream_request_new(stream, OL_SOP_WRITE, 1, 41),
                       ol_stream_request_new(other, OL_SOP_WRITE, 1, 42)};
    if (held == NULL || writes[0] == NULL || writes[1] == NULL ||
        ol_test_stream_read_barrier_arm() != 0 || ol_stream_submit(engine, held) != 0 ||
        write(sv[1], "h", 1) != 1 || ol_test_stream_read_barrier_wait(3000) != 1) {
        return 2;
    }
    check(ol_stream_take_dispatch(engine) == NULL && ol_test_stream_read_barrier_bytes() == 1,
          "empty dispatcher queue is observed while a confirmed read has not posted");
    int hints = ol_test_stream_saturate_wake(engine);
    check(hints > 1, "real command socket filled with duplicate hints");
    for (int i = 0; i < 2; i++) {
        ol_stream_request_buffer(writes[i])[0] = (unsigned char)('a' + i);
        if (ol_stream_submit(engine, writes[i]) != 0) {
            return 2;
        }
    }
    check(ol_test_notify_broken(engine) == 0 && ol_stream_take_dispatch(engine) == NULL,
          "two saturated wakes did not fault or fabricate a completion");
    if (ol_test_stream_read_barrier_resume() != 0) {
        return 2;
    }
    void *requests[3] = {held, writes[0], writes[1]};
    for (int i = 0; i < 3; i++) {
        void *r = wait_record(engine);
        if (r != requests[i]) {
            return 2;
        }
        check(ol_stream_request_status(r) == 0 && ol_stream_request_count(r) == 1 &&
              ol_stream_request_later_count(r) == 0, "coalesced wake settles its own original generation once");
        if (i == 0) {
            check(ol_stream_request_buffer(r)[0] == 'h', "racing post delivers the confirmed read");
        }
        ol_stream_ack(engine, r);
        ol_stream_request_free(r);
    }
    char a = 0, b = 0;
    check(read(sv[1], &a, 1) == 1 && read(peer[1], &b, 1) == 1 && a == 'a' && b == 'b',
          "deferred wakes delivered one distinct byte to each peer");
    struct ol_test_stream_read_probe before;
    check(ol_test_stream_read_probe_snapshot(engine, &before) == 0 &&
          ol_test_stream_wait_idle_round(engine, before.idle_rounds, 3000) == 1 &&
          ol_stream_take_dispatch(engine) == NULL && ol_test_notify_broken(engine) == 0,
          "drained duplicate hints did not create data, EOF, or a fault");
    ol_stream_release(stream);
    ol_stream_release(other);
    close(sv[0]);
    close(peer[0]);
    close(sv[1]);
    close(peer[1]);
    if (ol_stream_engine_free(engine) != 0) {
        return 2;
    }
    printf("coalesced hints=%d deferred=2 completed=40,41,42 fault=0 empty=1 peer=ab\n", hints);
    return 0;
}

/* Observe real TCP hints independently of the queue; a hint is not a record. */
static int bridge_read(int fd)
{
    struct pollfd ready = { .fd = fd, .events = POLLIN };
    unsigned char byte;
    if (poll(&ready, 1, 3000) != 1) {
        return -ETIMEDOUT;
    }
    const ssize_t count = recv(fd, &byte, 1, MSG_DONTWAIT);
    return count == 1 ? byte : (count == 0 ? 0 : -errno);
}

static int bridge_connect(void *engine, int invalid)
{
    const int fd = ol_test_tcp_connect(ol_stream_engine_port(engine));
    if (fd < 0) {
        return -1;
    }
    unsigned char token[OL_TOKEN_BYTES];
    for (int i = 0; i < OL_TOKEN_BYTES; i++) {
        token[i] = (unsigned char)ol_stream_engine_token(engine, i);
    }
    token[0] ^= invalid;
    if (send(fd, token, sizeof(token), MSG_NOSIGNAL) != (ssize_t)sizeof(token)) {
        close(fd);
        return -1;
    }
    return fd;
}

static int startup_shutdown(void)
{
    for (int phase = OL_TEST_STREAM_AUTH_ACCEPTED; phase <= OL_TEST_STREAM_AUTH_ACKNOWLEDGED; phase++) {
        void *engine = ol_stream_engine_new(1);
        if (engine == NULL || ol_test_stream_lifecycle_barrier_arm(engine, phase) != 0) {
            return 2;
        }
        const int port = ol_stream_engine_port(engine);
        const int before_auth = phase == OL_TEST_STREAM_AUTH_ACCEPTED;
        const int fd = before_auth ? ol_test_tcp_connect(port) : bridge_connect(engine, 0);
        if (fd < 0 || (!before_auth && bridge_read(fd) != 'A') || ol_test_exit_barrier_wait(engine, 3000) != 1) {
            return 2;
        }
        if (before_auth) {
            void *exit_control = ol_stream_engine_request_shutdown(engine);
            if (ol_stream_exit_outcome(exit_control) != 0) {
                return 2;
            }
        } else {
            /* The client can finish immediately after A, before notify_fd is set. */
            ol_stream_end_dispatch(engine);
        }
        if (ol_test_exit_barrier_resume(engine) != 0 || bridge_read(fd) != 0 ||
            ol_stream_engine_free(engine) != 0 || ol_test_tcp_connect(port) >= 0) {
            return 2;
        }
        close(fd);
    }
    puts("completion startup accepted=stopped post-ack=closed joined=2 listeners=closed");
    return 0;
}

static int startup_command_failure(void)
{
    void *engine = ol_stream_engine_new(1);
    if (engine == NULL ||
        ol_test_stream_lifecycle_barrier_arm(engine, OL_TEST_STREAM_AUTH_ACKNOWLEDGED) != 0) {
        return 2;
    }
    int bridge = bridge_connect(engine, 0);
    int pair[2];
    if (bridge < 0 || bridge_read(bridge) != 'A' || ol_test_exit_barrier_wait(engine, 3000) != 1 ||
        socketpair(AF_UNIX, SOCK_STREAM, 0, pair) != 0) {
        return 2;
    }
    void *endpoint = ol_stream_from_fd(engine, pair[0], NULL);
    void *request = ol_stream_request_new(endpoint, OL_SOP_WRITE, 1, 60);
    if (request == NULL || ol_test_stream_fail_next_command(engine) != 1) { return 2; }
    ol_stream_request_buffer(request)[0] = 'k';
    if (ol_stream_submit(engine, request) != 0 || ol_test_notify_broken(engine) != 1 ||
        ol_test_exit_barrier_resume(engine) != 0 || bridge_read(bridge) != 0 ||
        ol_stream_take_notify_fault(engine) != 1) {
        return 2;
    }
    void *record = wait_record(engine);
    if (record != request || ol_stream_request_status(record) != 0 || ol_stream_request_count(record) != 1) {
        return 2;
    }
    ol_stream_ack(engine, record);
    ol_stream_request_free(record);
    char got;
    if (read(pair[1], &got, 1) != 1 || got != 'k' || ol_stream_release(endpoint) != 0 ||
        ol_stream_engine_free(engine) != 0) {
        return 2;
    }
    close(pair[0]);
    close(pair[1]);
    close(bridge);
    puts("completion startup command-fault=ENOBUFS before-install=1 bridge=eof original=60,k");
    return 0;
}

static int parked_end_shutdown(void)
{
    void *engine = ol_stream_engine_new(1);
    if (engine == NULL ||
        ol_test_stream_lifecycle_barrier_arm(engine, OL_TEST_STREAM_DISPATCH_ENDED_PARK) != 0) {
        return 2;
    }
    const int bridge = bridge_connect(engine, 0);
    if (bridge < 0 || bridge_read(bridge) != 'A') {
        return 2;
    }
    ol_stream_end_dispatch(engine);
    if (bridge_read(bridge) != 0 || close(bridge) != 0 || ol_test_exit_barrier_wait(engine, 3000) != 1 ||
        ol_test_stream_fail_next_command(engine) != 1) {
        return 2;
    }
    const int recycled = ol_test_stream_completion_fd(engine);
    void *control = ol_stream_engine_request_shutdown(engine);
    if (recycled < 0 || ol_stream_exit_outcome(control) != 0 || ol_test_notify_broken(engine) != 1 ||
        ol_test_exit_barrier_resume(engine) != 0 || ol_stream_engine_stop(engine) != 0 ||
        ol_test_stream_ack_exit_and_wait(engine) != 0 || ol_stream_engine_release(engine) != 0) {
        return 2;
    }
    int replacement[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, replacement) != 0) {
        return 2;
    }
    if (replacement[1] == recycled) {
        replacement[1] = replacement[0];
        replacement[0] = recycled;
    } else if (replacement[0] != recycled) {
        if (dup2(replacement[0], recycled) != recycled) { return 2; }
        close(replacement[0]);
        replacement[0] = recycled;
    }
    ol_stream_end_dispatch(engine);
    char got = 0;
    if (send(replacement[0], "r", 1, MSG_NOSIGNAL) != 1 || read(replacement[1], &got, 1) != 1 ||
        got != 'r' || ol_stream_engine_destroy(engine) != 0) {
        return 2;
    }
    close(replacement[0]);
    close(replacement[1]);
    puts("completion teardown parked=1 send-injected=ENOBUFS joined=1 reused-fd=r");
    return 0;
}

static int drain_bridge_filler(int fd, int remaining)
{
    while (remaining > 0) {
        struct pollfd ready = { .fd = fd, .events = POLLIN };
        unsigned char buffer[4096];
        const size_t max = remaining < (int)sizeof(buffer) ? (size_t)remaining : sizeof(buffer);
        if (poll(&ready, 1, 3000) != 1) {
            return -ETIMEDOUT;
        }
        const ssize_t n = recv(fd, buffer, max, MSG_DONTWAIT);
        if (n == 0 || (n < 0 && errno != EAGAIN && errno != EINTR)) {
            return -EIO;
        }
        for (ssize_t i = 0; i < n; i++) {
            if (buffer[i] != 0x7f) {
                return -EPROTO;
            }
        }
        if (n > 0) {
            remaining -= (int)n;
        }
    }
    return 0;
}

/* Arm only while the worker is paused after a real TCP read. The worker is
 * the sole sender on this descriptor. Queue observation synchronizes results. */
static atomic_int tracked_fd = -1;
static int first_fault;
static int filler_size;
static int sends;
static int writable_polls;
static int polls_before_first;

int __real_poll(struct pollfd *fds, nfds_t count, int timeout);
ssize_t __real_send(int fd, const void *data, size_t size, int flags);

int __wrap_poll(struct pollfd *fds, nfds_t count, int timeout)
{
    int tracked = atomic_load(&tracked_fd);
    if (tracked >= 0) {
        for (nfds_t i = 0; i < count; ++i) {
            if (fds[i].fd == tracked && (fds[i].events & POLLOUT)) {
                writable_polls++;
            }
        }
    }
    return __real_poll(fds, count, timeout);
}

static int fill_completion_socket(int fd)
{
    unsigned char filler[4096];
    memset(filler, 0x7f, sizeof(filler));
    while (filler_size < 8 * 1024 * 1024) {
        ssize_t n = __real_send(fd, filler, sizeof(filler), MSG_DONTWAIT | MSG_NOSIGNAL);
        if (n < 0 && errno == EAGAIN) { return 0; }
        if (n <= 0) { return -1; }
        filler_size += (int)n;
    }
    return -1;
}

ssize_t __wrap_send(int fd, const void *data, size_t size, int flags)
{
    if (fd == atomic_load(&tracked_fd) && fd >= 0 && ++sends == 1) {
        polls_before_first = writable_polls;
        /* Return the actual saturation result without racing an ACK. On
         * EPIPE leave the socket open: production must wake the peer itself. */
        errno = first_fault == EAGAIN && fill_completion_socket(fd) != 0 ? EIO : first_fault;
        return -1;
    }
    return __real_send(fd, data, size, flags);
}

static int take_tcp_byte(void *engine, void *request, unsigned char byte)
{
    void *record = ol_stream_take_dispatch(engine);
    if (record != request || ol_stream_request_status(record) != 0 ||
        ol_stream_request_count(record) != 1 || ol_stream_request_buffer(record)[0] != byte ||
        ol_stream_request_later_count(record) != 0) {
        return 2;
    }
    ol_stream_ack(engine, record);
    ol_stream_request_free(record);
    return 0;
}

static int tcp_first_hint(int fault)
{
    int pair[2];
    void *engine = ol_stream_engine_new(2);
    if (engine == NULL || ol_test_tcp_pair(pair, 4096) != 0) { return 2; }
    int bridge = bridge_connect(engine, 0);
    if (bridge < 0 || bridge_read(bridge) != 'A') { return 2; }
    void *stream = ol_stream_from_fd_tcp(engine, pair[0], NULL);
    if (stream == NULL || write(pair[1], "abc", 3) != 3) { return 2; }
    void *first = ol_stream_request_new(stream, OL_SOP_READ, 1, 70);
    if (first == NULL || ol_test_stream_read_barrier_arm() != 0 || ol_stream_submit(engine, first) != 0 ||
        ol_test_stream_read_barrier_wait(3000) != 1 || ol_stream_take_dispatch(engine) != NULL) { return 2; }

    first_fault = fault;
    sends = writable_polls = filler_size = 0;
    atomic_store(&tracked_fd, ol_test_stream_completion_fd(engine));
    if (ol_test_stream_read_barrier_resume() != 0 ||
        ol_test_stream_wait_queue(engine, 1, fault == EPIPE, 3000) != 1) { return 2; }
    if (fault == EPIPE) {
        if (bridge_read(bridge) != 0 || ol_stream_take_dispatch(engine) != NULL ||
            ol_stream_take_notify_fault(engine) != 1 ||
            ol_stream_notify_error(engine) != EPIPE || ol_stream_take_notify_fault(engine) != 0 ||
            take_tcp_byte(engine, first, 'a') != 0 || sends != 1) { return 2; }
    } else {
        if (fault == EAGAIN && (filler_size <= 0 || drain_bridge_filler(bridge, filler_size) != 0)) { return 2; }
        if (bridge_read(bridge) != 1 || take_tcp_byte(engine, first, 'a') != 0 ||
            sends != 2 || writable_polls == 0) { return 2; }
        /* A second post before empty observation coalesces; the third must rearm. */
        for (int i = 1; i <= 2; i++) {
            void *next = ol_stream_request_new(stream, OL_SOP_READ, 1, 70 + i);
            if (next == NULL || ol_stream_submit(engine, next) != 0 ||
                ol_test_stream_wait_queue(engine, 1, 0, 3000) != 1 ||
                (i == 2 && bridge_read(bridge) != 1) || take_tcp_byte(engine, next, 'a' + i) != 0 ||
                sends != 1 + i || ol_stream_take_dispatch(engine) != NULL) { return 2; }
        }
    }
    atomic_store(&tracked_fd, -1);
    if (polls_before_first != 0 || ol_stream_take_dispatch(engine) != NULL ||
        ol_stream_release(stream) != 0) { return 2; }
    close(pair[0]);
    close(pair[1]);
    ol_stream_end_dispatch(engine);
    if (ol_stream_engine_free(engine) != 0) { return 2; }
    close(bridge);
    return 0;
}

static int completion_bridge(void)
{
    void *rejected = ol_stream_engine_new(1);
    if (rejected == NULL) {
        return 2;
    }
    int wrong = bridge_connect(rejected, 1);
    if (wrong < 0 || bridge_read(wrong) != 0 ||
        ol_test_stream_wait_queue(rejected, 0, 1, 3000) != 1) {
        return 2;
    }
    close(wrong);
    if (ol_stream_engine_free(rejected) != 0) {
        return 2;
    }

    void *engine = ol_stream_engine_new(2);
    if (engine == NULL) {
        return 2;
    }
    ol_test_stream_hold_completion(engine, 1);
    int bridge = bridge_connect(engine, 0);
    int sv[2];
    if (bridge < 0 || bridge_read(bridge) != 'A' || socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) {
        return 2;
    }
    void *endpoint = ol_stream_from_fd(engine, sv[0], NULL);
    if (endpoint == NULL || write(sv[1], "abc", 3) != 3) {
        return 2;
    }
    void *requests[3];
    for (int round = 0; round < 2; round++) {
        const int first = round == 0 ? 0 : 2;
        const int limit = round == 0 ? 2 : 3;
        for (int i = first; i < limit; i++) {
            requests[i] = ol_stream_request_new(endpoint, OL_SOP_READ, 1, 50 + i);
            if (requests[i] == NULL || ol_stream_submit(engine, requests[i]) != 0) {
                return 2;
            }
        }
        if (round == 0) {
            if (ol_test_stream_wait_queue(engine, 2, 0, 3000) != 1) {
                return 2;
            }
            const int filler = ol_test_stream_saturate_completion(engine);
            if (filler <= 0) {
                return 2;
            }
            ol_test_stream_hold_completion(engine, 0);
            if (drain_bridge_filler(bridge, filler) != 0) {
                return 2;
            }
        }
        if (bridge_read(bridge) != 1) {
            return 2;
        }
        for (int i = first; i < limit; i++) {
            void *record = ol_stream_take_dispatch(engine);
            if (record != requests[i] || ol_stream_request_status(record) != 0 ||
                ol_stream_request_count(record) != 1 || ol_stream_request_buffer(record)[0] != 'a' + i) {
                return 2;
            }
            ol_stream_ack(engine, record);
            ol_stream_request_free(record);
        }
        char extra;
        if (ol_stream_take_dispatch(engine) != NULL ||
            recv(bridge, &extra, 1, MSG_DONTWAIT) != -1 || errno != EAGAIN) {
            return 2;
        }
    }
    if (ol_test_tcp_connect(ol_stream_engine_port(engine)) >= 0 || ol_stream_release(endpoint) != 0) {
        return 2;
    }
    close(sv[0]);
    close(sv[1]);
    ol_stream_end_dispatch(engine);
    if (bridge_read(bridge) != 0 || ol_stream_engine_free(engine) != 0) {
        return 2;
    }
    close(bridge);
    puts("completion bridge wrong-token=closed listener=closed wakes=1,1 generations=50,51,52 payload=abc empty=2");
    return 0;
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
    if (startup_shutdown() != 0) {
        fputs("FAIL completion startup did not retire correctly\n", stderr);
        return 2;
    }
    if (startup_command_failure() != 0) {
        fputs("FAIL command fault before bridge installation stranded the dispatcher\n", stderr);
        return 2;
    }
    if (parked_end_shutdown() != 0) {
        fputs("FAIL hard command failure or reused completion descriptor stranded teardown\n", stderr);
        return 2;
    }
    if (completion_bridge() != 0) {
        fputs("FAIL completion bridge did not preserve authenticated, coalesced and rearmed delivery\n", stderr);
        return 2;
    }
    if (tcp_first_hint(EAGAIN) || tcp_first_hint(EINTR) || tcp_first_hint(EPIPE)) {
        fputs("FAIL TCP first completion hint, retry, fault or rearm\n", stderr);
        return 2;
    }
    puts("TCP first hint: backpressure, interruption, disconnect and rearm passed");
    int coalesced = coalesced_wake();
    if (coalesced != 0) {
        return coalesced;
    }

    /* A socketpair stands in for a connected stream; the transport is not the point. */
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) {
        perror("socketpair");
        return 2;
    }
    engine = ol_test_stream_engine_new(4);
    check(engine != NULL, "stream engine started");
    stream = ol_stream_from_fd(engine, sv[0], NULL);
    check(stream != NULL, "endpoint adopted");

    /* --- 1. Work still completes after the channel is broken. --------------- */
    check(ol_test_break_wake(engine) == 0, "the wake channel was broken");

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
    writer = ol_stream_from_fd(engine, sv[1], NULL);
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

        if (socketpair(AF_UNIX, SOCK_STREAM, 0, dead) != 0) {
            perror("socketpair");
            return 2;
        }
        cause_stream = ol_stream_from_fd(engine, dead[0], NULL);
        check(cause_stream != NULL, "the endpoint for the cause check was adopted");
        close(dead[1]);
        check(ol_test_stream_wait_queue(engine, 0, 1, 3000) == 1, "the wake is broken and the queue was drained");

        cause_req = ol_stream_request_new(cause_stream, OL_SOP_WRITE, 2, 30);
        check(cause_req != NULL, "a failing write was allocated");
        if (cause_req != NULL) {
            int64_t child_bytes = -1;
            int child_kind = 0;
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
                printf("%s failed write status=%d first-native=%d later=%d\n",
                       (status == EPIPE && first_native == EPIPE) ? "ok  " : "FAIL", status, first_native,
                       ol_stream_request_later_count(cause_rec));
                check(status == EPIPE && first_native == EPIPE, "the closed peer causes a genuine EPIPE");
                check(ol_stream_request_failure_reason(cause_rec) == OL_STREAM_REASON_SOCKET_BROKEN_PIPE,
                      "the socket reason belongs to send, not the later wake failure");
                check(ol_stream_request_later_count(cause_rec) == 1,
                      "the broken wake was recorded as a later cause");
                check(ol_stream_request_later(cause_rec, 0, &child_kind, &child_native, &child_bytes) == 0,
                      "the later cause is readable");
                printf("%s later cause native=%d bytes=%lld\n",
                       (child_kind == -5 && child_native == EBADF && child_bytes == 0) ? "ok  " : "FAIL",
                       child_native, (long long)child_bytes);
                if (child_kind != -5 || child_native != EBADF || child_bytes != 0) {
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
    check(ol_test_stream_ack_exit_and_wait(engine) == 0 && ol_stream_engine_ready_to_release(engine) == 1,
          "the engine is destroyable with a broken channel");
    check(ol_stream_engine_release(engine) == 0, "the engine was freed with a broken channel");
    check(ol_stream_engine_destroy(engine) == 0, "the engine control was destroyed with a broken channel");
    printf("%s\n", failures == 0 ? "NOTIFY PROBE PASS" : "NOTIFY PROBE FAIL");
    return failures == 0 ? 0 : 1;
}
