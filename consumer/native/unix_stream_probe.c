/*
 * Unix stream lane probe: the public ol_network ABI against the real kernel.
 *
 * This file exercises the AF_UNIX acquisition slice exactly as the managed
 * adapter will: one engine, the adopted completion read end, an abstract or
 * pathname listener, staged connect/accept requests over copied name bytes,
 * real completions, taken descriptors, exact observed names, and the ordinary
 * stop/exit handshake. Nothing here is a mock: every fact below is read from
 * the kernel through a descriptor or a name the kernel reported.
 *
 * Rules this file keeps:
 *   - One process, loopback only. No external host, no name resolution.
 *   - Waits are bounded polls of the adopted completion channel or of a state
 *     that must become true; a hang becomes a FAIL, never a sleep-based race
 *     oracle. The pathname open states are observed by polling the authority
 *     fact (ol_net_listener_state), which is what the managed dispatcher does
 *     after its hint wakes.
 *   - A record is identified by its own pointer, never by arrival order.
 *   - A pathname node is created once by this probe (the library never does)
 *     and removed once at the end by this probe.
 */
#define _GNU_SOURCE

#include "ol_network.h"

#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <limits.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#define PROBE_WAIT_MS 5000
/* A worker that is inside a VFS call can outlive the plain probe bound. */
#define PROBE_WORKER_MS 20000

static int checks;
static int failures;

static void teardown(void *engine);
/* Refused-operation provenance fixtures, defined with the other checks. */
static void bind_provenance(void);
static void dial_provenance(const char *absent_path);
#ifdef OL_TEST_PROBES
static void accept_provenance(void);
#endif

#ifdef OL_TEST_PROBES
/* Qualification-only gates, declared here because the oldest fixtures that use
 * them appear before the gate helpers. */
static int wait_actor_gate(void *engine, int32_t point, int limit_ms);
static int wait_worker_gate(void *engine, int32_t point, int limit_ms);
static int wait_listener_state(void *listener, int limit_ms);
static int wait_endpoint_closed(void *endpoint, int limit_ms);
#endif

static void check(int ok, const char *format, ...)
{
    va_list args;

    checks++;
    if (!ok) {
        failures++;
    }
    va_start(args, format);
    fprintf(ok ? stdout : stderr, "%s ", ok ? "ok" : "FAIL");
    vfprintf(ok ? stdout : stderr, format, args);
    fputc('\n', ok ? stdout : stderr);
    va_end(args);
}

static int64_t now_ms(void)
{
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (int64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000;
}

/* Bounded poll of the adopted completion read end. 1 readable, 0 timeout. */
static int wait_hint(int fd, int limit_ms)
{
    struct pollfd p = {.fd = fd, .events = POLLIN};
    const int64_t deadline = now_ms() + limit_ms;

    for (;;) {
        const int64_t remaining = deadline - now_ms();
        if (remaining <= 0) {
            return 0;
        }
        const int rc = poll(&p, 1, (int)remaining);
        if (rc > 0) {
            return 1;
        }
        if (rc < 0 && errno != EINTR) {
            return 0;
        }
    }
}

static void drain_hint(int fd)
{
    uint8_t buffer[64];
    while (recv(fd, buffer, sizeof(buffer), MSG_DONTWAIT) > 0) {
    }
}

/* Takes one record whose request is `expected`, or NULL on timeout. */
static void *wait_record(void *engine, int hint_fd, void *expected, int limit_ms)
{
    const int64_t deadline = now_ms() + limit_ms;

    for (;;) {
        void *record = ol_net_take(engine);
        while (record != NULL) {
            if (record == expected) {
                return record;
            }
            /* No other request may complete in these single-lane scenarios. */
            check(0, "unexpected record %p (wanted %p)", record, expected);
            (void)ol_net_ack(engine, record);
            (void)ol_net_free(record);
            return NULL;
        }
        if (now_ms() >= deadline) {
            return NULL;
        }
        (void)wait_hint(hint_fd, 20);
        drain_hint(hint_fd);
    }
}

/* Stages and submits one Unix connect; returns its request, or NULL. */
static void *submit_connect(void *engine, int32_t kind, const uint8_t *name, int32_t name_len,
                            int64_t key)
{
    int32_t error = 0;
    void *request = ol_net_prepare(engine, OL_NET_UNIX_CONNECT, NULL, 0, key, &error);

    if (request == NULL) {
        check(0, "connect staged (error=%d)", error);
        return NULL;
    }
    if (ol_net_request_unix_peer(request, kind, name, name_len) != 0 ||
        ol_net_submit(engine, request) != 0) {
        check(0, "connect destination staged and submitted");
        (void)ol_net_free(request);
        return NULL;
    }
    return request;
}

/* Collects up to `n` distinct expected records, tolerating completion order.
 * Returns how many of them were seen; nothing is acked here. */
static int collect_records(void *engine, int hint_fd, void *const *expected, int n, int limit_ms)
{
    int seen = 0;
    const int64_t deadline = now_ms() + limit_ms;

    while (seen < n && now_ms() < deadline) {
        void *record = ol_net_take(engine);
        while (record != NULL) {
            int index = -1;
            for (int i = 0; i < n; i++) {
                if (record == expected[i]) {
                    index = i;
                    break;
                }
            }
            if (index < 0) {
                check(0, "unexpected record %p during a multi-record wait", record);
                (void)ol_net_ack(engine, record);
                (void)ol_net_free(record);
                return seen;
            }
            seen++;
            record = ol_net_take(engine);
        }
        if (seen < n) {
            (void)wait_hint(hint_fd, 20);
            drain_hint(hint_fd);
        }
    }
    return seen;
}

/*
 * 1 only when the handle is really still pending: the open has not been
 * published and the endpoint does not yet report the real retirement. The two
 * authority calls are cheap and the window is narrowed by re-checking after the
 * second, so a harvest that lands in between is not mistaken for a pending
 * handle. 0 means the open already settled.
 */
static int pending_retirement(void *endpoint)
{
    for (int attempt = 0; attempt < 3; attempt++) {
        if (ol_net_listener_state(endpoint, NULL, NULL) != 0) {
            return 0;
        }
        if (ol_net_endpoint_closed(endpoint) == 0) {
            if (ol_net_listener_state(endpoint, NULL, NULL) == 0) {
                return 1;
            }
            return 0;
        }
    }
    return 0;
}

#ifdef OL_TEST_PROBES
/* 1 when no record arrived within the bound; keeps the engine polling. */
static int no_record_settle(void *engine, int hint_fd, int limit_ms)
{
    const int64_t deadline = now_ms() + limit_ms;

    for (;;) {
        void *record = ol_net_take(engine);
        if (record != NULL) {
            (void)ol_net_ack(engine, record);
            (void)ol_net_free(record);
            return 0;
        }
        if (now_ms() >= deadline) {
            return 1;
        }
        (void)wait_hint(hint_fd, 10);
        drain_hint(hint_fd);
    }
}
#endif /* OL_TEST_PROBES */

/* Waits for the real descriptor release, which only the harvest publishes. */
static int wait_endpoint_closed(void *endpoint, int limit_ms)
{
    const int64_t deadline = now_ms() + limit_ms;

    for (;;) {
        const int closed = ol_net_endpoint_closed(endpoint);
        if (closed != 0 || now_ms() >= deadline) {
            return closed;
        }
        (void)poll(NULL, 0, 2);
    }
}

static int wait_listener_state(void *listener, int limit_ms)
{
    const int64_t deadline = now_ms() + limit_ms;

    for (;;) {
        const int state = ol_net_listener_state(listener, NULL, NULL);
        if (state != 0 || now_ms() >= deadline) {
            return state;
        }
        (void)poll(NULL, 0, 2);
    }
}

/* The state and both snapshot facts from one call, so they cannot disagree. */
struct listener_snapshot {
    int32_t state;
    int32_t stop_code;
    int32_t native_errno;
};

static struct listener_snapshot listener_snapshot(void *listener)
{
    struct listener_snapshot snapshot;

    snapshot.stop_code = 0;
    snapshot.native_errno = 0;
    snapshot.state =
        ol_net_listener_state(listener, &snapshot.stop_code, &snapshot.native_errno);
    return snapshot;
}

static struct listener_snapshot wait_listener_snapshot(void *listener, int limit_ms)
{
    const int64_t deadline = now_ms() + limit_ms;
    struct listener_snapshot snapshot = listener_snapshot(listener);

    while (snapshot.state == 0 && now_ms() < deadline) {
        (void)poll(NULL, 0, 2);
        snapshot = listener_snapshot(listener);
    }
    return snapshot;
}

#ifdef OL_TEST_PROBES
/*
 * A released listener fd is provable without the library: connect to the
 * retained node. A live listener would accept or queue the connection; a
 * released one makes the kernel refuse it. Returns 1 when the node refused.
 */
static int node_refuses_connect(const char *path)
{
    struct sockaddr_un target;
    const int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    int refused;

    if (fd < 0) {
        return 0;
    }
    memset(&target, 0, sizeof(target));
    target.sun_family = AF_UNIX;
    snprintf(target.sun_path, sizeof(target.sun_path), "%s", path);
    refused = connect(fd, (const struct sockaddr *)&target,
                      (socklen_t)(offsetof(struct sockaddr_un, sun_path) + strlen(path))) != 0 &&
              errno == ECONNREFUSED;
    (void)close(fd);
    return refused;
}
#endif /* OL_TEST_PROBES */

/* One complete request: stage, submit, wait, read, take fd, ack. */
struct outcome {
    int32_t status;
    int32_t native;
    int32_t class;
    int64_t count;
    int fd;
};

static int run_request(void *engine, int hint_fd, int32_t op, void *endpoint,
                       const uint8_t *name, int32_t name_len, int32_t kind, struct outcome *out,
                       int limit_ms)
{
    void *request = ol_net_prepare(engine, op, endpoint, 0, 1, &out->status);
    if (request == NULL) {
        return 0;
    }
    if (op == OL_NET_UNIX_CONNECT) {
        out->status = ol_net_request_unix_peer(request, kind, name, name_len);
        if (out->status != 0) {
            (void)ol_net_free(request);
            return 0;
        }
    }
    if (ol_net_submit(engine, request) != 0) {
        (void)ol_net_free(request);
        return 0;
    }
    if (wait_record(engine, hint_fd, request, limit_ms) == NULL) {
        return 0;
    }
    out->status = ol_net_result_status(request);
    out->native = ol_net_result_native(request);
    out->class = ol_net_result_connect_error(request);
    out->count = ol_net_result_count(request);
    out->fd = ol_net_take_fd(request);
    if (ol_net_ack(engine, request) != 0) {
        return 0;
    }
    if (ol_net_free(request) != 0) {
        return 0;
    }
    return 1;
}

static int write_all(int fd, const void *data, size_t size)
{
    const uint8_t *p = data;
    while (size > 0) {
        const ssize_t n = write(fd, p, size);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            return 0;
        }
        p += n;
        size -= (size_t)n;
    }
    return 1;
}

static int read_exact(int fd, void *data, size_t size, int limit_ms)
{
    uint8_t *p = data;
    const int64_t deadline = now_ms() + limit_ms;

    while (size > 0) {
        struct pollfd f = {.fd = fd, .events = POLLIN};
        const int64_t remaining = deadline - now_ms();
        if (remaining <= 0) {
            return 0;
        }
        if (poll(&f, 1, (int)remaining) <= 0) {
            return 0;
        }
        const ssize_t n = read(fd, p, size);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            return 0;
        }
        if (n == 0) {
            return 0;
        }
        p += n;
        size -= (size_t)n;
    }
    return 1;
}

static int expect_name(void *handle, int32_t which, int32_t kind, const uint8_t *name,
                       int32_t length, const char *label)
{
    uint8_t buffer[108];
    int32_t got_kind = -1;
    const int32_t got = ol_net_unix_address(handle, which, &got_kind, buffer, (int32_t)sizeof(buffer));

    check(got == length && got_kind == kind &&
              (length == 0 || memcmp(buffer, name, (size_t)length) == 0),
          "%s: exact name kind=%d len=%d (wanted kind=%d len=%d)", label, got_kind, got, kind,
          length);
    if (got > 0) {
        check(ol_net_unix_address(handle, which, &got_kind, buffer, got - 1) == -ERANGE,
              "%s: a short buffer is refused rather than truncated", label);
    }
    return got == length && got_kind == kind;
}

/* ------------------------------------------------------------------------- */
/* Abstract listener, exact bytes, bidirectional traffic                     */
/* ------------------------------------------------------------------------- */

static void abstract_round_trip(void *engine, int hint_fd)
{
    /* Embedded and trailing NUL are name bytes, not padding. */
    static const uint8_t name[] = {'o', 'r', 'o', 's', 0, 'u', 0};
    const int32_t name_len = (int32_t)sizeof(name);
    int32_t error = 0;
    void *listener = ol_net_unix_listener(engine, OL_NET_UNIX_ABSTRACT, name, name_len, 8, &error);

    check(listener != NULL && error == 0, "abstract: listener opened (error=%d)", error);
    if (listener == NULL) {
        return;
    }
    check(ol_net_listener_state(listener, NULL, NULL) == 1, "abstract: ready before return");
    expect_name(listener, OL_NET_ADDR_LOCAL, OL_NET_UNIX_ABSTRACT, name, name_len, "abstract local");

    /* A staged accept before any connection waits; the client then connects. */
    void *accept_req = ol_net_prepare(engine, OL_NET_ACCEPT, listener, 0, 20, &error);
    check(accept_req != NULL && error == 0, "abstract: accept staged");
    if (accept_req == NULL) {
        (void)ol_net_endpoint_close(listener);
        (void)ol_net_endpoint_free(listener);
        return;
    }
    check(ol_net_submit(engine, accept_req) == 0, "abstract: accept submitted");
    void *client_req = submit_connect(engine, OL_NET_UNIX_ABSTRACT, name, name_len, 21);
    if (client_req == NULL) {
        (void)ol_net_request_stop(accept_req, OL_NET_CLOSED);
        (void)wait_record(engine, hint_fd, accept_req, PROBE_WAIT_MS);
        (void)ol_net_ack(engine, accept_req);
        (void)ol_net_free(accept_req);
        (void)ol_net_endpoint_close(listener);
        (void)ol_net_endpoint_free(listener);
        return;
    }
    {
        void *expected[2] = {accept_req, client_req};
        check(collect_records(engine, hint_fd, expected, 2, PROBE_WAIT_MS) == 2,
              "abstract: connect and accept both completed");
    }
    const int32_t connect_status = ol_net_result_status(client_req);
    const int32_t accept_status = ol_net_result_status(accept_req);
    const int client_fd = ol_net_take_fd(client_req);
    const int server_fd = ol_net_take_fd(accept_req);
    check(connect_status == 0, "abstract: connect succeeded (status=%d native=%d)", connect_status,
          ol_net_result_native(client_req));
    check(accept_status == 0 && server_fd >= 0, "abstract: accept status=%d fd=%d", accept_status,
          server_fd);
    check(ol_net_result_connect_error(accept_req) == OL_NET_CONNECT_UNCLASSIFIED,
          "abstract: a stream accept carries no connect classification");

    if (accept_status == 0) {
        uint8_t peer[108];
        int32_t peer_kind = -1;
        const int32_t peer_len =
            ol_net_unix_address(accept_req, OL_NET_ADDR_PEER, &peer_kind, peer, sizeof(peer));
        check(peer_len >= 0, "abstract: accepted peer address recorded (kind=%d len=%d)", peer_kind,
              peer_len);
        /* A connect that named no local address is unnamed at the peer: the
         * kernel reports length 0, which is an observation, not a name. */
        check(peer_len == 0 && peer_kind == OL_NET_UNIX_UNNAMED,
              "abstract: an anonymous client peer is unnamed (kind=%d len=%d)", peer_kind,
              peer_len);
        expect_name(accept_req, OL_NET_ADDR_LOCAL, OL_NET_UNIX_ABSTRACT, name, name_len,
                    "accepted local");
        check(ol_net_address(accept_req, OL_NET_ADDR_LOCAL, peer, sizeof(peer), &peer_kind, NULL,
                             NULL) == -EAFNOSUPPORT,
              "abstract: the IP address entry point refuses a Unix handle");
    }
    check(ol_net_ack(engine, accept_req) == 0, "abstract: accept acked");
    check(ol_net_free(accept_req) == 0, "abstract: accept freed");
    check(ol_net_ack(engine, client_req) == 0, "abstract: connect acked");
    check(ol_net_free(client_req) == 0, "abstract: connect freed");

    if (client_fd >= 0 && server_fd >= 0) {
        static const char payload[] = "exact-bytes";
        char echo[sizeof(payload)];
        memset(echo, 0, sizeof(echo));
        check(write_all(client_fd, payload, sizeof(payload)), "abstract: client wrote");
        check(read_exact(server_fd, echo, sizeof(payload), PROBE_WAIT_MS) &&
                  memcmp(echo, payload, sizeof(payload)) == 0,
              "abstract: server read the exact bytes");
        /* A real half-close: the client's write side is shut, the read side
         * stays usable, and the server observes EOF, not a connection error. */
        check(shutdown(client_fd, SHUT_WR) == 0, "abstract: client half-closed its write side");
        {
            char tail;
            struct pollfd f = {.fd = server_fd, .events = POLLIN};
            check(poll(&f, 1, PROBE_WAIT_MS) == 1, "abstract: server sees the half-close");
            check(read(server_fd, &tail, 1) == 0, "abstract: server sees EOF, not an error");
        }
        check(write_all(server_fd, "reply", 5), "abstract: server reply written");
        {
            char reply[5];
            check(read_exact(client_fd, reply, sizeof(reply), PROBE_WAIT_MS) &&
                      memcmp(reply, "reply", 5) == 0,
                  "abstract: client read the reply after its own half-close");
        }
    }
    if (server_fd >= 0) {
        (void)close(server_fd);
    }
    if (client_fd >= 0) {
        (void)close(client_fd);
    }
    check(ol_net_endpoint_close(listener) == 0, "abstract: listener close requested");
    check(ol_net_endpoint_closed(listener) == 1, "abstract: listener descriptor really closed");
    check(ol_net_endpoint_free(listener) == 0, "abstract: listener freed");
}

