/*
 * Real-kernel probe for read-only TCP listener options.
 *
 * Every fact below is read back from the kernel: the listener's effective
 * socket values after the documented bind policy was applied, the exact
 * effective buffer sizes (never the requested numbers), the IPv6-only value on
 * a real IPv6 listener, the accept/query arbitration against a live accept
 * record and a real accepted descriptor, and the refusals for lanes that are
 * not a native Internet TCP listener.
 *
 * Rules this file keeps:
 *   - Loopback only, one process, no external peer and no name resolution.
 *   - Every wait is a bounded poll of the adopted completion channel or of a
 *     state that must become true; a hang becomes a FAIL, never a sleep-based
 *     race oracle.
 *   - A record is identified by its own pointer, never by arrival order.
 *   - Each query runs as its own statement and the status is a separate local,
 *     so an assertion can never read a stale value from before the call.
 *   - The query is observed to be read-only: no assertion here passes by
 *     setting an option through this entry point, because no such entry point
 *     exists.
 */
#define _GNU_SOURCE

#include "ol_network.h"

#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <poll.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

/* Bound on every wait. Not a race oracle: it only turns a hang into a FAIL. */
#define PROBE_WAIT_MS 5000

/* A value no kernel option here can legitimately be, so a refusal that wrote
 * the output at all is visible. */
#define UNTOUCHED 0x5A5A

static int checks;
static int failures;

static void check(int ok, const char *message, ...)
{
    va_list args;

    checks++;
    if (!ok) {
        failures++;
    }
    fputs(ok ? "ok   " : "FAIL ", stdout);
    va_start(args, message);
    vprintf(message, args);
    va_end(args);
    fputc('\n', stdout);
    fflush(stdout);
}

