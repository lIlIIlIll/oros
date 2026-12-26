/*
 * Real-kernel probe for connected-TCP option control.
 *
 * Every fact below is read back from the kernel on a real loopback connection:
 * the effective value after a set, the refusal class of an unsupported target,
 * the preserved applied prefix, and a stop that prevents a later syscall.
 *
 * The mid-batch stop is exact, not timed: this binary must link with
 * `-Wl,--wrap=setsockopt` (the wrapper is in this file), and it offers the stop
 * from the poll thread itself, after the first real syscall has returned and
 * before the batch can claim its second step. The prefix and suffix are then
 * read back with independent getsockopt calls on the same adopted descriptor.
 */
#define _GNU_SOURCE

#include "ol_stream.h"

#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static int failures;

/*
 * Mid-batch gate state. `gate_request` is published before `gate_armed`, and
 * the arm/release pair is the only synchronization this hand-off needs: only
 * the poll thread enters the wrapper.
 */
static void *gate_request;
static _Atomic int gate_fd = -1;
static _Atomic int gate_armed;
static _Atomic int gate_calls;
static _Atomic int gate_stop_result;
static _Atomic int gate_first_status;

int __real_setsockopt(int fd, int level, int name, const void *value, socklen_t length);
int __wrap_setsockopt(int fd, int level, int name, const void *value, socklen_t length)
{
    /* The real syscall runs first; only then does the stop compete for the
     * second step. A stop offered earlier would not prove the prefix rule. */
    const int status = __real_setsockopt(fd, level, name, value, length);

    if (atomic_load(&gate_armed) && fd == atomic_load(&gate_fd)) {
        const int call = atomic_fetch_add(&gate_calls, 1) + 1;
        if (call == 1) {
            atomic_store(&gate_first_status, status);
            atomic_store(&gate_stop_result,
                         ol_stream_request_stop(gate_request, OL_SSTOP_CANCELLED));
        }
    }
    return status;
}

static void check(int ok, const char *what)
{
    printf("%s %s\n", ok ? "ok  " : "FAIL", what);
    if (!ok) {
        failures++;
    }
}

static void *settle(void *engine, void *expected, const char *what)
{
    void *r = NULL;

    for (int i = 0; i < 2000; i++) {
        r = ol_stream_take(engine);
        if (r != NULL) {
            break;
        }
        usleep(1000);
    }
    if (r == NULL) {
        printf("FAIL %s: no completion\n", what);
        failures++;
        return NULL;
    }
    if (r != expected) {
        printf("FAIL %s: completion belongs to another request\n", what);
        failures++;
    }
    return r;
}

static int64_t query(void *engine, void *stream, int tag, int64_t key, int *status_out)
{
    void *r = ol_stream_tcp_query_new(stream, tag, key);
    int64_t value = -1;

    if (r == NULL) {
        check(0, "created a query request");
        return -1;
    }
    check(ol_stream_submit(engine, r) == 0, "submitted a query request");
    if (settle(engine, r, "query completion") == NULL) {
        return -1;
    }
    const int status = ol_stream_request_status(r);
    const int64_t count = ol_stream_request_count(r);
    value = ol_stream_request_value(r);
    printf("     query tag=%d status=%d count=%lld value=%lld\n", tag, status, (long long)count,
           (long long)value);
    check(count == 0, "a query completion transfers no bytes");
    if (status_out != NULL) {
        *status_out = status;
    }
    ol_stream_ack(engine, r);
    ol_stream_request_free(r);
    return value;
}

static int apply(void *engine, void *stream, const int *tags, const int64_t *values, int count, int64_t key,
                 int *failure_status)
{
    void *r = ol_stream_tcp_apply_new(stream, tags, values, count, key);

    if (r == NULL) {
        check(0, "created a setting batch");
        return -1;
    }
    check(ol_stream_submit(engine, r) == 0, "submitted a setting batch");
    if (settle(engine, r, "batch completion") == NULL) {
        return -1;
    }
    const int status = ol_stream_request_status(r);
    const int64_t count_done = ol_stream_request_count(r);
    printf("     batch status=%d count=%lld value=%lld\n", status, (long long)count_done,
           (long long)ol_stream_request_value(r));
    check(count_done == 0, "a batch completion transfers no bytes");
    if (failure_status != NULL) {
        *failure_status = status;
    }
    ol_stream_ack(engine, r);
    ol_stream_request_free(r);
    return status == 0 ? 0 : -1;
}