/* ------------------------------------------------------------------------- */
/* Pathname listener: deferred open, unnamed peer, node never unlinked      */
/* ------------------------------------------------------------------------- */

static void pathname_round_trip(const char *path, void *engine, int hint_fd)
{
    const uint8_t *name = (const uint8_t *)path;
    const int32_t name_len = (int32_t)strlen(path);
    int32_t error = 0;
    void *listener = ol_net_unix_listener(engine, OL_NET_UNIX_PATHNAME, name, name_len, 8, &error);

    check(listener != NULL && error == 0, "pathname: listener admitted (error=%d)", error);
    if (listener == NULL) {
        return;
    }
    expect_name(listener, OL_NET_ADDR_LOCAL, OL_NET_UNIX_PATHNAME, name, name_len,
                "pathname local request");
    const int state = wait_listener_state(listener, PROBE_WAIT_MS);
    check(state == 1, "pathname: opening completed (state=%d)", state);
    if (state != 1) {
        (void)ol_net_endpoint_close(listener);
        (void)ol_net_endpoint_free(listener);
        return;
    }
    drain_hint(hint_fd);
    {
        struct stat st;
        check(stat(path, &st) == 0 && S_ISSOCK(st.st_mode), "pathname: node exists as a socket");
    }

    void *accept_req = ol_net_prepare(engine, OL_NET_ACCEPT, listener, 0, 30, &error);
    check(accept_req != NULL && error == 0, "pathname: accept staged");
    if (accept_req == NULL) {
        (void)ol_net_endpoint_close(listener);
        (void)ol_net_endpoint_free(listener);
        return;
    }
    check(ol_net_submit(engine, accept_req) == 0, "pathname: accept submitted");
    void *client_req = submit_connect(engine, OL_NET_UNIX_PATHNAME, name, name_len, 31);
    if (client_req == NULL) {
        (void)ol_net_request_stop(accept_req, OL_NET_CLOSED);
        (void)wait_record(engine, hint_fd, accept_req, PROBE_WAIT_MS);
        (void)ol_net_ack(engine, accept_req);
        (void)ol_net_free(accept_req);
        (void)ol_net_endpoint_close(listener);
        (void)ol_net_endpoint_free(listener);
        return;
    }
    {
        void *expected[2] = {accept_req, client_req};
        check(collect_records(engine, hint_fd, expected, 2, PROBE_WAIT_MS) == 2,
              "pathname: connect and accept both completed through the worker");
    }
    const int32_t connect_status = ol_net_result_status(client_req);
    const int32_t accept_status = ol_net_result_status(accept_req);
    const int client_fd = ol_net_take_fd(client_req);
    const int server_fd = ol_net_take_fd(accept_req);
    check(connect_status == 0, "pathname: connect succeeded (status=%d native=%d)", connect_status,
          ol_net_result_native(client_req));
    check(accept_status == 0 && server_fd >= 0, "pathname: accept status=%d fd=%d", accept_status,
          server_fd);
    if (accept_status == 0) {
        uint8_t peer[108];
        int32_t peer_kind = -1;
        const int32_t peer_len =
            ol_net_unix_address(accept_req, OL_NET_ADDR_PEER, &peer_kind, peer, sizeof(peer));
        check(peer_len == 0 && peer_kind == OL_NET_UNIX_UNNAMED,
              "pathname: anonymous client peer is unnamed (kind=%d len=%d)", peer_kind, peer_len);
        expect_name(accept_req, OL_NET_ADDR_LOCAL, OL_NET_UNIX_PATHNAME, name, name_len,
                    "accepted local");
    }
    check(ol_net_ack(engine, accept_req) == 0, "pathname: accept acked");
    check(ol_net_free(accept_req) == 0, "pathname: accept freed");
    check(ol_net_ack(engine, client_req) == 0, "pathname: connect acked");
    check(ol_net_free(client_req) == 0, "pathname: connect freed");
    if (client_fd >= 0 && server_fd >= 0) {
        static const char payload[] = "path-bytes";
        char echo[sizeof(payload)];
        check(write_all(client_fd, payload, sizeof(payload)), "pathname: client wrote");
        check(read_exact(server_fd, echo, sizeof(payload), PROBE_WAIT_MS) &&
                  memcmp(echo, payload, sizeof(payload)) == 0,
              "pathname: server read the exact bytes");
    }
    if (server_fd >= 0) {
        (void)close(server_fd);
    }
    if (client_fd >= 0) {
        (void)close(client_fd);
    }
    check(ol_net_endpoint_close(listener) == 0, "pathname: listener close requested");
    check(ol_net_endpoint_closed(listener) == 1, "pathname: listener descriptor closed");
    {
        struct stat st;
        check(stat(path, &st) == 0 && S_ISSOCK(st.st_mode),
              "pathname: close did not unlink the node");
    }
    check(ol_net_endpoint_free(listener) == 0, "pathname: listener freed");
}

/*
 * A pathname connect must not stall the reactor: a different request on the
 * same engine (an abstract listener open, then an abstract connect) must finish
 * while the pathname VFS call is in the worker. That is the concrete reason the
 * VFS work is not performed on the reactor thread.
 */
static void pathname_concurrent_poll(void *engine, int hint_fd)
{
    static const uint8_t name[] = {'o', 'r', 'o', 's', '-', 'c', 'o', 'n', 'c'};
    const int32_t name_len = (int32_t)sizeof(name);
    int32_t error = 0;
    void *listener = ol_net_unix_listener(engine, OL_NET_UNIX_ABSTRACT, name, name_len, 4, &error);
    check(listener != NULL, "concurrent: abstract listener opened (error=%d)", error);
    if (listener == NULL) {
        return;
    }
    void *accept_req = ol_net_prepare(engine, OL_NET_ACCEPT, listener, 0, 11, &error);
    check(accept_req != NULL && ol_net_submit(engine, accept_req) == 0,
          "concurrent: accept waiting for a peer");

    /* An absent pathname connect takes the single worker. This checks that the
     * reactor keeps serving other requests while that VFS call is in the
     * worker, not that the call itself is slow. */
    /* Relative inside the owned directory, and never present. */
    const char *absent = "concurrent-absent.sock";
    void *path_req = ol_net_prepare(engine, OL_NET_UNIX_CONNECT, NULL, 0, 12, &error);
    void *client_req = ol_net_prepare(engine, OL_NET_UNIX_CONNECT, NULL, 0, 13, &error);
    check(path_req != NULL && client_req != NULL, "concurrent: requests staged");
    if (path_req != NULL) {
        check(ol_net_request_unix_peer(path_req, OL_NET_UNIX_PATHNAME, (const uint8_t *)absent,
                                       (int32_t)strlen(absent)) == 0,
              "concurrent: pathname destination staged");
        check(ol_net_submit(engine, path_req) == 0, "concurrent: pathname connect submitted");
    }
    if (client_req != NULL) {
        check(ol_net_request_unix_peer(client_req, OL_NET_UNIX_ABSTRACT, name, name_len) == 0,
              "concurrent: abstract destination staged");
        check(ol_net_submit(engine, client_req) == 0, "concurrent: abstract connect submitted");
    }
    {
        void *expected[3] = {accept_req, path_req, client_req};
        const int seen = collect_records(engine, hint_fd, expected, 3, PROBE_WAIT_MS);
        check(seen == 3, "concurrent: all three requests completed (%d/3)", seen);
        if (client_req != NULL) {
            check(ol_net_result_status(client_req) == 0,
                  "concurrent: abstract connect succeeded while the worker was busy (%d)",
                  ol_net_result_status(client_req));
        }
        if (path_req != NULL) {
            check(ol_net_result_status(path_req) == ENOENT,
                  "concurrent: absent path decided ENOENT (%d)", ol_net_result_status(path_req));
        }
        if (accept_req != NULL) {
            check(ol_net_result_status(accept_req) == 0 && ol_net_take_fd(accept_req) >= 0,
                  "concurrent: accept delivered the abstract peer (%d)", ol_net_result_status(accept_req));
        }
    }
    {
        void *all[3] = {accept_req, path_req, client_req};
        for (int i = 0; i < 3; i++) {
            if (all[i] == NULL) {
                continue;
            }
            const int fd = ol_net_take_fd(all[i]);
            if (fd >= 0) {
                (void)close(fd);
            }
            check(ol_net_ack(engine, all[i]) == 0, "concurrent: record %d acked", i);
            check(ol_net_free(all[i]) == 0, "concurrent: record %d freed", i);
        }
    }
    (void)ol_net_endpoint_close(listener);
    (void)ol_net_endpoint_free(listener);
}

/*
 * No same-handle rebind exists. The owner closes a listener and a caller makes a
 * separate new named one, so recovery is close/recreate:
 *   - a successfully opened pathname listener is closed and freed, and its node
 *     stays on disk (the library never unlinks);
 *   - a real open failure (an existing non-socket node makes bind fail) reaches
 *     a terminal state while leaving the path owner's file untouched, and a
 *     fresh listener on a different name then opens and carries real bytes.
 */
static void listener_recreate(const char *base, void *engine, int hint_fd)
{
    char first_path[108];
    char busy_path[108];
    char fresh_path[108];
    int32_t error = 0;

    (void)snprintf(first_path, sizeof(first_path), "%s", base);
    /* Bound the composed names so no truncation can silently rename a path. */
    (void)snprintf(busy_path, sizeof(busy_path), "%.90s-busy", base);
    (void)snprintf(fresh_path, sizeof(fresh_path), "%.80s-fresh", base);
    (void)unlink(first_path);
    (void)unlink(busy_path);
    (void)unlink(fresh_path);

    void *listener = ol_net_unix_listener(engine, OL_NET_UNIX_PATHNAME,
                                          (const uint8_t *)first_path,
                                          (int32_t)strlen(first_path), 4, &error);
    check(listener != NULL, "recreate: first listener admitted (error=%d)", error);
    if (listener == NULL) {
        return;
    }
    check(wait_listener_state(listener, PROBE_WORKER_MS) == 1,
          "recreate: first listener opened for real");
    check(ol_net_endpoint_close(listener) == 0, "recreate: first listener closed");
    check(wait_endpoint_closed(listener, PROBE_WORKER_MS) == 1,
          "recreate: first listener release observed");
    check(ol_net_endpoint_free(listener) == 0, "recreate: first listener freed");
    {
        struct stat st;
        check(stat(first_path, &st) == 0 && S_ISSOCK(st.st_mode),
              "recreate: the first node survived the close");
    }

    /* A regular file at the target name is a real bind failure. The library
     * must publish that failure and must not remove the owner's file. */
    const int file = open(busy_path, O_CREAT | O_WRONLY | O_CLOEXEC, 0600);
    check(file >= 0, "recreate: the path owner created a regular file");
    if (file >= 0) {
        check(write(file, "x", 1) == 1, "recreate: the file has content");
        (void)close(file);
    }
    void *failed = ol_net_unix_listener(engine, OL_NET_UNIX_PATHNAME,
                                       (const uint8_t *)busy_path,
                                       (int32_t)strlen(busy_path), 4, &error);
    check(failed != NULL, "recreate: the failing listener was admitted (error=%d)", error);
    if (failed != NULL) {
        int state = ol_net_listener_state(failed, NULL, NULL);
        const int64_t deadline = now_ms() + PROBE_WORKER_MS;
        while (state == 0 && now_ms() < deadline) {
            state = ol_net_listener_state(failed, NULL, NULL);
            if (state == 0) {
                (void)poll(NULL, 0, 2);
            }
        }
        check(state == -EADDRINUSE, "recreate: real bind failure published (state=%d)", state);
        check(ol_net_endpoint_closed(failed) == 1,
              "recreate: a failed open holds no descriptor");
        check(ol_net_endpoint_free(failed) == 0, "recreate: failed listener freed");
        {
            struct stat st;
            check(stat(busy_path, &st) == 0 && S_ISREG(st.st_mode),
                  "recreate: the owner's file was not replaced or unlinked");
            char content = 0;
            const int again = open(busy_path, O_RDONLY | O_CLOEXEC);
            if (again >= 0) {
                const ssize_t got = read(again, &content, 1);
                check(got == 1 && content == 'x', "recreate: the file content is unchanged");
                (void)close(again);
            }
        }
        (void)unlink(busy_path);
    }

    /* A separate new named listener is the supported recovery path. */
    void *fresh = ol_net_unix_listener(engine, OL_NET_UNIX_PATHNAME,
                                       (const uint8_t *)fresh_path,
                                       (int32_t)strlen(fresh_path), 4, &error);
    check(fresh != NULL, "recreate: the replacement listener was admitted (error=%d)", error);
    if (fresh == NULL) {
        (void)unlink(first_path);
        return;
    }
    check(wait_listener_state(fresh, PROBE_WORKER_MS) == 1,
          "recreate: the replacement listener opened");
    expect_name(fresh, OL_NET_ADDR_LOCAL, OL_NET_UNIX_PATHNAME, (const uint8_t *)fresh_path,
                (int32_t)strlen(fresh_path), "recreate local");
    {
        struct stat st;
        check(stat(first_path, &st) == 0,
              "recreate: the earlier node still belongs to the path owner");
    }
    void *accept_req = ol_net_prepare(engine, OL_NET_ACCEPT, fresh, 0, 61, &error);
    void *client_req = submit_connect(engine, OL_NET_UNIX_PATHNAME, (const uint8_t *)fresh_path,
                                      (int32_t)strlen(fresh_path), 62);
    if (accept_req != NULL && ol_net_submit(engine, accept_req) == 0 && client_req != NULL) {
        void *expected[2] = {accept_req, client_req};
        check(collect_records(engine, hint_fd, expected, 2, PROBE_WAIT_MS) == 2,
              "recreate: the replacement listener really accepts");
        check(ol_net_result_status(client_req) == 0 && ol_net_result_status(accept_req) == 0,
              "recreate: connect=%d accept=%d", ol_net_result_status(client_req),
              ol_net_result_status(accept_req));
        const int client_fd = ol_net_take_fd(client_req);
        const int server_fd = ol_net_take_fd(accept_req);
        if (client_fd >= 0 && server_fd >= 0) {
            char echo[2];
            check(write_all(client_fd, "rb", 2), "recreate: client wrote");
            check(read_exact(server_fd, echo, 2, PROBE_WAIT_MS) && memcmp(echo, "rb", 2) == 0,
                  "recreate: server read the exact bytes");
        }
        if (client_fd >= 0) {
            (void)close(client_fd);
        }
        if (server_fd >= 0) {
            (void)close(server_fd);
        }
    }
    if (client_req != NULL) {
        (void)ol_net_ack(engine, client_req);
        (void)ol_net_free(client_req);
    }
    if (accept_req != NULL) {
        (void)ol_net_ack(engine, accept_req);
        (void)ol_net_free(accept_req);
    }
    check(ol_net_endpoint_close(fresh) == 0, "recreate: replacement listener closed");
    check(wait_endpoint_closed(fresh, PROBE_WORKER_MS) == 1,
          "recreate: replacement release observed");
    check(ol_net_endpoint_free(fresh) == 0, "recreate: replacement listener freed");
    (void)unlink(first_path);
    (void)unlink(fresh_path);
}