static int64_t now_ms(void)
{
    struct timespec now;

    if (clock_gettime(CLOCK_MONOTONIC, &now) != 0) {
        return 0;
    }
    return (int64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000;
}

/* One query with the output poisoned first, so a refusal that wrote it is
 * detectable. The status is returned separately from the value. */
static int32_t query(void *endpoint, int32_t tag, int32_t *value)
{
    *value = UNTOUCHED;
    return ol_net_tcp_listener_option(endpoint, tag, value);
}

/* Waits for one decided record on the adopted completion channel. */
static void *take_record(void *engine, int wake_fd)
{
    const int64_t deadline = now_ms() + PROBE_WAIT_MS;

    for (;;) {
        void *record = ol_net_take(engine);

        if (record != NULL) {
            return record;
        }
        {
            const int64_t left = deadline - now_ms();
            char scratch[64];

            if (left <= 0) {
                return NULL;
            }
            (void)poll(&(struct pollfd){.fd = wake_fd, .events = POLLIN}, 1, (int)left);
            while (read(wake_fd, scratch, sizeof(scratch)) > 0) {
            }
        }
    }
}

/* Bounded wait for a state predicate. */
static int wait_until(int (*fn)(void *), void *arg)
{
    const int64_t deadline = now_ms() + PROBE_WAIT_MS;

    while (now_ms() < deadline) {
        if (fn(arg)) {
            return 1;
        }
        (void)poll(NULL, 0, 1);
    }
    return fn(arg);
}

static int endpoint_is_closed(void *endpoint)
{
    return ol_net_endpoint_closed(endpoint) == 1;
}

static int exit_joined(void *control)
{
    return ol_net_exit_outcome(control) == 1;
}

static int destroyable(void *engine)
{
    return ol_net_destroyable(engine) == 1;
}

/*
 * The single teardown path: fence admission, drain and reclaim every record,
 * release the adopted completion end, wait for the real join, acknowledge it,
 * prove destroyable, then destroy. A leaked request, endpoint or record shows
 * up as a FAIL here instead of a silent orphan.
 */
static void teardown(void *engine, int wake_fd)
{
    void *control = ol_net_request_shutdown(engine);

    check(control != NULL, "teardown: independent join control was handed out");
    if (control != NULL) {
        const int64_t deadline = now_ms() + PROBE_WAIT_MS;

        while (ol_net_exit_outcome(control) == 0 && now_ms() < deadline) {
            void *record = ol_net_take(engine);
            char scratch[64];

            if (record == NULL) {
                (void)poll(&(struct pollfd){.fd = wake_fd, .events = POLLIN}, 1, 10);
                while (read(wake_fd, scratch, sizeof(scratch)) > 0) {
                }
                continue;
            }
            check(ol_net_result_status(record) != OL_NET_NOT_DECIDED,
                  "teardown: every drained record is decided");
            check(ol_net_ack(engine, record) == 0, "teardown: a drained record was acknowledged");
            check(ol_net_free(record) == 0, "teardown: the drained handle was freed");
        }
    }
    check(close(wake_fd) == 0, "teardown: the adopted completion end was released");
    check(control == NULL || wait_until(exit_joined, control) == 1,
          "teardown: the reactor thread really joined");
    check(ol_net_ack_exit(engine) == 0, "teardown: the join confirmation was acknowledged");
    check(wait_until(destroyable, engine) == 1,
          "teardown: destroyable only after every handle and record was reclaimed");
    check(ol_net_destroy(engine) == 0, "teardown: the engine was destroyed");
}

/* Closes and frees one endpoint in the only order the ABI allows. */
static void retire(void *endpoint)
{
    const int32_t closed = ol_net_endpoint_close(endpoint);
    const int released = wait_until(endpoint_is_closed, endpoint);

    check(closed == 0 && released == 1, "retire: the endpoint was really closed");
    check(ol_net_endpoint_free(endpoint) == 0, "retire: the closed endpoint handle was freed");
}

static void octets_v4(uint8_t out[4], const char *text)
{
    if (inet_pton(AF_INET, text, out) != 1) {
        memset(out, 0, 4);
    }
}

static void octets_v6(uint8_t out[16], const char *text)
{
    if (inet_pton(AF_INET6, text, out) != 1) {
        memset(out, 0, 16);
    }
}

static int32_t local_port(void *endpoint, int32_t *family)
{
    uint8_t octets[16];
    int32_t port = 0;
    int32_t scope = 0;
    const int32_t count = ol_net_address(endpoint, OL_NET_ADDR_LOCAL, octets, 16, family, &port,
                                         &scope);

    return count > 0 ? port : -1;
}

/* A blocking loopback dialer. The listener side is always the library's. */
static int dial_loopback(int32_t family, int32_t port, const uint8_t *octets)
{
    int fd;

    if (family == OL_NET_FAMILY_INET) {
        struct sockaddr_in target;

        fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
        if (fd < 0) {
            return -1;
        }
        memset(&target, 0, sizeof(target));
        target.sin_family = AF_INET;
        target.sin_port = htons((uint16_t)port);
        memcpy(&target.sin_addr, octets, 4);
        if (connect(fd, (const struct sockaddr *)&target, sizeof(target)) != 0) {
            close(fd);
            return -1;
        }
        return fd;
    }
    {
        struct sockaddr_in6 target;

        fd = socket(AF_INET6, SOCK_STREAM | SOCK_CLOEXEC, 0);
        if (fd < 0) {
            return -1;
        }
        memset(&target, 0, sizeof(target));
        target.sin6_family = AF_INET6;
        target.sin6_port = htons((uint16_t)port);
        memcpy(&target.sin6_addr, octets, 16);
        if (connect(fd, (const struct sockaddr *)&target, sizeof(target)) != 0) {
            close(fd);
            return -1;
        }
        return fd;
    }
}

/*
 * The kernel's effective value for a requested buffer size, read on an
 * independent socket with the same request. Linux doubles the requested
 * SO_RCVBUF/SO_SNDBUF and reports the doubled value, so equality here proves
 * the listener query reports effectiveness rather than the request.
 */
static int effective_buffer(int name, int requested, int *effective)
{
    const int fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
    int value = requested;
    socklen_t length = (socklen_t)sizeof(value);

    if (fd < 0) {
        return -1;
    }
    if (setsockopt(fd, SOL_SOCKET, name, &value, sizeof(value)) != 0 ||
        getsockopt(fd, SOL_SOCKET, name, &value, &length) != 0 ||
        length != sizeof(value)) {
        close(fd);
        return -1;
    }
    close(fd);
    *effective = value;
    return 0;
}

/* An independent kernel capability probe: can this host bind ::1 at all? */
static int raw_can_bind_v6(void)
{
    struct sockaddr_in6 address;
    int fd = socket(AF_INET6, SOCK_STREAM | SOCK_CLOEXEC, 0);

    if (fd < 0) {
        return 0;
    }
    memset(&address, 0, sizeof(address));
    address.sin6_family = AF_INET6;
    address.sin6_port = 0;
    if (inet_pton(AF_INET6, "::1", &address.sin6_addr) != 1) {
        close(fd);
        return 0;
    }
    if (bind(fd, (const struct sockaddr *)&address, sizeof(address)) != 0) {
        close(fd);
        return 0;
    }
    close(fd);
    return 1;
}

/*
 * The kernel's own IPv6-only decision for a given bind address, read on an
 * independent socket that requested dual-stack. Linux rewrites the value to
 * v6-only when a concrete IPv6 address is bound, so this is the comparison
 * fact for the listener query -- never an assumption about the option.
 */
static int raw_v6_only_after_bind(const char *text, int requested)
{
    struct sockaddr_in6 address;
    const int fd = socket(AF_INET6, SOCK_STREAM | SOCK_CLOEXEC, 0);
    int value = requested ? 1 : 0;
    socklen_t length = (socklen_t)sizeof(value);

    if (fd < 0) {
        return -1;
    }
    if (setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &value, sizeof(value)) != 0) {
        close(fd);
        return -1;
    }
    memset(&address, 0, sizeof(address));
    address.sin6_family = AF_INET6;
    address.sin6_port = 0;
    if (inet_pton(AF_INET6, text, &address.sin6_addr) != 1 ||
        bind(fd, (const struct sockaddr *)&address, sizeof(address)) != 0 ||
        getsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &value, &length) != 0 ||
        length != sizeof(value)) {
        close(fd);
        return -1;
    }
    close(fd);
    return value;
}