/* Writes a real raw setsockopt value so the probe can mark a kernel field. */
static int raw_set(int fd, int level, int name, int value)
{
    return setsockopt(fd, level, name, &value, (socklen_t)sizeof(value));
}

/* Reads a real raw getsockopt value for an independent comparison. */
static int raw_get(int fd, int level, int name)
{
    int value = -1;
    socklen_t length = (socklen_t)sizeof(value);

    if (getsockopt(fd, level, name, &value, &length) != 0) {
        return -1;
    }
    return value;
}

static void check_profile_refusals(void *engine)
{
    int fds[2];
    void *stream;
    int error = 0;

    /* A pipe is not TCP: the dedicated entry point must refuse it. */
    if (ol_test_pipe(fds) != 0) {
        check(0, "created a pipe for the profile refusal");
        return;
    }
    stream = ol_stream_from_fd_tcp(engine, fds[0], &error);
    check(stream == NULL && error == -EINVAL, "a pipe cannot be adopted as TCP");
    check(fcntl(fds[0], F_GETFL) >= 0, "the refused pipe end was left with the caller");
    if (stream != NULL) {
        ol_stream_release(stream);
    }
    close(fds[0]);
    close(fds[1]);

    /* A datagram socket is not a stream even though it is a socket. */
    {
        const int datagram = socket(AF_INET, SOCK_DGRAM, 0);
        if (datagram < 0) {
            check(0, "created a datagram socket");
            return;
        }
        stream = ol_stream_from_fd_tcp(engine, datagram, &error);
        check(stream == NULL && error == -EINVAL, "a datagram socket cannot be adopted as TCP");
        if (stream != NULL) {
            ol_stream_release(stream);
        }
        close(datagram);
    }

    /* A Unix stream socket has the duplex shape but the wrong domain. */
    {
        int pair[2];
        if (socketpair(AF_UNIX, SOCK_STREAM, 0, pair) != 0) {
            check(0, "created a Unix stream pair");
            return;
        }
        stream = ol_stream_from_fd_tcp(engine, pair[0], &error);
        check(stream == NULL && error == -EINVAL, "a Unix stream cannot be adopted as TCP");
        if (stream != NULL) {
            ol_stream_release(stream);
        }
        close(pair[0]);
        close(pair[1]);
    }
}