/* ------------------------------------------------------------------------- */
/* Backlog truth: EAGAIN is not a connection, retry after the slot frees    */
/* ------------------------------------------------------------------------- */

/*
 * A listener with backlog 1 and one already-queued, unaccepted connection.
 * A second connect gets EAGAIN from Linux while the socket is writable and
 * SO_ERROR stays 0. The library must not publish success there: the request
 * stays undecided, and the very same request connects once the kernel backlog
 * is freed by a real accept. The raw peer below is an independent kernel
 * fixture, not a library call.
 */
static void backlog_truth(void *engine, int hint_fd)
{
    static const uint8_t name[] = {'o', 'r', 'o', 's', '-', 'b', 'a', 'c', 'k'};
    const int32_t name_len = (int32_t)sizeof(name);
    int32_t error = 0;
    void *listener = ol_net_unix_listener(engine, OL_NET_UNIX_ABSTRACT, name, name_len, 1, &error);
    check(listener != NULL, "backlog: listener opened (error=%d)", error);
    if (listener == NULL) {
        return;
    }
    /* Independent raw peers: Linux grants one extra queued connection over
     * the requested backlog, so two fills the slot and the next connect really
     * returns EAGAIN. These are kernel facts from a raw fixture, never a
     * library call. */
    int raw[2] = {-1, -1};
    int raw_connected = 0;
    {
        struct sockaddr_un target;
        memset(&target, 0, sizeof(target));
        target.sun_family = AF_UNIX;
        target.sun_path[0] = 0;
        memcpy(target.sun_path + 1, name, (size_t)name_len);
        const socklen_t length =
            (socklen_t)(offsetof(struct sockaddr_un, sun_path) + 1 + (size_t)name_len);
        for (int i = 0; i < 2; i++) {
            raw[i] = socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
            if (raw[i] >= 0 && connect(raw[i], (const struct sockaddr *)&target, length) == 0) {
                raw_connected++;
            }
        }
    }
    check(raw_connected == 2, "backlog: raw peers filled the kernel slot (%d)", raw_connected);

    void *request = ol_net_prepare(engine, OL_NET_UNIX_CONNECT, NULL, 0, 6, &error);
    check(request != NULL, "backlog: connect staged");
    if (request != NULL) {
        check(ol_net_request_unix_peer(request, OL_NET_UNIX_ABSTRACT, name, name_len) == 0,
              "backlog: destination staged");
        check(ol_net_submit(engine, request) == 0, "backlog: connect submitted");
        /* Kernel truth: the attempt really returned EAGAIN and was not taken
         * as a connection. Wait well past the poll round, then assert that no
         * record exists. */
        (void)poll(NULL, 0, 150);
        check(ol_net_take(engine) == NULL, "backlog: a full backlog did not publish success");
        if (ol_net_result_status(request) != OL_NET_NOT_DECIDED) {
            check(0, "backlog: the request is still undecided (status=%d native=%d)",
                  ol_net_result_status(request), ol_net_result_native(request));
            (void)ol_net_request_stop(request, OL_NET_CLOSED);
            (void)wait_record(engine, hint_fd, request, PROBE_WAIT_MS);
            (void)ol_net_ack(engine, request);
            (void)ol_net_free(request);
            for (int i = 0; i < 2; i++) {
                if (raw[i] >= 0) {
                    (void)close(raw[i]);
                }
            }
            (void)ol_net_endpoint_close(listener);
            (void)ol_net_endpoint_free(listener);
            return;
        }
        check(1, "backlog: the request is still undecided");

        /* Free the slot with a real accept through the library. */
        int accepted_fd = -1;
        {
            void *accept_req = ol_net_prepare(engine, OL_NET_ACCEPT, listener, 0, 7, &error);
            check(accept_req != NULL, "backlog: accept staged");
            if (accept_req != NULL && ol_net_submit(engine, accept_req) == 0 &&
                wait_record(engine, hint_fd, accept_req, PROBE_WAIT_MS) != NULL) {
                check(ol_net_result_status(accept_req) == 0, "backlog: raw peer accepted");
                accepted_fd = ol_net_take_fd(accept_req);
                check(ol_net_ack(engine, accept_req) == 0 && ol_net_free(accept_req) == 0,
                      "backlog: accept retired");
            }
        }
        if (accepted_fd >= 0) {
            (void)close(accepted_fd);
        }
        /* The same request must now connect; no second call was made. */
        void *record = wait_record(engine, hint_fd, request, PROBE_WAIT_MS);
        check(record != NULL, "backlog: the paced retry completed after the slot freed");
        if (record != NULL) {
            check(ol_net_result_status(request) == 0, "backlog: retry connected (status=%d native=%d)",
                  ol_net_result_status(request), ol_net_result_native(request));
            const int client_fd = ol_net_take_fd(request);
            check(client_fd >= 0, "backlog: retry produced a descriptor");
            if (client_fd >= 0) {
                /* Accept the retry and prove real bytes flow on it. */
                /* One raw peer is still queued ahead of the retried client, so
                 * drain it first: two accepts, in kernel queue order. */
                void *pre = ol_net_prepare(engine, OL_NET_ACCEPT, listener, 0, 9, &error);
                int pre_fd = -1;
                if (pre != NULL && ol_net_submit(engine, pre) == 0 &&
                    wait_record(engine, hint_fd, pre, PROBE_WAIT_MS) != NULL) {
                    pre_fd = ol_net_take_fd(pre);
                    (void)ol_net_ack(engine, pre);
                    (void)ol_net_free(pre);
                }
                if (pre_fd >= 0) {
                    (void)close(pre_fd);
                }
                void *second = ol_net_prepare(engine, OL_NET_ACCEPT, listener, 0, 8, &error);
                if (second != NULL && ol_net_submit(engine, second) == 0 &&
                    wait_record(engine, hint_fd, second, PROBE_WAIT_MS) != NULL) {
                    const int server_fd = ol_net_take_fd(second);
                    if (server_fd >= 0) {
                        static const char payload[] = "backlog-bytes";
                        char echo[sizeof(payload)];
                        check(write_all(client_fd, payload, sizeof(payload)) &&
                                  read_exact(server_fd, echo, sizeof(payload), PROBE_WAIT_MS) &&
                                  memcmp(echo, payload, sizeof(payload)) == 0,
                              "backlog: the retried connection carries exact bytes");
                        (void)close(server_fd);
                    } else {
                        check(0, "backlog: second accept produced no descriptor");
                    }
                    (void)ol_net_ack(engine, second);
                    (void)ol_net_free(second);
                } else {
                    check(0, "backlog: second accept did not complete");
                }
                (void)close(client_fd);
            }
            (void)ol_net_ack(engine, request);
            (void)ol_net_free(request);
        } else {
            (void)ol_net_request_stop(request, OL_NET_CLOSED);
            (void)wait_record(engine, hint_fd, request, PROBE_WAIT_MS);
            (void)ol_net_ack(engine, request);
            (void)ol_net_free(request);
        }
    }
    for (int i = 0; i < 2; i++) {
        if (raw[i] >= 0) {
            (void)close(raw[i]);
        }
    }
    check(ol_net_endpoint_close(listener) == 0, "backlog: listener closed");
    check(ol_net_endpoint_free(listener) == 0, "backlog: listener freed");
}

/* ------------------------------------------------------------------------- */
/* Stop after the kernel returned but before the hand-off        */
/* ------------------------------------------------------------------------- */

/*
 * The three distinguishable stop points required by the design. Here the
 * kernel has already produced a connection and the library has already taken
 * it: a stop that arrives after that hand-off must not steal the success. The
 * other two points are covered by `stop_before_syscall` (stop before the real
 * connect) and `close_during_open` (stop before the deferred open returned).
 */
static void stop_after_handoff(void *engine, int hint_fd)
{
    static const uint8_t name[] = {'o', 'r', 'o', 's', '-', 'h', 'o', 'f', 'f'};
    const int32_t name_len = (int32_t)sizeof(name);
    int32_t error = 0;
    void *listener = ol_net_unix_listener(engine, OL_NET_UNIX_ABSTRACT, name, name_len, 4, &error);
    check(listener != NULL, "handoff: listener opened (error=%d)", error);
    if (listener == NULL) {
        return;
    }
    struct outcome client;
    memset(&client, 0, sizeof(client));
    client.fd = -1;
    check(run_request(engine, hint_fd, OL_NET_UNIX_CONNECT, NULL, name, name_len,
                      OL_NET_UNIX_ABSTRACT, &client, PROBE_WAIT_MS),
          "handoff: connect completed");
    check(client.status == 0 && client.fd >= 0, "handoff: connect succeeded (status=%d fd=%d)",
          client.status, client.fd);

    /* Accept, then stop only after the record is really published. */
    void *accept_req = ol_net_prepare(engine, OL_NET_ACCEPT, listener, 0, 14, &error);
    if (accept_req != NULL && ol_net_submit(engine, accept_req) == 0 &&
        wait_record(engine, hint_fd, accept_req, PROBE_WAIT_MS) != NULL) {
        check(ol_net_result_status(accept_req) == 0, "handoff: accept decided before the stop");
        check(ol_net_offer_stop(accept_req, OL_NET_CANCELLED) == 0,
              "handoff: a decided request cannot be restamped");
        const int server_fd = ol_net_take_fd(accept_req);
        check(server_fd >= 0, "handoff: the committed connection is still deliverable");
        check(ol_net_result_status(accept_req) == 0, "handoff: the success was not stolen");
        if (server_fd >= 0) {
            (void)close(server_fd);
        }
        (void)ol_net_ack(engine, accept_req);
        (void)ol_net_free(accept_req);
    } else {
        check(0, "handoff: accept did not complete");
        if (accept_req != NULL) {
            (void)ol_net_ack(engine, accept_req);
            (void)ol_net_free(accept_req);
        }
    }
    if (client.fd >= 0) {
        (void)close(client.fd);
    }
    (void)ol_net_endpoint_close(listener);
    (void)ol_net_endpoint_free(listener);
}

/* ------------------------------------------------------------------------- */
/* Two-phase stop: early offer, then the ordinary wake                     */
/* ------------------------------------------------------------------------- */

static int raw_tcp_client(int port)
{
    const int fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
    struct sockaddr_in target;
    if (fd < 0) {
        return -1;
    }
    memset(&target, 0, sizeof(target));
    target.sin_family = AF_INET;
    target.sin_port = htons((uint16_t)port);
    target.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (connect(fd, (const struct sockaddr *)&target, sizeof(target)) != 0) {
        (void)close(fd);
        return -1;
    }
    return fd;
}

/*
 * The same two-phase stop contract the managed observation uses, exercised on
 * the real authority over a TCP accept:
 *   - an offer latched before the reactor claims the generation must produce
 *     no accept4 at all, so a connection already queued stays queued for the
 *     next accept;
 *   - a request whose class is already latched is still woken by the ordinary
 *     notification, and its first class stays the published one.
 */
static void two_phase_stop(void *engine, int hint_fd)
{
    static const uint8_t loopback[4] = {127, 0, 0, 1};
    int32_t error = 0;
    uint8_t octets[16];
    int32_t family = 0;
    int32_t port = 0;

    void *listener = ol_net_listener(engine, loopback, OL_NET_FAMILY_INET, 0, 0, 8, &error);
    check(listener != NULL, "two-phase: TCP listener opened (error=%d)", error);
    if (listener == NULL) {
        return;
    }
    check(ol_net_address(listener, OL_NET_ADDR_LOCAL, octets, (int32_t)sizeof(octets), &family,
                         &port, NULL) == 4 &&
              family == OL_NET_FAMILY_INET,
          "two-phase: listener port read (port=%d)", port);
    const int queued = raw_tcp_client(port);
    check(queued >= 0, "two-phase: one connection really queued in the backlog");

    /* Pre-claim offer: latch before submission, so no permit can ever win. */
    void *accept_req = ol_net_prepare(engine, OL_NET_ACCEPT, listener, 0, 50, &error);
    check(accept_req != NULL, "two-phase: accept staged");
    if (accept_req == NULL) {
        if (queued >= 0) {
            (void)close(queued);
        }
        (void)ol_net_endpoint_close(listener);
        (void)ol_net_endpoint_free(listener);
        return;
    }
    check(ol_net_offer_stop(accept_req, OL_NET_CANCELLED) == 1,
          "two-phase: the offer latched before any claim");
    check(ol_net_submit(engine, accept_req) == 0, "two-phase: the stopped accept submitted");
    if (wait_record(engine, hint_fd, accept_req, PROBE_WAIT_MS) != NULL) {
        check(ol_net_result_status(accept_req) == OL_NET_CANCELLED,
              "two-phase: the published class is the early offer (%d)",
              ol_net_result_status(accept_req));
        check(ol_net_take_fd(accept_req) == -ENOENT,
              "two-phase: the early offer accepted no descriptor");
        check(ol_net_ack(engine, accept_req) == 0 && ol_net_free(accept_req) == 0,
              "two-phase: the stopped accept retired");
    } else {
        check(0, "two-phase: the early-offer accept never completed");
        (void)ol_net_ack(engine, accept_req);
        (void)ol_net_free(accept_req);
    }

    /* The queued connection must still be there: no accept4 consumed it. */
    void *next_accept = ol_net_prepare(engine, OL_NET_ACCEPT, listener, 0, 51, &error);
    if (next_accept != NULL && ol_net_submit(engine, next_accept) == 0 &&
        wait_record(engine, hint_fd, next_accept, PROBE_WAIT_MS) != NULL) {
        const int server_fd = ol_net_take_fd(next_accept);
        check(ol_net_result_status(next_accept) == 0 && server_fd >= 0,
              "two-phase: the queued connection was still available (status=%d fd=%d)",
              ol_net_result_status(next_accept), server_fd);
        if (server_fd >= 0 && queued >= 0) {
            check(write_all(queued, "queued", 6), "two-phase: queued client wrote");
            {
                char echo[6];
                check(read_exact(server_fd, echo, sizeof(echo), PROBE_WAIT_MS) &&
                          memcmp(echo, "queued", 6) == 0,
                      "two-phase: the queued connection carries exact bytes");
            }
        }
        if (server_fd >= 0) {
            (void)close(server_fd);
        }
        (void)ol_net_ack(engine, next_accept);
        (void)ol_net_free(next_accept);
    } else {
        check(0, "two-phase: the queued connection was lost");
        if (next_accept != NULL) {
            (void)ol_net_ack(engine, next_accept);
            (void)ol_net_free(next_accept);
        }
    }
    if (queued >= 0) {
        (void)close(queued);
    }

    /* Idle poll: nothing is queued, so the reactor parks. A latched class is
     * not itself a wake; the ordinary notification is what publishes it. The
     * actor gate holds the reactor exactly at its idle wait, so this is proven
     * rather than sampled with a pause. */
#ifdef OL_TEST_PROBES
    /* The reactor is held exactly at its idle wait, so this proves the ordering
     * instead of sampling it with a pause. */
    check(ol_test_net_actor_hold(engine, 1) == 0, "two-phase: the reactor actor gate armed");
#endif
    void *idle = ol_net_prepare(engine, OL_NET_ACCEPT, listener, 0, 52, &error);
    check(idle != NULL && ol_net_submit(engine, idle) == 0, "two-phase: idle accept submitted");
    if (idle != NULL) {
#ifdef OL_TEST_PROBES
        check(wait_actor_gate(engine, 1, PROBE_WAIT_MS),
              "two-phase: the reactor is parked at its idle wait");
        check(ol_net_offer_stop(idle, OL_NET_TIMEOUT) == 1,
              "two-phase: the idle request's class latched");
        check(ol_net_take(engine) == NULL,
              "two-phase: a latched class alone did not publish the record");
        check(ol_net_request_stop(idle, OL_NET_CANCELLED) == 0,
              "two-phase: the ordinary notify does not restamp the class");
        check(ol_test_net_actor_gate_hit(engine) == 1,
              "two-phase: the reactor was still parked by the ordinary notify");
        check(ol_test_net_actor_hold(engine, 0) == 0,
              "two-phase: the reactor actor gate released");
#else
        /*
         * Without the actor gate this cannot prove the reactor had parked, so
         * neither ordering is asserted. The request may already be published
         * or still pending; both are correct. What is checked is the class
         * discipline itself, which holds either way.
         */
        const int latched_now = ol_net_offer_stop(idle, OL_NET_TIMEOUT);
        check(latched_now == 0 || latched_now == 1,
              "two-phase: the idle stop offer was accepted or the record was already decided");
        (void)ol_net_request_stop(idle, OL_NET_CANCELLED);
#endif
        if (wait_record(engine, hint_fd, idle, PROBE_WAIT_MS) != NULL) {
            check(ol_net_result_status(idle) == OL_NET_TIMEOUT,
                  "two-phase: the published class is the first winner (%d)",
                  ol_net_result_status(idle));
            check(ol_net_take_fd(idle) == -ENOENT, "two-phase: idle publish produced no fd");
            (void)ol_net_ack(engine, idle);
            (void)ol_net_free(idle);
        } else {
            check(0, "two-phase: the ordinary notify did not wake the latched request");
            (void)ol_net_ack(engine, idle);
            (void)ol_net_free(idle);
        }
    }
    (void)ol_net_endpoint_close(listener);
    (void)ol_net_endpoint_free(listener);
}