static void *configured_listener(void *engine, const uint8_t *octets, int32_t family,
                                 const struct ol_net_listener_config *config)
{
    const int32_t address[] = {family, 0, 0};
    int32_t error = -1;
    void *listener = ol_net_listener_configured(engine, octets, address, config, &error);

    check(listener != NULL, "a listener was published for family=%d (error=%d)", family, error);
    return listener;
}

static void listener_policy_and_buffers(void *engine, int wake_fd)
{
    struct ol_net_listener_config config = {
        .backlog = 8, .reuse_address = 1, .reuse_port = 1, .ipv6_only = -1,
        .receive_bytes = 65536, .send_bytes = 32768
    };
    uint8_t loopback[4];
    void *listener;
    int32_t value = 0;
    int32_t status = 0;
    int32_t family = 0;

    octets_v4(loopback, "127.0.0.1");
    listener = configured_listener(engine, loopback, OL_NET_FAMILY_INET, &config);
    if (listener == NULL) {
        return;
    }

    /* 1. The kernel's real bind policy, read back through the query. */
    status = query(listener, OL_NET_TCP_LISTENER_REUSE_ADDRESS, &value);
    check(status == 0 && value == 1, "ReuseAddress reports the enabled kernel value (status=%d value=%d)",
          status, value);
    status = query(listener, OL_NET_TCP_LISTENER_REUSE_PORT, &value);
    check(status == 0 && value == 1, "ReusePort reports the enabled kernel value (status=%d value=%d)",
          status, value);

    /* 2. Buffers are the kernel's effective sizes, not the requested ones. */
    {
        int expected_receive = -1;
        int expected_send = -1;
        const int receive_known = effective_buffer(SO_RCVBUF, 65536, &expected_receive);
        const int send_known = effective_buffer(SO_SNDBUF, 32768, &expected_send);

        status = query(listener, OL_NET_TCP_LISTENER_RECEIVE_BUFFER, &value);
        check(status == 0 && receive_known == 0 && value == expected_receive && value >= 65536,
              "ReceiveBuffer is the effective kernel value %d, above the request (status=%d value=%d)",
              expected_receive, status, value);
        status = query(listener, OL_NET_TCP_LISTENER_SEND_BUFFER, &value);
        check(status == 0 && send_known == 0 && value == expected_send && value >= 32768,
              "SendBuffer is the effective kernel value %d, above the request (status=%d value=%d)",
              expected_send, status, value);
    }

    /* 3. The query is read-only: repeated reads report the same kernel facts. */
    {
        int32_t first[4] = {0, 0, 0, 0};
        int32_t second[4] = {0, 0, 0, 0};
        int read_ok = 1;

        for (int32_t tag = OL_NET_TCP_LISTENER_REUSE_ADDRESS;
             tag <= OL_NET_TCP_LISTENER_SEND_BUFFER; tag++) {
            read_ok = read_ok && query(listener, tag, &first[tag - 1]) == 0;
        }
        for (int32_t tag = OL_NET_TCP_LISTENER_REUSE_ADDRESS;
             tag <= OL_NET_TCP_LISTENER_SEND_BUFFER; tag++) {
            read_ok = read_ok && query(listener, tag, &second[tag - 1]) == 0 &&
                      first[tag - 1] == second[tag - 1];
        }
        check(read_ok, "repeated queries report identical kernel values without changing them");
    }

    /* 4. IPv4 has no IPv6-only fact: refused before any syscall, output kept. */
    status = query(listener, OL_NET_TCP_LISTENER_IPV6_ONLY, &value);
    check(status == -EAFNOSUPPORT && value == UNTOUCHED,
          "Ipv6Only on an IPv4 listener is EAFNOSUPPORT and writes nothing (status=%d value=0x%X)",
          status, value);

    /* 5. Shape refusals never touch the output. */
    {
        const int32_t bad_tags[] = {0, 6, 99, -1};
        int refused = 1;

        for (size_t i = 0; i < sizeof(bad_tags) / sizeof(bad_tags[0]); i++) {
            status = query(listener, bad_tags[i], &value);
            refused = refused && status == -EINVAL && value == UNTOUCHED;
        }
        check(refused, "tags outside 1..5 are EINVAL and write nothing");
        value = UNTOUCHED;
        status = ol_net_tcp_listener_option(NULL, OL_NET_TCP_LISTENER_REUSE_ADDRESS, &value);
        check(status == -EINVAL && value == UNTOUCHED, "a NULL endpoint is EINVAL (status=%d)", status);
        status = ol_net_tcp_listener_option(listener, OL_NET_TCP_LISTENER_REUSE_ADDRESS, NULL);
        check(status == -EINVAL, "a NULL output pointer is EINVAL (status=%d)", status);
    }

    /* 6. A request handle is never a listener handle. */
    {
        int32_t error = 0;
        void *request = ol_net_prepare(engine, OL_NET_CONNECT, NULL, 0, 900, &error);

        check(request != NULL, "staged a request handle for the identity refusal (error=%d)", error);
        if (request != NULL) {
            status = query(request, OL_NET_TCP_LISTENER_REUSE_ADDRESS, &value);
            check(status == -EAFNOSUPPORT && value == UNTOUCHED,
                  "a request handle is EAFNOSUPPORT, never a listener (status=%d)", status);
            check(ol_net_free(request) == 0, "freed the staged request handle");
        }
    }

    /* 7. Accept/query arbitration on the same endpoint, then the real fd. */
    {
        int32_t error = 0;
        void *accept_req = ol_net_prepare(engine, OL_NET_ACCEPT, listener, 0, 901, &error);
        const int32_t port = local_port(listener, &family);
        void *record;
        int accepted = -1;
        int dialed = -1;

        check(accept_req != NULL, "staged an accept against the listener (error=%d)", error);
        check(port > 0 && family == OL_NET_FAMILY_INET,
              "the listener reports its kernel port (port=%d family=%d)", port, family);

        /* A staged accept already references the endpoint: the query waits. */
        status = query(listener, OL_NET_TCP_LISTENER_REUSE_ADDRESS, &value);
        check(status == -EBUSY && value == UNTOUCHED,
              "a query while an accept record is staged is EBUSY (status=%d)", status);
        status = query(listener, OL_NET_TCP_LISTENER_IPV6_ONLY, &value);
        check(status == -EBUSY, "arbitration precedes the family check (status=%d)", status);

        if (accept_req != NULL) {
            check(ol_net_submit(engine, accept_req) == 0, "submitted the accept");
            dialed = dial_loopback(OL_NET_FAMILY_INET, port, loopback);
            check(dialed >= 0, "a real loopback peer connected to the listener");
            record = take_record(engine, wake_fd);
            check(record != NULL, "the accept produced a completion");
            if (record != NULL) {
                check(record == accept_req, "the completion belongs to the accept");
                check(ol_net_result_status(record) == 0, "the accept succeeded (status=%d)",
                      ol_net_result_status(record));
                accepted = ol_net_take_fd(record);
                check(accepted >= 0, "the accepted descriptor transferred (fd=%d)", accepted);
                check(ol_net_take_fd(record) == -ENOENT,
                      "the accepted descriptor transfers exactly once");
                status = query(listener, OL_NET_TCP_LISTENER_REUSE_ADDRESS, &value);
                check(status == -EBUSY,
                      "a completed but unacknowledged accept still arbitrates the query (status=%d)",
                      status);
                check(ol_net_ack(engine, record) == 0, "the accept record was acknowledged");
                check(ol_net_free(record) == 0, "the accept record was freed");
                /* The reference the record held is gone: the same endpoint is
                 * queryable again, with the kernel's unchanged value. */
                status = query(listener, OL_NET_TCP_LISTENER_REUSE_ADDRESS, &value);
                check(status == 0 && value == 1,
                      "after the real fd transfer the same endpoint queries again (status=%d value=%d)",
                      status, value);
            }
            if (accepted >= 0 && dialed >= 0) {
                char byte = 0;
                struct pollfd pfd = {.fd = accepted, .events = POLLIN};
                const int64_t deadline = now_ms() + PROBE_WAIT_MS;
                int ready = 0;

                check(write(dialed, "L", 1) == 1, "the dialed end wrote one byte");
                while (!ready && now_ms() < deadline) {
                    ready = poll(&pfd, 1, (int)(deadline - now_ms())) > 0;
                }
                check(ready == 1 && read(accepted, &byte, 1) == 1 && byte == 'L',
                      "the accepted descriptor delivered the real byte");
            }
            if (accepted >= 0) {
                close(accepted);
            }
            if (dialed >= 0) {
                close(dialed);
            }
        }
    }

    retire(listener);

    /* 8. A listener with the opposite policy reports its own values, and a
     *    defaulted buffer is still a real kernel number. */
    config.reuse_address = 0;
    config.reuse_port = 0;
    config.receive_bytes = 0;
    config.send_bytes = 0;
    {
        void *plain = configured_listener(engine, loopback, OL_NET_FAMILY_INET, &config);

        if (plain != NULL) {
            status = query(plain, OL_NET_TCP_LISTENER_REUSE_ADDRESS, &value);
            check(status == 0 && value == 0,
                  "ReuseAddress reports the disabled kernel value (status=%d value=%d)", status,
                  value);
            status = query(plain, OL_NET_TCP_LISTENER_REUSE_PORT, &value);
            check(status == 0 && value == 0,
                  "ReusePort reports the disabled kernel value (status=%d value=%d)", status, value);
            status = query(plain, OL_NET_TCP_LISTENER_RECEIVE_BUFFER, &value);
            check(status == 0 && value > 0,
                  "a default receive buffer is still reported as a real kernel value (value=%d)",
                  value);
            retire(plain);
        }
    }
}