int main(void)
{
    int listen_fd;
    int client_fd;
    int peer_fd;
    int port = 0;
    int64_t key = 500;
    void *engine;
    void *stream;
    int status = 0;
    const int tags_noop[] = {OL_SOPT_NO_DELAY};
    const int64_t values_noop[] = {1};

    setvbuf(stdout, NULL, _IOLBF, 0);
    ol_stream_trace_set(3);

    listen_fd = ol_test_tcp_listen(&port);
    check(listen_fd >= 0 && port > 0, "listening endpoint bound to a loopback port");
    if (listen_fd < 0) {
        return 2;
    }
    peer_fd = ol_test_tcp_connect(port);
    check(peer_fd >= 0, "client connected to the listening endpoint");
    client_fd = ol_test_tcp_accept(listen_fd);
    check(client_fd >= 0, "server accepted the connection");
    close(listen_fd);
    if (peer_fd < 0 || client_fd < 0) {
        return 2;
    }

    engine = ol_test_stream_engine_new(8);
    stream = ol_stream_from_fd_tcp(engine, client_fd, NULL);
    check(stream != NULL, "adopted the connected Internet TCP socket");
    if (stream == NULL) {
        return 2;
    }

    /* 1. A query reports the real kernel value, not a cached wish. */
    {
        const int32_t before = ol_test_stream_tcp_option_calls();
        int64_t value = query(engine, stream, OL_SOPT_NO_DELAY, key++, &status);
        check(status == 0 && value == raw_get(client_fd, IPPROTO_TCP, TCP_NODELAY),
              "NoDelay query returned the real kernel value");
        check(ol_test_stream_tcp_option_calls() - before == 1,
              "a query claimed exactly one permit for its one syscall");
    }

    /* 2. A batch really changes the kernel, and the query sees the change. */
    {
        const int tags[] = {OL_SOPT_NO_DELAY, OL_SOPT_KEEP_ALIVE};
        const int64_t values[] = {1, 1};
        const int32_t before = ol_test_stream_tcp_option_calls();

        check(apply(engine, stream, tags, values, 2, key++, NULL) == 0, "applied NoDelay plus KeepAlive");
        check(ol_test_stream_tcp_option_calls() - before == 5,
              "the batch claimed one permit per real syscall (NoDelay, 3 tuning, SO_KEEPALIVE)");
        check(raw_get(client_fd, IPPROTO_TCP, TCP_NODELAY) == 1,
              "the kernel really enabled TCP_NODELAY");
        check(raw_get(client_fd, SOL_SOCKET, SO_KEEPALIVE) == 1,
              "the kernel really enabled SO_KEEPALIVE");
        check(raw_get(client_fd, IPPROTO_TCP, TCP_KEEPIDLE) == 45, "keepalive idle uses the 45s policy");
        check(raw_get(client_fd, IPPROTO_TCP, TCP_KEEPINTVL) == 5, "keepalive interval uses the 5s policy");
        check(raw_get(client_fd, IPPROTO_TCP, TCP_KEEPCNT) == 5, "keepalive count uses the 5 probe policy");
        check(query(engine, stream, OL_SOPT_NO_DELAY, key++, &status) == 1 &&
              status == 0, "the query reports the value the batch just set");
        check(query(engine, stream, OL_SOPT_KEEP_ALIVE, key++, &status) == 1 &&
              status == 0, "the keepalive query reports the enabled value");
    }

    /* 3. Buffers are applied and read back as effective kernel sizes. */
    {
        const int tags[] = {OL_SOPT_RECEIVE_BUFFER, OL_SOPT_SEND_BUFFER};
        const int64_t values[] = {65536, 65536};
        int64_t receive;
        int64_t send;

        check(apply(engine, stream, tags, values, 2, key++, NULL) == 0, "applied both socket buffers");
        receive = query(engine, stream, OL_SOPT_RECEIVE_BUFFER, key++, &status);
        check(status == 0 && receive == raw_get(client_fd, SOL_SOCKET, SO_RCVBUF),
              "receive buffer query returned the effective size");
        check(receive >= 65536, "the receive buffer reflects the requested minimum");
        send = query(engine, stream, OL_SOPT_SEND_BUFFER, key++, &status);
        check(status == 0 && send == raw_get(client_fd, SOL_SOCKET, SO_SNDBUF),
              "send buffer query returned the effective size");
    }

    /* 4. Disabling keepalive skips the tuning sub-steps and clears it. */
    {
        const int tags[] = {OL_SOPT_KEEP_ALIVE};
        const int64_t values[] = {0};
        const int32_t before = ol_test_stream_tcp_option_calls();

        check(apply(engine, stream, tags, values, 1, key++, NULL) == 0, "disabled keepalive");
        check(ol_test_stream_tcp_option_calls() - before == 1,
              "disabling keepalive skipped the tuning syscalls");
        check(raw_get(client_fd, SOL_SOCKET, SO_KEEPALIVE) == 0, "the kernel really cleared SO_KEEPALIVE");
        check(raw_get(client_fd, IPPROTO_TCP, TCP_KEEPIDLE) == 45,
              "the tuning values were left untouched by the disable");
    }

    /* 5. A refused list never reaches the endpoint: no prefix is applied. */
    {
        const int tags[] = {OL_SOPT_NO_DELAY, OL_SOPT_RECEIVE_BUFFER};
        const int64_t values[] = {0, 0};

        check(ol_stream_tcp_apply_new(stream, tags, values, 2, key++) == NULL && errno == EINVAL,
              "a non-positive buffer size is refused before submission");
        /* NoDelay is still 1 from case 2: the refused list must not have run. */
        check(raw_get(client_fd, IPPROTO_TCP, TCP_NODELAY) == 1,
              "the refused list applied no prefix, including its valid first entry");
    }

    /* 6. Duplicates and out-of-range shapes are refused at construction. */
    {
        const int dup[] = {OL_SOPT_NO_DELAY, OL_SOPT_NO_DELAY};
        const int64_t ones[] = {1, 1};
        const int bad_tag[] = {99};
        const int64_t one[] = {1};

        check(ol_stream_tcp_apply_new(stream, dup, ones, 2, key++) == NULL && errno == EINVAL,
              "a duplicate option is refused");
        check(ol_stream_tcp_apply_new(stream, bad_tag, one, 1, key++) == NULL && errno == EINVAL,
              "an unknown option tag is refused");
        check(ol_stream_tcp_query_new(stream, 99, key++) == NULL && errno == EINVAL,
              "an unknown query tag is refused");
    }

    /* 7. The ordinary constructor cannot smuggle a control request. */
    {
        check(ol_stream_request_new(stream, OL_SOP_TCP_OPTIONS, 0, key++) == NULL && errno == EINVAL,
              "the data constructor refuses the option opcode");
    }

    /* 8. A stop that wins before the claim prevents the syscall; the applied
     *    prefix of the current step is what was already committed. */
    {
        /* Ask for the opposite of the current value so an executed syscall is visible. */
        const int tags[] = {OL_SOPT_NO_DELAY};
        const int64_t ones[] = {0};
        void *r = ol_stream_tcp_apply_new(stream, tags, ones, 1, key++);
        const int32_t before = ol_test_stream_tcp_option_calls();

        check(r != NULL, "created a batch to stop");
        check(ol_stream_request_stop(r, OL_SSTOP_CANCELLED) == 1, "the stop won before submission");
        check(ol_stream_submit(engine, r) == 0, "submitted the stopped batch");
        if (settle(engine, r, "stopped batch") != NULL) {
            check(ol_stream_request_status(r) == OL_SSTOP_CANCELLED,
                  "the stopped batch reports the stop class");
            check(ol_stream_request_count(r) == 0, "the stopped batch transferred nothing");
            ol_stream_ack(engine, r);
            ol_stream_request_free(r);
        }
        check(ol_test_stream_tcp_option_calls() == before,
              "the winning stop made no option syscall at all");
        check(raw_get(client_fd, IPPROTO_TCP, TCP_NODELAY) == 1,
              "the stop prevented the syscall, so the kernel keeps its unchanged value");
    }

    /*
     * 8b. The exact mid-batch stop. Both settings are individually valid, so
     *     only the gate decides how far the batch gets: the wrapper offers the
     *     stop from the poll thread after the first real setsockopt returned.
     *     The outcome must be the applied first setting plus the untouched
     *     second one, with the stop's own class and no invented cause.
     */
    {
        const int tags[] = {OL_SOPT_NO_DELAY, OL_SOPT_KEEP_ALIVE};
        const int64_t values[] = {0, 1};
        const int no_delay_before = raw_get(client_fd, IPPROTO_TCP, TCP_NODELAY);
        const int keep_alive_before = raw_get(client_fd, SOL_SOCKET, SO_KEEPALIVE);
        const int32_t calls_before = ol_test_stream_tcp_option_calls();
        void *r;

        /*
         * Mark the tuning field with a value no policy step writes, so a
         * suffix that did run its keepalive sub-steps is visible on its own
         * rather than coinciding with the 45s policy left by an earlier case.
         */
        check(raw_set(client_fd, IPPROTO_TCP, TCP_KEEPIDLE, 37) == 0,
              "marked TCP_KEEPIDLE with a value the suffix would overwrite");
        r = ol_stream_tcp_apply_new(stream, tags, values, 2, key++);

        /* The prefix flips NoDelay and the suffix would enable keepalive, so
         * either half is visible in its own independent kernel read. */
        check(r != NULL && no_delay_before == 1 && keep_alive_before == 0,
              "the mid-batch gate starts from a distinguishable kernel state");
        gate_calls = 0;
        gate_stop_result = 0;
        gate_first_status = -1;
        gate_request = r;
        atomic_store(&gate_fd, client_fd);
        atomic_store(&gate_armed, 1);
        check(ol_stream_submit(engine, r) == 0, "submitted the gated batch");
        if (settle(engine, r, "gated batch") != NULL) {
            atomic_store(&gate_armed, 0);
            check(atomic_load(&gate_calls) == 1,
                  "the gate saw exactly one real setsockopt before the stop won");
            check(atomic_load(&gate_first_status) == 0,
                  "the first real setsockopt succeeded before the stop was offered");
            check(atomic_load(&gate_stop_result) == 1,
                  "the stop was accepted after the first syscall, not before it");
            check(ol_stream_request_status(r) == OL_SSTOP_CANCELLED,
                  "the batch reports the stop class, not the applied prefix's success");
            check(ol_stream_request_first_native(r) == 0,
                  "a host-side stop carries no invented native errno");
            check(ol_stream_request_later_count(r) == 0,
                  "a host-side stop appends no later cause");
            check(ol_stream_request_count(r) == 0, "the stopped batch reports no byte progress");
            check(ol_stream_request_value(r) == 0, "the stopped batch carries no query value");
            ol_stream_ack(engine, r);
            ol_stream_request_free(r);
        }
        atomic_store(&gate_armed, 0);
        gate_request = NULL;
        check(ol_test_stream_tcp_option_calls() - calls_before == 1,
              "the winning mid-batch stop prevented the second syscall");
        /* Independent getsockopt: prefix applied, suffix original. */
        check(raw_get(client_fd, IPPROTO_TCP, TCP_NODELAY) == 0,
              "the applied prefix reached the kernel (NoDelay 1 -> 0)");
        check(raw_get(client_fd, SOL_SOCKET, SO_KEEPALIVE) == 0,
              "the second setting's suffix never reached the kernel");
        check(raw_get(client_fd, IPPROTO_TCP, TCP_KEEPIDLE) == 37,
              "the suffix's keepalive tuning sub-steps never ran");
    }

    /*
     * 9. Options stay available after a completed write half-close; only a
     *    pending first half-close excludes them. The host enforces the pending
     *    case; here the native lane must still execute the syscall.
     */
    {
        void *r = ol_stream_request_new(stream, OL_SOP_SHUTDOWN_WRITE, 0, key++);
        const int tag[] = {OL_SOPT_NO_DELAY};
        const int64_t one[] = {1};

        check(ol_stream_submit(engine, r) == 0, "submitted the half-close");
        if (settle(engine, r, "half-close") != NULL) {
            check(ol_stream_request_status(r) == 0, "the write half-close completed");
            ol_stream_ack(engine, r);
            ol_stream_request_free(r);
        }
        check(apply(engine, stream, tag, one, 1, key++, NULL) == 0,
              "a completed half-close still allows options");
        check(raw_get(client_fd, IPPROTO_TCP, TCP_NODELAY) == 1,
              "the post-half-close option really reached the kernel");
    }

    /* 9b. Differential: the same descriptor adopted by the ordinary entry
     *     point keeps its data path but is never offered the option facet. */
    {
        int pair[2];
        void *ordinary;
        void *sample;
        int error = 0;

        if (ol_test_tcp_pair(pair, 4096) != 0) {
            check(0, "created a second real TCP pair");
        } else {
            ordinary = ol_stream_from_fd(engine, pair[0], &error);
            check(ordinary != NULL && error == 0, "the same TCP socket adopts through the ordinary entry");
            if (ordinary != NULL) {
                check(ol_stream_tcp_query_new(ordinary, OL_SOPT_NO_DELAY, key++) == NULL && errno == EINVAL,
                      "an ordinary adoption refuses the option protocol");
                check(ol_stream_tcp_apply_new(ordinary, tags_noop, values_noop, 1, key++) == NULL && errno == EINVAL,
                      "an ordinary adoption refuses an option batch");
                /* Ordinary data still works on that binding. */
                sample = ol_stream_request_new(ordinary, OL_SOP_WRITE, 1, key++);
                check(sample != NULL, "ordinary adoption still allocates data requests");
                if (sample != NULL) {
                    ol_stream_request_buffer(sample)[0] = 'z';
                    check(ol_stream_submit(engine, sample) == 0, "ordinary adoption still submits data");
                    if (settle(engine, sample, "ordinary write") != NULL) {
                        ol_stream_ack(engine, sample);
                        ol_stream_request_free(sample);
                    }
                }
                sample = ol_stream_request_new(ordinary, OL_SOP_CLOSE, 0, key++);
                check(ol_stream_submit(engine, sample) == 0, "closed the ordinary-adopted TCP endpoint");
                if (settle(engine, sample, "ordinary close") != NULL) {
                    ol_stream_ack(engine, sample);
                    ol_stream_request_free(sample);
                }
                check(ol_stream_release(ordinary) == 0, "released the ordinary-adopted endpoint");
            }
            close(pair[1]);
        }
    }

    /* 10. Adoption of a non-TCP descriptor never offers options at all. */
    check_profile_refusals(engine);

    /* 11. Close retires the endpoint with the ordinary path. */
    {
        void *r = ol_stream_request_new(stream, OL_SOP_CLOSE, 0, key++);

        check(ol_stream_submit(engine, r) == 0, "submitted the close");
        if (settle(engine, r, "close") != NULL) {
            check(ol_stream_request_status(r) == 0, "close succeeded");
            ol_stream_ack(engine, r);
            ol_stream_request_free(r);
        }
        check(ol_stream_release(stream) == 0, "released the adopted TCP endpoint");
    }
    close(peer_fd);
    check(ol_stream_engine_free(engine) == 0, "engine freed after the queue drained");

    printf("%s\n", failures == 0 ? "TCP-OPTIONS PROBE PASS" : "TCP-OPTIONS PROBE FAIL");
    return failures == 0 ? 0 : 1;
}