#ifdef OL_TEST_PROBES
/*
 * Exact TCP sweep witness. After the reactor samples `stopping`, it decides a
 * request that no stop has latched. The qualification gate parks it between
 * that zero-stop precheck and the sealing section, so a real second actor can
 * latch a distinct class there. The seal must publish the latched class -- not
 * the sweep's own Closed -- with zero progress, no transferred descriptor, and
 * a fully retired record.
 *
 * The pending request is a real TCP accept on a listener with no queued peer,
 * so the reactor has already spent a permit and parked on a live socket: the
 * request is genuinely undecided with no descriptor of its own.
 */
static void tcp_sweep_latched_class(void)
{
    static const uint8_t loopback[4] = {127, 0, 0, 1};
    int32_t error = 0;
    uint8_t octets[16];
    int32_t family = 0;
    int32_t port = 0;

    void *engine = ol_net_new(8, 4096, &error);
    check(engine != NULL && error == 0, "tcp-sweep: engine created (error=%d)", error);
    if (engine == NULL) {
        return;
    }
    const int hint_fd = ol_net_take_wake_fd(engine);
    check(hint_fd >= 0, "tcp-sweep: completion read end adopted (fd=%d)", hint_fd);
    void *listener = ol_net_listener(engine, loopback, OL_NET_FAMILY_INET, 0, 0, 1, &error);
    check(listener != NULL, "tcp-sweep: TCP listener opened (error=%d)", error);
    if (listener != NULL) {
        check(ol_net_address(listener, OL_NET_ADDR_LOCAL, octets, (int32_t)sizeof(octets), &family,
                             &port, NULL) == 4,
              "tcp-sweep: listener port read (port=%d)", port);
    }
    /* Linux admits one extra entry beyond a backlog-1 queue, so two queued
     * peers make the next connect return EAGAIN while the socket stays
     * writable and SO_ERROR stays 0. The request is then genuinely undecided
     * with an in-progress socket and no endpoint: the sweep's
     * pending-cancellation path, not the endpoint-closed one. */
    const int queued_one = listener != NULL ? raw_tcp_client(port) : -1;
    const int queued_two = queued_one >= 0 ? raw_tcp_client(port) : -1;
    check(queued_one >= 0 && queued_two >= 0, "tcp-sweep: the accept queue is really full");

    void *request = NULL;
    if (listener != NULL) {
        request = ol_net_prepare(engine, OL_NET_CONNECT, NULL, 0, 70, &error);
        check(request != NULL, "tcp-sweep: connect staged (error=%d)", error);
        if (request != NULL) {
            check(ol_net_request_peer(request, octets, OL_NET_FAMILY_INET, port, 0) == 0,
                  "tcp-sweep: destination staged");
            check(ol_net_submit(engine, request) == 0, "tcp-sweep: connect submitted");
            check(no_record_settle(engine, hint_fd, 150),
                  "tcp-sweep: the in-progress connect published nothing yet");
        }
    }
    if (request != NULL) {
        check(ol_test_net_actor_hold(engine, 2) == 0, "tcp-sweep: the settle gate armed");
        ol_net_stop(engine);
        const int reached = wait_actor_gate(engine, 2, PROBE_WAIT_MS);
        check(reached, "tcp-sweep: the reactor reached the seal between precheck and decision");
        if (reached) {
            check(ol_net_offer_stop(request, OL_NET_TIMEOUT) == 1,
                  "tcp-sweep: a distinct class latched inside the sweep");
        }
        check(ol_test_net_actor_hold(engine, 0) == 0, "tcp-sweep: the settle gate released");
        if (wait_record(engine, hint_fd, request, PROBE_WAIT_MS) != NULL) {
            const int32_t status = ol_net_result_status(request);
            if (reached) {
                check(status == OL_NET_TIMEOUT,
                      "tcp-sweep: the latched class is the published one (%d)", status);
                check(status != OL_NET_CLOSED,
                      "tcp-sweep: the sweep did not overwrite the latched class (%d)", status);
            } else {
                check(status == OL_NET_CLOSED,
                      "tcp-sweep: an unlatched sweep publishes Closed (%d)", status);
            }
            check(ol_net_result_count(request) == 0,
                  "tcp-sweep: the published record has zero progress (%lld)",
                  (long long)ol_net_result_count(request));
            check(ol_net_take_fd(request) == -ENOENT,
                  "tcp-sweep: no socket was transferred");
            check(ol_net_ack(engine, request) == 0, "tcp-sweep: acked");
            check(ol_net_free(request) == 0, "tcp-sweep: freed");
        } else {
            check(0, "tcp-sweep: the sweep never published the record");
            (void)ol_net_ack(engine, request);
            (void)ol_net_free(request);
        }
    }
    if (queued_one >= 0) {
        (void)close(queued_one);
    }
    if (queued_two >= 0) {
        (void)close(queued_two);
    }
    if (listener != NULL) {
        (void)ol_net_endpoint_close(listener);
        (void)ol_net_endpoint_free(listener);
    }
    teardown(engine);
}
/*
 * Distinguishing listener precedence, both directions, on the same engine:
 *   - an offer latched BEFORE the engine fence keeps its own class;
 *   - an offer that arrives AFTER the sticky fence reports Closed.
 * Both are decided by the first-winner rule, so a reversed comparator would
 * fail one of them.
 */
static void listener_stop_precedence(const char *early_path, const char *late_path)
{
    int32_t error = 0;

    /* A. Caller stop first, engine fence second: Cancelled must survive. */
    void *engine = ol_net_new(8, 4096, &error);
    check(engine != NULL && error == 0, "precedence: engine created (error=%d)", error);
    if (engine == NULL) {
        return;
    }
    const int hint_fd = ol_net_take_wake_fd(engine);
    (void)unlink(early_path);
    check(ol_test_net_worker_hold(engine, 1) == 0, "precedence: the worker gate armed");
    void *listener = ol_net_unix_listener(engine, OL_NET_UNIX_PATHNAME, (const uint8_t *)early_path,
                                          (int32_t)strlen(early_path), 4, &error);
    check(listener != NULL && error == 0, "precedence: listener admitted (error=%d)", error);
    if (listener != NULL) {
        check(wait_worker_gate(engine, 1, PROBE_WAIT_MS),
              "precedence: the worker is parked before the claim");
        check(ol_net_endpoint_offer_close(listener, OL_NET_CANCELLED) == 0,
              "precedence: the caller stop latched first");
        /* The engine fence lands second, while the open is still unpublished. */
        ol_net_stop(engine);
        ol_test_net_worker_release(engine);
        {
            const struct listener_snapshot settled = wait_listener_snapshot(listener, PROBE_WORKER_MS);
            check(settled.state == OL_NET_LISTENER_STOPPED,
                  "precedence: an early caller stop settles on the sentinel (%d)", settled.state);
            check(settled.stop_code == OL_NET_CANCELLED,
                  "precedence: the FIRST stop wins over a later engine fence (%d)",
                  settled.stop_code);
            check(settled.native_errno == 0,
                  "precedence: a skipped open reports no errno (%d)", settled.native_errno);
        }
        check(ol_net_endpoint_close(listener) == 0, "precedence: closed");
        check(wait_endpoint_closed(listener, PROBE_WORKER_MS) == 1, "precedence: released");
        check(ol_net_endpoint_free(listener) == 0, "precedence: freed");
    }
    (void)unlink(early_path);
    {
        void *control = ol_net_request_shutdown(engine);
        const int64_t deadline = now_ms() + PROBE_WORKER_MS;
        while (control != NULL && ol_net_exit_outcome(control) == 0 && now_ms() < deadline) {
            void *record = ol_net_take(engine);
            if (record != NULL) {
                (void)ol_net_ack(engine, record);
                (void)ol_net_free(record);
            }
            (void)poll(NULL, 0, 1);
        }
        (void)ol_net_ack_exit(engine);
        {
            const int64_t wait = now_ms() + PROBE_WAIT_MS;
            while (ol_net_destroyable(engine) != 1 && now_ms() < wait) {
                (void)poll(NULL, 0, 1);
            }
        }
        check(ol_net_destroy(engine) == 0, "precedence: engine destroyed");
    }
    if (hint_fd >= 0) {
        (void)close(hint_fd);
    }

    /* B. Engine fence first, caller stop second: Closed must win. */
    engine = ol_net_new(8, 4096, &error);
    check(engine != NULL && error == 0, "precedence-late: engine created (error=%d)", error);
    if (engine == NULL) {
        return;
    }
    const int hint2 = ol_net_take_wake_fd(engine);
    (void)unlink(late_path);
    check(ol_test_net_worker_hold(engine, 1) == 0, "precedence-late: the worker gate armed");
    void *late = ol_net_unix_listener(engine, OL_NET_UNIX_PATHNAME, (const uint8_t *)late_path,
                                      (int32_t)strlen(late_path), 4, &error);
    check(late != NULL && error == 0, "precedence-late: listener admitted (error=%d)", error);
    if (late != NULL) {
        check(wait_worker_gate(engine, 1, PROBE_WAIT_MS),
              "precedence-late: the worker is parked before the claim");
        ol_net_stop(engine);
        check(ol_net_endpoint_offer_close(late, OL_NET_CANCELLED) == 0,
              "precedence-late: a stop offered after the fence is still latched");
        check(ol_net_endpoint_offer_close(late, OL_NET_TIMEOUT) == 0,
              "precedence-late: a second offer is idempotent");
        ol_test_net_worker_release(engine);
        {
            const struct listener_snapshot settled = wait_listener_snapshot(late, PROBE_WORKER_MS);
            check(settled.state == OL_NET_LISTENER_STOPPED,
                  "precedence-late: the fenced open settles on the sentinel (%d)", settled.state);
            check(settled.stop_code == OL_NET_CLOSED,
                  "precedence-late: the engine fence wins over a later stop (%d)",
                  settled.stop_code);
            check(settled.native_errno == 0,
                  "precedence-late: the fence reports no native errno (%d)", settled.native_errno);
        }
        check(ol_net_endpoint_close(late) == 0, "precedence-late: closed");
        check(wait_endpoint_closed(late, PROBE_WORKER_MS) == 1, "precedence-late: released");
        check(ol_net_endpoint_free(late) == 0, "precedence-late: freed");
    }
    (void)unlink(late_path);
    {
        void *control = ol_net_request_shutdown(engine);
        const int64_t deadline = now_ms() + PROBE_WORKER_MS;
        while (control != NULL && ol_net_exit_outcome(control) == 0 && now_ms() < deadline) {
            void *record = ol_net_take(engine);
            if (record != NULL) {
                (void)ol_net_ack(engine, record);
                (void)ol_net_free(record);
            }
            (void)poll(NULL, 0, 1);
        }
        (void)ol_net_ack_exit(engine);
        {
            const int64_t wait = now_ms() + PROBE_WAIT_MS;
            while (ol_net_destroyable(engine) != 1 && now_ms() < wait) {
                (void)poll(NULL, 0, 1);
            }
        }
        check(ol_net_destroy(engine) == 0, "precedence-late: engine destroyed");
    }
    if (hint2 >= 0) {
        (void)close(hint2);
    }
}

static void listener_stop_keeps_native_errno(const char *path, void *engine, int stop_before_seal)
{
    const int owner = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
    check(owner >= 0, "listen-errno: the path owner created an ordinary file");
    if (owner < 0) {
        return;
    }
    close(owner);
    if (stop_before_seal) {
        check(ol_test_net_worker_hold(engine, 2) == 0, "listen-errno: post-VFS gate armed");
    }
    int32_t error = 0;
    void *listener = ol_net_unix_listener(engine, OL_NET_UNIX_PATHNAME,
        (const uint8_t *)path, (int32_t)strlen(path), 1, &error);
    check(listener != NULL && error == 0, "listen-errno: listener open admitted");
    if (listener != NULL) {
        if (stop_before_seal) {
            check(wait_worker_gate(engine, 2, PROBE_WORKER_MS), "listen-errno: real bind returned before settlement");
            check(ol_net_endpoint_offer_close(listener, OL_NET_TIMEOUT) == 0, "listen-errno: earlier timeout offered");
        } else {
            const struct listener_snapshot failed = wait_listener_snapshot(listener, PROBE_WORKER_MS);
            check(failed.state == -EADDRINUSE, "listen-errno: real bind failed before the offer");
            check(ol_net_endpoint_offer_close(listener, OL_NET_TIMEOUT) == 0, "listen-errno: later timeout offered");
        }
        ol_test_net_worker_release(engine);
        const struct listener_snapshot settled = wait_listener_snapshot(listener, PROBE_WORKER_MS);
        if (stop_before_seal) {
            check(settled.state == OL_NET_LISTENER_STOPPED && settled.stop_code == OL_NET_TIMEOUT &&
                  settled.native_errno == EADDRINUSE, "listen-errno: timeout winner preserved actual EADDRINUSE");
        } else {
            check(settled.state == -EADDRINUSE && settled.stop_code == 0 && settled.native_errno == EADDRINUSE,
                  "listen-errno: a later timeout did not rewrite sealed EADDRINUSE");
        }
        check(ol_net_endpoint_close(listener) == 0 && ol_net_endpoint_free(listener) == 0,
              "listen-errno: the listener retired");
    } else {
        ol_test_net_worker_release(engine);
    }
    struct stat st;
    check(lstat(path, &st) == 0 && S_ISREG(st.st_mode), "listen-errno: the original path owner retained its file");
    unlink(path);
}

/*
 * The pathname dial gap: the worker's addresses are read outside every lock,
 * then the fence lands, then the seal runs. The seal must decide from the fence
 * it observes, not from an earlier sample, so the socket never escapes.
 */