static void listener_ipv6_only(void *engine)
{
    struct ol_net_listener_config only = {
        .backlog = 8, .reuse_address = 1, .reuse_port = 0, .ipv6_only = 1
    };
    struct ol_net_listener_config dual = {
        .backlog = 8, .reuse_address = 1, .reuse_port = 0, .ipv6_only = 0
    };
    uint8_t loopback[16];
    uint8_t wildcard[16];
    int32_t value = 0;
    int32_t status = 0;

    octets_v6(loopback, "::1");
    octets_v6(wildcard, "::");

    /* An address-specific IPv6 binding reports the kernel's own value. Linux
     * turns a requested dual-stack binding of a concrete address into a
     * v6-only socket, and the query must report that policy, not the request. */
    {
        const int probed = raw_v6_only_after_bind("::1", 0);

        check(probed >= 0, "the kernel reported IPv6-only policy for ::1 (value=%d)", probed);
        {
            void *strict = configured_listener(engine, loopback, OL_NET_FAMILY_INET6, &only);

            if (strict != NULL) {
                status = query(strict, OL_NET_TCP_LISTENER_IPV6_ONLY, &value);
                check(status == 0 && value == 1,
                      "an IPv6-only ::1 listener reports the kernel's enabled value (status=%d value=%d)",
                      status, value);
                status = query(strict, OL_NET_TCP_LISTENER_REUSE_ADDRESS, &value);
                check(status == 0 && value == 1,
                      "the same IPv6 listener reports its reuse policy (status=%d value=%d)", status,
                      value);
                retire(strict);
            }
        }
        {
            void *requested_dual = configured_listener(engine, loopback, OL_NET_FAMILY_INET6, &dual);

            if (requested_dual != NULL) {
                status = query(requested_dual, OL_NET_TCP_LISTENER_IPV6_ONLY, &value);
                check(status == 0 && value == probed,
                      "a ::1 listener queried as dual-stack reports the kernel's own policy %d (status=%d value=%d)",
                      probed, status, value);
                retire(requested_dual);
            }
        }
    }

    /* The wildcard address keeps a requested dual-stack binding dual-stack, so
     * a real 0 is observable rather than an invariant asserted on faith. */
    {
        const int probed = raw_v6_only_after_bind("::", 0);

        check(probed == 0, "the kernel keeps a wildcard dual-stack binding at 0 (value=%d)", probed);
        {
            void *shared = configured_listener(engine, wildcard, OL_NET_FAMILY_INET6, &dual);

            if (shared != NULL) {
                status = query(shared, OL_NET_TCP_LISTENER_IPV6_ONLY, &value);
                check(status == 0 && value == 0,
                      "a wildcard dual-stack listener reports the kernel's disabled value (status=%d value=%d)",
                      status, value);
                retire(shared);
            }
        }
    }
    {
        void *strict_wild = configured_listener(engine, wildcard, OL_NET_FAMILY_INET6, &only);

        if (strict_wild != NULL) {
            status = query(strict_wild, OL_NET_TCP_LISTENER_IPV6_ONLY, &value);
            check(status == 0 && value == 1,
                  "a wildcard IPv6-only listener reports the kernel's enabled value (status=%d value=%d)",
                  status, value);
            retire(strict_wild);
        }
    }
}

