/*
 * Unix datagram lane probe: the public ol_network ABI against the real kernel.
 *
 * This fixture exercises the AF_UNIX SOCK_DGRAM slice exactly as the managed
 * adapter will: one engine and its adopted completion read end, bound pathname
 * and abstract endpoints, owned receives with the kernel's real source, empty
 * and truncated datagrams, explicit sends staged as exact name bytes, one
 * endpoint-bound peer change, real connected sends to the kernel's own peer,
 * peer replacement while the old peer stays alive, and the ordinary
 * stop/exit handshake.
 *
 * Rules this file keeps:
 *   - One process, a private temporary directory. No external peer.
 *   - Waits are bounded polls of the completion channel or of a state that must
 *     become true; a hang becomes a FAIL, never a sleep-based race oracle.
 *   - A record is identified by its own pointer, never by arrival order.
 *   - Every pathname node is created by this probe and removed by this probe;
 *     the library never unlinks.
 *   - Native facts (peer identity, source bytes, errno) are read from the
 *     kernel, never inferred from the staged target.
 */
#define _GNU_SOURCE

#include "ol_network.h"

#include <errno.h>
#include <limits.h>
#include <poll.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#define PROBE_WAIT_MS 5000
#define PROBE_WORKER_MS 20000

static int checks;
static int failures;

static int wait_listener_state(void *endpoint, int limit_ms);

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

static int wait_listener_state(void *endpoint, int limit_ms)
{
    const int64_t deadline = now_ms() + limit_ms;

    for (;;) {
        const int state = ol_net_listener_state(endpoint, NULL, NULL);
        if (state != 0) {
            return state;
        }
        if (now_ms() >= deadline) {
            return 0;
        }
        (void)poll(NULL, 0, 5);
    }
}

static void *submit_receive(void *engine, void *endpoint, void *buffer, int64_t capacity,
                            int64_t key)
{
    int32_t error = 0;
    void *request = ol_net_prepare(engine, OL_NET_RECVFROM, endpoint, capacity, key, &error);

    if (request == NULL) {
        check(0, "receive staged (error=%d)", error);
        return NULL;
    }
    if (buffer != NULL) {
        memcpy(ol_net_request_buffer(request), buffer, (size_t)capacity);
    }
    if (ol_net_submit(engine, request) != 0) {
        check(0, "receive submitted");
        (void)ol_net_free(request);
        return NULL;
    }
    return request;
}

static void *submit_sendto(void *engine, void *endpoint, int32_t kind, const uint8_t *name,
                           int32_t name_len, const void *payload, int64_t length, int64_t key)
{
    int32_t error = 0;
    void *request = ol_net_prepare(engine, OL_NET_SENDTO, endpoint, length, key, &error);

    if (request == NULL) {
        check(0, "sendto staged (error=%d)", error);
        return NULL;
    }
    if (ol_net_request_unix_peer(request, kind, name, name_len) != 0) {
        check(0, "sendto destination staged");
        (void)ol_net_free(request);
        return NULL;
    }
    if (length > 0) {
        memcpy(ol_net_request_buffer(request), payload, (size_t)length);
    }
    if (ol_net_submit(engine, request) != 0) {
        check(0, "sendto submitted");
        (void)ol_net_free(request);
        return NULL;
    }
    return request;
}

static void *submit_send(void *engine, void *endpoint, const void *payload, int64_t length,
                         int64_t key)
{
    int32_t error = 0;
    void *request = ol_net_prepare(engine, OL_NET_SEND, endpoint, length, key, &error);

    if (request == NULL) {
        check(0, "send staged (error=%d)", error);
        return NULL;
    }
    if (length > 0) {
        memcpy(ol_net_request_buffer(request), payload, (size_t)length);
    }
    if (ol_net_submit(engine, request) != 0) {
        check(0, "send submitted");
        (void)ol_net_free(request);
        return NULL;
    }
    return request;
}

static void *submit_peer_change(void *engine, void *endpoint, int32_t kind, const uint8_t *name,
                                int32_t name_len, int64_t key)
{
    int32_t error = 0;
    void *request = ol_net_prepare(engine, OL_NET_UNIX_PEER, endpoint, 0, key, &error);

    if (request == NULL) {
        check(0, "peer change staged (error=%d)", error);
        return NULL;
    }
    if (ol_net_request_unix_peer(request, kind, name, name_len) != 0) {
        check(0, "peer change destination staged");
        (void)ol_net_free(request);
        return NULL;
    }
    if (ol_net_submit(engine, request) != 0) {
        check(0, "peer change submitted");
        (void)ol_net_free(request);
        return NULL;
    }
    return request;
}

/* Reads the exact name a handle reports for one selector. */
static int32_t read_name(void *handle, int32_t which, int32_t *kind, uint8_t *name)
{
    return ol_net_unix_address(handle, which, kind, name, 108);
}