static void dial_fence_before_seal(const char *path, void *engine, int hint_fd)
{
    struct sockaddr_un address = {.sun_family = AF_UNIX};
    const size_t length = strlen(path);
    const int listener = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
    const int valid = length < sizeof(address.sun_path);
    if (valid) {
        memcpy(address.sun_path, path, length + 1);
    }
    const int listening = listener >= 0 && valid &&
        bind(listener, (struct sockaddr *)&address, sizeof(address)) == 0 && listen(listener, 8) == 0;
    check(listening, "dial-seal: independent pathname listener opened");
    if (!listening) {
        if (listener >= 0) { close(listener); }
        return;
    }
    int32_t error = 0;

    void *request = ol_net_prepare(engine, OL_NET_UNIX_CONNECT, NULL, 0, 90, &error);
    check(request != NULL, "dial-seal: connect staged (error=%d)", error);
    if (request != NULL) {
        check(ol_net_request_unix_peer(request, OL_NET_UNIX_PATHNAME, (const uint8_t *)path,
                                       (int32_t)strlen(path)) == 0,
              "dial-seal: destination staged");
        check(ol_test_net_worker_hold(engine, 4) == 0, "dial-seal: the pre-seal gate armed");
        check(ol_net_submit(engine, request) == 0, "dial-seal: connect submitted");
        check(wait_worker_gate(engine, 4, PROBE_WORKER_MS),
              "dial-seal: the worker parked after the address getters, before the seal");
        const int peer = accept4(listener, NULL, NULL, SOCK_CLOEXEC | SOCK_NONBLOCK);
        check(peer >= 0, "dial-seal: independent listener accepted the real connection");
        ol_net_stop(engine);
        check(ol_test_net_worker_hold(engine, 3) == 0, "dial-seal: pre-close gate armed after the fence");
        check(wait_worker_gate(engine, 3, PROBE_WAIT_MS), "dial-seal: the losing descriptor is still live");
        void *early = ol_net_take(engine);
        check(early == NULL, "dial-seal: no result before actual descriptor release");
        if (early != NULL && early != request) {
            (void)ol_net_ack(engine, early);
            (void)ol_net_free(early);
        }
        unsigned char byte;
        if (peer >= 0) {
            check(recv(peer, &byte, 1, 0) < 0 && errno == EAGAIN, "dial-seal: the peer has not seen EOF yet");
        }
        ol_test_net_worker_release(engine);
        if (early == request || wait_record(engine, hint_fd, request, PROBE_WORKER_MS) != NULL) {
            const int32_t status = ol_net_result_status(request);
            check(status == OL_NET_CLOSED,
                  "dial-seal: the fence decides the seal, not a stale sample (%d)", status);
            check(ol_net_take_fd(request) == -ENOENT,
                  "dial-seal: the already-connected socket never escaped");
            if (peer >= 0) {
                check(recv(peer, &byte, 1, 0) == 0, "dial-seal: peer EOF precedes visible stopped record");
            }
            (void)ol_net_ack(engine, request);
            (void)ol_net_free(request);
        } else {
            check(0, "dial-seal: the fenced dial never published a record");
            (void)ol_net_ack(engine, request);
            (void)ol_net_free(request);
        }
        if (peer >= 0) { close(peer); }
    }
    close(listener);
    (void)unlink(path);
}

#endif /* OL_TEST_PROBES */

/*
 * The worker may return after the close request and even after engine stop was
 * published. Its real event must still be harvested: the engine joins only
 * after the worker returned, the endpoint is then really closed, and only then
 * can free and destruction succeed.
 */
static void fence_then_engine_stop(const char *path)
{
    int saw_pending = 0;

    /* The fence usually wins before the worker enters the syscall; the pending
     * window is the interesting one and is retried a bounded number of times
     * because the winner is a real race, not a controllable stage. */
    for (int attempt = 0; attempt < 4 && !saw_pending; attempt++) {
        int32_t error = 0;
        void *engine;
        void *listener;

        (void)unlink(path);
        engine = ol_net_new(8, 4096, &error);
        check(engine != NULL, "fence-stop: engine created (error=%d)", error);
        if (engine == NULL) {
            return;
        }
        const int hint_fd = ol_net_take_wake_fd(engine);
        listener = ol_net_unix_listener(engine, OL_NET_UNIX_PATHNAME, (const uint8_t *)path,
                                        (int32_t)strlen(path), 4, &error);
        check(listener != NULL, "fence-stop: listener admitted (error=%d)", error);
        if (listener == NULL) {
            close(hint_fd);
            (void)ol_net_request_shutdown(engine);
            return;
        }
        const int opening = ol_net_listener_state(listener, NULL, NULL) == 0;
        if (opening) {
            const int64_t started = now_ms();
            check(ol_net_endpoint_close(listener) == 0,
                  "fence-stop: close returned while the worker was held");
            check(now_ms() - started < PROBE_WAIT_MS,
                  "fence-stop: close stayed bounded during a pathname open");
            /* `opening` is the pre-close sample and the real witness: the
             * fence was requested while the worker had not published. The
             * harvest may legitimately finish between the close and this read,
             * so a still-pending handle is checked only when it is still
             * pending, and a completed retirement is not a failure. */
            saw_pending = opening;
            if (ol_net_listener_state(listener, NULL, NULL) == 0) {
                /* Only assert the pending facts while they are still
                 * observable: the harvest may publish mid-read. */
                (void)pending_retirement(listener);
            }
        } else {
            check(ol_net_listener_state(listener, NULL, NULL) == 1, "fence-stop: listener became ready");
            check(ol_net_endpoint_close(listener) == 0, "fence-stop: ready listener closed");
        }
        /* Stop the engine while the worker may still be inside the VFS call:
         * the join must cover the real worker return, and the harvest must
         * still publish the release (or the open failure) after that. */
        void *control = ol_net_request_shutdown(engine);
        const int64_t deadline = now_ms() + PROBE_WORKER_MS;
        int outcome = control != NULL ? ol_net_exit_outcome(control) : -1;
        while (outcome == 0 && now_ms() < deadline) {
            void *record = ol_net_take(engine);
            if (record != NULL) {
                (void)ol_net_ack(engine, record);
                (void)ol_net_free(record);
            }
            outcome = ol_net_exit_outcome(control);
        }
        check(outcome == 1, "fence-stop: reactor joined only after the worker returned (%d)",
              outcome);
        check(ol_net_endpoint_closed(listener) == 1,
              "fence-stop: the worker event was harvested and published after stop");
        {
            /* A worker that was skipped or lost the race reports a negative
             * state; one whose bind already completed and was then closed
             * legitimately reports the closed descriptor instead. Both are
             * settled; only "still opening" would be wrong here. */
            const int32_t settled_state = ol_net_listener_state(listener, NULL, NULL);
            check(settled_state != 0,
                  "fence-stop: the open is settled after the real return (%d)",
                  settled_state);
        }
        if (opening) {
            check(ol_net_endpoint_free(listener) == 0, "fence-stop: fenced listener freed");
        } else {
            check(ol_net_endpoint_free(listener) == 0, "fence-stop: ready listener freed");
        }
        {
            /* A worker that did reach bind leaves a socket node; one that was
             * skipped leaves nothing. Neither case may be an unlink. */
            struct stat st;
            if (stat(path, &st) == 0) {
                check(S_ISSOCK(st.st_mode),
                      "fence-stop: a harvested open left a real socket node");
            }
            (void)unlink(path);
        }
        check(ol_net_ack_exit(engine) == 0, "fence-stop: join confirmed");
        {
            const int64_t wait = now_ms() + PROBE_WORKER_MS;
            while (ol_net_destroyable(engine) != 1 && now_ms() < wait) {
                (void)poll(NULL, 0, 1);
            }
        }
        check(ol_net_destroy(engine) == 0, "fence-stop: engine destroyed");
        close(hint_fd);
    }
}

static void admission_truth(const char *absent_path, void *engine, int hint_fd)
{
    static const uint8_t abstract_name[] = {'o', 'r', 'o', 's', '-', 'a', 'd', 'm'};
    int32_t error = 0;

    check(ol_net_unix_listener(engine, OL_NET_UNIX_UNNAMED, abstract_name, 4, 1, &error) == NULL &&
              error == -EINVAL,
          "admission: unnamed is not a listener target (error=%d)", error);
    check(ol_net_unix_listener(engine, OL_NET_UNIX_ABSTRACT, abstract_name, 0, 1, &error) == NULL &&
              error == -EINVAL,
          "admission: an empty abstract name is refused (error=%d)", error);
    {
        static const uint8_t nul_path[] = {'o', 'r', 0, 's'};
        check(ol_net_unix_listener(engine, OL_NET_UNIX_PATHNAME, nul_path, 4, 1, &error) == NULL &&
                  error == -EINVAL,
              "admission: a pathname with an embedded NUL is refused (error=%d)", error);
    }

    /* Connecting to an absent pathname is an ENOENT decision, not a hang. */
    struct outcome absent;
    memset(&absent, 0, sizeof(absent));
    absent.fd = -1;
    const int32_t length = (int32_t)strlen(absent_path);
    check(run_request(engine, hint_fd, OL_NET_UNIX_CONNECT, NULL, (const uint8_t *)absent_path,
                      length, OL_NET_UNIX_PATHNAME, &absent, PROBE_WAIT_MS),
          "admission: connect to an absent path decided");
    check(absent.status == ENOENT, "admission: absent path status=%d (wanted %d)", absent.status,
          ENOENT);
    check(absent.fd < 0, "admission: absent path produced no descriptor (fd=%d)", absent.fd);
    {
        struct stat st;
        check(stat(absent_path, &st) != 0, "admission: nothing was created at the absent path");
    }

    /* A staged request that was never submitted rolls its admission back. */
    {
        void *request = ol_net_prepare(engine, OL_NET_UNIX_CONNECT, NULL, 0, 10, &error);
        check(request != NULL, "admission: unsubmitted request staged");
        if (request != NULL) {
            check(ol_net_request_unix_peer(request, OL_NET_UNIX_PATHNAME,
                                           (const uint8_t *)"x", 2) == -EINVAL,
                  "admission: a 1-byte pathname needs no terminator");
            check(ol_net_request_unix_peer(request, OL_NET_UNIX_ABSTRACT,
                                           (const uint8_t *)"\0n", 2) == 0,
                  "admission: abstract bytes keep a leading NUL");
            check(ol_net_free(request) == 0, "admission: the reservation was returned");
        }
    }
}

/* ------------------------------------------------------------------------- */
/* Close during a deferred open                                         */
/* ------------------------------------------------------------------------- */

/*
 * The VFS call is already in the kernel when close arrives. The exported close
 * is a bounded fence, so the fixture itself must wait (through listener state
 * and the closed observation) for the worker to return; the record must reach
 * a terminal state and no descriptor may be lost. The single slot must also
 * never be duplicated: a second pathname listener admitted while the first is
 * opening is refused with -EBUSY rather than queueing.
 *
 * Whether the close really lands inside the bind window is a race, so the
 * fixture retries a bounded number of times on its own engines and asserts the
 * pending-state facts only in a round that observed the window. A close that
 * arrives after the bind has already returned is the ordinary ready-listener
 * case, not a failure.
 */
static void close_during_open(const char *path)
{
    for (int attempt = 0; attempt < 4; attempt++) {
        int32_t error = 0;
        int pending_seen = 0;
        void *engine = ol_net_new(8, 4096, &error);

        check(engine != NULL && error == 0, "open-close: engine created (error=%d)", error);
        if (engine == NULL) {
            return;
        }
        const int hint_fd = ol_net_take_wake_fd(engine);
        const uint8_t *name = (const uint8_t *)path;
        const int32_t name_len = (int32_t)strlen(path);

        (void)unlink(path);
        void *first = ol_net_unix_listener(engine, OL_NET_UNIX_PATHNAME, name, name_len, 4,
                                           &error);
        check(first != NULL, "open-close: listener admitted (error=%d)", error);
        if (first == NULL) {
            if (hint_fd >= 0) {
                (void)close(hint_fd);
            }
            (void)ol_net_destroy(engine);
            return;
        }
        const int32_t before = ol_net_listener_state(first, NULL, NULL);
        if (before == 0) {
            char second_path[108];
            snprintf(second_path, sizeof(second_path), "%s-2", path);
            (void)unlink(second_path);
            void *second = ol_net_unix_listener(engine, OL_NET_UNIX_PATHNAME,
                                               (const uint8_t *)second_path,
                                               (int32_t)strlen(second_path), 4, &error);
            /* Reading state 0 does not pin the slot: the worker may finish
             * between that read and this admission. Both outcomes are legal --
             * -EBUSY while it is still busy, or a new handle once it is free. */
            check((second == NULL && error == -EBUSY) || (second != NULL && error == 0),
                  "open-close: a second admission is refused only while the slot is busy (%d)",
                  error);
            if (second != NULL) {
                check(ol_net_endpoint_close(second) == 0, "open-close: successor fenced");
                check(wait_endpoint_closed(second, PROBE_WAIT_MS) == 1, "open-close: successor retired");
                check(ol_net_endpoint_free(second) == 0, "open-close: successor freed");
                (void)unlink(second_path);
            }
            /* The exported close is a bounded fence: no internal wait. */
            const int64_t started = now_ms();
            check(ol_net_endpoint_close(first) == 0, "open-close: close accepted while opening");
            check(now_ms() - started < PROBE_WAIT_MS,
                  "open-close: close did not block on the worker");
            check(ol_net_endpoint_close(first) == 0, "open-close: close is idempotent");
            /* `before == 0` is the pre-close witness. Whether the handle is
             * still pending now is a race with the harvest, so the pending
             * facts are asserted only while they are still observable. */
            pending_seen = 1;
            int already_retired = 0;
            if (ol_net_listener_state(first, NULL, NULL) == 0 && pending_retirement(first)) {
                /* The observation is the truth: while the open is unpublished
                 * the record cannot be freed. The harvest may still complete
                 * between that read and this call, and then the free is the
                 * retirement itself -- both outcomes are correct, and a success
                 * means the handle is already gone. */
                const int32_t rc = ol_net_endpoint_free(first);
                check(rc == -EBUSY || rc == 0,
                      "open-close: free refuses a pending record or retires a released one (%d)",
                      rc);
                already_retired = rc == 0;
            }
            if (!already_retired) {
                /* Wait outside the library: state and the closed observation
                 * are the authority, and the fixture waits only through those. */
                check(wait_endpoint_closed(first, PROBE_WAIT_MS) == 1,
                      "open-close: the worker event published the real release");
                const int32_t state = ol_net_listener_state(first, NULL, NULL);
                check(state != 0, "open-close: terminal listener state after the release (%d)", state);
                check(ol_net_endpoint_free(first) == 0, "open-close: pending listener freed");
            }
        } else {
            check(before == 1, "open-close: an already-open listener reports ready (%d)", before);
            check(ol_net_endpoint_close(first) == 0, "open-close: close accepted");
            check(ol_net_endpoint_closed(first) == 1, "open-close: close did not return early");
            check(ol_net_endpoint_free(first) == 0, "open-close: listener freed");
        }
        {
            /* The library never unlinks. A worker skipped before bind created
             * nothing, which is also not an unlink. */
            struct stat st;
            if (stat(path, &st) == 0) {
                check(S_ISSOCK(st.st_mode), "open-close: an existing node is still a socket");
            } else {
                check(errno == ENOENT, "open-close: a skipped open created nothing");
            }
            (void)unlink(path);
        }
        if (hint_fd >= 0) {
            (void)close(hint_fd);
        }
        {
            void *control = ol_net_request_shutdown(engine);
            const int64_t deadline = now_ms() + PROBE_WORKER_MS;
            int outcome = control != NULL ? ol_net_exit_outcome(control) : -1;
            while (outcome == 0 && now_ms() < deadline) {
                void *record = ol_net_take(engine);
                if (record != NULL) {
                    (void)ol_net_ack(engine, record);
                    (void)ol_net_free(record);
                }
                outcome = ol_net_exit_outcome(control);
            }
            check(outcome == 1, "open-close: the reactor joined (outcome=%d)", outcome);
            check(ol_net_ack_exit(engine) == 0, "open-close: join confirmed");
            {
                const int64_t wait = now_ms() + PROBE_WAIT_MS;
                while (ol_net_destroyable(engine) != 1 && now_ms() < wait) {
                    (void)poll(NULL, 0, 1);
                }
            }
            check(ol_net_destroy(engine) == 0, "open-close: engine destroyed");
        }
        if (pending_seen) {
            return;
        }
    }
}

/* ------------------------------------------------------------------------- */
/* Early stop before the worker claims the open                             */
/* ------------------------------------------------------------------------- */