static void non_listener_lanes(void *engine)
{
    uint8_t loopback[4];
    int32_t value = 0;
    int32_t error = 0;

    octets_v4(loopback, "127.0.0.1");

    /* A UDP endpoint is an Internet socket but never a TCP listener. */
    {
        const int32_t address[] = {OL_NET_FAMILY_INET, 0, 0};
        const struct ol_net_udp_bind_config bind_config = {
            .reuse_address = 1, .reuse_port = 0, .ipv6_only = -1
        };
        void *udp = ol_net_udp(engine, loopback, address, &bind_config, &error);

        check(udp != NULL, "bound a real UDP endpoint for the lane refusal (error=%d)", error);
        if (udp != NULL) {
            int refused = 1;

            for (int32_t tag = OL_NET_TCP_LISTENER_REUSE_ADDRESS;
                 tag <= OL_NET_TCP_LISTENER_IPV6_ONLY; tag++) {
                refused = refused && query(udp, tag, &value) == -EAFNOSUPPORT &&
                          value == UNTOUCHED;
            }
            check(refused, "a UDP endpoint refuses every listener tag as EAFNOSUPPORT");
            retire(udp);
        }
    }

    /* A Unix datagram endpoint shares the datagram arbitration, not TCP. */
    {
        static const uint8_t name[] = {'o', 'r', 'o', 's', 0, 'l', 'i', 's', 't', 'o', 'p', 't'};
        const int32_t length = (int32_t)(sizeof(name) - 1);
        void *unix_dgram = ol_net_unix_datagram(engine, OL_NET_UNIX_ABSTRACT, name, length, &error);
        int32_t status = 0;

        check(unix_dgram != NULL, "bound a real Unix datagram endpoint (error=%d)", error);
        if (unix_dgram != NULL) {
            status = query(unix_dgram, OL_NET_TCP_LISTENER_REUSE_ADDRESS, &value);
            check(status == -EAFNOSUPPORT && value == UNTOUCHED,
                  "a Unix datagram endpoint is EAFNOSUPPORT, not a TCP listener (status=%d)",
                  status);
            retire(unix_dgram);
        }
    }

    /* A Unix stream listener accepts, but on the wrong address family. */
    {
        static const uint8_t name[] = {'o', 'r', 'o', 's', 0, 'u', 's', 't', 'r', 'e', 'a', 'm'};
        const int32_t length = (int32_t)(sizeof(name) - 1);
        void *unix_stream = ol_net_unix_listener(engine, OL_NET_UNIX_ABSTRACT, name, length, 4, &error);

        check(unix_stream != NULL, "bound a real Unix stream listener (error=%d)", error);
        if (unix_stream != NULL) {
            int refused = 1;

            for (int32_t tag = OL_NET_TCP_LISTENER_REUSE_ADDRESS;
                 tag <= OL_NET_TCP_LISTENER_IPV6_ONLY; tag++) {
                refused = refused && query(unix_stream, tag, &value) == -EAFNOSUPPORT &&
                          value == UNTOUCHED;
            }
            check(refused, "a Unix stream listener refuses every listener tag as EAFNOSUPPORT");
            retire(unix_stream);
        }
    }
}