static int expect_name(void *handle, int32_t which, int32_t kind, const uint8_t *name,
                       int32_t length, const char *label)
{
    uint8_t buffer[108];
    int32_t got_kind = -1;
    const int32_t got = read_name(handle, which, &got_kind, buffer);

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

/* The recorded peer is never the staged destination: a handle whose socket the
 * kernel does not report as connected must answer Unnamed. */
static void expect_unnamed_peer(void *handle, const char *label)
{
    uint8_t buffer[108];
    int32_t kind = -1;
    const int32_t length = read_name(handle, OL_NET_ADDR_PEER, &kind, buffer);

    check(length == 0 && kind == OL_NET_UNIX_UNNAMED,
          "%s: peer is a genuine Unnamed (kind=%d len=%d)", label, kind, length);
}

/* Closes and frees a datagram endpoint, checking the real retirement. */
static void retire_endpoint(void *endpoint, const char *label)
{
    const int64_t deadline = now_ms() + PROBE_WAIT_MS;

    check(ol_net_endpoint_close(endpoint) == 0, "%s: close requested", label);
    while (ol_net_endpoint_closed(endpoint) != 1 && now_ms() < deadline) {
        (void)poll(NULL, 0, 5);
    }
    check(ol_net_endpoint_closed(endpoint) == 1, "%s: descriptor really closed", label);
    check(ol_net_endpoint_free(endpoint) == 0, "%s: endpoint freed", label);
}

/* ------------------------------------------------------------------------- */
/* Bound endpoints: creation, readiness and exact local names                */
/* ------------------------------------------------------------------------- */

static void unix_bound_endpoints(void *engine, int hint_fd)
{
    static const uint8_t abstract_name[] = {'o', 'r', 'o', 's', 0, 'd', 'g', 'r', 'a', 'm'};
    const int32_t abstract_len = (int32_t)sizeof(abstract_name);
    int32_t error = 0;
    void *abstract_ep;
    void *path_ep;
    const char *path = "probe-peer.sock";

    abstract_ep = ol_net_unix_datagram(engine, OL_NET_UNIX_ABSTRACT, abstract_name, abstract_len,
                                       &error);
    check(abstract_ep != NULL && error == 0,
          "abstract datagram endpoint created (error=%d)", error);
    if (abstract_ep != NULL) {
        check(ol_net_listener_state(abstract_ep, NULL, NULL) == 1,
              "abstract datagram endpoint is ready before return");
        expect_name(abstract_ep, OL_NET_ADDR_LOCAL, OL_NET_UNIX_ABSTRACT, abstract_name,
                    abstract_len, "abstract datagram local");
        expect_unnamed_peer(abstract_ep, "abstract datagram before any peer change");
    }

    /* Unnamed is refused as a target, exactly as for a stream listener. */
    check(ol_net_unix_datagram(engine, OL_NET_UNIX_UNNAMED, abstract_name, abstract_len, &error) ==
                  NULL &&
              error == -EINVAL,
          "an unnamed datagram endpoint is refused (error=%d)", error);
    check(ol_net_unix_datagram(engine, OL_NET_UNIX_PATHNAME, (const uint8_t *)"has\0nul", 7,
                               &error) == NULL &&
              error == -EINVAL,
          "a pathname with an embedded NUL is refused (error=%d)", error);

    path_ep = ol_net_unix_datagram(engine, OL_NET_UNIX_PATHNAME, (const uint8_t *)path,
                                   (int32_t)strlen(path), &error);
    check(path_ep != NULL && error == 0, "pathname datagram endpoint admitted (error=%d)", error);
    (void)hint_fd;
    if (path_ep != NULL) {
        {
            const int32_t state = wait_listener_state(path_ep, PROBE_WORKER_MS);
            int32_t stop_code = 0;
            int32_t native_errno = 0;

            (void)ol_net_listener_state(path_ep, &stop_code, &native_errno);
            check(state == 1,
                  "pathname datagram bind completed on the shared worker (state=%d stop=%d native=%d)",
                  state, stop_code, native_errno);
        }
        expect_name(path_ep, OL_NET_ADDR_LOCAL, OL_NET_UNIX_PATHNAME, (const uint8_t *)path,
                    (int32_t)strlen(path), "pathname datagram local");
        {
            struct stat st;
            check(stat(path, &st) == 0 && S_ISSOCK(st.st_mode),
                  "pathname datagram node is a real socket");
        }
        /* Close first, then observe the readiness fact while the handle is
         * still live: a retired datagram reports Closed, never its historical
         * ready state. */
        check(ol_net_endpoint_close(path_ep) == 0, "pathname datagram: close requested");
        {
            const int64_t deadline = now_ms() + PROBE_WAIT_MS;

            while (ol_net_endpoint_closed(path_ep) != 1 && now_ms() < deadline) {
                (void)poll(NULL, 0, 5);
            }
        }
        check(ol_net_endpoint_closed(path_ep) == 1, "pathname datagram: descriptor really closed");
        {
            struct stat st;
            int32_t stop_code = 0;
            const int32_t retired = ol_net_listener_state(path_ep, &stop_code, NULL);

            check(stat(path, &st) == 0, "closing the datagram did not unlink the node");
            check(retired == OL_NET_CLOSED && stop_code == OL_NET_CLOSED,
                  "a retired datagram reports Closed, not its historical ready state (%d/%d)",
                  retired, stop_code);
        }
        check(ol_net_endpoint_free(path_ep) == 0, "pathname datagram: endpoint freed");
        (void)unlink(path);
    }
    if (abstract_ep != NULL) {
        retire_endpoint(abstract_ep, "abstract datagram");
    }
}

/* ------------------------------------------------------------------------- */
/* Receive: real source, empty packet, truncation, zero capacity             */
/* ------------------------------------------------------------------------- */

static void receive_facts(void *engine, int hint_fd)
{
    static const uint8_t local_name[] = {'o', 'r', 'o', 's', 0, 'r', 'c', 'v'};
    static const uint8_t sender_name[] = {'o', 'r', 'o', 's', 0, 's', 'n', 'd'};
    const int32_t local_len = (int32_t)sizeof(local_name);
    const int32_t sender_len = (int32_t)sizeof(sender_name);
    int32_t error = 0;
    void *receiver = ol_net_unix_datagram(engine, OL_NET_UNIX_ABSTRACT, local_name, local_len,
                                          &error);
    void *sender = ol_net_unix_datagram(engine, OL_NET_UNIX_ABSTRACT, sender_name, sender_len,
                                        &error);
    uint8_t buffer[16];

    check(receiver != NULL && sender != NULL, "receive fixtures created (error=%d)", error);
    if (receiver == NULL || sender == NULL) {
        return;
    }

    /* A real named sender: the source is the kernel's exact report. */
    {
        static const char payload[] = "five!";
        void *send = submit_sendto(engine, sender, OL_NET_UNIX_ABSTRACT, local_name, local_len,
                                   payload, 5, 40);
        void *recv;
        void *record;

        if (send != NULL) {
            record = wait_record(engine, hint_fd, send, PROBE_WAIT_MS);
            check(record != NULL && ol_net_result_status(send) == 0 &&
                      ol_net_result_count(send) == 5,
                  "explicit send reported its real octet count (status=%d count=%lld)",
                  record != NULL ? ol_net_result_status(send) : OL_NET_NOT_DECIDED,
                  record != NULL ? (long long)ol_net_result_count(send) : -1);
            if (record != NULL) {
                (void)ol_net_ack(engine, send);
                (void)ol_net_free(send);
            }
        }
        recv = submit_receive(engine, receiver, buffer, sizeof(buffer), 41);
        if (recv != NULL) {
            record = wait_record(engine, hint_fd, recv, PROBE_WAIT_MS);
            check(record != NULL && ol_net_result_status(recv) == 0,
                  "receive completed (status=%d)",
                  record != NULL ? ol_net_result_status(recv) : OL_NET_NOT_DECIDED);
            if (record != NULL) {
                const uint8_t *delivered = ol_net_request_buffer(recv);

                check(ol_net_result_count(recv) == 5 && ol_net_result_value(recv) == 5 &&
                          delivered != NULL && memcmp(delivered, payload, 5) == 0,
                      "receive delivered the exact payload (count=%lld value=%lld)",
                      (long long)ol_net_result_count(recv),
                      (long long)ol_net_result_value(recv));
                expect_name(recv, OL_NET_ADDR_PEER, OL_NET_UNIX_ABSTRACT, sender_name,
                            sender_len, "receive source is the sender's real name");
                (void)ol_net_ack(engine, recv);
                (void)ol_net_free(recv);
            }
        }
    }

    /* A live receive must not expose its source before the record settles:
     * the source is published in the same locked transition as the status. */
    {
        void *send = submit_sendto(engine, sender, OL_NET_UNIX_ABSTRACT, local_name, local_len,
                                   "s", 1, 39);
        void *recv = NULL;
        void *record = send != NULL ? wait_record(engine, hint_fd, send, PROBE_WAIT_MS) : NULL;

        if (record != NULL) {
            (void)ol_net_ack(engine, send);
            (void)ol_net_free(send);
        }
#ifdef OL_TEST_PROBES
        /* Park the reactor at the seal entry: the datagram is already read and
         * its source is known to this thread, but nothing has been published. */
        check(ol_test_net_actor_hold(engine, 3) == 0, "live source: seal-entry gate armed");
#endif
        recv = submit_receive(engine, receiver, buffer, sizeof(buffer), 9);
#ifdef OL_TEST_PROBES
        if (recv != NULL) {
            int64_t deadline = now_ms() + PROBE_WORKER_MS;

            while (ol_test_net_actor_gate_hit(engine) != 3 && now_ms() < deadline) {
                (void)poll(NULL, 0, 5);
            }
            check(ol_test_net_actor_gate_hit(engine) == 3,
                  "live source: reactor parked at the seal entry");
            {
                uint8_t name[108];
                int32_t kind = -1;
                const int32_t live = read_name(recv, OL_NET_ADDR_PEER, &kind, name);

                check(live == 0 && kind == 0,
                      "a live receive reports no source before it settles (%d/%d)", live, kind);
                check(ol_net_result_status(recv) == OL_NET_NOT_DECIDED,
                      "a live receive is still undecided before its seal");
            }
            (void)ol_test_net_actor_hold(engine, 0);
        }
#endif
        if (recv != NULL) {
            /* This receive consumes the one byte sent above, so the following
             * fixtures start from an empty queue. */
            void *settled = wait_record(engine, hint_fd, recv, PROBE_WAIT_MS);

            check(settled != NULL && ol_net_result_count(recv) == 1,
                  "the live receive settled with its one byte");
            if (settled != NULL) {
                expect_name(recv, OL_NET_ADDR_PEER, OL_NET_UNIX_ABSTRACT, sender_name,
                            sender_len, "settled receive source");
                (void)ol_net_ack(engine, recv);
                (void)ol_net_free(recv);
            }
        }
    }

    /* An unbound raw sender: Linux reports msg_namelen == 0, a real absence. */
    {
        int raw = socket(AF_UNIX, SOCK_DGRAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
        struct sockaddr_un target;
        socklen_t target_len;
        void *recv;
        void *record;

        memset(&target, 0, sizeof(target));
        target.sun_family = AF_UNIX;
        target.sun_path[0] = 0;
        memcpy(target.sun_path + 1, local_name, (size_t)local_len);
        target_len = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + 1 + (size_t)local_len);
        check(raw >= 0 && connect(raw, (const struct sockaddr *)&target, target_len) == 0,
              "raw unbound sender connected to the library endpoint");
        if (raw >= 0) {
            check(send(raw, "u", 1, MSG_NOSIGNAL) == 1, "raw unbound sender wrote one byte");
            recv = submit_receive(engine, receiver, buffer, sizeof(buffer), 42);
            record = recv != NULL ? wait_record(engine, hint_fd, recv, PROBE_WAIT_MS) : NULL;
            check(record != NULL && ol_net_result_count(recv) == 1,
                  "unbound source receive delivered the payload");
            if (record != NULL) {
                expect_unnamed_peer(recv, "unbound source receive");
                (void)ol_net_ack(engine, recv);
                (void)ol_net_free(recv);
            }
            (void)close(raw);
        }
    }

    /* An empty datagram is a success with zero octets, not EOF. */
    {
        void *send = submit_sendto(engine, sender, OL_NET_UNIX_ABSTRACT, local_name, local_len,
                                   NULL, 0, 43);
        void *recv;
        void *record;

        if (send != NULL) {
            record = wait_record(engine, hint_fd, send, PROBE_WAIT_MS);
            check(record != NULL && ol_net_result_status(send) == 0 &&
                      ol_net_result_count(send) == 0 && ol_net_result_value(send) == 0,
                  "an empty datagram send succeeded with zero octets");
            if (record != NULL) {
                (void)ol_net_ack(engine, send);
                (void)ol_net_free(send);
            }
        }
        recv = submit_receive(engine, receiver, buffer, sizeof(buffer), 44);
        record = recv != NULL ? wait_record(engine, hint_fd, recv, PROBE_WAIT_MS) : NULL;
        check(record != NULL && ol_net_result_status(recv) == 0 && ol_net_result_count(recv) == 0 &&
                  ol_net_result_value(recv) == 0,
              "an empty datagram receive is a zero-length success");
        if (record != NULL) {
            (void)ol_net_ack(engine, recv);
            (void)ol_net_free(recv);
        }
    }

    /* A short buffer keeps the verified prefix and reports the full length. */
    {
        static const char big[] = "abcdefgh";
        void *send = submit_sendto(engine, sender, OL_NET_UNIX_ABSTRACT, local_name, local_len,
                                   big, 8, 45);
        void *recv;
        void *record;

        if (send != NULL) {
            record = wait_record(engine, hint_fd, send, PROBE_WAIT_MS);
            if (record != NULL) {
                (void)ol_net_ack(engine, send);
                (void)ol_net_free(send);
            }
        }
        recv = submit_receive(engine, receiver, buffer, 3, 46);
        record = recv != NULL ? wait_record(engine, hint_fd, recv, PROBE_WAIT_MS) : NULL;
        {
            const uint8_t *delivered = record != NULL ? ol_net_request_buffer(recv) : NULL;

            check(record != NULL && ol_net_result_status(recv) == 0 &&
                      ol_net_result_count(recv) == 3 && ol_net_result_value(recv) == 8 &&
                      delivered != NULL && memcmp(delivered, "abc", 3) == 0,
                  "a short buffer keeps the prefix and reports the full length (count=%lld value=%lld)",
                  (long long)ol_net_result_count(recv),
                  (long long)ol_net_result_value(recv));
        }
        if (record != NULL) {
            (void)ol_net_ack(engine, recv);
            (void)ol_net_free(recv);
        }
    }

    /* Zero capacity still consumes exactly one datagram and reports its size. */
    {
        static const char two[] = "hi";
        void *send = submit_sendto(engine, sender, OL_NET_UNIX_ABSTRACT, local_name, local_len,
                                   two, 2, 47);
        void *recv;
        void *record;

        if (send != NULL) {
            record = wait_record(engine, hint_fd, send, PROBE_WAIT_MS);
            if (record != NULL) {
                (void)ol_net_ack(engine, send);
                (void)ol_net_free(send);
            }
        }
        recv = submit_receive(engine, receiver, NULL, 0, 48);
        record = recv != NULL ? wait_record(engine, hint_fd, recv, PROBE_WAIT_MS) : NULL;
        check(record != NULL && ol_net_result_status(recv) == 0 &&
                  ol_net_result_count(recv) == 0 && ol_net_result_value(recv) == 2,
              "a zero-capacity receive consumes the packet and reports its length");
        if (record != NULL) {
            (void)ol_net_ack(engine, recv);
            (void)ol_net_free(recv);
        }
        /* The datagram was consumed: no second record waits for delivery. */
        {
            void *second = submit_receive(engine, receiver, buffer, sizeof(buffer), 49);
            check(second != NULL && ol_net_take(engine) == NULL,
                  "a zero-capacity receive consumed exactly one datagram");
            if (second != NULL) {
                (void)ol_net_request_stop(second, OL_NET_CANCELLED);
                check(wait_record(engine, hint_fd, second, PROBE_WAIT_MS) != NULL,
                      "the idle receive was stopped and settled");
                (void)ol_net_ack(engine, second);
                (void)ol_net_free(second);
            }
        }
    }

    retire_endpoint(sender, "receive sender");
    retire_endpoint(receiver, "receive receiver");
}

/* ------------------------------------------------------------------------- */
/* Peer change: kernel peer, replacement, cached-target refusal              */
/* ------------------------------------------------------------------------- */

#ifdef OL_PROBE_WRAP_GETPEERNAME
/*
 * Negative control for the SEND path: a linked `--wrap=getpeername` lets the
 * fixture make the address query fail with an exact errno. A connected SEND must
 * not depend on that query at all, so injecting ENOMEM must not change either
 * the delivery or the published result. Without this flag the wrapper is not
 * linked and the fixture is compiled out.
 */
static _Atomic int probe_getpeername_errno;

int __real_getpeername(int fd, struct sockaddr *address, socklen_t *length);

int __wrap_getpeername(int fd, struct sockaddr *address, socklen_t *length)
{
    const int injected = atomic_load(&probe_getpeername_errno);

    if (injected != 0) {
        errno = injected;
        return -1;
    }
    return __real_getpeername(fd, address, length);
}
#endif

/* Waits for one datagram on a raw peer; returns its first byte or -1. */
static int raw_expect(int fd, int limit_ms)
{
    uint8_t byte = 0;
    const int64_t deadline = now_ms() + limit_ms;

    for (;;) {
        const ssize_t n = recv(fd, &byte, 1, MSG_DONTWAIT);
        if (n == 1) {
            return (int)byte;
        }
        if (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
            return -1;
        }
        if (now_ms() >= deadline) {
            return -1;
        }
        (void)poll(NULL, 0, 5);
    }
}

/* ------------------------------------------------------------------------- */
/* Request windows: pathname send, peer change, empty wire, long source      */
/* ------------------------------------------------------------------------- */

/* Waits for a gate hit, or reports 0. */
/* Binds a raw pathname datagram socket, or -1 with errno preserved. */
static int raw_bind(const char *path)
{
    int fd = socket(AF_UNIX, SOCK_DGRAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    struct sockaddr_un address;

    if (fd < 0) {
        return -1;
    }
    memset(&address, 0, sizeof(address));
    address.sun_family = AF_UNIX;
    memcpy(address.sun_path, path, strlen(path));
    if (bind(fd, (const struct sockaddr *)&address,
             (socklen_t)(offsetof(struct sockaddr_un, sun_path) + strlen(path))) != 0) {
        const int error = errno;
        (void)close(fd);
        errno = error;
        return -1;
    }
    return fd;
}

static void peer_change_facts(void *engine, int hint_fd)
{
    static const uint8_t local_name[] = {'o', 'r', 'o', 's', 0, 'p', 'e', 'e', 'r'};
    const int32_t local_len = (int32_t)sizeof(local_name);
    const char *old_path = "peer-old.sock";
    const char *new_path = "peer-new.sock";
    int32_t error = 0;
    void *client = ol_net_unix_datagram(engine, OL_NET_UNIX_ABSTRACT, local_name, local_len,
                                        &error);
    int old_raw = raw_bind(old_path);

    check(client != NULL && error == 0, "peer change client bound (error=%d)", error);
    check(old_raw >= 0, "the original raw peer bound its pathname (errno=%d)", errno);
    if (client == NULL || old_raw < 0) {
        return;
    }

    /* A change to the original peer publishes the kernel's actual name. */
    {
        void *change = submit_peer_change(engine, client, OL_NET_UNIX_PATHNAME,
                                          (const uint8_t *)old_path, (int32_t)strlen(old_path), 50);
        void *record = change != NULL ? wait_record(engine, hint_fd, change, PROBE_WAIT_MS) : NULL;

        check(record != NULL && ol_net_result_status(change) == 0 &&
                  ol_net_result_value(change) == OL_NET_UNIX_PEER_CHANGED,
              "peer change succeeded and published the peer-changed tag (status=%d value=%lld)",
              record != NULL ? ol_net_result_status(change) : OL_NET_NOT_DECIDED,
              record != NULL ? (long long)ol_net_result_value(change) : -1);
        if (record != NULL) {
            expect_name(change, OL_NET_ADDR_PEER, OL_NET_UNIX_PATHNAME, (const uint8_t *)old_path,
                        (int32_t)strlen(old_path), "peer change record");
            expect_name(client, OL_NET_ADDR_PEER, OL_NET_UNIX_PATHNAME, (const uint8_t *)old_path,
                        (int32_t)strlen(old_path), "endpoint after peer change");
            (void)ol_net_ack(engine, change);
            (void)ol_net_free(change);
        }
    }

    /* The kernel peer, not the recorded name, decides delivery: bind a raw
     * socket at the replacement pathname, change to it, then keep that socket
     * alive while the name is rebound to a fresh raw socket. Connected send
     * must reach only the original; explicit sendTo only the replacement. */
    {
        int second_raw = raw_bind(new_path);
        int32_t stage_error = 0;
        void *staged;

        check(second_raw >= 0, "the second raw peer bound its pathname (errno=%d)", errno);
        staged = ol_net_prepare(engine, OL_NET_UNIX_PEER, client, 0, 51, &stage_error);
        check(staged != NULL && stage_error == 0, "peer change staged without submitting");
        if (staged != NULL) {
            check(ol_net_request_unix_peer(staged, OL_NET_UNIX_PATHNAME,
                                           (const uint8_t *)new_path,
                                           (int32_t)strlen(new_path)) == 0,
                  "replacement destination staged");
            expect_name(client, OL_NET_ADDR_PEER, OL_NET_UNIX_PATHNAME,
                        (const uint8_t *)old_path, (int32_t)strlen(old_path),
                        "a staged target never replaces the recorded peer");
            check(ol_net_submit(engine, staged) == 0, "staged peer change submitted");
            check(wait_record(engine, hint_fd, staged, PROBE_WAIT_MS) != NULL,
                  "peer replacement completed");
            expect_name(client, OL_NET_ADDR_PEER, OL_NET_UNIX_PATHNAME,
                        (const uint8_t *)new_path, (int32_t)strlen(new_path),
                        "endpoint after peer replacement");
            (void)ol_net_ack(engine, staged);
            (void)ol_net_free(staged);
        }

        if (second_raw >= 0) {
            int replacement;

            check(unlink(new_path) == 0, "the replacement node was removed for re-binding");
            replacement = raw_bind(new_path);
            check(replacement >= 0, "a fresh raw peer bound the replacement pathname (errno=%d)",
                  errno);
            {
                void *send = submit_send(engine, client, "c", 1, 53);
                void *record =
                    send != NULL ? wait_record(engine, hint_fd, send, PROBE_WAIT_MS) : NULL;

                check(record != NULL && ol_net_result_status(send) == 0 &&
                          ol_net_result_count(send) == 1,
                      "connected send succeeded on the same kernel peer");
                if (record != NULL) {
                    (void)ol_net_ack(engine, send);
                    (void)ol_net_free(send);
                }
            }
            check(raw_expect(second_raw, PROBE_WAIT_MS) == 'c',
                  "connected send reached the ORIGINAL kernel peer");
            if (replacement >= 0) {
                check(raw_expect(replacement, 100) == -1,
                      "connected send did not bypass the original peer's filter");

                /* Explicit sendTo is the opposite: it resolves the name now. */
                {
                    void *sendto = submit_sendto(engine, client, OL_NET_UNIX_PATHNAME,
                                                 (const uint8_t *)new_path,
                                                 (int32_t)strlen(new_path), "e", 1, 54);
                    void *record = sendto != NULL
                                       ? wait_record(engine, hint_fd, sendto, PROBE_WAIT_MS)
                                       : NULL;

                    check(record != NULL && ol_net_result_status(sendto) == 0,
                          "explicit sendTo completed");
                    if (record != NULL) {
                        (void)ol_net_ack(engine, sendto);
                        (void)ol_net_free(sendto);
                    }
                }
                check(raw_expect(replacement, PROBE_WAIT_MS) == 'e',
                      "explicit sendTo reached only the REPLACEMENT pathname");
                check(raw_expect(second_raw, 100) == -1,
                      "explicit sendTo did not reach the original peer");
                (void)close(replacement);
            }
            (void)close(second_raw);
            (void)unlink(new_path);
        }
    }

    /* A refusal leaves the old kernel peer in place: it stays usable. */
    {
        static const char unbound[] = "absent-peer.sock";
        void *change = submit_peer_change(engine, client, OL_NET_UNIX_PATHNAME,
                                          (const uint8_t *)unbound, (int32_t)strlen(unbound), 52);
        void *record = change != NULL ? wait_record(engine, hint_fd, change, PROBE_WAIT_MS) : NULL;

        check(record != NULL && ol_net_result_status(change) == ENOENT &&
                  ol_net_result_value(change) == 0,
              "an absent destination is refused with the real errno and no peer tag (status=%d native=%d)",
              record != NULL ? ol_net_result_status(change) : OL_NET_NOT_DECIDED,
              record != NULL ? ol_net_result_native(change) : -1);
        if (record != NULL) {
            expect_name(client, OL_NET_ADDR_PEER, OL_NET_UNIX_PATHNAME,
                        (const uint8_t *)new_path, (int32_t)strlen(new_path),
                        "a refusal kept the previous recorded peer");
            (void)ol_net_ack(engine, change);
            (void)ol_net_free(change);
        }
        /* The peer was never replaced by the refusal: the recorded name is
         * still the second pathname, and the kernel peer is unchanged. Its node
         * is gone by now, so a send reports the kernel's real ENOENT -- the
         * important fact is that the peer identity did not move. */
        {
            void *send = submit_send(engine, client, "k", 1, 55);
            void *sent = send != NULL ? wait_record(engine, hint_fd, send, PROBE_WAIT_MS) : NULL;

            check(sent != NULL &&
                      (ol_net_result_status(send) == ENOENT ||
                       ol_net_result_status(send) == ECONNREFUSED) &&
                      ol_net_result_status(send) == ol_net_result_native(send),
                  "the unchanged kernel peer reports its real errno after a refusal (status=%d native=%d)",
                  sent != NULL ? ol_net_result_status(send) : OL_NET_NOT_DECIDED,
                  sent != NULL ? ol_net_result_native(send) : -1);
            if (sent != NULL) {
                (void)ol_net_ack(engine, send);
                (void)ol_net_free(send);
            }
        }
    }

    retire_endpoint(client, "peer change client");
    (void)close(old_raw);
    (void)unlink(old_path);
}

#ifdef OL_TEST_PROBES
static int wait_gate(void *engine, int32_t point, int limit_ms)
{
    const int64_t deadline = now_ms() + limit_ms;

    while (ol_test_net_worker_gate_hit(engine) != point && now_ms() < deadline) {
        (void)poll(NULL, 0, 5);
    }
    return ol_test_net_worker_gate_hit(engine) == point;
}

static int wait_gate_handle(void *engine, int32_t point)
{
    return wait_gate(engine, point, PROBE_WORKER_MS);
}

/* The explicit pathname send is delivered by the kernel and published only by
 * the harvest: one peer datagram, no record and no retirement while parked, and
 * a close that lands in that window wins the class with the actual count. */
static void pathname_send_window(void *engine, int hint_fd)
{
    static const uint8_t local_name[] = {'o', 'r', 'o', 's', 0, 's', 'w', 'i', 'n'};
    const int32_t local_len = (int32_t)sizeof(local_name);
    const char *peer_path = "send-window.sock";
    int raw = raw_bind(peer_path);
    int32_t error = 0;
    void *client = ol_net_unix_datagram(engine, OL_NET_UNIX_ABSTRACT, local_name, local_len,
                                        &error);
    void *send;

    check(client != NULL && raw >= 0, "send window: fixtures created (error=%d errno=%d)", error,
          errno);
    if (client == NULL || raw < 0) {
        return;
    }
    check(ol_test_net_worker_hold(engine, 5) == 0, "send window: post-syscall gate armed");
    send = submit_sendto(engine, client, OL_NET_UNIX_PATHNAME, (const uint8_t *)peer_path,
                         (int32_t)strlen(peer_path), "WXYZ", 4, 70);
    check(send != NULL, "send window: pathname send submitted");
    if (send == NULL) {
        ol_test_net_worker_release(engine);
        return;
    }
    check(wait_gate(engine, 5, PROBE_WORKER_MS), "send window: worker parked after the real send");

    /* Kernel fact: the datagram is already there, exactly once. */
    {
        uint8_t buffer[8];
        const ssize_t first = recv(raw, buffer, sizeof(buffer), MSG_DONTWAIT);
        const ssize_t second = recv(raw, buffer, sizeof(buffer), MSG_DONTWAIT);

        check(first == 4 && memcmp(buffer, "WXYZ", 4) == 0,
              "send window: the peer really received the datagram while unpublished (%zd)",
              first);
        check(second < 0 && (errno == EAGAIN || errno == EWOULDBLOCK),
              "send window: exactly one datagram was delivered");
    }
    check(ol_net_take(engine) == NULL, "send window: no record was published before harvest");
    check(ol_net_result_status(send) == OL_NET_NOT_DECIDED,
          "send window: the request is still undecided");
    check(ol_net_endpoint_closed(client) == 0,
          "send window: the endpoint was not retired under a live request");
    check(ol_net_endpoint_free(client) == -EBUSY,
          "send window: the endpoint cannot be freed under a live request");

    /* Close now wins the class, and the real sent count stays a fact. */
    check(ol_net_endpoint_close(client) == 0, "send window: close fenced the live request");
    ol_test_net_worker_release(engine);
    {
        void *record = wait_record(engine, hint_fd, send, PROBE_WAIT_MS);

        check(record != NULL && ol_net_result_status(send) == OL_NET_CLOSED,
              "send window: the winning class is Closed (%d)",
              record != NULL ? ol_net_result_status(send) : OL_NET_NOT_DECIDED);
        check(record != NULL && ol_net_result_count(send) == 4 &&
                  ol_net_result_value(send) == 4,
              "send window: the actual sent count is retained (count=%lld value=%lld)",
              (long long)ol_net_result_count(send), (long long)ol_net_result_value(send));
        if (record != NULL) {
            (void)ol_net_ack(engine, send);
            (void)ol_net_free(send);
        }
    }
    retire_endpoint(client, "send window client");
    (void)close(raw);
    (void)unlink(peer_path);
}

/* A peer change the kernel really performed keeps the peer-changed value even
 * when a stop wins the class; a stop before the mutation keeps the old peer. */
static void peer_stop_window(void *engine, int hint_fd)
{
    static const uint8_t local_name[] = {'o', 'r', 'o', 's', 0, 's', 't', 'o', 'p'};
    const int32_t local_len = (int32_t)sizeof(local_name);
    const char *old_path = "stop-old.sock";
    const char *new_path = "stop-new.sock";
    int old_raw = raw_bind(old_path);
    int new_raw = raw_bind(new_path);
    int32_t error = 0;
    void *client = ol_net_unix_datagram(engine, OL_NET_UNIX_ABSTRACT, local_name, local_len,
                                        &error);

    check(client != NULL && old_raw >= 0 && new_raw >= 0,
          "peer stop: fixtures created (error=%d errno=%d)", error, errno);
    if (client == NULL || old_raw < 0 || new_raw < 0) {
        return;
    }
    {
        void *change = submit_peer_change(engine, client, OL_NET_UNIX_PATHNAME,
                                          (const uint8_t *)old_path, (int32_t)strlen(old_path), 71);
        void *record = change != NULL ? wait_record(engine, hint_fd, change, PROBE_WAIT_MS) : NULL;

        check(record != NULL && ol_net_result_status(change) == 0,
              "peer stop: the original peer was installed");
        if (record != NULL) {
            (void)ol_net_ack(engine, change);
            (void)ol_net_free(change);
        }
    }

    /* A stop before the worker reads the request: no kernel mutation. */
    {
        void *change;

        check(ol_test_net_worker_hold(engine, 7) == 0, "peer stop: pre-claim gate armed");
        change = submit_peer_change(engine, client, OL_NET_UNIX_PATHNAME,
                                    (const uint8_t *)new_path, (int32_t)strlen(new_path), 72);
        check(change != NULL && wait_gate(engine, 7, PROBE_WORKER_MS),
              "peer stop: worker parked before reading the request");
        check(ol_net_offer_stop(change, OL_NET_CANCELLED) == 1,
              "peer stop: the stop latched in the pre-claim window");
        ol_test_net_worker_release(engine);
        {
            void *record = wait_record(engine, hint_fd, change, PROBE_WAIT_MS);

            check(record != NULL && ol_net_result_status(change) == OL_NET_CANCELLED &&
                      ol_net_result_value(change) == 0,
                  "peer stop: pre-claim stop published with no peer tag (status=%d value=%lld)",
                  record != NULL ? ol_net_result_status(change) : OL_NET_NOT_DECIDED,
                  record != NULL ? (long long)ol_net_result_value(change) : -1);
            expect_name(client, OL_NET_ADDR_PEER, OL_NET_UNIX_PATHNAME,
                        (const uint8_t *)old_path, (int32_t)strlen(old_path),
                        "peer stop: the old peer survived a pre-claim stop");
            if (record != NULL) {
                (void)ol_net_ack(engine, change);
                (void)ol_net_free(change);
            }
        }
        {
            void *send = submit_send(engine, client, "p", 1, 73);
            void *record = send != NULL ? wait_record(engine, hint_fd, send, PROBE_WAIT_MS) : NULL;

            check(record != NULL && ol_net_result_status(send) == 0,
                  "peer stop: a connected send still works after the pre-claim stop");
            if (record != NULL) {
                (void)ol_net_ack(engine, send);
                (void)ol_net_free(send);
            }
        }
        check(raw_expect(old_raw, PROBE_WAIT_MS) == 'p',
              "peer stop: the send reached the original kernel peer");
    }

    /* A stop after the kernel really moved the peer keeps value=1. */
    {
        void *change;

        check(ol_test_net_worker_hold(engine, 6) == 0, "peer stop: post-connect gate armed");
        change = submit_peer_change(engine, client, OL_NET_UNIX_PATHNAME,
                                    (const uint8_t *)new_path, (int32_t)strlen(new_path), 74);
        check(change != NULL && wait_gate(engine, 6, PROBE_WORKER_MS),
              "peer stop: worker parked after the real connect");
        check(ol_net_take(engine) == NULL, "peer stop: nothing was published while parked");
        expect_name(client, OL_NET_ADDR_PEER, OL_NET_UNIX_PATHNAME,
                    (const uint8_t *)old_path, (int32_t)strlen(old_path),
                    "peer stop: no new peer fact before the seal");
        check(ol_net_offer_stop(change, OL_NET_TIMEOUT) == 1,
              "peer stop: the stop latched after the real mutation");
        ol_test_net_worker_release(engine);
        {
            void *record = wait_record(engine, hint_fd, change, PROBE_WAIT_MS);

            check(record != NULL && ol_net_result_status(change) == OL_NET_TIMEOUT &&
                      ol_net_result_value(change) == OL_NET_UNIX_PEER_CHANGED,
                  "peer stop: a real mutation keeps the peer tag under a stop (status=%d value=%lld)",
                  record != NULL ? ol_net_result_status(change) : OL_NET_NOT_DECIDED,
                  record != NULL ? (long long)ol_net_result_value(change) : -1);
            expect_name(client, OL_NET_ADDR_PEER, OL_NET_UNIX_PATHNAME,
                        (const uint8_t *)new_path, (int32_t)strlen(new_path),
                        "peer stop: the endpoint reports the kernel's new peer");
            if (record != NULL) {
                (void)ol_net_ack(engine, change);
                (void)ol_net_free(change);
            }
        }
    }

    retire_endpoint(client, "peer stop client");
    (void)close(old_raw);
    (void)close(new_raw);
    (void)unlink(old_path);
    (void)unlink(new_path);
}
#endif

/* A raw peer can bind the kernel's full 108-byte pathname. A short symlink
 * reaches it with a representable target, so connect(2) succeeds while the
 * actual getpeername name cannot be represented. The record must then fail with
 * that real errno (ENAMETOOLONG) in both the status and the native field, keep
 * the peer-changed value for the mutation that really happened, and report no
 * peer name rather than a fabricated Unnamed. */
static void long_peer_readback(void *engine, int hint_fd)
{
    static const uint8_t local_name[] = {'o', 'r', 'o', 's', 0, 'r', 'e', 'a', 'd'};
    const int32_t local_len = (int32_t)sizeof(local_name);
    const char *link_path = "readback-link";
    char target[109];
    int raw = socket(AF_UNIX, SOCK_DGRAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    int32_t error = 0;
    void *client = ol_net_unix_datagram(engine, OL_NET_UNIX_ABSTRACT, local_name, local_len,
                                        &error);
    struct sockaddr_un address;

    memset(target, 'R', 108);
    target[108] = '\0';
    check(client != NULL && raw >= 0, "long peer: fixtures created (error=%d errno=%d)", error,
          errno);
    if (client == NULL || raw < 0) {
        return;
    }
    memset(&address, 0, sizeof(address));
    address.sun_family = AF_UNIX;
    memcpy(address.sun_path, target, 108);
    check(bind(raw, (const struct sockaddr *)&address,
               (socklen_t)(offsetof(struct sockaddr_un, sun_path) + 108)) == 0,
          "long peer: the kernel accepted a 108-byte peer pathname (errno=%d)", errno);
    (void)unlink(link_path);
    check(symlink(target, link_path) == 0, "long peer: a short symlink reaches that peer");
    {
        void *change = submit_peer_change(engine, client, OL_NET_UNIX_PATHNAME,
                                          (const uint8_t *)link_path,
                                          (int32_t)strlen(link_path), 79);
        void *record = change != NULL ? wait_record(engine, hint_fd, change, PROBE_WAIT_MS) : NULL;
        uint8_t name[108];
        int32_t kind = -1;

        check(record != NULL && ol_net_result_status(change) == ENAMETOOLONG,
              "long peer: the unrepresentable peer fails with the real errno (status=%d)",
              record != NULL ? ol_net_result_status(change) : OL_NET_NOT_DECIDED);
        check(record != NULL && ol_net_result_native(change) == ENAMETOOLONG,
              "long peer: the native status is the same real errno (native=%d)",
              record != NULL ? ol_net_result_native(change) : -1);
        check(record != NULL && ol_net_result_value(change) == OL_NET_UNIX_PEER_CHANGED,
              "long peer: the real mutation still reports the peer-changed value (%lld)",
              record != NULL ? (long long)ol_net_result_value(change) : -1);
        check(ol_net_unix_address(change, OL_NET_ADDR_PEER, &kind, name, sizeof(name)) == 0 &&
                  kind == 0,
              "long peer: the record reports no peer name rather than a guess (kind=%d)", kind);
        check(ol_net_unix_address(client, OL_NET_ADDR_PEER, &kind, name, sizeof(name)) == 0 &&
                  kind == 0,
              "long peer: the endpoint reports no peer name rather than Unnamed (kind=%d)", kind);
        if (record != NULL) {
            (void)ol_net_ack(engine, change);
            (void)ol_net_free(change);
        }
    }
    /* The kernel peer is real: a connected send still reaches it. */
    {
        void *send = submit_send(engine, client, "R!", 2, 80);
        void *record = send != NULL ? wait_record(engine, hint_fd, send, PROBE_WAIT_MS) : NULL;

        check(record != NULL && ol_net_result_status(send) == 0 && ol_net_result_count(send) == 2,
              "long peer: a connected send still reaches the kernel peer");
        if (record != NULL) {
            (void)ol_net_ack(engine, send);
            (void)ol_net_free(send);
        }
    }
    retire_endpoint(client, "long peer client");
    (void)close(raw);
    (void)unlink(link_path);
    (void)unlink(target);
}

#ifdef OL_TEST_PROBES
/* A paced retry holds its own instant: with the worker slot busy, the explicit
 * pathname send keeps pacing while unrelated traffic completes, and the reactor
 * must not turn each unrelated wake into another attempt of that request. */
static void retry_deadline_gate(void *engine, int hint_fd)
{
    static const uint8_t local_name[] = {'o', 'r', 'o', 's', 0, 'p', 'a', 'c', 'e'};
    const char *busy_path = "busy-bind.sock";
    const int32_t local_len = (int32_t)sizeof(local_name);
    const char *peer_path = "pace-peer.sock";
    int raw = raw_bind(peer_path);
    int32_t error = 0;
    void *sender = ol_net_unix_datagram(engine, OL_NET_UNIX_ABSTRACT, local_name, local_len,
                                        &error);
    void *busy = NULL;
    void *send;
    int32_t attempts;
    int64_t held;

    check(sender != NULL && raw >= 0, "retry gate: fixtures created (error=%d errno=%d)", error,
          errno);
    if (sender == NULL || raw < 0) {
        return;
    }
    /* Freeze the retry clock before the request exists, so the first pacing
     * deadline is measured from a value the fixture controls. */
    ol_test_net_clock_hold();
    held = ol_test_net_clock_value();
    /* Occupy the one worker slot with a parked pathname bind. */
    check(ol_test_net_worker_hold(engine, 1) == 0, "retry gate: worker gate armed");
    busy = ol_net_unix_datagram(engine, OL_NET_UNIX_PATHNAME, (const uint8_t *)busy_path,
                                (int32_t)strlen(busy_path), &error);
    check(busy != NULL && error == 0, "retry gate: a pathname bind holds the worker");
    send = submit_sendto(engine, sender, OL_NET_UNIX_PATHNAME, (const uint8_t *)peer_path,
                         (int32_t)strlen(peer_path), "1", 1, 81);
    check(send != NULL, "retry gate: the pathname send was submitted");
    if (send == NULL) {
        ol_test_net_clock_release();
        ol_test_net_worker_release(engine);
        (void)close(raw);
        return;
    }
    /* With the clock frozen, 40 unrelated reactor round trips must buy no
     * attempt of the paced send: its own deadline has not arrived, and an
     * unrelated wake is not a permit. Nothing here depends on scheduling. */
    {
        /* The first attempt is immediate; wait for it while the clock is held,
         * then sample, so the measurement starts from a request that has really
         * been attempted and cannot be re-attempted before its deadline. */
        int32_t before;
        int cycles = 0;
        int64_t attempt_deadline = now_ms() + PROBE_WAIT_MS;

        do {
            before = ol_test_net_request_attempts(send);
            if (before >= 1) {
                break;
            }
            (void)poll(NULL, 0, 1);
        } while (now_ms() < attempt_deadline);
        check(before >= 1, "retry gate: the request really attempted once before the hold (%d)",
              before);

        while (cycles < 40) {
            void *probe = submit_receive(engine, sender, NULL, 0, 300 + cycles);

            if (probe != NULL) {
                (void)ol_net_request_stop(probe, OL_NET_CANCELLED);
                (void)wait_record(engine, hint_fd, probe, PROBE_WAIT_MS);
                (void)ol_net_ack(engine, probe);
                (void)ol_net_free(probe);
            }
            cycles++;
        }
        attempts = ol_test_net_request_attempts(send);
        check(attempts == before,
              "retry gate: %d unrelated wakes bought no attempt while the clock was held (%d -> %d)",
              cycles, before, attempts);
        check(ol_test_net_clock_value() == held, "retry gate: the pacing clock stayed held");
    }
    check(ol_net_result_status(send) == OL_NET_NOT_DECIDED,
          "retry gate: the paced send is still undecided while the slot is busy");

    /* Harvest the busy worker FIRST: with the slot still occupied, advancing
     * the frozen clock would let the reactor spend the retry on -EBUSY and set
     * a new deadline beyond the instant, which is correct production behavior
     * but would make this fixture time out. Only once the slot is really free
     * may the clock pass the deadline, so the very next attempt can claim it. */
    ol_test_net_worker_release(engine);
    if (busy != NULL) {
        check(wait_listener_state(busy, PROBE_WORKER_MS) == 1,
              "retry gate: the busy bind harvested before the clock advanced");
        retire_endpoint(busy, "retry gate busy endpoint");
        (void)unlink(busy_path);
        busy = NULL;
    }
    ol_test_net_clock_set(held + 1000);
    {
        void *record = wait_record(engine, hint_fd, send, PROBE_WAIT_MS);
        uint8_t buffer[4];

        check(record != NULL && ol_net_result_status(send) == 0 &&
                  ol_net_result_count(send) == 1,
              "retry gate: the paced send completed after the clock advanced");
        check(recv(raw, buffer, sizeof(buffer), MSG_DONTWAIT) == 1 && buffer[0] == '1',
              "retry gate: the peer received exactly one datagram");
        check(recv(raw, buffer, sizeof(buffer), MSG_DONTWAIT) < 0,
              "retry gate: no duplicate datagram was delivered");
        if (record != NULL) {
            (void)ol_net_ack(engine, send);
            (void)ol_net_free(send);
        }
    }
    ol_test_net_clock_release();
    retire_endpoint(sender, "retry gate sender");
    (void)close(raw);
    (void)unlink(peer_path);
}
#endif

#ifdef OL_PROBE_WRAP_GETPEERNAME
/* The connected SEND is decided by send(2) alone: an injected address-query
 * failure must not appear in the result. */
static void send_ignores_address_query(void *engine, int hint_fd)
{
    static const uint8_t local_name[] = {'o', 'r', 'o', 's', 0, 'q', 'r', 'y'};
    const int32_t local_len = (int32_t)sizeof(local_name);
    const char *peer_path = "query-peer.sock";
    int raw = raw_bind(peer_path);
    int32_t error = 0;
    void *client = ol_net_unix_datagram(engine, OL_NET_UNIX_ABSTRACT, local_name, local_len,
                                        &error);

    check(client != NULL && raw >= 0, "query send: fixtures created (error=%d errno=%d)", error,
          errno);
    if (client == NULL || raw < 0) {
        return;
    }
    {
        void *change = submit_peer_change(engine, client, OL_NET_UNIX_PATHNAME,
                                          (const uint8_t *)peer_path,
                                          (int32_t)strlen(peer_path), 110);
        void *record = change != NULL ? wait_record(engine, hint_fd, change, PROBE_WAIT_MS) : NULL;

        check(record != NULL && ol_net_result_status(change) == 0,
              "query send: the peer was connected");
        if (record != NULL) {
            (void)ol_net_ack(engine, change);
            (void)ol_net_free(change);
        }
    }
    /* Inject ENOMEM only across this one SEND, then restore. The record may be
     * decided before the injection is disarmed; clearing it immediately after
     * the wait bounds the window to this request. */
    atomic_store(&probe_getpeername_errno, ENOMEM);
    {
        void *send = submit_send(engine, client, "q", 1, 111);
        void *record = send != NULL ? wait_record(engine, hint_fd, send, PROBE_WAIT_MS) : NULL;

        atomic_store(&probe_getpeername_errno, 0);
        check(record != NULL && ol_net_result_status(send) == 0 && ol_net_result_native(send) == 0,
              "query send: an injected ENOMEM never reaches the SEND result (%d/%d)",
              record != NULL ? ol_net_result_status(send) : OL_NET_NOT_DECIDED,
              record != NULL ? ol_net_result_native(send) : -1);
        {
            uint8_t buffer[4];

            check(recv(raw, buffer, sizeof(buffer), MSG_DONTWAIT) == 1 && buffer[0] == 'q',
                  "query send: the datagram still reached the kernel peer");
        }
        if (record != NULL) {
            (void)ol_net_ack(engine, send);
            (void)ol_net_free(send);
        }
    }
    retire_endpoint(client, "query send client");
    (void)close(raw);
    (void)unlink(peer_path);
}
#endif

#ifdef OL_TEST_PROBES
/*
 * Shutdown and destroy while a real worker syscall is held.
 *
 * Each case uses its own engine, so the ordinary probe engine keeps its
 * adopted completion lane. The fixture proves that a started stop is not a
 * join, that destroy refuses while the worker still owns the record, that the
 * SAME record is published with the real class/native fact once the worker is
 * released, and that the engine joins and destroys exactly once afterwards.
 */
static void destroy_drains_held_request(int kind)
{
    int32_t error = 0;
    void *engine = ol_net_new(8, 4096, &error);
    int hint_fd;
    void *endpoint = NULL;
    void *request = NULL;
    void *record = NULL;
    void *control;
    const char *label = kind == 0 ? "destroy-send" : "destroy-peer";
    static const uint8_t local_name[] = {'o', 'r', 'o', 's', 0, 'd', 's', 't'};
    static const uint8_t peer_name[] = {'o', 'r', 'o', 's', 0, 'd', 'p', 'r'};
    const int32_t local_len = (int32_t)sizeof(local_name);
    const int32_t peer_len = (int32_t)sizeof(peer_name);
    const char *peer_path = kind == 0 ? "destroy-send-peer.sock" : "destroy-peer-target";
    int raw = -1;
    char long_target[109];
    char link_path[64];

    check(engine != NULL && error == 0, "%s: separate engine created (error=%d)", label, error);
    if (engine == NULL) {
        return;
    }
    hint_fd = ol_net_take_wake_fd(engine);
    check(hint_fd >= 0, "%s: completion lane adopted", label);

    if (kind == 0) {
        raw = raw_bind(peer_path);
        endpoint = ol_net_unix_datagram(engine, OL_NET_UNIX_ABSTRACT, local_name, local_len,
                                        &error);
        check(raw >= 0 && endpoint != NULL, "%s: fixtures ready (errno=%d error=%d)", label, errno,
              error);
        if (raw >= 0 && endpoint != NULL) {
            check(ol_test_net_worker_hold(engine, 5) == 0, "%s: post-send gate armed", label);
            request = submit_sendto(engine, endpoint, OL_NET_UNIX_PATHNAME,
                                    (const uint8_t *)peer_path, (int32_t)strlen(peer_path), "QRS",
                                    3, 200);
            check(request != NULL && wait_gate_handle(engine, 5), "%s: worker parked after the real send",
                  label);
        }
    } else {
        snprintf(long_target, sizeof(long_target), "%s", "destroy-long-target-not-used");
        /* A raw peer bound to the full 108-byte pathname, reached by a symlink,
         * so connect succeeds and only the readback name is unrepresentable. */
        memset(long_target, 'D', 108);
        long_target[108] = '\0';
        snprintf(link_path, sizeof(link_path), "destroy-peer-link");
        (void)unlink(link_path);
        raw = socket(AF_UNIX, SOCK_DGRAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
        if (raw >= 0) {
            struct sockaddr_un address;

            memset(&address, 0, sizeof(address));
            address.sun_family = AF_UNIX;
            memcpy(address.sun_path, long_target, 108);
            if (bind(raw, (const struct sockaddr *)&address,
                     (socklen_t)(offsetof(struct sockaddr_un, sun_path) + 108)) != 0) {
                (void)close(raw);
                raw = -1;
            }
        }
        endpoint = ol_net_unix_datagram(engine, OL_NET_UNIX_ABSTRACT, peer_name, peer_len, &error);
        check(raw >= 0 && endpoint != NULL && symlink(long_target, link_path) == 0,
              "%s: 108-byte fixtures ready (errno=%d error=%d)", label, errno, error);
        if (raw >= 0 && endpoint != NULL) {
            check(ol_test_net_worker_hold(engine, 6) == 0, "%s: post-connect gate armed", label);
            request = submit_peer_change(engine, endpoint, OL_NET_UNIX_PATHNAME,
                                         (const uint8_t *)link_path, (int32_t)strlen(link_path), 201);
            check(request != NULL && wait_gate_handle(engine, 6),
                  "%s: worker parked after the real kernel mutation", label);
        }
    }

    if (request == NULL || endpoint == NULL) {
        if (engine != NULL) {
            (void)ol_net_destroy(engine);
        }
        return;
    }

    /* Destroy must refuse while the worker still owns the record, and a
     * started stop must not report a join. */
    check(ol_net_destroyable(engine) == 0, "%s: destroyable is 0 with a worker-held record", label);
    check(ol_net_destroy(engine) == -EBUSY, "%s: destroy refuses the live engine", label);
    control = ol_net_request_shutdown(engine);
    check(control != NULL, "%s: shutdown published its control block", label);
    check(ol_net_exit_outcome(control) == 0, "%s: a started stop is not a join", label);
    check(ol_net_exit_stage(engine) < OL_NET_EXIT_JOINED,
          "%s: the engine has not reported a joined stage yet (%d)", label,
          ol_net_exit_stage(engine));
    check(ol_net_result_status(request) == OL_NET_NOT_DECIDED,
          "%s: the held request is still undecided", label);

    /* Release: the same record must be published, still the same pointer. */
    ol_test_net_worker_release(engine);
    {
        const int64_t deadline = now_ms() + PROBE_WORKER_MS;

        while (record == NULL && now_ms() < deadline) {
            void *taken = ol_net_take(engine);

            if (taken != NULL) {
                record = taken;
                break;
            }
            (void)wait_hint(hint_fd, 20);
            drain_hint(hint_fd);
        }
    }
    check(record == request, "%s: the very same record was published", label);
    if (record != request) {
        return;
    }
    check(ol_net_result_status(record) == OL_NET_CLOSED,
          "%s: the winning class is Closed (%d)", label, ol_net_result_status(record));
    if (kind == 0) {
        check(ol_net_result_count(record) == 3 && ol_net_result_value(record) == 3,
              "%s: the actual sent count survived the stop (count=%lld value=%lld)", label,
              (long long)ol_net_result_count(record), (long long)ol_net_result_value(record));
    } else {
        check(ol_net_result_native(record) == ENAMETOOLONG,
              "%s: the real readback errno survived the stop (native=%d)", label,
              ol_net_result_native(record));
        check(ol_net_result_value(record) == OL_NET_UNIX_PEER_CHANGED,
              "%s: the real peer mutation is still recorded (value=%lld)", label,
              (long long)ol_net_result_value(record));
    }

    check(ol_net_ack(engine, request) == 0, "%s: the stopped record was acknowledged", label);
    check(ol_net_free(request) == 0, "%s: the stopped request was freed", label);
    {
        const int64_t deadline = now_ms() + PROBE_WAIT_MS;

        while (ol_net_endpoint_closed(endpoint) != 1 && now_ms() < deadline) {
            (void)poll(NULL, 0, 5);
        }
    }
    check(ol_net_endpoint_closed(endpoint) == 1, "%s: the endpoint descriptor really closed", label);
    check(ol_net_endpoint_free(endpoint) == 0, "%s: the endpoint was freed", label);

    /* The real join is observed through the published outcome, never assumed. */
    {
        const int64_t deadline = now_ms() + PROBE_WAIT_MS;

        while (ol_net_exit_outcome(control) == 0 && now_ms() < deadline) {
            (void)wait_hint(hint_fd, 20);
            drain_hint(hint_fd);
        }
        check(ol_net_exit_outcome(control) == 1, "%s: the reactor really joined (outcome=%d)",
              label, ol_net_exit_outcome(control));
    }
    check(ol_net_exit_stage(engine) == OL_NET_EXIT_JOINED ||
              ol_net_exit_stage(engine) == OL_NET_EXIT_DESTROYABLE,
          "%s: the joined stage was reached (%d)", label, ol_net_exit_stage(engine));
    check(ol_net_ack_exit(engine) == 0, "%s: the terminal state was acknowledged", label);
    {
        const int64_t deadline = now_ms() + PROBE_WAIT_MS;

        while (ol_net_destroyable(engine) != 1 && now_ms() < deadline) {
            (void)poll(NULL, 0, 5);
        }
    }
    check(ol_net_destroyable(engine) == 1, "%s: the engine is destroyable once", label);
    check(ol_net_destroy(engine) == 0, "%s: the engine was destroyed exactly once", label);
    if (hint_fd >= 0) {
        (void)close(hint_fd);
    }
    if (raw >= 0) {
        (void)close(raw);
    }
    if (kind == 0) {
        (void)unlink(peer_path);
    } else {
        (void)unlink(link_path);
        (void)unlink(long_target);
    }
}
#endif

#ifdef OL_TEST_PROBES
/* Acknowledging a decided request drops only its operational reference: closing
 * and freeing the endpoint while the request handle is still alive is valid,
 * and a later stop offer on that decided record must return 0 without touching
 * freed memory. */
static void late_stop_after_ack(void)
{
    static const uint8_t local_name[] = {'o', 'r', 'o', 's', 0, 'p', 'o', 's', 't'};
    const int32_t local_len = (int32_t)sizeof(local_name);
    const char *peer_path = "post-ack-peer.sock";
    int raw = raw_bind(peer_path);
    int32_t error = 0;
    void *engine = ol_net_new(8, 4096, &error);
    void *endpoint;
    void *send;
    void *record;

    check(engine != NULL && raw >= 0 && error == 0,
          "post-ack: fixtures created (engine=%p errno=%d)", engine, errno);
    if (engine == NULL || raw < 0) {
        return;
    }
    {
        const int hint_fd = ol_net_take_wake_fd(engine);

        endpoint = ol_net_unix_datagram(engine, OL_NET_UNIX_ABSTRACT, local_name, local_len,
                                        &error);
        check(endpoint != NULL && error == 0, "post-ack: endpoint bound (error=%d)", error);
        send = endpoint != NULL ? submit_sendto(engine, endpoint, OL_NET_UNIX_PATHNAME,
                                                (const uint8_t *)peer_path,
                                                (int32_t)strlen(peer_path), "A", 1, 900)
                                : NULL;
        record = send != NULL ? wait_record(engine, hint_fd, send, PROBE_WAIT_MS) : NULL;
        check(record != NULL && ol_net_result_status(send) == 0,
              "post-ack: the request really completed");
        if (record != NULL) {
            check(ol_net_ack(engine, send) == 0, "post-ack: the decided record was acknowledged");
        }
        /* The handle is still alive; the endpoint may now physically retire. */
        if (endpoint != NULL) {
            check(ol_net_endpoint_close(endpoint) == 0, "post-ack: endpoint close accepted");
            {
                const int64_t deadline = now_ms() + PROBE_WAIT_MS;

                while (ol_net_endpoint_closed(endpoint) != 1 && now_ms() < deadline) {
                    (void)poll(NULL, 0, 5);
                }
            }
            check(ol_net_endpoint_closed(endpoint) == 1,
                  "post-ack: the endpoint descriptor is really gone");
            check(ol_net_endpoint_free(endpoint) == 0,
                  "post-ack: the endpoint was freed while the request handle lives");
        }
        /* Late stops on a decided record: refused, and they must not touch the
         * released endpoint block (this fixture is run under ASan as well). */
        if (send != NULL) {
            check(ol_net_offer_stop(send, OL_NET_CANCELLED) == 0,
                  "post-ack: a late offer on a decided record returns 0");
            check(ol_net_request_stop(send, OL_NET_TIMEOUT) == 0,
                  "post-ack: a late request stop on a decided record returns 0");
            check(ol_net_result_status(send) == 0,
                  "post-ack: the published result is unchanged (%d)",
                  ol_net_result_status(send));
            check(ol_net_free(send) == 0,
                  "post-ack: the request handle was freed after its endpoint");
        }
        {
            void *control = ol_net_request_shutdown(engine);

            while (ol_net_exit_outcome(control) == 0) {
                void *drained = ol_net_take(engine);

                if (drained != NULL) {
                    (void)ol_net_ack(engine, drained);
                    (void)ol_net_free(engine ? drained : drained);
                }
                (void)poll(NULL, 0, 1);
            }
            check(ol_net_exit_outcome(control) == 1, "post-ack: the engine joined");
            check(ol_net_ack_exit(engine) == 0, "post-ack: terminal state acknowledged");
            {
                const int64_t deadline = now_ms() + PROBE_WAIT_MS;

                while (ol_net_destroyable(engine) != 1 && now_ms() < deadline) {
                    (void)poll(NULL, 0, 5);
                }
            }
            check(ol_net_destroy(engine) == 0, "post-ack: the engine was destroyed");
        }
        if (hint_fd >= 0) {
            (void)close(hint_fd);
        }
    }
    (void)close(raw);
    (void)unlink(peer_path);
}

/* A hard command-channel fault sets the engine's sticky fence without touching
 * any endpoint. Both arbiters must honour it: no syscall for an ungranted
 * permit, and no late caller class over the fence. */
static void engine_fault_wins(void)
{
    /* (a) The receive permit is ungranted when the fault lands first. */
    {
        static const uint8_t rx_name[] = {'o', 'r', 'o', 's', 0, 'f', 'l', 't', '1'};
        static const uint8_t spare_name[] = {'o', 'r', 'o', 's', 0, 'f', 'l', 't', '2'};
        int32_t error = 0;
        void *engine = ol_net_new(8, 4096, &error);
        void *receiver;
        void *spare;
        void *receive = NULL;
        int64_t before;

        check(engine != NULL && error == 0, "fault-recv: engine created (error=%d)", error);
        if (engine != NULL) {
            const int hint_fd = ol_net_take_wake_fd(engine);

            receiver = ol_net_unix_datagram(engine, OL_NET_UNIX_ABSTRACT, rx_name, 9, &error);
            spare = ol_net_unix_datagram(engine, OL_NET_UNIX_ABSTRACT, spare_name, 9, &error);
            check(receiver != NULL && spare != NULL, "fault-recv: fixtures ready");
            if (receiver != NULL && spare != NULL) {
                int raw_tx = socket(AF_UNIX, SOCK_DGRAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
                struct sockaddr_un address;

                check(ol_test_net_actor_hold(engine, 4) == 0, "fault-recv: permit gate armed");
                receive = submit_receive(engine, receiver, NULL, 4, 910);
                {
                    const int64_t deadline = now_ms() + PROBE_WORKER_MS;

                    while (ol_test_net_actor_gate_hit(engine) != 4 && now_ms() < deadline) {
                        (void)poll(NULL, 0, 5);
                    }
                }
                check(ol_test_net_actor_gate_hit(engine) == 4,
                      "fault-recv: parked before the permit");
                before = ol_test_net_recv_calls(engine);
                memset(&address, 0, sizeof(address));
                address.sun_family = AF_UNIX;
                address.sun_path[0] = 0;
                memcpy(address.sun_path + 1, rx_name, 9);
                if (raw_tx >= 0) {
                    (void)sendto(raw_tx, "ZZ", 2, MSG_NOSIGNAL, (const struct sockaddr *)&address,
                                 (socklen_t)(offsetof(struct sockaddr_un, sun_path) + 1 + 9));
                    (void)close(raw_tx);
                }
                /* Fault first: the spare endpoint's close wake really fails. */
                ol_test_net_break_next_command();
                check(ol_net_endpoint_close(spare) == 0, "fault-recv: fault triggered");
                check(ol_net_take_fault(engine) == -EPIPE,
                      "fault-recv: the hard command fault was really latched");
                (void)ol_test_net_actor_hold(engine, 0);
                {
                    void *record = receive != NULL
                                       ? wait_record(engine, hint_fd, receive, PROBE_WAIT_MS)
                                       : NULL;

                    check(record != NULL && ol_net_result_status(receive) == OL_NET_CLOSED,
                          "fault-recv: the fenced class is Closed (%d)",
                          record != NULL ? ol_net_result_status(receive) : OL_NET_NOT_DECIDED);
                    check(ol_test_net_recv_calls(engine) == before,
                          "fault-recv: the engine fence granted no permit and issued no recvmsg");
                    check(record != NULL && ol_net_result_count(receive) == 0,
                          "fault-recv: no packet was consumed");
                    if (record != NULL) {
                        (void)ol_net_ack(engine, receive);
                        (void)ol_net_free(receive);
                    }
                }
                {
                    const int64_t deadline = now_ms() + PROBE_WAIT_MS;

                    while (ol_net_endpoint_closed(receiver) != 1 && now_ms() < deadline) {
                        (void)poll(NULL, 0, 5);
                    }
                    (void)ol_net_endpoint_free(receiver);
                }
            }
            {
                void *control = ol_net_request_shutdown(engine);

                while (ol_net_exit_outcome(control) == 0) {
                    void *drained = ol_net_take(engine);

                    if (drained != NULL) {
                        (void)ol_net_ack(engine, drained);
                        (void)ol_net_free(drained);
                    }
                    (void)poll(NULL, 0, 1);
                }
            }
            if (hint_fd >= 0) {
                (void)close(hint_fd);
            }
        }
    }

    /* (b) A late caller class must not beat the engine fence. */
    {
        static const uint8_t tx_name[] = {'o', 'r', 'o', 's', 0, 'f', 'l', 't', '3'};
        static const uint8_t spare_name[] = {'o', 'r', 'o', 's', 0, 'f', 'l', 't', '4'};
        const char *peer_path = "fault-send-peer.sock";
        int raw = raw_bind(peer_path);
        int32_t error = 0;
        void *engine = ol_net_new(8, 4096, &error);
        void *client;
        void *spare;
        void *send = NULL;

        check(engine != NULL && raw >= 0 && error == 0, "fault-send: fixtures created");
        if (engine != NULL && raw >= 0) {
            const int hint_fd = ol_net_take_wake_fd(engine);

            client = ol_net_unix_datagram(engine, OL_NET_UNIX_ABSTRACT, tx_name, 9, &error);
            spare = ol_net_unix_datagram(engine, OL_NET_UNIX_ABSTRACT, spare_name, 9, &error);
            check(client != NULL && spare != NULL, "fault-send: fixtures ready");
            if (client != NULL && spare != NULL) {
                check(ol_test_net_worker_hold(engine, 5) == 0, "fault-send: post-send gate armed");
                send = submit_sendto(engine, client, OL_NET_UNIX_PATHNAME,
                                     (const uint8_t *)peer_path, (int32_t)strlen(peer_path), "FG",
                                     2, 911);
                check(send != NULL && wait_gate_handle(engine, 5),
                      "fault-send: worker parked after the real send");
                if (send != NULL) {
                    uint8_t buffer[4];

                    check(recv(raw, buffer, sizeof(buffer), MSG_DONTWAIT) == 2 &&
                              memcmp(buffer, "FG", 2) == 0,
                          "fault-send: the peer already received the datagram");
                    ol_test_net_break_next_command();
                    check(ol_net_endpoint_close(spare) == 0, "fault-send: fault triggered");
                    check(ol_net_take_fault(engine) == -EPIPE,
                          "fault-send: the hard command fault was really latched");
                    /* The late offer is accepted but stores the winning fence. */
                    check(ol_net_offer_stop(send, OL_NET_CANCELLED) == 1,
                          "fault-send: the late class is latched as Closed");
                    ol_test_net_worker_release(engine);
                    {
                        void *record = wait_record(engine, hint_fd, send, PROBE_WAIT_MS);

                        check(record != NULL && ol_net_result_status(send) == OL_NET_CLOSED,
                              "fault-send: the engine fence won the class (%d)",
                              record != NULL ? ol_net_result_status(send) : OL_NET_NOT_DECIDED);
                        check(record != NULL && ol_net_result_count(send) == 2,
                              "fault-send: the real sent count survived (%lld)",
                              (long long)ol_net_result_count(send));
                        if (record != NULL) {
                            (void)ol_net_ack(engine, send);
                            (void)ol_net_free(send);
                        }
                    }
                }
                {
                    const int64_t deadline = now_ms() + PROBE_WAIT_MS;

                    while (ol_net_endpoint_closed(client) != 1 && now_ms() < deadline) {
                        (void)poll(NULL, 0, 5);
                    }
                    (void)ol_net_endpoint_free(client);
                }
            }
            {
                void *control = ol_net_request_shutdown(engine);

                while (ol_net_exit_outcome(control) == 0) {
                    void *drained = ol_net_take(engine);

                    if (drained != NULL) {
                        (void)ol_net_ack(engine, drained);
                        (void)ol_net_free(drained);
                    }
                    (void)poll(NULL, 0, 1);
                }
            }
            if (hint_fd >= 0) {
                (void)close(hint_fd);
            }
            (void)close(raw);
            (void)unlink(peer_path);
        }
    }
}

/* The lazy worker is created joinable explicitly, so a process-wide detached
 * default cannot turn retirement into a failed join. */
static void detached_default_worker(void)
{
    pthread_attr_t previous;
    pthread_attr_t detached;
    int applied = 0;

    if (pthread_attr_init(&previous) != 0 || pthread_attr_init(&detached) != 0) {
        check(0, "detached-default: attributes could be initialised");
        return;
    }
    if (pthread_getattr_default_np(&previous) == 0 &&
        pthread_attr_setdetachstate(&detached, PTHREAD_CREATE_DETACHED) == 0 &&
        pthread_setattr_default_np(&detached) == 0) {
        applied = 1;
    }
    check(applied == 1, "detached-default: the process default is now detached");
    if (applied) {
        int32_t error = 0;
        void *engine = ol_net_new(8, 4096, &error);
        void *endpoint = NULL;

        check(engine != NULL && error == 0, "detached-default: engine created (error=%d)", error);
        if (engine != NULL) {
            const int hint_fd = ol_net_take_wake_fd(engine);

            /* A pathname bind really starts the lazy worker under that default. */
            check(ol_test_net_worker_hold(engine, 1) == 0, "detached-default: worker gate armed");
            endpoint = ol_net_unix_datagram(engine, OL_NET_UNIX_PATHNAME,
                                            (const uint8_t *)"detached.sock", 13, &error);
            check(endpoint != NULL && error == 0, "detached-default: pathname bind admitted");
            if (endpoint != NULL) {
                ol_test_net_worker_release(engine);
                check(wait_listener_state(endpoint, PROBE_WORKER_MS) == 1,
                      "detached-default: the worker ran and bound");
                retire_endpoint(endpoint, "detached-default endpoint");
                (void)unlink("detached.sock");
            }
            {
                void *control = ol_net_request_shutdown(engine);

                while (ol_net_exit_outcome(control) == 0) {
                    void *drained = ol_net_take(engine);

                    if (drained != NULL) {
                        (void)ol_net_ack(engine, drained);
                        (void)ol_net_free(drained);
                    }
                    (void)poll(NULL, 0, 1);
                }
                check(ol_net_exit_outcome(control) == 1,
                      "detached-default: the worker really joined despite the detached default (%d)",
                      ol_net_exit_outcome(control));
                check(ol_net_ack_exit(engine) == 0, "detached-default: terminal state acknowledged");
                {
                    const int64_t deadline = now_ms() + PROBE_WAIT_MS;

                    while (ol_net_destroyable(engine) != 1 && now_ms() < deadline) {
                        (void)poll(NULL, 0, 5);
                    }
                }
                check(ol_net_destroyable(engine) == 1,
                      "detached-default: the engine is destroyable");
                check(ol_net_destroy(engine) == 0, "detached-default: the engine was destroyed");
            }
            if (hint_fd >= 0) {
                (void)close(hint_fd);
            }
        }
        (void)pthread_setattr_default_np(&previous);
    }
    (void)pthread_attr_destroy(&detached);
    (void)pthread_attr_destroy(&previous);
}
#endif

#ifdef OL_TEST_PROBES
/* Both precedence orders around a claimed pathname send: the class that lands
 * first wins, and either way the real sent count stays a fact. */
static void send_stop_orders(void)
{
    static const uint8_t names[2][9] = {
        {'o', 'r', 'o', 's', 0, 'o', 'r', 'd', '0'},
        {'o', 'r', 'o', 's', 0, 'o', 'r', 'd', '1'},
    };
    static const int32_t codes[2] = {OL_NET_CANCELLED, OL_NET_TIMEOUT};
    static const char *const labels[2] = {"order-close-first", "order-stop-first"};

    for (int which = 0; which < 2; which++) {
        int32_t error = 0;
        void *engine = ol_net_new(8, 4096, &error);
        char peer_path[64];
        int raw;
        void *client;
        void *send;

        check(engine != NULL && error == 0, "%s: engine created (error=%d)", labels[which], error);
        if (engine == NULL) {
            return;
        }
        {
            const int hint_fd = ol_net_take_wake_fd(engine);

            snprintf(peer_path, sizeof(peer_path), "%s-peer.sock", labels[which]);
            raw = raw_bind(peer_path);
            client = ol_net_unix_datagram(engine, OL_NET_UNIX_ABSTRACT, names[which], 9, &error);
            check(raw >= 0 && client != NULL, "%s: fixtures ready (errno=%d error=%d)",
                  labels[which], errno, error);
            if (raw >= 0 && client != NULL) {
                check(ol_test_net_worker_hold(engine, 5) == 0, "%s: post-send gate armed",
                      labels[which]);
                send = submit_sendto(engine, client, OL_NET_UNIX_PATHNAME,
                                     (const uint8_t *)peer_path, (int32_t)strlen(peer_path), "AB",
                                     2, 500 + which);
                check(send != NULL && wait_gate_handle(engine, 5),
                      "%s: worker parked after the real send", labels[which]);
                if (send != NULL) {
                    if (which == 0) {
                        /* close first, caller class second */
                        check(ol_net_endpoint_close(client) == 0,
                              "order-close-first: close landed first");
                        /* The latch is accepted, but it stores the close that
                         * already won, not the late caller class. */
                        check(ol_net_offer_stop(send, OL_NET_CANCELLED) == 1,
                              "order-close-first: the later class is latched as Closed");
                    } else {
                        check(ol_net_offer_stop(send, OL_NET_TIMEOUT) == 1,
                              "order-stop-first: the caller class landed first");
                        check(ol_net_endpoint_close(client) == 0,
                              "order-stop-first: close landed second");
                    }
                    ol_test_net_worker_release(engine);
                    {
                        void *record = wait_record(engine, hint_fd, send, PROBE_WAIT_MS);

                        check(record != NULL &&
                                  ol_net_result_status(send) ==
                                      (which == 0 ? OL_NET_CLOSED : codes[which]),
                              "%s: the first class won (%d)", labels[which],
                              record != NULL ? ol_net_result_status(send) : OL_NET_NOT_DECIDED);
                        check(record != NULL && ol_net_result_count(send) == 2 &&
                                  ol_net_result_value(send) == 2,
                              "%s: the real sent count survived (%lld/%lld)", labels[which],
                              (long long)ol_net_result_count(send),
                              (long long)ol_net_result_value(send));
                        if (record != NULL) {
                            (void)ol_net_ack(engine, send);
                            (void)ol_net_free(send);
                        }
                    }
                }
                {
                    const int64_t deadline = now_ms() + PROBE_WAIT_MS;

                    while (ol_net_endpoint_closed(client) != 1 && now_ms() < deadline) {
                        (void)poll(NULL, 0, 5);
                    }
                }
                check(ol_net_endpoint_free(client) == 0, "%s: endpoint freed", labels[which]);
            }
            if (raw >= 0) {
                (void)close(raw);
            }
            (void)unlink(peer_path);
            {
                void *control = ol_net_request_shutdown(engine);

                while (ol_net_exit_outcome(control) == 0) {
                    void *record = ol_net_take(engine);

                    if (record != NULL) {
                        (void)ol_net_ack(engine, record);
                        (void)ol_net_free(record);
                    }
                    (void)poll(NULL, 0, 1);
                }
                (void)ol_net_ack_exit(engine);
                {
                    const int64_t deadline = now_ms() + PROBE_WAIT_MS;

                    while (ol_net_destroyable(engine) != 1 && now_ms() < deadline) {
                        (void)poll(NULL, 0, 5);
                    }
                }
                (void)ol_net_destroy(engine);
            }
            if (hint_fd >= 0) {
                (void)close(hint_fd);
            }
        }
    }
}

/* A close before the receive permit must leave the queued packet untouched; a
 * close after the permit may retain the packet's real prefix under Closed. */
static void receive_permit_orders(void)
{
    static const uint8_t rx_name[] = {'o', 'r', 'o', 's', 0, 'p', 'e', 'r', 'm'};
    static const uint8_t tx_name[] = {'o', 'r', 'o', 's', 0, 'p', 'e', 'r', 's'};
    static const int64_t keys[2] = {600, 601};
    static const char *const labels[2] = {"permit-close-first", "permit-claim-first"};

    for (int which = 0; which < 2; which++) {
        int32_t error = 0;
        void *engine = ol_net_new(8, 4096, &error);
        void *receiver;
        void *sender;
        void *receive;
        int64_t before;

        check(engine != NULL && error == 0, "%s: engine created (error=%d)", labels[which], error);
        if (engine == NULL) {
            return;
        }
        {
            const int hint_fd = ol_net_take_wake_fd(engine);

            receiver = ol_net_unix_datagram(engine, OL_NET_UNIX_ABSTRACT, rx_name, 9, &error);
            sender = ol_net_unix_datagram(engine, OL_NET_UNIX_ABSTRACT, tx_name, 9, &error);
            check(receiver != NULL && sender != NULL, "%s: fixtures ready (error=%d)",
                  labels[which], error);
            if (receiver != NULL && sender != NULL) {
                /* Park at the permit point under test. */
                check(ol_test_net_actor_hold(engine, which == 0 ? 4 : 5) == 0,
                      "%s: gate armed", labels[which]);
                receive = submit_receive(engine, receiver, NULL, 4, keys[which]);
                {
                    const int64_t deadline = now_ms() + PROBE_WORKER_MS;

                    while (ol_test_net_actor_gate_hit(engine) != (which == 0 ? 4 : 5) &&
                           now_ms() < deadline) {
                        (void)poll(NULL, 0, 5);
                    }
                }
                check(ol_test_net_actor_gate_hit(engine) == (which == 0 ? 4 : 5),
                      "%s: reactor parked at the permit point", labels[which]);
                before = ol_test_net_recv_calls(engine);
                /* Queue the packet with a raw sender: the reactor is parked, so
                 * it cannot carry a library send at this point. */
                {
                    int raw_tx = socket(AF_UNIX, SOCK_DGRAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
                    struct sockaddr_un address;
                    ssize_t sent = -1;

                    memset(&address, 0, sizeof(address));
                    address.sun_family = AF_UNIX;
                    address.sun_path[0] = 0;
                    memcpy(address.sun_path + 1, rx_name, 9);
                    if (raw_tx >= 0) {
                        sent = sendto(raw_tx, "PQ", 2, MSG_NOSIGNAL,
                                      (const struct sockaddr *)&address,
                                      (socklen_t)(offsetof(struct sockaddr_un, sun_path) + 1 + 9));
                        (void)close(raw_tx);
                    }
                    check(sent == 2, "%s: the packet was queued before the close (%zd)",
                          labels[which], sent);
                }
                check(ol_net_endpoint_close(receiver) == 0, "%s: close landed at the gate",
                      labels[which]);
                (void)ol_test_net_actor_hold(engine, 0);
                {
                    void *record = wait_record(engine, hint_fd, receive, PROBE_WAIT_MS);

                    check(record != NULL && ol_net_result_status(receive) == OL_NET_CLOSED,
                          "%s: the class is Closed (%d)", labels[which],
                          record != NULL ? ol_net_result_status(receive) : OL_NET_NOT_DECIDED);
                    if (which == 0) {
                        check(ol_test_net_recv_calls(engine) == before,
                              "%s: no recvmsg was issued at all (%lld calls)", labels[which],
                              (long long)(ol_test_net_recv_calls(engine) - before));
                        check(record != NULL && ol_net_result_count(receive) == 0 &&
                                  ol_net_result_value(receive) == 0,
                              "permit-close-first: no packet was consumed");
                    } else {
                        check(ol_test_net_recv_calls(engine) == before + 1,
                              "%s: exactly one recvmsg was issued", labels[which]);
                        check(record != NULL && ol_net_result_count(receive) == 2 &&
                                  ol_net_result_value(receive) == 2,
                              "permit-claim-first: the real prefix survived Closed (%lld/%lld)",
                              (long long)ol_net_result_count(receive),
                              (long long)ol_net_result_value(receive));
                    }
                    if (record != NULL) {
                        (void)ol_net_ack(engine, receive);
                        (void)ol_net_free(receive);
                    }
                }
                {
                    const int64_t deadline = now_ms() + PROBE_WAIT_MS;

                    while (ol_net_endpoint_closed(receiver) != 1 && now_ms() < deadline) {
                        (void)poll(NULL, 0, 5);
                    }
                }
                check(ol_net_endpoint_free(receiver) == 0, "%s: receiver freed", labels[which]);
                retire_endpoint(sender, labels[which]);
            }
            {
                void *control = ol_net_request_shutdown(engine);

                while (ol_net_exit_outcome(control) == 0) {
                    void *record = ol_net_take(engine);

                    if (record != NULL) {
                        (void)ol_net_ack(engine, record);
                        (void)ol_net_free(record);
                    }
                    (void)poll(NULL, 0, 1);
                }
                (void)ol_net_ack_exit(engine);
                {
                    const int64_t deadline = now_ms() + PROBE_WAIT_MS;

                    while (ol_net_destroyable(engine) != 1 && now_ms() < deadline) {
                        (void)poll(NULL, 0, 5);
                    }
                }
                (void)ol_net_destroy(engine);
            }
            if (hint_fd >= 0) {
                (void)close(hint_fd);
            }
        }
    }
}

/* A pending pathname bind: an ordinary close first wins over a later caller
 * class; the reverse order keeps the caller class. */
static void pending_bind_stop_orders(void)
{
    static const char *const paths[2] = {"pending-close.sock", "pending-stop.sock"};

    for (int which = 0; which < 2; which++) {
        int32_t error = 0;
        void *engine = ol_net_new(8, 4096, &error);
        void *endpoint;

        check(engine != NULL && error == 0, "%s: engine created (error=%d)", paths[which], error);
        if (engine == NULL) {
            return;
        }
        (void)unlink(paths[which]);
        check(ol_test_net_worker_hold(engine, 1) == 0, "%s: pre-claim gate armed", paths[which]);
        endpoint = ol_net_unix_datagram(engine, OL_NET_UNIX_PATHNAME,
                                        (const uint8_t *)paths[which],
                                        (int32_t)strlen(paths[which]), &error);
        check(endpoint != NULL && error == 0, "%s: pathname endpoint admitted (error=%d)",
              paths[which], error);
        if (endpoint != NULL) {
            int32_t stop_code = 0;
            int32_t native_errno = -1;

            check(wait_gate_handle(engine, 1), "%s: worker parked before the bind",
                  paths[which]);
            if (which == 0) {
                check(ol_net_endpoint_close(endpoint) == 0,
                      "pending-close: ordinary close landed first");
                check(ol_net_endpoint_offer_close(endpoint, OL_NET_TIMEOUT) == 0,
                      "pending-close: a later caller class is accepted without effect");
            } else {
                check(ol_net_endpoint_offer_close(endpoint, OL_NET_TIMEOUT) == 0,
                      "pending-stop: the caller class landed first");
                check(ol_net_endpoint_close(endpoint) == 0,
                      "pending-stop: ordinary close landed second");
            }
            ol_test_net_worker_release(engine);
            check(wait_listener_state(endpoint, PROBE_WORKER_MS) == OL_NET_LISTENER_STOPPED,
                  "%s: the pending open stopped", paths[which]);
            (void)ol_net_listener_state(endpoint, &stop_code, &native_errno);
            check(stop_code == (which == 0 ? OL_NET_CLOSED : OL_NET_TIMEOUT),
                  "%s: the first class won (%d)", paths[which], stop_code);
            check(native_errno == 0, "%s: no errno was invented (%d)", paths[which],
                  native_errno);
            {
                const int64_t deadline = now_ms() + PROBE_WAIT_MS;

                while (ol_net_endpoint_closed(endpoint) != 1 && now_ms() < deadline) {
                    (void)poll(NULL, 0, 5);
                }
            }
            check(ol_net_endpoint_free(endpoint) == 0, "%s: endpoint freed", paths[which]);
        }
        {
            void *control = ol_net_request_shutdown(engine);

            while (ol_net_exit_outcome(control) == 0) {
                void *record = ol_net_take(engine);

                if (record != NULL) {
                    (void)ol_net_ack(engine, record);
                    (void)ol_net_free(record);
                }
                (void)poll(NULL, 0, 1);
            }
            (void)ol_net_ack_exit(engine);
            {
                const int64_t deadline = now_ms() + PROBE_WAIT_MS;

                while (ol_net_destroyable(engine) != 1 && now_ms() < deadline) {
                    (void)poll(NULL, 0, 5);
                }
            }
            (void)ol_net_destroy(engine);
        }
        (void)unlink(paths[which]);
    }
}

/* A worker join that is not successfully received must never authorize
 * destruction, even after the reactor really joined. */
static void worker_join_receipt(void)
{
    int32_t error = 0;
    void *engine = ol_net_new(8, 4096, &error);
    void *endpoint;
    void *send;
    void *control;

    check(engine != NULL && error == 0, "join receipt: engine created (error=%d)", error);
    if (engine == NULL) {
        return;
    }
    {
        const int hint_fd = ol_net_take_wake_fd(engine);

        /* Compile the shared worker, then make its join receipt fail. */
        check(ol_test_net_worker_hold(engine, 1) == 0, "join receipt: worker gate armed");
        endpoint = ol_net_unix_datagram(engine, OL_NET_UNIX_PATHNAME,
                                        (const uint8_t *)"join.sock", 9, &error);
        check(endpoint != NULL && error == 0, "join receipt: pathname bind admitted");
        if (endpoint != NULL) {
            ol_test_net_worker_release(engine);
            check(wait_listener_state(endpoint, PROBE_WORKER_MS) == 1,
                  "join receipt: the worker thread is really started");
        }
        ol_test_net_fail_worker_join(engine, 1);
        send = endpoint != NULL ? submit_send(engine, endpoint, "x", 1, 800) : NULL;
        if (send != NULL) {
            void *record;

            (void)ol_net_request_stop(send, OL_NET_CANCELLED);
            record = wait_record(engine, hint_fd, send, PROBE_WAIT_MS);
            if (record != NULL) {
                (void)ol_net_ack(engine, send);
                (void)ol_net_free(send);
            }
        }
        if (endpoint != NULL) {
            retire_endpoint(endpoint, "join receipt endpoint");
            (void)unlink("join.sock");
        }
        control = ol_net_request_shutdown(engine);
        {
            const int64_t deadline = now_ms() + PROBE_WAIT_MS;

            while (ol_net_exit_outcome(control) == 0 && now_ms() < deadline) {
                void *record = ol_net_take(engine);

                if (record != NULL) {
                    (void)ol_net_ack(engine, record);
                    (void)ol_net_free(record);
                }
                (void)poll(NULL, 0, 1);
            }
        }
        /* The failed worker receipt is a terminal outcome published exactly
         * once: it is the negative errno, not a success, and it does not wait
         * for an acknowledgement that could never be granted. */
        check(ol_net_exit_outcome(control) == -EINVAL,
              "join receipt: a failed worker join is published once as the terminal outcome (%d)",
              ol_net_exit_outcome(control));
        check(ol_net_exit_stage(engine) < OL_NET_EXIT_JOINED,
              "join receipt: a failed worker join never reports a joined stage (%d)",
              ol_net_exit_stage(engine));
        check(ol_net_ack_exit(engine) == -EBUSY,
              "join receipt: exit acknowledgement refuses without a worker join receipt");
        check(ol_net_destroy(engine) == -EBUSY,
              "join receipt: destroy refuses without a successful worker join");
        /* The worker thread really ran and really returned; only its RECEIPT
         * was made to fail. Its mutex, condition variable and this engine stay
         * untouched here, which is exactly what destroy refuses to do. */
        check(ol_net_destroyable(engine) == 0,
              "join receipt: the engine stays unsafe to destroy");
        if (hint_fd >= 0) {
            (void)close(hint_fd);
        }
    }
}
#endif

/* A ready datagram keeps the first stop class offered while it was still
 * usable, and reports Closed for a class-less ordinary retirement. Both are
 * decided without any syscall on the retired handle. */
static void ready_datagram_classes(void *engine)
{
    static const uint8_t abstract_a[] = {'o', 'r', 'o', 's', 0, 'r', 'd', 'y', '1'};
    static const uint8_t abstract_b[] = {'o', 'r', 'o', 's', 0, 'r', 'd', 'y', '2'};
    const int32_t a_len = (int32_t)sizeof(abstract_a);
    const int32_t b_len = (int32_t)sizeof(abstract_b);
    int32_t error = 0;

    /* Offered first, then physically retired: the offered class wins. */
    {
        void *endpoint = ol_net_unix_datagram(engine, OL_NET_UNIX_ABSTRACT, abstract_a, a_len,
                                              &error);

        check(endpoint != NULL && error == 0, "ready class: first endpoint bound (error=%d)",
              error);
        if (endpoint != NULL) {
            int32_t stop_code = -99;
            int32_t native_errno = -99;

            check(ol_net_listener_state(endpoint, NULL, NULL) == 1,
                  "ready class: the endpoint is ready before any offer");
            check(ol_net_endpoint_offer_close(endpoint, OL_NET_CANCELLED) == 0,
                  "ready class: Cancelled offered while ready");
            check(ol_net_endpoint_close(endpoint) == 0, "ready class: physical close requested");
            {
                const int64_t deadline = now_ms() + PROBE_WAIT_MS;

                while (ol_net_endpoint_closed(endpoint) != 1 && now_ms() < deadline) {
                    (void)poll(NULL, 0, 5);
                }
            }
            check(ol_net_endpoint_closed(endpoint) == 1, "ready class: descriptor really closed");
            check(ol_net_listener_state(endpoint, &stop_code, &native_errno) == OL_NET_CLOSED,
                  "ready class: the retired state is Closed (%d)",
                  ol_net_listener_state(endpoint, NULL, NULL));
            check(stop_code == OL_NET_CANCELLED,
                  "ready class: the offered class survives READY -> retired (%d)", stop_code);
            check(native_errno == 0, "ready class: no native errno is invented (%d)",
                  native_errno);
            check(ol_net_endpoint_free(endpoint) == 0, "ready class: offered endpoint freed");
        }
    }
    /* Ordinary close first, late offer afterwards: the offer must not restamp
     * the retirement, which stays Closed with no native errno. */
    {
        void *endpoint = ol_net_unix_datagram(engine, OL_NET_UNIX_ABSTRACT, abstract_b, b_len,
                                              &error);

        check(endpoint != NULL && error == 0, "ready class: second endpoint bound (error=%d)",
              error);
        if (endpoint != NULL) {
            int32_t stop_code = 0;
            int32_t native_errno = -99;

            check(ol_net_endpoint_close(endpoint) == 0,
                  "ready class: ordinary close won before any offer");
            check(ol_net_endpoint_offer_close(endpoint, OL_NET_TIMEOUT) == 0,
                  "ready class: a late offer is accepted without effect");
            {
                const int64_t deadline = now_ms() + PROBE_WAIT_MS;

                while (ol_net_endpoint_closed(endpoint) != 1 && now_ms() < deadline) {
                    (void)poll(NULL, 0, 5);
                }
            }
            check(ol_net_listener_state(endpoint, &stop_code, &native_errno) == OL_NET_CLOSED,
                  "ready class: the retired state is Closed (%d)",
                  ol_net_listener_state(endpoint, NULL, NULL));
            check(stop_code == OL_NET_CLOSED,
                  "ready class: an ordinary retirement reports Closed, not the late offer (%d)",
                  stop_code);
            check(native_errno == 0,
                  "ready class: an ordinary retirement reports no native errno (%d)",
                  native_errno);
            check(ol_net_endpoint_free(endpoint) == 0, "ready class: closed endpoint freed");
        }
    }
}

/* Connected send asks the kernel by sending, so the kernel's own errno reaches
 * the published record instead of being replaced by a connectivity guess. */
static void connected_send_errno(void *engine, int hint_fd)
{
    static const uint8_t local_name[] = {'o', 'r', 'o', 's', 0, 's', 'e', 'n', 'd'};
    const int32_t local_len = (int32_t)sizeof(local_name);
    const char *peer_path = "send-errno.sock";
    int raw = raw_bind(peer_path);
    int32_t error = 0;
    void *client = ol_net_unix_datagram(engine, OL_NET_UNIX_ABSTRACT, local_name, local_len,
                                        &error);

    check(client != NULL && raw >= 0, "send errno: fixtures created (error=%d errno=%d)", error,
          errno);
    if (client == NULL || raw < 0) {
        return;
    }
    /* No peer at all: the kernel's own ENOTCONN, not a fabricated one. */
    {
        void *send = submit_send(engine, client, "x", 1, 95);
        void *record = send != NULL ? wait_record(engine, hint_fd, send, PROBE_WAIT_MS) : NULL;

        check(record != NULL && ol_net_result_status(send) == ENOTCONN &&
                  ol_net_result_native(send) == ENOTCONN,
              "send errno: an unconnected socket reports the kernel's ENOTCONN (%d/%d)",
              record != NULL ? ol_net_result_status(send) : OL_NET_NOT_DECIDED,
              record != NULL ? ol_net_result_native(send) : -1);
        if (record != NULL) {
            (void)ol_net_ack(engine, send);
            (void)ol_net_free(send);
        }
    }
    {
        void *change = submit_peer_change(engine, client, OL_NET_UNIX_PATHNAME,
                                          (const uint8_t *)peer_path,
                                          (int32_t)strlen(peer_path), 96);
        void *record = change != NULL ? wait_record(engine, hint_fd, change, PROBE_WAIT_MS) : NULL;

        check(record != NULL && ol_net_result_status(change) == 0,
              "send errno: the peer was connected");
        if (record != NULL) {
            (void)ol_net_ack(engine, change);
            (void)ol_net_free(change);
        }
    }
    /* The peer disappears: the kernel's real send errno must be published as
     * that errno, never replaced by a connectivity preflight result. */
    (void)close(raw);
    raw = -1;
    {
        void *send = submit_send(engine, client, "x", 1, 97);
        void *record = send != NULL ? wait_record(engine, hint_fd, send, PROBE_WAIT_MS) : NULL;
        const int32_t status = record != NULL ? ol_net_result_status(send) : OL_NET_NOT_DECIDED;
        const int32_t native = record != NULL ? ol_net_result_native(send) : -1;

        check(record != NULL && status > 0 && status == native && status != ENOTCONN,
              "send errno: a real kernel send errno is published unchanged (%d/%d)", status,
              native);
        if (record != NULL) {
            (void)ol_net_ack(engine, send);
            (void)ol_net_free(send);
        }
    }
    retire_endpoint(client, "send errno client");
    (void)unlink(peer_path);
}

/* A zero-length datagram on a pathname destination is a real empty packet, and
 * an empty connected send is the same fact on the kernel peer. */
static void empty_wire_packet(void *engine, int hint_fd)
{
    static const uint8_t local_name[] = {'o', 'r', 'o', 's', 0, 'z', 'e', 'r', 'o'};
    const int32_t local_len = (int32_t)sizeof(local_name);
    const char *peer_path = "empty-wire.sock";
    int raw = raw_bind(peer_path);
    int32_t error = 0;
    void *client = ol_net_unix_datagram(engine, OL_NET_UNIX_ABSTRACT, local_name, local_len,
                                        &error);

    check(client != NULL && raw >= 0, "empty wire: fixtures created (error=%d errno=%d)", error,
          errno);
    if (client == NULL || raw < 0) {
        return;
    }
    {
        void *send = submit_sendto(engine, client, OL_NET_UNIX_PATHNAME,
                                   (const uint8_t *)peer_path, (int32_t)strlen(peer_path), NULL, 0,
                                   75);
        void *record = send != NULL ? wait_record(engine, hint_fd, send, PROBE_WAIT_MS) : NULL;
        uint8_t buffer[4];

        check(record != NULL && ol_net_result_status(send) == 0 &&
                  ol_net_result_count(send) == 0 && ol_net_result_value(send) == 0,
              "empty wire: an empty pathname send is a zero-length success");
        check(recv(raw, buffer, sizeof(buffer), MSG_DONTWAIT) == 0,
              "empty wire: the raw peer really received a zero-length datagram");
        {
            const ssize_t next = recv(raw, buffer, sizeof(buffer), MSG_DONTWAIT);

            check(next < 0 && (errno == EAGAIN || errno == EWOULDBLOCK),
                  "empty wire: a zero-length receive is a packet, not EOF (next=%zd errno=%d)",
                  next, errno);
        }
        if (record != NULL) {
            (void)ol_net_ack(engine, send);
            (void)ol_net_free(send);
        }
    }
    {
        void *change = submit_peer_change(engine, client, OL_NET_UNIX_PATHNAME,
                                          (const uint8_t *)peer_path,
                                          (int32_t)strlen(peer_path), 76);
        void *record = change != NULL ? wait_record(engine, hint_fd, change, PROBE_WAIT_MS) : NULL;
        int connected = record != NULL && ol_net_result_status(change) == 0;

        if (record != NULL) {
            (void)ol_net_ack(engine, change);
            (void)ol_net_free(change);
        }
        if (connected) {
            void *send = submit_send(engine, client, NULL, 0, 77);
            void *sent = send != NULL ? wait_record(engine, hint_fd, send, PROBE_WAIT_MS) : NULL;
            uint8_t buffer[4];

            check(sent != NULL && ol_net_result_status(send) == 0 &&
                      ol_net_result_count(send) == 0,
                  "empty wire: an empty connected send is a zero-length success");
            check(recv(raw, buffer, sizeof(buffer), MSG_DONTWAIT) == 0,
                  "empty wire: the kernel peer received the zero-length packet");
            if (sent != NULL) {
                (void)ol_net_ack(engine, send);
                (void)ol_net_free(send);
            }
        }
    }
    retire_endpoint(client, "empty wire client");
    (void)close(raw);
    (void)unlink(peer_path);
}

/* A raw peer can bind the kernel's full 108-byte pathname. Its datagram source
 * cannot be represented in the published 107-byte name bound, so the receive
 * must fail with ENAMETOOLONG while keeping the copied prefix and leaving the
 * destination suffix untouched. */
static void long_source_name(void *engine, int hint_fd)
{
    static const uint8_t local_name[] = {'o', 'r', 'o', 's', 0, 'l', 'o', 'n', 'g'};
    const int32_t local_len = (int32_t)sizeof(local_name);
    char long_path[109];
    int raw = socket(AF_UNIX, SOCK_DGRAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    int32_t error = 0;
    void *receiver = ol_net_unix_datagram(engine, OL_NET_UNIX_ABSTRACT, local_name, local_len,
                                          &error);
    uint8_t destination[16];
    void *receive;

    memset(long_path, 'L', 108);
    long_path[108] = '\0';
    check(receiver != NULL, "long source: receiver bound (error=%d)", error);
    check(raw >= 0, "long source: raw sender socket created");
    if (receiver == NULL || raw < 0) {
        return;
    }
    {
        struct sockaddr_un address;

        memset(&address, 0, sizeof(address));
        address.sun_family = AF_UNIX;
        memcpy(address.sun_path, long_path, 108);
        check(bind(raw, (const struct sockaddr *)&address,
                   (socklen_t)(offsetof(struct sockaddr_un, sun_path) + 108)) == 0,
              "long source: the kernel accepted a 108-byte pathname (errno=%d)", errno);
        memset(&address, 0, sizeof(address));
        address.sun_family = AF_UNIX;
        address.sun_path[0] = 0;
        memcpy(address.sun_path + 1, local_name, (size_t)local_len);
        check(connect(raw, (const struct sockaddr *)&address,
                      (socklen_t)(offsetof(struct sockaddr_un, sun_path) + 1 + (size_t)local_len)) ==
                  0,
              "long source: raw sender connected to the receiver");
        check(send(raw, "abc", 3, MSG_NOSIGNAL) == 3, "long source: three bytes sent");
    }
    memset(destination, 0x5a, sizeof(destination));
    receive = submit_receive(engine, receiver, destination, 8, 78);
    if (receive != NULL) {
        void *record = wait_record(engine, hint_fd, receive, PROBE_WAIT_MS);
        uint8_t *buffer = ol_net_request_buffer(receive);

        check(record != NULL && ol_net_result_status(receive) == ENAMETOOLONG,
              "long source: the unrepresentable source fails with ENAMETOOLONG (status=%d)",
              record != NULL ? ol_net_result_status(receive) : OL_NET_NOT_DECIDED);
        check(record != NULL && ol_net_result_count(receive) == 3 &&
                  ol_net_result_value(receive) == 3,
              "long source: the real copied prefix is retained (count=%lld value=%lld)",
              (long long)ol_net_result_count(receive), (long long)ol_net_result_value(receive));
        check(buffer != NULL && memcmp(buffer, "abc", 3) == 0,
              "long source: the destination holds the exact prefix");
        check(buffer != NULL && buffer[3] == 0x5a && buffer[7] == 0x5a,
              "long source: the destination suffix was never rewritten");
        {
            uint8_t name[108];
            int32_t kind = -1;
            const int32_t length = read_name(receive, OL_NET_ADDR_PEER, &kind, name);

            /* kind 0 is "no representable source"; OL_NET_UNIX_UNNAMED is the
             * different, real unnamed-sender fact and must not appear here. */
            check(length == 0 && kind == 0,
                  "long source: a failed receive reports no name and no Unnamed identity (kind=%d len=%d)",
                  kind, length);
        }
        if (record != NULL) {
            (void)ol_net_ack(engine, receive);
            (void)ol_net_free(receive);
        }
    }
    retire_endpoint(receiver, "long source receiver");
    (void)close(raw);
    (void)unlink(long_path);
}

/* ------------------------------------------------------------------------- */
/* Worker states: a stop before the syscall and a stop after it              */
/* ------------------------------------------------------------------------- */

#ifdef OL_TEST_PROBES
static void worker_stop_states(void *engine, int hint_fd)
{
    const char *path = "worker-stop.sock";

    /* Preclaim: the worker is parked before it reads `closing`; the stop wins
     * and no VFS call happens. The endpoint is created on the worker, so hold
     * the gate before creation by parking the worker for this job. */
    {
        void *endpoint;
        int32_t error = 0;

        check(ol_test_net_worker_hold(engine, 1) == 0, "preclaim: worker gate armed");
        endpoint = ol_net_unix_datagram(engine, OL_NET_UNIX_PATHNAME, (const uint8_t *)path,
                                        (int32_t)strlen(path), &error);
        check(endpoint != NULL && error == 0, "preclaim: pathname datagram admitted");
        if (endpoint != NULL) {
            struct stat st;
            check(stat(path, &st) != 0 && errno == ENOENT,
                  "preclaim: no node exists while the worker is parked");
            check(ol_net_endpoint_close(endpoint) == 0, "preclaim: close fenced the open");
            ol_test_net_worker_release(engine);
            check(wait_listener_state(endpoint, PROBE_WORKER_MS) == OL_NET_LISTENER_STOPPED,
                  "preclaim: the stopped datagram never became ready");
            check(stat(path, &st) != 0 && errno == ENOENT,
                  "preclaim: the stop created no node at all");
            {
                const int64_t closed_deadline = now_ms() + PROBE_WORKER_MS;
                while (ol_net_endpoint_closed(endpoint) != 1 && now_ms() < closed_deadline) {
                    (void)poll(NULL, 0, 5);
                }
            }
            check(ol_net_endpoint_free(endpoint) == 0, "preclaim: stopped endpoint freed");
        }
    }

    /* Late: the worker is inside the VFS call when the stop lands; the
     * descriptor it produced is reclaimed and never published. */
    {
        void *endpoint;
        int32_t error = 0;

        check(ol_test_net_worker_hold(engine, 2) == 0, "late: post-VFS gate armed");
        endpoint = ol_net_unix_datagram(engine, OL_NET_UNIX_PATHNAME, (const uint8_t *)"late.sock",
                                        (int32_t)strlen("late.sock"), &error);
        check(endpoint != NULL && error == 0, "late: pathname datagram admitted");
        if (endpoint != NULL) {
            const int64_t deadline = now_ms() + PROBE_WORKER_MS;
            int32_t stop_code = 0;
            int32_t native_errno = 0;

            while (ol_test_net_worker_gate_hit(engine) != 2 && now_ms() < deadline) {
                (void)poll(NULL, 0, 5);
            }
            check(ol_test_net_worker_gate_hit(engine) == 2, "late: the worker reached the gate");
            check(ol_net_endpoint_close(endpoint) == 0, "late: close fenced the finished bind");
            ol_test_net_worker_release(engine);
            check(wait_listener_state(endpoint, PROBE_WORKER_MS) == OL_NET_LISTENER_STOPPED,
                  "late: the late descriptor was not published");
            (void)ol_net_listener_state(endpoint, &stop_code, &native_errno);
            check(stop_code == OL_NET_CLOSED, "late: the winning class is Closed (%d)", stop_code);
            {
                const int64_t closed_deadline = now_ms() + PROBE_WORKER_MS;
                while (ol_net_endpoint_closed(endpoint) != 1 && now_ms() < closed_deadline) {
                    (void)poll(NULL, 0, 5);
                }
            }
            check(ol_net_endpoint_free(endpoint) == 0, "late: stopped endpoint freed");
            (void)unlink("late.sock");
        }
    }

    /* Saturation: one worker job held, an unrelated receive still progresses. */
    {
        static const uint8_t local_name[] = {'o', 'r', 'o', 's', 0, 's', 'a', 't'};
        const int32_t local_len = (int32_t)sizeof(local_name);
        void *receiver;
        void *holder;
        void *other;
        int32_t error = 0;
        void *receive;
        void *record;

        check(ol_test_net_worker_hold(engine, 1) == 0, "saturation: worker gate armed");
        holder = ol_net_unix_datagram(engine, OL_NET_UNIX_PATHNAME, (const uint8_t *)"held.sock",
                                      (int32_t)strlen("held.sock"), &error);
        check(holder != NULL && error == 0, "saturation: pathname job admitted");
        receiver = ol_net_unix_datagram(engine, OL_NET_UNIX_ABSTRACT, local_name, local_len, &error);
        other = ol_net_unix_datagram(engine, OL_NET_UNIX_ABSTRACT, local_name, local_len, &error);
        (void)other;
        check(receiver != NULL, "saturation: unrelated abstract endpoint bound");
        if (holder != NULL) {
            /* While the worker is busy, a second pathname job is refused, and a
             * plain receive on another endpoint still completes. */
            int32_t busy_error = 0;
            check(ol_net_unix_datagram(engine, OL_NET_UNIX_PATHNAME, (const uint8_t *)"refused.sock",
                                       (int32_t)strlen("refused.sock"), &busy_error) == NULL &&
                      busy_error == -EBUSY,
                  "saturation: a competing pathname bind is Busy (error=%d)", busy_error);
        }
        if (receiver != NULL) {
            receive = submit_receive(engine, receiver, NULL, 0, 60);
            /* An idle receive stays pending, which is the proof that the reactor
             * is not blocked behind the worker. */
            check(receive != NULL && ol_net_result_status(receive) == OL_NET_NOT_DECIDED,
                  "saturation: an unrelated receive was admitted while the worker was busy");
            if (receive != NULL) {
                (void)ol_net_request_stop(receive, OL_NET_CANCELLED);
                record = wait_record(engine, hint_fd, receive, PROBE_WAIT_MS);
                check(record != NULL && ol_net_result_status(receive) == OL_NET_CANCELLED,
                      "saturation: the unrelated receive settled on its own stop");
                if (record != NULL) {
                    (void)ol_net_ack(engine, receive);
                    (void)ol_net_free(receive);
                }
            }
        }
        ol_test_net_worker_release(engine);
        if (holder != NULL) {
            check(wait_listener_state(holder, PROBE_WORKER_MS) == 1,
                  "saturation: the held bind completed after release");
            retire_endpoint(holder, "saturation holder");
            (void)unlink("held.sock");
        }
        if (receiver != NULL) {
            retire_endpoint(receiver, "saturation receiver");
        }
    }
}
#endif

/* ------------------------------------------------------------------------- */
/* Shutdown                                                                  */
/* ------------------------------------------------------------------------- */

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
    }
    check(ol_net_exit_stage(engine) == OL_NET_EXIT_JOINED ||
              ol_net_exit_stage(engine) == OL_NET_EXIT_DESTROYABLE,
          "teardown: join stage reached");
    check(ol_net_ack_exit(engine) == 0, "teardown: terminal state acknowledged");
    {
        const int64_t deadline = now_ms() + PROBE_WAIT_MS;

        while (ol_net_destroyable(engine) != 1 && now_ms() < deadline) {
            (void)poll(NULL, 0, 5);
        }
    }
    check(ol_net_destroyable(engine) == 1, "teardown: engine destroyable");
    check(ol_net_destroy(engine) == 0, "teardown: engine destroyed");
}

/* ------------------------------------------------------------------------- */

static int make_owned_directory(char recorded[PATH_MAX])
{
    const char *base = getenv("TMPDIR");
    char template_path[PATH_MAX];
    int written;

    if (base == NULL || base[0] == '\0') {
        base = "/tmp";
    }
    written = snprintf(template_path, sizeof(template_path), "%s/oros-unix-dgram-XXXXXX", base);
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
        (void)rmdir(template_path);
        return -1;
    }
    return 0;
}

int main(void)
{
    static char owned[PATH_MAX];
    int32_t error = 0;
    void *engine;
    int hint_fd;

    if (make_owned_directory(owned) != 0) {
        fprintf(stderr, "FAIL owned temporary directory could not be created\n");
        return 1;
    }
    engine = ol_net_new(32, 64 * 1024, &error);
    check(engine != NULL && error == 0, "engine created (error=%d)", error);
    if (engine == NULL) {
        (void)chdir("/");
        (void)rmdir(owned);
        return 1;
    }
    hint_fd = ol_net_take_wake_fd(engine);
    check(hint_fd >= 0, "completion read end adopted (fd=%d)", hint_fd);

    unix_bound_endpoints(engine, hint_fd);
    receive_facts(engine, hint_fd);
    peer_change_facts(engine, hint_fd);
#ifdef OL_TEST_PROBES
    worker_stop_states(engine, hint_fd);
    pathname_send_window(engine, hint_fd);
    peer_stop_window(engine, hint_fd);
#endif
    empty_wire_packet(engine, hint_fd);
    connected_send_errno(engine, hint_fd);
#ifdef OL_PROBE_WRAP_GETPEERNAME
    send_ignores_address_query(engine, hint_fd);
#endif
#ifdef OL_TEST_PROBES
    destroy_drains_held_request(0);
    destroy_drains_held_request(1);
#endif
    ready_datagram_classes(engine);
#ifdef OL_TEST_PROBES
    retry_deadline_gate(engine, hint_fd);
    send_stop_orders();
    receive_permit_orders();
    pending_bind_stop_orders();
    worker_join_receipt();
    late_stop_after_ack();
    engine_fault_wins();
    detached_default_worker();
#endif
    long_source_name(engine, hint_fd);
    long_peer_readback(engine, hint_fd);

    if (hint_fd >= 0) {
        (void)close(hint_fd);
    }
    teardown(engine);
    if (chdir("/") != 0 || rmdir(owned) != 0) {
        check(0, "final: the owned temporary directory was removed");
    }
    printf("UNIX DATAGRAM PROBE %s checks=%d failures=%d\n", failures == 0 ? "PASS" : "FAIL",
           checks, failures);
    return failures == 0 ? 0 : 1;
}