/*
 * Two-phase early stop on a real pathname listener. The offer latches the same
 * `closing` fact the full close latches, under ep->mu only: no descriptor, no
 * wake, no engine lock. The full close afterwards is still the real release.
 *
 * This part runs in every build, including the shipping archive where no
 * qualification gate exists, so it only asserts facts that are true whichever
 * side of the VFS entry won:
 *   - the offer is bounded, idempotent, and refuses a non-endpoint handle;
 *   - it never itself closes a descriptor;
 *   - the endpoint settles on OL_NET_LISTENER_STOPPED or a real native error,
 *     and a stopped listener never publishes a usable descriptor;
 *   - the ordinary close performs the real release and the handle frees.
 */
static void offer_close_stop(const char *path)
{
    int32_t error = 0;
    void *engine = ol_net_new(8, 4096, &error);
    check(engine != NULL && error == 0, "offer: engine created (error=%d)", error);
    if (engine == NULL) {
        return;
    }
    const int hint_fd = ol_net_take_wake_fd(engine);
    check(hint_fd >= 0, "offer: completion read end adopted (fd=%d)", hint_fd);

    (void)unlink(path);
    void *listener = ol_net_unix_listener(engine, OL_NET_UNIX_PATHNAME, (const uint8_t *)path,
                                          (int32_t)strlen(path), 4, &error);
    check(listener != NULL && error == 0, "offer: listener admitted (error=%d)", error);
    if (listener != NULL) {
        check(ol_net_endpoint_offer_close(NULL, OL_NET_CLOSED) == -EINVAL,
              "offer: a NULL handle is refused");
        check(ol_net_endpoint_offer_close(engine, OL_NET_CLOSED) == -EINVAL,
              "offer: a non-endpoint handle is refused");
        const int64_t started = now_ms();
        check(ol_net_endpoint_offer_close(listener, OL_NET_CANCELLED) == 0,
              "offer: the early stop latched its class on the real handle");
        check(now_ms() - started < PROBE_WAIT_MS,
              "offer: the early stop did not wait for the worker");
        check(ol_net_endpoint_offer_close(listener, OL_NET_CANCELLED) == 0,
              "offer: the early stop is idempotent");
        check(ol_net_endpoint_offer_close(listener, -EINVAL) == -EINVAL,
              "offer: an unnormalized class is refused");
        {
            /*
             * Whichever side of the VFS entry the offer won, the listener must
             * settle on the stop sentinel, a genuine native failure, or -- when
             * the real bind already won the race -- a ready descriptor that the
             * published gate still refuses. A fenced stop is never reported as
             * an errno alias (-ESRCH/-ECANCELED), and the snapshot class is
             * exactly the one that settlement owns.
             */
            const struct listener_snapshot settled =
                wait_listener_snapshot(listener, PROBE_WORKER_MS);
            check(settled.state == OL_NET_LISTENER_STOPPED || settled.state < 0 ||
                      settled.state == 1,
                  "offer: the stopped listener has a settled state (%d)", settled.state);
            check(settled.state != -ESRCH,
                  "offer: a fenced stop is not reported as real ESRCH (%d)", settled.state);
            check(settled.state != -ECANCELED,
                  "offer: a fenced stop is not reported as real ECANCELED (%d)", settled.state);
            check(settled.native_errno == 0 || settled.state < 0,
                  "offer: no errno is reported for a ready handle (%d)",
                  settled.native_errno);
            if (settled.state == OL_NET_LISTENER_STOPPED) {
                check(settled.stop_code == OL_NET_CANCELLED,
                      "offer: the offered class is the settled one (%d)", settled.stop_code);
                check(settled.native_errno == 0,
                      "offer: a logical stop reports no native errno (%d)",
                      settled.native_errno);
                check(ol_net_prepare(engine, OL_NET_ACCEPT, listener, 0, 7, &error) == NULL &&
                          error == -EBADF,
                      "offer: a stopped listener refuses accept admission (error=%d)", error);
            }
        }
        check(ol_net_endpoint_close(listener) == 0, "offer: the ordinary close is the real one");
        check(wait_endpoint_closed(listener, PROBE_WORKER_MS) == 1,
              "offer: the ordinary close released the descriptor");
        check(ol_net_endpoint_free(listener) == 0, "offer: the stopped listener freed");
    }
    {
        struct stat st;
        if (stat(path, &st) == 0) {
            check(S_ISSOCK(st.st_mode), "offer: any node left is a real socket");
        }
        (void)unlink(path);
    }

    if (hint_fd >= 0) {
        (void)close(hint_fd);
    }
    {
        void *control = ol_net_request_shutdown(engine);
        const int64_t deadline = now_ms() + PROBE_WORKER_MS;
        int outcome = control != NULL ? ol_net_exit_outcome(control) : -1;
        while (outcome == 0 && now_ms() < deadline) {
            void *record = ol_net_take(engine);
            if (record != NULL) {
                (void)ol_net_ack(engine, record);
                (void)ol_net_free(record);
            }
            outcome = ol_net_exit_outcome(control);
        }
        check(outcome == 1, "offer: the reactor joined (outcome=%d)", outcome);
        check(ol_net_ack_exit(engine) == 0, "offer: join confirmed");
        {
            const int64_t wait = now_ms() + PROBE_WAIT_MS;
            while (ol_net_destroyable(engine) != 1 && now_ms() < wait) {
                (void)poll(NULL, 0, 1);
            }
        }
        check(ol_net_destroy(engine) == 0, "offer: engine destroyed");
    }
}

#ifdef OL_TEST_PROBES
/*
 * Bounded poll of the qualification gates. Worker points: 1 before a listener
 * job reads `closing`, 2 in the harvest before publication, 3 immediately
 * before a pathname connect enters the kernel. The reactor gate is its idle
 * wait.
 */
static int wait_actor_gate(void *engine, int32_t point, int limit_ms)
{
    const int64_t deadline = now_ms() + limit_ms;

    for (;;) {
        const int32_t hit = ol_test_net_actor_gate_hit(engine);
        if (hit == point || now_ms() >= deadline) {
            return hit == point;
        }
        (void)poll(NULL, 0, 2);
    }
}

static int wait_worker_gate(void *engine, int32_t point, int limit_ms)
{
    const int64_t deadline = now_ms() + limit_ms;

    for (;;) {
        const int32_t hit = ol_test_net_worker_gate_hit(engine);
        if (hit == point || now_ms() >= deadline) {
            return hit == point;
        }
        (void)poll(NULL, 0, 2);
    }
}

/*
 * The same two-phase early stop, with both windows held deterministically by
 * the qualification gate so the exact pre-claim stop is proven rather than
 * sampled:
 *
 *   A. The worker is parked before it reads `closing`. The offer latches the
 *      fact, the worker then re-reads it and touches no VFS: no node may
 *      exist, the state is OL_NET_LISTENER_STOPPED, and the descriptor stays
 *      untouched until the ordinary close.
 *   B. The worker is parked inside the harvest, after the real bind returned.
 *      The descriptor already exists, so the offer must not publish it: the
 *      harvest releases it, keeps no descriptor on the endpoint, and reports
 *      the same sentinel. The node the kernel created is its own artifact and
 *      this probe removes it, never the library.
 */
static void offer_close_preclaim(const char *preclaim_path, const char *late_path)
{
    int32_t error = 0;
    void *engine = ol_net_new(8, 4096, &error);
    check(engine != NULL && error == 0, "offer-preclaim: engine created (error=%d)", error);
    if (engine == NULL) {
        return;
    }
    const int hint_fd = ol_net_take_wake_fd(engine);
    check(hint_fd >= 0, "offer-preclaim: completion read end adopted (fd=%d)", hint_fd);

    /* A. Pre-claim stop: the VFS call must never be reached. */
    (void)unlink(preclaim_path);
    check(ol_test_net_worker_hold(engine, 1) == 0, "offer-preclaim: the gate armed");
    void *listener = ol_net_unix_listener(engine, OL_NET_UNIX_PATHNAME,
                                          (const uint8_t *)preclaim_path,
                                          (int32_t)strlen(preclaim_path), 4, &error);
    check(listener != NULL && error == 0, "offer-preclaim: listener admitted (error=%d)", error);
    if (listener != NULL) {
        check(wait_worker_gate(engine, 1, PROBE_WAIT_MS),
              "offer-preclaim: the worker parked before the claim");
        check(ol_net_listener_state(listener, NULL, NULL) == 0,
              "offer-preclaim: still opening while the worker is parked");
        check(ol_net_endpoint_offer_close(listener, OL_NET_CANCELLED) == 0,
              "offer-preclaim: the early stop latched its class while parked");
        check(ol_net_endpoint_closed(listener) == 0,
              "offer-preclaim: the still-pending handle is not reported retired");
        check(ol_net_endpoint_free(listener) == -EBUSY,
              "offer-preclaim: the pending handle cannot be freed");
        ol_test_net_worker_release(engine);
        {
            const struct listener_snapshot settled = wait_listener_snapshot(listener, PROBE_WAIT_MS);
            check(settled.state == OL_NET_LISTENER_STOPPED,
                  "offer-preclaim: the preclaim stop published the sentinel (%d)", settled.state);
            check(settled.stop_code == OL_NET_CANCELLED,
                  "offer-preclaim: the offered class is the settled one (%d)", settled.stop_code);
            check(settled.native_errno == 0,
                  "offer-preclaim: a skipped-before-claim open reports no errno (%d)",
                  settled.native_errno);
        }
        {
            struct stat st;
            check(stat(preclaim_path, &st) != 0 && errno == ENOENT,
                  "offer-preclaim: the preclaim stop created no node");
        }
        /* The worker never reached bind, so no descriptor ever existed: the
         * handle now reports a real retirement that the library did perform. */
        check(ol_net_endpoint_closed(listener) == 1,
              "offer-preclaim: a skipped open retires with no descriptor");
        check(ol_net_endpoint_close(listener) == 0,
              "offer-preclaim: the ordinary close still succeeds");
        check(wait_endpoint_closed(listener, PROBE_WAIT_MS) == 1,
              "offer-preclaim: the ordinary close released the descriptor");
        check(ol_net_endpoint_free(listener) == 0, "offer-preclaim: the stopped listener freed");
    }

    /* B. Late real open: the VFS already returned, the harvest still owns it. */
    (void)unlink(late_path);
    check(ol_test_net_worker_hold(engine, 2) == 0, "offer-late: the gate armed");
    void *late = ol_net_unix_listener(engine, OL_NET_UNIX_PATHNAME, (const uint8_t *)late_path,
                                      (int32_t)strlen(late_path), 4, &error);
    check(late != NULL && error == 0, "offer-late: listener admitted (error=%d)", error);
    if (late != NULL) {
        check(wait_worker_gate(engine, 2, PROBE_WORKER_MS),
              "offer-late: the harvest parked before publishing the real open");
        check(ol_net_endpoint_offer_close(late, OL_NET_TIMEOUT) == 0,
              "offer-late: the early stop latched its class during the harvest");
        ol_test_net_worker_release(engine);
        {
            const struct listener_snapshot settled = wait_listener_snapshot(late, PROBE_WORKER_MS);
            check(settled.state == OL_NET_LISTENER_STOPPED,
                  "offer-late: the released open published the sentinel (%d)", settled.state);
            check(settled.stop_code == OL_NET_TIMEOUT,
                  "offer-late: the offered class is the settled one (%d)", settled.stop_code);
            check(settled.native_errno == 0,
                  "offer-late: a released successful open reports no errno (%d)",
                  settled.native_errno);
            check(settled.state != -ECANCELED,
                  "offer-late: the stop sentinel is not a real native class (%d)",
                  settled.state);
        }
        check(ol_net_endpoint_closed(late) == 1,
              "offer-late: the released descriptor was reclaimed, not published");
        {
            struct stat st;
            /* A real bind did happen, so the node the kernel created stays:
             * the library never unlinks it. Removing it is this probe's job. */
            check(stat(late_path, &st) == 0 && S_ISSOCK(st.st_mode),
                  "offer-late: the late bind left a real node for the owner");
        }
        /*
         * Prove the descriptor itself was really released, not merely dropped:
         * the retained node must now refuse a real connection. A listener that
         * was still open would accept or at least queue this peer.
         */
        check(node_refuses_connect(late_path),
              "offer-late: the retained node refuses a real connect");
        /* One more authority read: the fd is gone and the class is unchanged. */
        check(ol_net_endpoint_closed(late) == 1,
              "offer-late: the release is stable across later observations");
        (void)unlink(late_path);
        check(ol_net_endpoint_free(late) == 0, "offer-late: the late listener freed");
    }

    if (hint_fd >= 0) {
        (void)close(hint_fd);
    }
    {
        void *control = ol_net_request_shutdown(engine);
        const int64_t deadline = now_ms() + PROBE_WORKER_MS;
        int outcome = control != NULL ? ol_net_exit_outcome(control) : -1;
        while (outcome == 0 && now_ms() < deadline) {
            void *record = ol_net_take(engine);
            if (record != NULL) {
                (void)ol_net_ack(engine, record);
                (void)ol_net_free(record);
            }
            outcome = ol_net_exit_outcome(control);
        }
        check(outcome == 1, "offer-preclaim: the reactor joined (outcome=%d)", outcome);
        check(ol_net_ack_exit(engine) == 0, "offer-preclaim: join confirmed");
        {
            const int64_t wait = now_ms() + PROBE_WAIT_MS;
            while (ol_net_destroyable(engine) != 1 && now_ms() < wait) {
                (void)poll(NULL, 0, 1);
            }
        }
        check(ol_net_destroy(engine) == 0, "offer-preclaim: engine destroyed");
    }
}
#endif /* OL_TEST_PROBES */

/* Stops are observed on both sides: one latched before a submitted accept ever
 * reaches a peer, and one latched on a connect that already created a socket. */
static void stop_before_syscall(void *engine, int hint_fd)
{
    static const uint8_t name[] = {'o', 'r', 'o', 's', '-', 's', 't', 'o', 'p'};
    const int32_t name_len = (int32_t)sizeof(name);
    int32_t error = 0;
    void *listener = ol_net_unix_listener(engine, OL_NET_UNIX_ABSTRACT, name, name_len, 4, &error);

    check(listener != NULL, "stop: listener opened (error=%d)", error);
    if (listener == NULL) {
        return;
    }
    void *accept_req = ol_net_prepare(engine, OL_NET_ACCEPT, listener, 0, 4, &error);
    check(accept_req != NULL, "stop: accept staged");
    if (accept_req == NULL) {
        (void)ol_net_endpoint_close(listener);
        (void)ol_net_endpoint_free(listener);
        return;
    }
    check(ol_net_submit(engine, accept_req) == 0, "stop: accept submitted");
    check(ol_net_offer_stop(accept_req, OL_NET_CANCELLED) == 1, "stop: offer latched");
    check(ol_net_offer_stop(accept_req, OL_NET_TIMEOUT) == 0, "stop: first class is fixed");
    check(ol_net_request_stop(accept_req, OL_NET_TIMEOUT) == 0,
          "stop: notify keeps the first class");
    void *record = wait_record(engine, hint_fd, accept_req, PROBE_WAIT_MS);
    check(record != NULL, "stop: stopped accept completed");
    if (record != NULL) {
        check(ol_net_result_status(accept_req) == OL_NET_CANCELLED,
              "stop: published class is the latched one (%d)", ol_net_result_status(accept_req));
        check(ol_net_take_fd(accept_req) == -ENOENT, "stop: no descriptor escaped");
        check(ol_net_ack(engine, accept_req) == 0, "stop: acked");
        check(ol_net_free(accept_req) == 0, "stop: freed");
    }

    /* A connect stopped in flight must reclaim the socket it created. */
    void *connect_req = ol_net_prepare(engine, OL_NET_UNIX_CONNECT, NULL, 0, 5, &error);
    if (connect_req != NULL) {
        check(ol_net_request_unix_peer(connect_req, OL_NET_UNIX_ABSTRACT, (const uint8_t *)"absent",
                                       6) == 0,
              "stop: connect destination staged");
        check(ol_net_submit(engine, connect_req) == 0, "stop: connect submitted");
        /* The destination is absent, so this connect can be decided by its own
         * attempt before the stop is latched. Either outcome is real; what must
         * hold is that a latched stop owns the published class and no produced
         * socket escapes. */
        const int latched = ol_net_request_stop(connect_req, OL_NET_CLOSED);
        check(latched == 1 || latched == 0, "stop: the connect stop offer was accepted or moot");
        record = wait_record(engine, hint_fd, connect_req, PROBE_WAIT_MS);
        check(record != NULL, "stop: the connect record completed");
        if (record != NULL) {
            const int status = ol_net_result_status(connect_req);
            if (latched == 1) {
                /* The latched class owns the published result; a real errno
                 * survives only as the diagnostic native code. */
                check(status == OL_NET_CLOSED,
                      "stop: a latched connect stop publishes Closed (%d)", status);
                check(ol_net_result_native(connect_req) >= 0,
                      "stop: the connect diagnostic errno is non-negative (%d)",
                      ol_net_result_native(connect_req));
            } else {
                check(status == 0 || status > 0,
                      "stop: an unlatched connect publishes its own outcome (%d)", status);
            }
            check(status != OL_NET_NOT_DECIDED,
                  "stop: the connect record is decided (%d)", status);
            check(ol_net_take_fd(connect_req) == -ENOENT, "stop: connect fd reclaimed");
            (void)ol_net_ack(engine, connect_req);
            (void)ol_net_free(connect_req);
        }
    }
    check(ol_net_endpoint_close(listener) == 0, "stop: listener closed");
    check(ol_net_endpoint_free(listener) == 0, "stop: listener freed");
}