static void close_and_reuse(void *engine)
{
    struct ol_net_listener_config config = {
        .backlog = 8, .reuse_address = 1, .reuse_port = 0, .ipv6_only = -1
    };
    uint8_t loopback[4];
    int32_t value = 0;
    int32_t status = 0;

    octets_v4(loopback, "127.0.0.1");

    /* 1. A closing listener is retired for this capability immediately, even
     *    while an accept record still references it. */
    {
        void *closing = configured_listener(engine, loopback, OL_NET_FAMILY_INET, &config);

        if (closing != NULL) {
            int32_t error = 0;
            void *accept_req = ol_net_prepare(engine, OL_NET_ACCEPT, closing, 0, 902, &error);

            check(accept_req != NULL, "staged an accept before closing (error=%d)", error);
            check(ol_net_endpoint_close(closing) == 0, "requested the listener close");
            status = query(closing, OL_NET_TCP_LISTENER_REUSE_ADDRESS, &value);
            check(status == -EBADF && value == UNTOUCHED,
                  "a closing listener is EBADF even while an accept record is staged (status=%d)",
                  status);
            if (accept_req != NULL) {
                check(ol_net_free(accept_req) == 0, "freed the unsubmitted accept record");
            }
            check(wait_until(endpoint_is_closed, closing) == 1,
                  "the closed listener's descriptor was really released");
            status = query(closing, OL_NET_TCP_LISTENER_REUSE_ADDRESS, &value);
            check(status == -EBADF, "a retired listener is EBADF (status=%d)", status);
            check(ol_net_endpoint_free(closing) == 0, "freed the retired listener handle");
        }
    }

    /* 2. A fresh handle with a different policy reports its own values; a
     *    recycled descriptor number can never resurrect the old answer. */
    config.reuse_address = 0;
    {
        void *fresh = configured_listener(engine, loopback, OL_NET_FAMILY_INET, &config);

        if (fresh != NULL) {
            status = query(fresh, OL_NET_TCP_LISTENER_REUSE_ADDRESS, &value);
            check(status == 0 && value == 0,
                  "a newly published listener reports its own disabled policy (status=%d value=%d)",
                  status, value);
            retire(fresh);
        }
    }

    /* 3. An engine fence retires the capability before the descriptor closes. */
    {
        void *fenced = configured_listener(engine, loopback, OL_NET_FAMILY_INET, &config);

        if (fenced != NULL) {
            ol_net_stop(engine);
            status = query(fenced, OL_NET_TCP_LISTENER_REUSE_ADDRESS, &value);
            check(status == -EBADF && value == UNTOUCHED,
                  "a stopping engine refuses the query as EBADF and writes nothing (status=%d)",
                  status);
            retire(fenced);
        }
    }
}

int main(void)
{
    int32_t error = 0;
    void *engine;
    int wake_fd;

    setvbuf(stdout, NULL, _IOLBF, 0);

    engine = ol_net_new(8, 64 * 1024, &error);
    check(engine != NULL, "network engine created (error=%d)", error);
    if (engine == NULL) {
        printf("TCP LISTENER OPTIONS PROBE FAIL checks=%d failures=%d\n", checks, failures);
        return 2;
    }
    wake_fd = ol_net_take_wake_fd(engine);
    check(wake_fd >= 0, "completion read end adopted (fd=%d)", wake_fd);

    listener_policy_and_buffers(engine, wake_fd);

    /* The IPv6 lane is attempted only after the kernel itself accepts a bind
     * on ::1; when it does not, the exact limit is printed and nothing passes
     * on the library's behalf. */
    if (raw_can_bind_v6()) {
        listener_ipv6_only(engine);
    } else {
        printf("LIMIT ipv6: this kernel cannot bind ::1; IPv6-only queries were not exercised\n");
    }

    non_listener_lanes(engine);
    close_and_reuse(engine);
    teardown(engine, wake_fd);

    printf("%s checks=%d failures=%d\n",
           failures == 0 ? "TCP LISTENER OPTIONS PROBE PASS" : "TCP LISTENER OPTIONS PROBE FAIL",
           checks, failures);
    return failures == 0 ? 0 : 1;
}