/* ------------------------------------------------------------------------- */
/* Endpoint provenance for refused Unix operations                           */
/* ------------------------------------------------------------------------- */

/*
 * A refusal is blamed on an operation only when that operation really entered
 * the kernel. Each fact is read through its own selector, so an attempt exists
 * exactly when bind(2)/connect(2) ran, and a configured target or a staged
 * destination never appears as a kernel observation.
 */
static void bind_provenance(void)
{
    static const uint8_t name[] = {'o', 'r', 'o', 's', 0, 'p', 'r', 'o', 'v'};
    const int32_t name_len = (int32_t)sizeof(name);
    static const uint8_t path[] = {'p', 'r', 'o', 'v', '-', 'o', 'c', 'c'};
    const int32_t path_len = (int32_t)sizeof(path);
    int32_t error = 0;
    uint8_t buffer[108];
    int32_t kind = -1;
    void *engine = ol_net_new(8, 8192, &error);

    check(engine != NULL && error == 0, "provenance-bind: engine created (error=%d)", error);
    if (engine == NULL) {
        return;
    }

    /* A synchronous abstract refusal is a real attempted bind. */
    {
        void *first;
        void *second;
        int32_t entered = -1;

        first = ol_net_unix_listener_result(engine, OL_NET_UNIX_ABSTRACT, name, name_len, 4, &error,
                                            &entered);

        check(first != NULL && error == 0 && entered == 1,
              "provenance-bind: abstract owner opened with a certified bind (error=%d entered=%d)",
              error, entered);
        entered = -1;
        second = ol_net_unix_listener_result(engine, OL_NET_UNIX_ABSTRACT, name, name_len, 4, &error,
                                            &entered);
        check(second == NULL && error == -EADDRINUSE,
              "provenance-bind: the second abstract bind is EADDRINUSE (error=%d)", error);
        check(entered == 1,
              "provenance-bind: the refusing call certifies its own bind (entered=%d)", entered);
        if (first != NULL) {
            (void)ol_net_endpoint_close(first);
            (void)ol_net_endpoint_free(first);
        }
    }

    /* A validation refusal never entered the kernel, so no attempt exists. */
    {
        int32_t entered = -1;

        check(ol_net_unix_listener_result(engine, OL_NET_UNIX_UNNAMED, name, name_len, 4, &error,
                                          &entered) == NULL &&
                  error == -EINVAL,
              "provenance-bind: an unnamed target is EINVAL (error=%d)", error);
        check(entered == 0,
              "provenance-bind: a pre-syscall refusal certifies no bind (entered=%d)", entered);
    }

    /* A real pathname bind failure keeps its handle and its exact input. */
    {
        static const char owned[] = "prov-occ";
        int file;
        void *failed;

        (void)unlink(owned);
        file = open(owned, O_CREAT | O_WRONLY | O_CLOEXEC, 0600);
        check(file >= 0, "provenance-bind: the path owner created a file");
        if (file >= 0) {
            (void)close(file);
        }
        {
            int32_t entered = -1;

            failed = ol_net_unix_listener_result(engine, OL_NET_UNIX_PATHNAME, path, path_len, 4,
                                                 &error, &entered);
            check(failed != NULL && error == 0,
                  "provenance-bind: the failing pathname bind is admitted (error=%d)", error);
            check(entered == 0,
                  "provenance-bind: a deferred pathname admission certifies no bind (entered=%d)",
                  entered);
        }
        if (failed != NULL) {
            {
                const struct listener_snapshot settled = wait_listener_snapshot(failed, PROBE_WORKER_MS);
                check(settled.state == -EADDRINUSE,
                      "provenance-bind: the real bind failure is published (%d)", settled.state);
            }
            check(expect_name(failed, OL_NET_ADDR_ATTEMPTED_LOCAL, OL_NET_UNIX_PATHNAME, path,
                              path_len, "provenance-bind attempted local"),
                  "provenance-bind: the failed bind reports the exact input it used");
            expect_name(failed, OL_NET_ADDR_LOCAL, OL_NET_UNIX_PATHNAME, path, path_len,
                        "provenance-bind configured local");
            kind = -1;
            check(ol_net_unix_address(failed, OL_NET_ADDR_OBSERVED_LOCAL, &kind, buffer,
                                      (int32_t)sizeof(buffer)) == 0 && kind == 0,
                  "provenance-bind: a bound endpoint reports no observed local (kind=%d)", kind);
            kind = -1;
            check(ol_net_unix_address(failed, OL_NET_ADDR_OBSERVED_PEER, &kind, buffer,
                                      (int32_t)sizeof(buffer)) == 0 && kind == 0,
                  "provenance-bind: a bound endpoint reports no observed peer (kind=%d)", kind);
            check(ol_net_endpoint_free(failed) == 0, "provenance-bind: the failed handle was freed");
        }
        (void)unlink(owned);
    }

    /* A bind skipped before the syscall keeps the stop class and no attempt. */
#ifdef OL_TEST_PROBES
    if (ol_test_net_worker_hold(engine, 1) == 0) {
        void *pending = ol_net_unix_listener(engine, OL_NET_UNIX_PATHNAME, path, path_len, 4,
                                             &error);

        check(pending != NULL && error == 0,
              "provenance-bind: the skipped pathname bind is admitted (error=%d)", error);
        if (pending != NULL) {
            check(wait_worker_gate(engine, 1, PROBE_WAIT_MS),
                  "provenance-bind: the worker parked before the VFS call");
            kind = -1;
            check(ol_net_unix_address(pending, OL_NET_ADDR_ATTEMPTED_LOCAL, &kind, buffer,
                                      (int32_t)sizeof(buffer)) == 0 && kind == 0,
                  "provenance-bind: a parked pre-claim bind reports no attempt (kind=%d)", kind);
            check(ol_net_endpoint_offer_close(pending, OL_NET_CANCELLED) == 0,
                  "provenance-bind: the early stop latched");
            ol_test_net_worker_release(engine);
            {
                const struct listener_snapshot settled = wait_listener_snapshot(pending, PROBE_WORKER_MS);
                check(settled.state == OL_NET_LISTENER_STOPPED &&
                          settled.stop_code == OL_NET_CANCELLED,
                      "provenance-bind: the skipped bind kept the stop class (%d/%d)",
                      settled.state, settled.stop_code);
            }
            kind = -1;
            check(ol_net_unix_address(pending, OL_NET_ADDR_ATTEMPTED_LOCAL, &kind, buffer,
                                      (int32_t)sizeof(buffer)) == 0 && kind == 0,
                  "provenance-bind: the skipped bind never gained an attempt (kind=%d)", kind);
            (void)ol_net_endpoint_close(pending);
            (void)ol_net_endpoint_free(pending);
        }
    } else {
        check(0, "provenance-bind: the worker gate armed");
    }
#else
    (void)path;
#endif

    {
        void *control = ol_net_request_shutdown(engine);
        const int64_t deadline = now_ms() + PROBE_WORKER_MS;
        int outcome = control != NULL ? ol_net_exit_outcome(control) : -1;

        while (outcome == 0 && now_ms() < deadline) {
            void *record = ol_net_take(engine);
            if (record != NULL) {
                (void)ol_net_ack(engine, record);
                (void)ol_net_free(record);
            }
            outcome = ol_net_exit_outcome(control);
        }
        check(outcome == 1, "provenance-bind: the reactor joined (outcome=%d)", outcome);
        check(ol_net_ack_exit(engine) == 0, "provenance-bind: join confirmed");
        {
            const int64_t wait = now_ms() + PROBE_WAIT_MS;
            while (ol_net_destroyable(engine) != 1 && now_ms() < wait) {
                (void)poll(NULL, 0, 1);
            }
        }
        check(ol_net_destroy(engine) == 0, "provenance-bind: engine destroyed");
    }
}

/* A refused dial reports the destination its connect(2) really used and never
 * a kernel peer; a dial stopped before any syscall reports neither. */
static void dial_provenance(const char *absent_path)
{
    static const uint8_t refused[] = {'o', 'r', 'o', 's', 0, 'n', 'o', 'p', 'e'};
    const int32_t refused_len = (int32_t)sizeof(refused);
    static const uint8_t stopped_name[] = {'o', 'r', 'o', 's', '-', 's', 't', 'o', 'p', 'd'};
    const int32_t stopped_len = (int32_t)sizeof(stopped_name);
    int32_t error = 0;
    void *engine = ol_net_new(8, 8192, &error);
    const int hint_fd = engine != NULL ? ol_net_take_wake_fd(engine) : -1;

    check(engine != NULL && hint_fd >= 0, "provenance-dial: engine ready (error=%d)", error);
    if (engine == NULL || hint_fd < 0) {
        if (engine != NULL) {
            (void)ol_net_destroy(engine);
        }
        return;
    }

    /* Abstract refusal: the kernel reported ECONNREFUSED for this destination. */
    {
        void *request = submit_connect(engine, OL_NET_UNIX_ABSTRACT, refused, refused_len, 91);

        if (request != NULL && wait_record(engine, hint_fd, request, PROBE_WAIT_MS) != NULL) {
            uint8_t buffer[108];
            int32_t kind = -1;

            check(ol_net_result_status(request) == ECONNREFUSED,
                  "provenance-dial: the abstract refusal is ECONNREFUSED (%d)",
                  ol_net_result_status(request));
            check(expect_name(request, OL_NET_ADDR_ATTEMPTED_PEER, OL_NET_UNIX_ABSTRACT, refused,
                              refused_len, "provenance-dial attempted peer"),
                  "provenance-dial: the refused dial reports its exact destination");
            kind = -1;
            check(ol_net_unix_address(request, OL_NET_ADDR_OBSERVED_PEER, &kind, buffer,
                                      (int32_t)sizeof(buffer)) == 0 && kind == 0,
                  "provenance-dial: a refused dial invents no peer (kind=%d)", kind);
            kind = -1;
            check(ol_net_unix_address(request, OL_NET_ADDR_ATTEMPTED_LOCAL, &kind, buffer,
                                      (int32_t)sizeof(buffer)) == 0 && kind == 0,
                  "provenance-dial: a dial reports no attempted bind (kind=%d)", kind);
            (void)ol_net_ack(engine, request);
        } else {
            check(0, "provenance-dial: the abstract refusal decided");
        }
        if (request != NULL) {
            (void)ol_net_free(request);
        }
    }

    /* A real pathname ENOENT is an attempted connect to those exact bytes. */
    {
        void *request = submit_connect(engine, OL_NET_UNIX_PATHNAME, (const uint8_t *)absent_path,
                                       (int32_t)strlen(absent_path), 92);

        if (request != NULL && wait_record(engine, hint_fd, request, PROBE_WAIT_MS) != NULL) {
            check(ol_net_result_status(request) == ENOENT,
                  "provenance-dial: the absent pathname is ENOENT (%d)",
                  ol_net_result_status(request));
            check(expect_name(request, OL_NET_ADDR_ATTEMPTED_PEER, OL_NET_UNIX_PATHNAME,
                              (const uint8_t *)absent_path, (int32_t)strlen(absent_path),
                              "provenance-dial attempted pathname"),
                  "provenance-dial: the pathname attempt is exact");
            (void)ol_net_ack(engine, request);
        } else {
            check(0, "provenance-dial: the absent pathname decided");
        }
        if (request != NULL) {
            (void)ol_net_free(request);
        }
    }

    /* A stop latched before submission reaches no syscall: no attempt. */
    {
        void *request = ol_net_prepare(engine, OL_NET_UNIX_CONNECT, NULL, 0, 93, &error);

        check(request != NULL && error == 0, "provenance-dial: the stopped request staged");
        if (request != NULL) {
            uint8_t buffer[108];
            int32_t kind = -1;

            check(ol_net_request_unix_peer(request, OL_NET_UNIX_ABSTRACT, stopped_name,
                                           stopped_len) == 0,
                  "provenance-dial: the stopped destination staged");
            check(ol_net_offer_stop(request, OL_NET_CANCELLED) == 1,
                  "provenance-dial: the pre-claim stop latched");
            check(ol_net_submit(engine, request) == 0, "provenance-dial: the stopped dial submitted");
            if (wait_record(engine, hint_fd, request, PROBE_WAIT_MS) != NULL) {
                check(ol_net_result_status(request) == OL_NET_CANCELLED,
                      "provenance-dial: the stop owns the class (%d)",
                      ol_net_result_status(request));
                kind = -1;
                check(ol_net_unix_address(request, OL_NET_ADDR_ATTEMPTED_PEER, &kind, buffer,
                                          (int32_t)sizeof(buffer)) == 0 && kind == 0,
                      "provenance-dial: a pre-syscall stop reports no attempt (kind=%d)", kind);
                (void)ol_net_ack(engine, request);
            } else {
                check(0, "provenance-dial: the stopped dial decided");
            }
            (void)ol_net_free(request);
        }
    }

    if (hint_fd >= 0) {
        (void)close(hint_fd);
    }
    {
        void *control = ol_net_request_shutdown(engine);
        const int64_t deadline = now_ms() + PROBE_WORKER_MS;
        int outcome = control != NULL ? ol_net_exit_outcome(control) : -1;

        while (outcome == 0 && now_ms() < deadline) {
            void *record = ol_net_take(engine);
            if (record != NULL) {
                (void)ol_net_ack(engine, record);
                (void)ol_net_free(record);
            }
            outcome = ol_net_exit_outcome(control);
        }
        check(outcome == 1, "provenance-dial: the reactor joined (outcome=%d)", outcome);
        check(ol_net_ack_exit(engine) == 0, "provenance-dial: join confirmed");
        {
            const int64_t wait = now_ms() + PROBE_WAIT_MS;
            while (ol_net_destroyable(engine) != 1 && now_ms() < wait) {
                (void)poll(NULL, 0, 1);
            }
        }
        check(ol_net_destroy(engine) == 0, "provenance-dial: engine destroyed");
    }
}

#ifdef OL_TEST_PROBES
/*
 * An accepted socket whose peer name the published 1..107-byte bound cannot
 * represent is a decided failure carrying the real errno. The already decoded
 * local name survives and the peer stays absent: no truncation, no invented
 * Unnamed. The 108-byte peer is an independent raw socket.
 */
static void accept_provenance(void)
{
    static const uint8_t own[] = {'a', 'c', 'c', 0, 'o', 'w', 'n'};
    const int32_t own_len = (int32_t)sizeof(own);
    char long_path[109];
    int32_t error = 0;
    void *engine = ol_net_new(8, 8192, &error);
    const int hint_fd = engine != NULL ? ol_net_take_wake_fd(engine) : -1;
    uint8_t buffer[108];
    int32_t kind = -1;
    void *listener = NULL;
    int raw = -1;

    check(engine != NULL && hint_fd >= 0, "provenance-accept: engine ready (error=%d)", error);
    if (engine == NULL || hint_fd < 0) {
        if (engine != NULL) {
            (void)ol_net_destroy(engine);
        }
        return;
    }
    memset(long_path, 'P', 108);
    long_path[108] = '\0';

    /* Positive control: a normal named peer must be returned by the strict
     * selector, so the oversized negative cannot pass by discarding every
     * stream peer. */
    {
        static const uint8_t named_peer[] = {'p', 'e', 'e', 'r', 0, 'n', 'a', 'm', 'e'};
        const int32_t named_len = (int32_t)sizeof(named_peer);
        static const uint8_t client_name[] = {'c', 'l', 'i', 0, 'n', 'a', 'm', 'e'};
        const int32_t client_len = (int32_t)sizeof(client_name);
        void *named_listener = ol_net_unix_listener(engine, OL_NET_UNIX_ABSTRACT, named_peer,
                                                    named_len, 4, &error);
        const int named_raw = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
        struct sockaddr_un target;
        void *accept_req;
        int32_t got_kind = -1;

        check(named_listener != NULL && error == 0,
              "provenance-accept: the named listener opened (error=%d)", error);
        check(named_raw >= 0, "provenance-accept: the named peer socket exists");
        if (named_listener != NULL && named_raw >= 0) {
            /* A named client, so the accepted peer is a representable name. An
             * unbound client would be a genuine Unnamed, not a missing fact. */
            memset(&target, 0, sizeof(target));
            target.sun_family = AF_UNIX;
            memcpy(target.sun_path + 1, client_name, (size_t)client_len);
            check(bind(named_raw, (const struct sockaddr *)&target,
                       (socklen_t)(offsetof(struct sockaddr_un, sun_path) + 1 + client_len)) == 0,
                  "provenance-accept: the named peer bound its own abstract name (errno=%d)", errno);
            memset(&target, 0, sizeof(target));
            target.sun_family = AF_UNIX;
            memcpy(target.sun_path + 1, named_peer, (size_t)named_len);
            check(connect(named_raw, (const struct sockaddr *)&target,
                          (socklen_t)(offsetof(struct sockaddr_un, sun_path) + 1 + named_len)) == 0,
                  "provenance-accept: the named peer connected (errno=%d)", errno);
            accept_req = ol_net_prepare(engine, OL_NET_ACCEPT, named_listener, 0, 95, &error);
            if (accept_req != NULL && ol_net_submit(engine, accept_req) == 0 &&
                wait_record(engine, hint_fd, accept_req, PROBE_WAIT_MS) != NULL) {
                const int accepted_fd = ol_net_take_fd(accept_req);

                check(ol_net_result_status(accept_req) == 0 && accepted_fd >= 0,
                      "provenance-accept: the named accept succeeded (status=%d)",
                      ol_net_result_status(accept_req));
                {
                    const int32_t got = ol_net_unix_address(accept_req, OL_NET_ADDR_OBSERVED_PEER,
                                                            &got_kind, buffer, (int32_t)sizeof(buffer));
                    check(got == client_len && got_kind == OL_NET_UNIX_ABSTRACT &&
                              memcmp(buffer, client_name, (size_t)client_len) == 0,
                          "provenance-accept: the strict selector returns the named peer (len=%d kind=%d)",
                          got, got_kind);
                }
                if (accepted_fd >= 0) {
                    (void)close(accepted_fd);
                }
                (void)ol_net_ack(engine, accept_req);
            } else {
                check(0, "provenance-accept: the named accept decided");
            }
            if (accept_req != NULL) {
                (void)ol_net_free(accept_req);
            }
        }
        if (named_raw >= 0) {
            (void)close(named_raw);
        }
        if (named_listener != NULL) {
            (void)ol_net_endpoint_close(named_listener);
            (void)ol_net_endpoint_free(named_listener);
        }
    }

    /* A real Unnamed observation is a fact, not an absent address. */
    {
        static const uint8_t anon_peer[] = {'p', 'e', 'e', 'r', 0, 'a', 'n', 'o', 'n'};
        const int32_t anon_len = (int32_t)sizeof(anon_peer);
        void *anon_listener = ol_net_unix_listener(engine, OL_NET_UNIX_ABSTRACT, anon_peer,
                                                   anon_len, 4, &error);
        const int anon_raw = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
        struct sockaddr_un target;
        void *accept_req;
        int32_t got_kind = -1;

        check(anon_listener != NULL && anon_raw >= 0,
              "provenance-accept: unnamed fixtures ready (error=%d)", error);
        if (anon_listener != NULL && anon_raw >= 0) {
            memset(&target, 0, sizeof(target));
            target.sun_family = AF_UNIX;
            memcpy(target.sun_path + 1, anon_peer, (size_t)anon_len);
            check(connect(anon_raw, (const struct sockaddr *)&target,
                          (socklen_t)(offsetof(struct sockaddr_un, sun_path) + 1 + anon_len)) == 0,
                  "provenance-accept: the unbound client connected (errno=%d)", errno);
            accept_req = ol_net_prepare(engine, OL_NET_ACCEPT, anon_listener, 0, 96, &error);
            if (accept_req != NULL && ol_net_submit(engine, accept_req) == 0 &&
                wait_record(engine, hint_fd, accept_req, PROBE_WAIT_MS) != NULL) {
                const int accepted_fd = ol_net_take_fd(accept_req);
                const int32_t got = ol_net_unix_address(accept_req, OL_NET_ADDR_OBSERVED_PEER,
                                                        &got_kind, buffer, (int32_t)sizeof(buffer));

                check(ol_net_result_status(accept_req) == 0 && accepted_fd >= 0,
                      "provenance-accept: the unnamed accept succeeded (status=%d)",
                      ol_net_result_status(accept_req));
                check(got == 0 && got_kind == OL_NET_UNIX_UNNAMED,
                      "provenance-accept: a real Unnamed peer stays observable (len=%d kind=%d)",
                      got, got_kind);
                if (accepted_fd >= 0) {
                    (void)close(accepted_fd);
                }
                (void)ol_net_ack(engine, accept_req);
            } else {
                check(0, "provenance-accept: the unnamed accept decided");
            }
            if (accept_req != NULL) {
                (void)ol_net_free(accept_req);
            }
            (void)close(anon_raw);
        }
        if (anon_listener != NULL) {
            (void)ol_net_endpoint_close(anon_listener);
            (void)ol_net_endpoint_free(anon_listener);
        }
    }

    listener = ol_net_unix_listener(engine, OL_NET_UNIX_ABSTRACT, own, own_len, 4, &error);
    check(listener != NULL && error == 0, "provenance-accept: listener opened (error=%d)", error);
    if (listener != NULL) {
        check(wait_listener_state(listener, PROBE_WORKER_MS) == 1,
              "provenance-accept: the listener is really listening");
    }
    raw = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    check(raw >= 0, "provenance-accept: the independent peer socket exists");
    if (listener != NULL && raw >= 0) {
        struct sockaddr_un address;
        struct sockaddr_un target;
        void *accept_req = NULL;

        memset(&address, 0, sizeof(address));
        address.sun_family = AF_UNIX;
        memcpy(address.sun_path, long_path, 108);
        check(bind(raw, (const struct sockaddr *)&address,
                   (socklen_t)(offsetof(struct sockaddr_un, sun_path) + 108)) == 0,
              "provenance-accept: the kernel accepted the 108-byte peer name (errno=%d)", errno);
        /* An abstract target keeps the kernel's leading namespace NUL; the
         * name bytes follow it verbatim. */
        memset(&target, 0, sizeof(target));
        target.sun_family = AF_UNIX;
        memcpy(target.sun_path + 1, own, (size_t)own_len);
        check(connect(raw, (const struct sockaddr *)&target,
                      (socklen_t)(offsetof(struct sockaddr_un, sun_path) + 1 + own_len)) == 0,
              "provenance-accept: the long-name peer really connected (errno=%d)", errno);
        accept_req = ol_net_prepare(engine, OL_NET_ACCEPT, listener, 0, 94, &error);
        if (accept_req != NULL && ol_net_submit(engine, accept_req) == 0 &&
            wait_record(engine, hint_fd, accept_req, PROBE_WAIT_MS) != NULL) {
            check(ol_net_result_status(accept_req) == ENAMETOOLONG,
                  "provenance-accept: the unrepresentable peer fails with ENAMETOOLONG (%d)",
                  ol_net_result_status(accept_req));
            check(ol_net_result_native(accept_req) == ENAMETOOLONG,
                  "provenance-accept: the native status is the same real errno (%d)",
                  ol_net_result_native(accept_req));
            check(ol_net_take_fd(accept_req) == -ENOENT,
                  "provenance-accept: no descriptor escaped a failed accept");
            check(expect_name(accept_req, OL_NET_ADDR_OBSERVED_LOCAL, OL_NET_UNIX_ABSTRACT, own,
                              own_len, "provenance-accept observed local"),
                  "provenance-accept: the already decoded local name survives");
            kind = -1;
            check(ol_net_unix_address(accept_req, OL_NET_ADDR_OBSERVED_PEER, &kind, buffer,
                                      (int32_t)sizeof(buffer)) == 0 && kind == 0,
                  "provenance-accept: the unrepresentable peer is absent, not truncated (kind=%d)",
                  kind);
            (void)ol_net_ack(engine, accept_req);
        } else {
            check(0, "provenance-accept: the accept over a long peer decided");
        }
        if (accept_req != NULL) {
            (void)ol_net_free(accept_req);
        }
    }
    if (raw >= 0) {
        (void)close(raw);
        /* The 108-byte node is this fixture's own; the library never creates it. */
        (void)unlink(long_path);
    }
    if (listener != NULL) {
        (void)ol_net_endpoint_close(listener);
        (void)ol_net_endpoint_free(listener);
    }
    if (hint_fd >= 0) {
        (void)close(hint_fd);
    }
    {
        void *control = ol_net_request_shutdown(engine);
        const int64_t deadline = now_ms() + PROBE_WORKER_MS;
        int outcome = control != NULL ? ol_net_exit_outcome(control) : -1;

        while (outcome == 0 && now_ms() < deadline) {
            void *record = ol_net_take(engine);
            if (record != NULL) {
                (void)ol_net_ack(engine, record);
                (void)ol_net_free(record);
            }
            outcome = ol_net_exit_outcome(control);
        }
        check(outcome == 1, "provenance-accept: the reactor joined (outcome=%d)", outcome);
        check(ol_net_ack_exit(engine) == 0, "provenance-accept: join confirmed");
        {
            const int64_t wait = now_ms() + PROBE_WAIT_MS;
            while (ol_net_destroyable(engine) != 1 && now_ms() < wait) {
                (void)poll(NULL, 0, 1);
            }
        }
        check(ol_net_destroy(engine) == 0, "provenance-accept: engine destroyed");
    }
}

#endif /* OL_TEST_PROBES */

static void teardown(void *engine)
{
    void *control = ol_net_request_shutdown(engine);
    check(control != NULL, "teardown: exit control published");
    if (control != NULL) {
        const int64_t deadline = now_ms() + PROBE_WAIT_MS;
        int outcome = ol_net_exit_outcome(control);
        while (outcome == 0 && now_ms() < deadline) {
            void *record = ol_net_take(engine);
            if (record != NULL) {
                check(ol_net_result_status(record) != OL_NET_NOT_DECIDED,
                      "teardown: drained record was decided");
                (void)ol_net_ack(engine, record);
                (void)ol_net_free(record);
            }
            outcome = ol_net_exit_outcome(control);
        }
        check(outcome == 1, "teardown: reactor joined (outcome=%d)", outcome);
        check(ol_net_ack_exit(engine) == 0, "teardown: join confirmed");
        {
            const int64_t deadline = now_ms() + PROBE_WAIT_MS;
            int stage = ol_net_exit_stage(engine);
            while (stage < OL_NET_EXIT_DESTROYABLE && now_ms() < deadline) {
                (void)poll(NULL, 0, 1);
                stage = ol_net_exit_stage(engine);
            }
            check(stage >= OL_NET_EXIT_DESTROYABLE, "teardown: terminal stage reached (stage=%d)",
                  stage);
        }
        check(ol_net_destroyable(engine) == 1, "teardown: engine destroyable");
        check(ol_net_destroy(engine) == 0, "teardown: engine destroyed");
    }
}

/*
 * The probe owns exactly one temporary directory created with mkdtemp below
 * TMPDIR. It chdirs into it and uses short relative socket names, so sun_path
 * stays bounded even when the task root is long, and every unlink it performs
 * names a path it composed inside that directory. The recorded directory is
 * removed only after the checks that need it.
 */
static int make_owned_directory(char recorded[PATH_MAX])
{
    const char *base = getenv("TMPDIR");
    char template_path[PATH_MAX];
    int written;

    if (base == NULL || base[0] == '\0') {
        base = "/tmp";
    }
    written = snprintf(template_path, sizeof(template_path), "%s/oros-unix-probe-XXXXXX", base);
    if (written < 0 || (size_t)written >= sizeof(template_path)) {
        return -1;
    }
    if (mkdtemp(template_path) == NULL) {
        return -1;
    }
    written = snprintf(recorded, PATH_MAX, "%s", template_path);
    if (written < 0 || (size_t)written >= PATH_MAX) {
        (void)rmdir(template_path);
        return -1;
    }
    if (chdir(recorded) != 0) {
        (void)rmdir(recorded);
        return -1;
    }
    return 0;
}

int main(void)
{
    static char owned[PATH_MAX];
    char path[108];
    int32_t error = 0;
    void *engine;

    if (make_owned_directory(owned) != 0) {
        fprintf(stderr, "FAIL owned temporary directory could not be created\n");
        return 1;
    }
    engine = ol_net_new(16, 64 * 1024, &error);

    check(engine != NULL && error == 0, "engine created (error=%d)", error);
    if (engine == NULL) {
        (void)chdir("/");
        (void)rmdir(owned);
        return 1;
    }
    const int hint_fd = ol_net_take_wake_fd(engine);
    check(hint_fd >= 0, "completion read end adopted (fd=%d)", hint_fd);
    check(ol_net_take_wake_fd(engine) == -EBADF, "the read end transfers exactly once");

    /* Relative inside the owned directory: short, exact and private. */
    snprintf(path, sizeof(path), "unit.sock");

    abstract_round_trip(engine, hint_fd);
    pathname_round_trip(path, engine, hint_fd);
    pathname_concurrent_poll(engine, hint_fd);
    backlog_truth(engine, hint_fd);
    {
        admission_truth("absent.sock", engine, hint_fd);
    }
    close_during_open("closing.sock");
    {
        listener_recreate("recreate.sock", engine, hint_fd);
    }
    stop_after_handoff(engine, hint_fd);
    stop_before_syscall(engine, hint_fd);
    two_phase_stop(engine, hint_fd);
    {
        fence_then_engine_stop("stopped.sock");
    }
    offer_close_stop("offer.sock");
#ifdef OL_TEST_PROBES
    offer_close_preclaim("offer-preclaim.sock", "offer-late.sock");
    tcp_sweep_latched_class();
    listener_stop_keeps_native_errno("errno-stop-first.sock", engine, 1);
    listener_stop_keeps_native_errno("errno-native-first.sock", engine, 0);
    dial_fence_before_seal("dial-seal.sock", engine, hint_fd);
    listener_stop_precedence("prec-early.sock", "prec-late.sock");
#endif
    /* Provenance of refused operations: real attempts only, no invention. */
    bind_provenance();
    dial_provenance("prov-absent.sock");
#ifdef OL_TEST_PROBES
    accept_provenance();
#endif

    /* The library never removes the node; this probe does, once, at the end. */
    {
        struct stat st;
        check(stat(path, &st) == 0, "final: pathname node still present after close");
        (void)unlink(path);
        check(stat(path, &st) != 0 && errno == ENOENT, "final: probe removed its own node");
    }
    if (hint_fd >= 0) {
        (void)close(hint_fd);
    }
    teardown(engine);
    /* Leave the process outside the directory before removing it, and remove
     * only the directory this probe created. */
    if (chdir("/") != 0 || rmdir(owned) != 0) {
        check(0, "final: the owned temporary directory was removed");
    } else {
        struct stat st;
        check(stat(owned, &st) != 0 && errno == ENOENT,
              "final: the owned directory is gone");
    }
    printf("UNIX STREAM PROBE %s checks=%d failures=%d\n", failures == 0 ? "PASS" : "FAIL", checks,
           failures);
    return failures == 0 ? 0 : 1;
}
