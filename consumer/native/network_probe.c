/*
 * Network lane probe: the public ol_network ABI against real kernel endpoints.
 *
 * Every operation below is the ABI the managed adapter will use, in the same
 * order: create an engine, adopt the completion read end, open a listener or a
 * datagram endpoint, stage a request against copied address octets, submit it,
 * wait for the real completion signal, take the record, read the result, take
 * any produced descriptor, ack, then free.
 *
 * Rules this file keeps:
 *   - Loopback only. Every connection is this process talking to itself. No
 *     external host and no name resolution.
 *   - No sleep used as a race oracle. Every wait is a bounded poll of the
 *     adopted completion channel or of a state that must become true, with a
 *     hard deadline; "nothing completed yet" is only asserted after both the
 *     channel and the queue were observed empty.
 *   - A record is identified by its own native pointer, never by arrival order,
 *     so a pair of concurrent completions cannot be silently swapped.
 *   - IPv6 is attempted only after the kernel is asked whether ::1 can be
 *     bound, and the exact limit is printed when it cannot. Nothing is
 *     swallowed.
 */
#define _GNU_SOURCE

#include "ol_network.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

/* Bound on every wait. Not a race oracle: it only turns a hang into a FAIL. */
#define PROBE_WAIT_MS 5000

static int checks;
static int failures;

/* Only this standalone qualification binary wraps these calls. */
static _Thread_local size_t refuse_payload;
static _Atomic int command_calls_left;
static _Atomic int command_read;
static _Atomic int interrupt_final_call;
static _Atomic int final_call_interrupted;
static _Thread_local int deny_setfl;
/* Borrow the socket only during the synchronous listener setup on this thread. */
static _Thread_local int *listener_socket;

enum connect_probe_path { DIRECT_ERROR, SOCKET_ERROR, SO_ERROR_QUERY_ERROR, PEER_QUERY_ERROR, SOCKET_CREATE_ERROR };
static _Atomic(void *) connect_probe_request;
static enum connect_probe_path connect_probe_path;
static int connect_probe_errno;
static int connect_probe_stop;
static int connect_probe_fd;
static int connect_probe_queries;

int __real_socket(int family, int type, int protocol);
int __wrap_socket(int family, int type, int protocol)
{
    if (family == AF_INET && (type & ~(SOCK_CLOEXEC | SOCK_NONBLOCK)) == SOCK_STREAM && atomic_load(&connect_probe_request) &&
        connect_probe_path == SOCKET_CREATE_ERROR) {
        errno = connect_probe_errno;
        return -1;
    }
    int fd = __real_socket(family, type, protocol);
    if (listener_socket && family == AF_INET && (type & ~(SOCK_CLOEXEC | SOCK_NONBLOCK)) == SOCK_STREAM) {
        *listener_socket = fd;
    }
    return fd;
}

int __real_connect(int fd, const struct sockaddr *addr, socklen_t length);
int __wrap_connect(int fd, const struct sockaddr *addr, socklen_t length)
{
    void *request = atomic_load(&connect_probe_request);
    if (request == NULL) { return __real_connect(fd, addr, length); }
    connect_probe_fd = fd;
    if (connect_probe_path == PEER_QUERY_ERROR) { return 0; }
    if (connect_probe_path != DIRECT_ERROR) { errno = EINPROGRESS; return -1; }
    if (connect_probe_stop != 0 && ol_net_request_stop(request, connect_probe_stop) != 1) { abort(); }
    errno = connect_probe_errno;
    return -1;
}

int __real_getpeername(int fd, struct sockaddr *addr, socklen_t *length);
int __wrap_getpeername(int fd, struct sockaddr *addr, socklen_t *length)
{
    if (atomic_load(&connect_probe_request) && fd == connect_probe_fd && connect_probe_path == PEER_QUERY_ERROR) {
        errno = connect_probe_errno;
        return -1;
    }
    return __real_getpeername(fd, addr, length);
}

int __real_getsockopt(int fd, int level, int name, void *value, socklen_t *size);
int __wrap_getsockopt(int fd, int level, int name, void *value, socklen_t *size)
{
    void *request = atomic_load(&connect_probe_request);
    if (request == NULL || fd != connect_probe_fd || level != SOL_SOCKET || name != SO_ERROR) {
        return __real_getsockopt(fd, level, name, value, size);
    }
    connect_probe_queries++;
    if (connect_probe_path == SO_ERROR_QUERY_ERROR) { errno = connect_probe_errno; return -1; }
    if (*size != sizeof(int)) { abort(); }
    if (connect_probe_queries == 1) {
        *(int *)value = EINPROGRESS;
    } else {
        if (ol_net_result_connect_error(request) != OL_NET_CONNECT_UNCLASSIFIED) { abort(); }
        if (connect_probe_stop != 0 && ol_net_request_stop(request, connect_probe_stop) != 1) { abort(); }
        *(int *)value = connect_probe_errno;
    }
    errno = ECONNREFUSED; /* A successful query need not clear stale errno. */
    return 0;
}

/* The standalone probe and its network archive use only flag queries,
 * integer flag setters, and F_DUPFD_CLOEXEC. The getters take no operand. */
int __real_fcntl(int fd, int op, ...);
int __wrap_fcntl(int fd, int op, ...)
{
    if (op == F_GETFL || op == F_GETFD) { return __real_fcntl(fd, op); }
    if (op == F_SETFL && deny_setfl) { errno = EPERM; return -1; }
    va_list ap;
    va_start(ap, op);
    int value = va_arg(ap, int);
    va_end(ap);
    return __real_fcntl(fd, op, value);
}

void *__real_malloc(size_t size);
void *__wrap_malloc(size_t size)
{
    if (refuse_payload != 0 && size == refuse_payload) {
        refuse_payload = 0;
        errno = ENOMEM;
        return NULL;
    }
    return __real_malloc(size);
}

ssize_t __real_recv(int fd, void *buf, size_t size, int flags);
ssize_t __wrap_recv(int fd, void *buf, size_t size, int flags)
{
    if (size == 32 && flags == MSG_DONTWAIT && atomic_load(&command_calls_left) > 0) {
        if (atomic_fetch_sub(&command_calls_left, 1) > 1) {
            errno = EINTR;
            return -1;
        }
        if (atomic_exchange(&interrupt_final_call, 0)) {
            atomic_store(&final_call_interrupted, 1);
            errno = EINTR;
            return -1;
        }
        /* The final read consumes a real control byte. Successful POSIX calls
         * need not clear a previous error; make that permitted state explicit. */
        ssize_t got = __real_recv(fd, buf, size, flags);
        if (got > 0) {
            atomic_store(&command_read, 1);
            errno = EINTR;
        }
        return got;
    }
    return __real_recv(fd, buf, size, flags);
}

static int saw_command_read(void *unused)
{
    (void)unused;
    return atomic_load(&command_read);
}

static int saw_final_interruption(void *unused)
{
    (void)unused;
    return atomic_load(&final_call_interrupted);
}

static void check(int ok, const char *fmt, ...)
{
    va_list ap;

    checks++;
    if (!ok) {
        failures++;
    }
    flockfile(stdout);
    fputs(ok ? "ok   " : "FAIL ", stdout);
    va_start(ap, fmt);
    vprintf(fmt, ap);
    va_end(ap);
    fputc('\n', stdout);
    funlockfile(stdout);
}

static int64_t now_ms(void)
{
    struct timespec ts;

    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

/* Bounded wait for the engine to publish something on the completion channel. */
static int wait_signal(int wake_fd, int timeout_ms)
{
    struct pollfd pfd = {.fd = wake_fd, .events = POLLIN};
    const int64_t deadline = now_ms() + timeout_ms;

    for (;;) {
        const int64_t left = deadline - now_ms();
        int polled;

        if (left <= 0) {
            return 0;
        }
        polled = poll(&pfd, 1, (int)left);
        if (polled > 0) {
            if (pfd.revents & POLLIN) {
                return 1;
            }
            return (pfd.revents & (POLLERR | POLLHUP)) ? -1 : 0;
        }
        if (polled < 0 && errno != EINTR) {
            return -1;
        }
    }
}

/* The hint byte is not the record; draining it only clears the readiness bit. */
static void drain_signal(int wake_fd)
{
    char buf[64];
    ssize_t n;

    do {
        n = read(wake_fd, buf, sizeof(buf));
    } while (n > 0 || (n < 0 && errno == EINTR));
}

/*
 * Waits for one completion. The queue is consulted first and again after every
 * signal, so a merged or duplicated hint can never hide a record.
 */
static void *take_record(void *engine, int wake_fd)
{
    const int64_t deadline = now_ms() + PROBE_WAIT_MS;

    for (;;) {
        void *record = ol_net_take(engine);

        if (record != NULL) {
            drain_signal(wake_fd);
            return record;
        }
        {
            const int64_t left = deadline - now_ms();

            if (left <= 0) {
                return NULL;
            }
            if (wait_signal(wake_fd, (int)left) != 1) {
                return ol_net_take(engine);
            }
        }
    }
}

/*
 * Asserts that no record appears inside the window. This is the honest form of
 * "it did not complete": both the channel and the queue are empty and stay so.
 */
static int no_record(void *engine, int wake_fd, int window_ms)
{
    if (wait_signal(wake_fd, window_ms) == 1) {
        drain_signal(wake_fd);
    }
    return ol_net_take(engine) == NULL;
}

/* Bounded wait for a state predicate that must become true. */
typedef int (*probe_predicate)(void *);

static int wait_until(probe_predicate fn, void *arg)
{
    const int64_t deadline = now_ms() + PROBE_WAIT_MS;

    while (now_ms() < deadline) {
        if (fn(arg)) {
            return 1;
        }
        /* Yield the CPU without pretending this proves ordering. */
        (void)poll(NULL, 0, 1);
    }
    return fn(arg);
}

typedef struct {
    uint8_t octets[16];
    int32_t count;
    int32_t family;
    int32_t port;
    int32_t scope_id;
} probe_addr;

static probe_addr read_addr(void *handle, int32_t which)
{
    probe_addr a;

    memset(&a, 0, sizeof(a));
    a.count = ol_net_address(handle, which, a.octets, (int32_t)sizeof(a.octets), &a.family, &a.port,
                             &a.scope_id);
    if (a.count <= 0) {
        a.count = 0;
    }
    return a;
}

static void octets_v4(uint8_t out[4], const char *text)
{
    if (inet_pton(AF_INET, text, out) != 1) {
        memset(out, 0, 4);
    }
}

/*
 * Stages one request on the happy path and asserts the reported status is 0.
 * The managed side must read this out-parameter: errno is not the contract.
 */
static void *stage(void *engine, int32_t op, void *endpoint, int64_t size, int64_t key)
{
    int32_t error = -1;
    void *req = ol_net_prepare(engine, op, endpoint, size, key, &error);

    if (req == NULL || error != 0) {
        check(0, "staging op=%d size=%lld unexpectedly refused (error=%d)", op, (long long)size,
              error);
        if (req != NULL) {
            (void)ol_net_free(req);
        }
        return NULL;
    }
    return req;
}

/*
 * Stages one request that must be refused and asserts the exact code, so a
 * capacity refusal can never be confused with an invalid argument or an
 * allocation failure.
 */
static void *stage_refused(void *engine, int32_t op, void *endpoint, int64_t size, int64_t key,
                           int32_t want_error, const char *what)
{
    int32_t error = 0;
    void *req = ol_net_prepare(engine, op, endpoint, size, key, &error);

    check(req == NULL && error == want_error, "%s (handle=%s error=%d)", what,
          req == NULL ? "NULL" : "non-NULL", error);
    if (req != NULL) {
        (void)ol_net_free(req);
    }
    return NULL;
}

static int exit_joined(void *control);
static int destroyable(void *engine);

/*
 * The single teardown path every case uses: fence admission, drain and reclaim
 * every outstanding record, release the adopted completion end, wait for the
 * real join, acknowledge it, prove destroyable, then destroy. No case may leave
 * a reactor thread running at process exit, so a leaked request, endpoint or
 * record shows up as a FAIL here instead of a silent orphan.
 */
static void teardown(void *engine, int wake_fd)
{
    void *control;
    int drained = 0;

    control = ol_net_request_shutdown(engine);
    check(control != NULL, "teardown: independent join control was handed out");
    {
        /* Nothing more can arrive after join. A quiet hint channel by itself
         * does not prove that the producer or any submitted request retired. */
        const int64_t deadline = now_ms() + PROBE_WAIT_MS;

        while (ol_net_exit_outcome(control) == 0 && now_ms() < deadline) {
            void *record = ol_net_take(engine);

            if (record != NULL) {
                check(ol_net_result_status(record) != OL_NET_NOT_DECIDED,
                      "teardown: every drained record is decided");
                check(ol_net_ack(engine, record) == 0, "teardown: a drained record was acknowledged");
                check(ol_net_free(record) == 0, "teardown: the drained handle was freed");
                drained++;
                continue;
            }
            if (wait_signal(wake_fd, 10) == 1) { drain_signal(wake_fd); }
        }
    }
    if (wake_fd >= 0) {
        check(close(wake_fd) == 0, "teardown: the adopted completion end was released");
    }
    check(wait_until(exit_joined, control) == 1, "teardown: the reactor thread really joined (outcome=%d)",
          control != NULL ? ol_net_exit_outcome(control) : 0);
    check(ol_net_ack_exit(engine) == 0, "teardown: the join confirmation was acknowledged");
    check(wait_until(destroyable, engine) == 1,
          "teardown: destroyable only after every handle and record was reclaimed");
    check(ol_net_destroy(engine) == 0, "teardown: the engine was destroyed");
    if (drained > 0) {
        printf("note teardown drained %d outstanding record(s)\n", drained);
    }
}

/* Closes and frees one endpoint in the only order the ABI allows. */
static void retire_endpoint(void *endpoint)
{
    (void)ol_net_endpoint_close(endpoint);
    (void)ol_net_endpoint_free(endpoint);
}

/* ------------------------------------------------------------------------- */
/* TCP: real accept and connect, descriptor identity, listener closure        */
/* ------------------------------------------------------------------------- */

static int int_option(int fd, int level, int name)
{
    int value = -1;
    socklen_t size = sizeof(value);
    if (getsockopt(fd, level, name, &value, &size) != 0 || size != sizeof(value)) {
        return -1;
    }
    return value;
}

static void verify_tcp_configuration(int dialed, int accepted)
{
    int reference = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
    const int receive_bytes = 4096;
    const int send_bytes = 8192;
    check(reference >= 0, "tcp options: kernel reference socket");
    if (reference < 0) {
        return;
    }
    check(int_option(dialed, IPPROTO_TCP, TCP_NODELAY) == 1 &&
          int_option(dialed, SOL_SOCKET, SO_KEEPALIVE) == 1 &&
          int_option(dialed, IPPROTO_TCP, TCP_KEEPIDLE) == 45 &&
          int_option(dialed, IPPROTO_TCP, TCP_KEEPINTVL) == 5 &&
          int_option(dialed, IPPROTO_TCP, TCP_KEEPCNT) == 5,
          "tcp options: enabled no-delay and real keepalive profile 45/5/5");
    check(int_option(accepted, IPPROTO_TCP, TCP_NODELAY) == 1 &&
          int_option(accepted, SOL_SOCKET, SO_KEEPALIVE) == 0,
          "tcp options: accepted socket has its separate no-delay and keepalive configuration");
    if (setsockopt(reference, SOL_SOCKET, SO_RCVBUF, &receive_bytes, sizeof(receive_bytes)) != 0 ||
        setsockopt(reference, SOL_SOCKET, SO_SNDBUF, &send_bytes, sizeof(send_bytes)) != 0) {
        check(0, "tcp options: failed to obtain independent kernel buffer values");
    } else {
        int receive = int_option(dialed, SOL_SOCKET, SO_RCVBUF);
        int send = int_option(dialed, SOL_SOCKET, SO_SNDBUF);
        check(receive > 0 && send > 0 && receive == int_option(reference, SOL_SOCKET, SO_RCVBUF) &&
              send == int_option(reference, SOL_SOCKET, SO_SNDBUF),
              "tcp options: effective buffers match independent setsockopt (%d/%d)", receive, send);
    }
    close(reference);
}

static int nonblocking_cloexec(int fd)
{
    int status = fcntl(fd, F_GETFL);
    int descriptor = fcntl(fd, F_GETFD);
    return status >= 0 && descriptor >= 0 && (status & O_NONBLOCK) && (descriptor & FD_CLOEXEC);
}

static void tcp_pair(void)
{
    int32_t error = 0;
    uint8_t addr[4];
    void *engine;
    void *listener;
    void *accept_req;
    void *connect_req;
    void *record;
    probe_addr local;
    int wake_fd;
    int accepted_fd = -1;
    int connected_fd = -1;
    int listen_port;

    deny_setfl = 1;
    engine = ol_net_new(8, 64 * 1024, &error);
    deny_setfl = 0;
    check(engine != NULL, "tcp: engine created (error=%d)", error);
    if (engine == NULL) {
        return;
    }
    wake_fd = ol_net_take_wake_fd(engine);
    check(wake_fd >= 0, "tcp: completion read end adopted (fd=%d)", wake_fd);
    const int fl = fcntl(wake_fd, F_GETFL), fdfl = fcntl(wake_fd, F_GETFD);
    check(fl >= 0 && (fl & O_NONBLOCK) && fdfl >= 0 && (fdfl & FD_CLOEXEC),
          "tcp: control channel is atomically nonblocking and close-on-exec without flag setters");
    check(ol_net_take_wake_fd(engine) == -EBADF, "tcp: the read end transfers exactly once");

    octets_v4(addr, "127.0.0.1");
    int32_t bind_address[] = {OL_NET_FAMILY_INET, 0, 0};
    struct ol_net_listener_config setup = {
        .backlog = 8, .reuse_address = 1, .reuse_port = 1, .ipv6_only = 1,
        .accepted_no_delay = 1, .accepted_keep_alive = -1
    };
    check(ol_net_listener_configured(engine, addr, bind_address, &setup, &error) == NULL && error == -EOPNOTSUPP,
          "tcp options: IPv6-only is unsupported on IPv4 before creating the listener");
    setup.ipv6_only = -1;
    int observed_listener = -1;
    listener_socket = &observed_listener;
    listener = ol_net_listener_configured(engine, addr, bind_address, &setup, &error);
    listener_socket = NULL;
    check(listener != NULL, "tcp: listener bound to 127.0.0.1:0 (error=%d)", error);
    if (listener == NULL) {
        teardown(engine, wake_fd);
        return;
    }
    local = read_addr(listener, OL_NET_ADDR_LOCAL);
    listen_port = local.port;
    check(local.count == 4 && local.family == OL_NET_FAMILY_INET && listen_port > 0,
          "tcp: listener reports the kernel port (octets=%d port=%d)", local.count, listen_port);
    check(ol_net_endpoint_closed(listener) == 0, "tcp: listener starts open");
    check(observed_listener >= 0 && int_option(observed_listener, SOL_SOCKET, SO_ACCEPTCONN) == 1 &&
          nonblocking_cloexec(observed_listener), "tcp: listening descriptor is nonblocking and close-on-exec");
    bind_address[1] = listen_port;
    void *same_port = ol_net_listener_configured(engine, addr, bind_address, &setup, &error);
    check(same_port != NULL && read_addr(same_port, OL_NET_ADDR_LOCAL).port == listen_port,
          "tcp options: a second real listener binds the same TCP port through SO_REUSEPORT");
    if (same_port != NULL) {
        int32_t reuse = 0;
        check(ol_net_tcp_listener_option(same_port, OL_NET_TCP_LISTENER_REUSE_PORT, &reuse) == 0 && reuse == 1,
              "tcp options: second listener reports SO_REUSEPORT enabled");
        retire_endpoint(same_port);
    }

    /* Accept is submitted before the peer exists: it must wait, not fail. */
    accept_req = stage(engine, OL_NET_ACCEPT, listener, 0, 101);
    check(accept_req != NULL, "tcp: accept staged against the listener");
    check(ol_net_submit(engine, accept_req) == 0, "tcp: accept submitted");
    check(no_record(engine, wake_fd, 60) == 1,
          "tcp: accept produced no record while no peer exists");

    connect_req = stage(engine, OL_NET_CONNECT, NULL, 0, 102);
    check(connect_req != NULL, "tcp: connect staged");
    check(ol_net_request_peer(connect_req, addr, OL_NET_FAMILY_INET, listen_port, 0) == 0,
          "tcp: connect target copied as 4 octets + port");
    check(ol_net_request_tcp_options(connect_req, 1, 1, 4096, 8192) == 0,
          "tcp options: stage values on the prepared outbound request");
    check(ol_net_request_tcp_options(connect_req, 0, 0, 4096, -1) == -EINVAL,
          "tcp options: reject invalid size before changing any staged value");
    check(ol_net_submit(engine, connect_req) == 0, "tcp: connect submitted");
    check(ol_net_request_tcp_options(connect_req, 0, 0, 0, 0) == -EBUSY,
          "tcp options: refuse updates once the socket is submitted");

    /* Identify each completion by its own request pointer, never by order. */
    for (int i = 0; i < 2; i++) {
        record = take_record(engine, wake_fd);
        check(record != NULL, "tcp: completion %d arrived", i + 1);
        if (record == NULL) {
            break;
        }
        check(record == accept_req || record == connect_req,
              "tcp: completion %d belongs to one of the two submitted requests", i + 1);
        check(ol_net_result_status(record) == 0, "tcp: %s succeeded (status=%d native=%d)",
              record == accept_req ? "accept" : "connect", ol_net_result_status(record),
              ol_net_result_native(record));
        if (ol_net_result_status(record) == 0) {
            const int fd = ol_net_take_fd(record);

            check(fd >= 0, "tcp: %s produced a descriptor (fd=%d)",
                  record == accept_req ? "accept" : "connect", fd);
            check(ol_net_take_fd(record) == -ENOENT,
                  "tcp: %s descriptor transfers exactly once",
                  record == accept_req ? "accept" : "connect");
            if (record == accept_req) {
                accepted_fd = fd;
            } else {
                connected_fd = fd;
            }
        }
        check(ol_net_ack(engine, record) == 0, "tcp: completion %d acknowledged", i + 1);
        ol_net_free(record);
    }
    check(connected_fd >= 0 && accepted_fd >= 0 && connected_fd != accepted_fd,
          "tcp: accept and connect gave distinct descriptors (dialer=%d accepted=%d)",
          connected_fd, accepted_fd);

    if (connected_fd >= 0 && accepted_fd >= 0) {
        verify_tcp_configuration(connected_fd, accepted_fd);
        char buf[4] = {0};
        struct pollfd pfd = {.fd = accepted_fd, .events = POLLIN};
        const int64_t deadline = now_ms() + PROBE_WAIT_MS;
        int ready = 0;

        check(nonblocking_cloexec(connected_fd), "tcp: dialed descriptor is nonblocking and close-on-exec");
        check(nonblocking_cloexec(accepted_fd), "tcp: accepted descriptor is nonblocking and close-on-exec");

        check(write(connected_fd, "hi", 2) == 2, "tcp: the dialed end wrote over the real connection");
        while (!ready && now_ms() < deadline) {
            ready = poll(&pfd, 1, (int)(deadline - now_ms())) > 0;
        }
        check(ready == 1, "tcp: the accepted end became readable");
        check(ready == 1 && read(accepted_fd, buf, 2) == 2 && memcmp(buf, "hi", 2) == 0,
              "tcp: the accepted descriptor delivered the real bytes");
    }

    /* Closing the listener must not disturb the connection it already gave up. */
    check(ol_net_endpoint_close(listener) == 0, "tcp: listener close accepted");
    check(ol_net_endpoint_closed(listener) == 1, "tcp: listener descriptor really closed");
    if (connected_fd >= 0 && accepted_fd >= 0) {
        char buf[1] = {0};
        struct pollfd pfd = {.fd = accepted_fd, .events = POLLIN};
        const int64_t deadline = now_ms() + PROBE_WAIT_MS;
        int ready = 0;

        check(write(connected_fd, "z", 1) == 1,
              "tcp: the transferred connection still writes after listener closure");
        while (!ready && now_ms() < deadline) {
            ready = poll(&pfd, 1, (int)(deadline - now_ms())) > 0;
        }
        check(ready == 1 && read(accepted_fd, buf, 1) == 1 && buf[0] == 'z',
              "tcp: the accepted connection still reads after listener closure");
    }
    check(ol_net_endpoint_free(listener) == 0, "tcp: the closed listener handle freed");

    if (connected_fd >= 0) {
        close(connected_fd);
    }
    if (accepted_fd >= 0) {
        close(accepted_fd);
    }
    teardown(engine, wake_fd);
}

/* ------------------------------------------------------------------------- */
/* TCP: an accept in flight when the listener closes settles as Closed       */
/* ------------------------------------------------------------------------- */

static void tcp_close_during_accept(void)
{
    int32_t error = 0;
    uint8_t addr[4];
    void *engine;
    void *listener;
    void *accept_req;
    void *record;
    int wake_fd;

    engine = ol_net_new(8, 64 * 1024, &error);
    check(engine != NULL, "close-accept: engine created (error=%d)", error);
    if (engine == NULL) {
        return;
    }
    wake_fd = ol_net_take_wake_fd(engine);
    octets_v4(addr, "127.0.0.1");
    listener = ol_net_listener(engine, addr, OL_NET_FAMILY_INET, 0, 0, 8, &error);
    check(listener != NULL && wake_fd >= 0, "close-accept: listener prepared (error=%d)", error);
    if (listener == NULL || wake_fd < 0) {
        return;
    }
    accept_req = stage(engine, OL_NET_ACCEPT, listener, 0, 201);
    check(accept_req != NULL && ol_net_submit(engine, accept_req) == 0,
          "close-accept: accept submitted against a live listener");
    check(no_record(engine, wake_fd, 60) == 1, "close-accept: nothing completed before the close");

    check(ol_net_endpoint_close(listener) == 0, "close-accept: listener closed with the accept in flight");
    record = take_record(engine, wake_fd);
    check(record == accept_req, "close-accept: the pending accept produced its own record");
    check(record != NULL && ol_net_result_status(record) == OL_NET_CLOSED,
          "close-accept: the class is Closed, not a descriptor error (status=%d)",
          record != NULL ? ol_net_result_status(record) : 0);
    check(record != NULL && ol_net_take_fd(record) == -ENOENT,
          "close-accept: no descriptor leaked out of the cancelled accept");
    if (record != NULL) {
        check(ol_net_ack(engine, record) == 0, "close-accept: record acknowledged");
        ol_net_free(record);
    }
    retire_endpoint(listener);
    teardown(engine, wake_fd);
}

/* ------------------------------------------------------------------------- */
/* UDP: real datagrams, MSG_TRUNC length, zero datagram, two never joined    */
/* ------------------------------------------------------------------------- */

/* Submits one send of `size` bytes and drains its record. */
static int udp_send(void *engine, void *sender, const uint8_t *addr, int port, const void *payload,
                    int64_t size, int64_t key, int wake_fd)
{
    void *req = stage(engine, OL_NET_SENDTO, sender, size, key);
    void *record;

    if (req == NULL) {
        return 0;
    }
    if (ol_net_request_peer(req, addr, OL_NET_FAMILY_INET, port, 0) != 0) {
        ol_net_free(req);
        return 0;
    }
    if (size > 0) {
        memcpy(ol_net_request_buffer(req), payload, (size_t)size);
    }
    if (ol_net_submit(engine, req) != 0) {
        ol_net_free(req);
        return 0;
    }
    record = take_record(engine, wake_fd);
    if (record == NULL) {
        return 0;
    }
    {
        const int ok = record == req && ol_net_result_status(record) == 0 &&
                       ol_net_result_count(record) == size;

        ol_net_ack(engine, record);
        ol_net_free(record);
        return ok;
    }
}

/* Submits one receive of `capacity` bytes and returns its record. */
static void *udp_receive(void *engine, void *receiver, int64_t capacity, int64_t key, int wake_fd)
{
    void *req = stage(engine, OL_NET_RECVFROM, receiver, capacity, key);

    if (req == NULL) {
        return NULL;
    }
    if (ol_net_submit(engine, req) != 0) {
        ol_net_free(req);
        return NULL;
    }
    return take_record(engine, wake_fd);
}

static void udp_datagrams(void)
{
    int32_t error = 0;
    uint8_t addr[4];
    void *engine;
    void *receiver;
    void *sender;
    void *record;
    probe_addr local;
    int wake_fd;
    int rport;

    engine = ol_net_new(8, 64 * 1024, &error);
    check(engine != NULL, "udp: engine created (error=%d)", error);
    if (engine == NULL) {
        return;
    }
    wake_fd = ol_net_take_wake_fd(engine);
    octets_v4(addr, "127.0.0.1");
    receiver = ol_net_datagram(engine, addr, OL_NET_FAMILY_INET, 0, 0, &error);
    sender = ol_net_datagram(engine, addr, OL_NET_FAMILY_INET, 0, 0, &error);
    check(receiver != NULL && sender != NULL && wake_fd >= 0, "udp: both sockets bound (error=%d)",
          error);
    if (receiver == NULL || sender == NULL || wake_fd < 0) {
        return;
    }
    local = read_addr(receiver, OL_NET_ADDR_LOCAL);
    rport = local.port;
    check(local.count == 4 && rport > 0, "udp: receiver reports a real bound port (port=%d)", rport);

    /* A refused payload must leave no handle, reference, slot or byte charge:
     * the ordinary traffic below still succeeds and teardown must ack/join. */
    refuse_payload = 6;
    stage_refused(engine, OL_NET_RECVFROM, receiver, 6, 300, -ENOMEM,
                  "udp: six-byte staging reports the original allocation refusal");
    check(refuse_payload == 0, "udp: the refusal reached the payload allocation");
    refuse_payload = 0;
    atomic_store(&command_calls_left, 16);

    /* Two datagrams, back to back, must never be joined into one receive. */
    check(udp_send(engine, sender, addr, rport, "abcdef", 6, 301, wake_fd),
          "udp: the first 6-byte datagram was sent");
    check(wait_until(saw_command_read, NULL), "udp: the final drain-budget call consumed a real hint");
    atomic_store(&interrupt_final_call, 1);
    atomic_store(&command_calls_left, 16);
    check(udp_send(engine, sender, addr, rport, "XYZ", 3, 302, wake_fd),
          "udp: the second 3-byte datagram was sent");
    check(wait_until(saw_final_interruption, NULL), "udp: the sixteenth control read returned EINTR");
    check(ol_net_take_fault(engine) == 0, "udp: a successful budget-limited drain did not fence the engine");

    record = udp_receive(engine, receiver, 64, 303, wake_fd);
    check(record != NULL && ol_net_result_status(record) == 0 &&
              ol_net_result_count(record) == 6 && ol_net_result_value(record) == 6,
          "udp: the first receive took only the first datagram (count=%lld value=%lld)",
          record != NULL ? (long long)ol_net_result_count(record) : -1LL,
          record != NULL ? (long long)ol_net_result_value(record) : -1LL);
    {
        const char *body = record != NULL ? (const char *)ol_net_request_buffer(record) : NULL;

        check(body != NULL && memcmp(body, "abcdef", 6) == 0,
              "udp: the first datagram body is exactly its own bytes");
        if (record != NULL) {
            const probe_addr source = read_addr(record, OL_NET_ADDR_PEER);
            const probe_addr sender_local = read_addr(sender, OL_NET_ADDR_LOCAL);

            check(source.count == 4 && source.port == sender_local.port,
                  "udp: the reported source is the sender's real port (source=%d sender=%d)",
                  source.port, sender_local.port);
            check(sender_local.port != rport, "udp: the two endpoints hold distinct ports");
        }
    }
    if (record != NULL) {
        ol_net_ack(engine, record);
        ol_net_free(record);
    }

    record = udp_receive(engine, receiver, 64, 304, wake_fd);
    {
        const char *body = record != NULL ? (const char *)ol_net_request_buffer(record) : NULL;

        check(record != NULL && ol_net_result_status(record) == 0 &&
                  ol_net_result_value(record) == 3 && body != NULL && memcmp(body, "XYZ", 3) == 0,
              "udp: the second receive took the second datagram, never a joined buffer (value=%lld)",
              record != NULL ? (long long)ol_net_result_value(record) : -1LL);
    }
    if (record != NULL) {
        ol_net_ack(engine, record);
        ol_net_free(record);
    }

    /* A datagram larger than the buffer: MSG_TRUNC keeps the true length. */
    {
        uint8_t big[64];
        int64_t count;
        int64_t value;

        memset(big, 0x5a, sizeof(big));
        check(udp_send(engine, sender, addr, rport, big, (int64_t)sizeof(big), 305, wake_fd),
              "udp: the whole 64-byte datagram was sent");
        record = udp_receive(engine, receiver, 8, 306, wake_fd);
        count = record != NULL ? ol_net_result_count(record) : -1;
        value = record != NULL ? ol_net_result_value(record) : -1;
        check(record != NULL && ol_net_result_status(record) == 0 && count == 8 &&
                  value == (int64_t)sizeof(big),
              "udp: MSG_TRUNC reported the copied prefix and the full length (count=%lld value=%lld)",
              (long long)count, (long long)value);
        check(count == 8 && count < value, "udp: truncation is visible as count < value");
        if (record != NULL) {
            const uint8_t *body = ol_net_request_buffer(record);

            check(body != NULL && body[0] == 0x5a,
                  "udp: the truncated prefix really holds the leading datagram bytes");
            ol_net_ack(engine, record);
            ol_net_free(record);
        }
    }

    /* A zero-byte datagram is a real datagram, not an empty queue and not EOF. */
    {
        int64_t count = -1;
        int64_t value = -1;

        check(udp_send(engine, sender, addr, rport, NULL, 0, 307, wake_fd),
              "udp: a zero-byte datagram was sent");
        record = udp_receive(engine, receiver, 32, 308, wake_fd);
        count = record != NULL ? ol_net_result_count(record) : -1;
        value = record != NULL ? ol_net_result_value(record) : -1;
        check(record != NULL && ol_net_result_status(record) == 0 && count == 0 && value == 0,
              "udp: a zero-byte datagram is a success with count 0 and length 0 (count=%lld value=%lld)",
              (long long)count, (long long)value);
        if (record != NULL) {
            ol_net_ack(engine, record);
            ol_net_free(record);
        }
    }

    /* A zero-capacity receive copies nothing yet still reports the true length. */
    {
        int64_t count = -1;
        int64_t value = -1;

        check(udp_send(engine, sender, addr, rport, "12345", 5, 309, wake_fd),
              "udp: a 5-byte datagram was sent for the zero-capacity case");
        record = udp_receive(engine, receiver, 0, 310, wake_fd);
        count = record != NULL ? ol_net_result_count(record) : -1;
        value = record != NULL ? ol_net_result_value(record) : -1;
        check(record != NULL && ol_net_result_status(record) == 0 && count == 0 && value == 5,
              "udp: a zero-capacity receive copies nothing but reports length 5 (count=%lld value=%lld)",
              (long long)count, (long long)value);
        if (record != NULL) {
            ol_net_ack(engine, record);
            ol_net_free(record);
        }
    }

    retire_endpoint(receiver);
    retire_endpoint(sender);
    teardown(engine, wake_fd);
}

/* ------------------------------------------------------------------------- */
/* Cancellation and timeout: no phantom consumed datagram                    */
/* ------------------------------------------------------------------------- */

/* A valid negative Busy class must not alias the undecided sentinel. */
static void udp_stop_class_round(void *engine, void *receiver, int wake_fd)
{
    const int32_t busy_stop = -4; /* IOErrorKind.Busy */
    void *req = stage(engine, OL_NET_RECVFROM, receiver, 16, 405);
    check(req != NULL && ol_net_result_status(req) == OL_NET_NOT_DECIDED,
          "busy stop: the prepared request is undecided");
    check(req != NULL && ol_net_request_stop(req, OL_NET_NOT_DECIDED) == -EINVAL,
          "busy stop: the sentinel cannot become a stop class");
    check(req != NULL && ol_net_request_stop(req, busy_stop) == 1 && ol_net_submit(engine, req) == 0,
          "busy stop: the valid class can be latched before submission");
    void *record = take_record(engine, wake_fd);
    check(record != NULL && record == req && ol_net_result_status(record) == busy_stop &&
              ol_net_result_status(record) != OL_NET_NOT_DECIDED &&
              ol_net_result_count(record) == 0 && ol_net_result_native(record) == 0,
          "busy stop: completion reports the winning class without inventing progress or errno");
    if (record != NULL) {
        check(ol_net_ack(engine, record) == 0 && ol_net_free(record) == 0,
              "busy stop: the original record is acknowledged and freed");
    }
}

static void udp_cancel_and_timeout(void)
{
    int32_t error = 0;
    uint8_t addr[4];
    void *engine;
    void *receiver;
    void *sender;
    void *req;
    void *record;
    probe_addr local;
    int wake_fd;
    int rport;

    engine = ol_net_new(8, 64 * 1024, &error);
    check(engine != NULL, "cancel: engine created (error=%d)", error);
    if (engine == NULL) {
        return;
    }
    wake_fd = ol_net_take_wake_fd(engine);
    octets_v4(addr, "127.0.0.1");
    receiver = ol_net_datagram(engine, addr, OL_NET_FAMILY_INET, 0, 0, &error);
    sender = ol_net_datagram(engine, addr, OL_NET_FAMILY_INET, 0, 0, &error);
    check(receiver != NULL && sender != NULL && wake_fd >= 0, "cancel: sockets prepared (error=%d)",
          error);
    if (receiver == NULL || sender == NULL || wake_fd < 0) {
        return;
    }
    local = read_addr(receiver, OL_NET_ADDR_LOCAL);
    rport = local.port;

    /* Cancel a receive with nothing queued: the class wins with zero bytes. */
    req = stage(engine, OL_NET_RECVFROM, receiver, 16, 401);
    check(req != NULL && ol_net_submit(engine, req) == 0, "cancel: a receive is in flight");
    check(no_record(engine, wake_fd, 60) == 1, "cancel: nothing completed before the stop");
    check(ol_net_request_stop(req, OL_NET_CANCELLED) == 1, "cancel: the stop latched");
    record = take_record(engine, wake_fd);
    check(record == req, "cancel: the original request produced the record");
    check(record != NULL && ol_net_result_status(record) == OL_NET_CANCELLED &&
              ol_net_result_count(record) == 0,
          "cancel: it settled as Cancelled(0), never a phantom byte (status=%d count=%lld)",
          record != NULL ? ol_net_result_status(record) : 0,
          record != NULL ? (long long)ol_net_result_count(record) : -1LL);
    if (record != NULL) {
        ol_net_ack(engine, record);
        ol_net_free(record);
    }

    /* Timeout uses the caller's own class and leaves the channel usable. */
    req = stage(engine, OL_NET_RECVFROM, receiver, 16, 402);
    check(req != NULL && ol_net_submit(engine, req) == 0, "timeout: a receive is in flight");
    check(ol_net_request_stop(req, OL_NET_TIMEOUT) == 1, "timeout: the stop latched");
    record = take_record(engine, wake_fd);
    check(record == req && ol_net_result_status(record) == OL_NET_TIMEOUT,
          "timeout: it settled with the caller's TimedOut class");
    if (record != NULL) {
        ol_net_ack(engine, record);
        ol_net_free(record);
    }

    udp_stop_class_round(engine, receiver, wake_fd);

    /* The cancelled generations did not consume a later datagram. */
    check(udp_send(engine, sender, addr, rport, "late", 4, 403, wake_fd),
          "cancel: a later datagram was sent");
    record = udp_receive(engine, receiver, 16, 404, wake_fd);
    check(record != NULL && ol_net_result_status(record) == 0 &&
              ol_net_result_count(record) == 4,
          "cancel: the fresh receive got the full 4 bytes, so nothing was eaten twice (count=%lld)",
          record != NULL ? (long long)ol_net_result_count(record) : -1LL);
    if (record != NULL) {
        const char *body = (const char *)ol_net_request_buffer(record);

        check(body != NULL && memcmp(body, "late", 4) == 0,
              "cancel: the datagram body is intact after the cancelled generations");
        ol_net_ack(engine, record);
        ol_net_free(record);
    }

    retire_endpoint(receiver);
    retire_endpoint(sender);
    teardown(engine, wake_fd);
}

/* ------------------------------------------------------------------------- */
/* Admission: cap refusal, invalid staging, payload budget                   */
/* ------------------------------------------------------------------------- */

static void admission_limits(void)
{
    int32_t error = 0;
    uint8_t addr[4];
    void *small;
    void *receiver;
    int small_wake;

    octets_v4(addr, "127.0.0.1");

    /* Capacity 1: the endpoint owns the slot, so staging must refuse. */
    small = ol_net_new(1, 64, &error);
    check(small != NULL, "cap: a one-slot engine was created (error=%d)", error);
    if (small == NULL) {
        return;
    }
    small_wake = ol_net_take_wake_fd(small);
    check(small_wake >= 0, "cap: the completion end was adopted (fd=%d)", small_wake);
    receiver = ol_net_datagram(small, addr, OL_NET_FAMILY_INET, 0, 0, &error);
    check(receiver != NULL, "cap: the only slot went to the endpoint (error=%d)", error);
    stage_refused(small, OL_NET_RECVFROM, receiver, 8, 501, -EBUSY,
                  "cap: staging past the request cap refused with EBUSY");
    stage_refused(small, OL_NET_RECVFROM, receiver, 65, 508, -E2BIG,
                  "cap: permanent oversize is E2BIG even with no free slot");

    /* Invalid staging is a different refusal from a full cap. */
    stage_refused(small, OL_NET_RECVFROM, NULL, 8, 502, -EINVAL,
                  "cap: a receive without an endpoint is invalid");
    stage_refused(small, OL_NET_CONNECT, receiver, 0, 503, -EINVAL,
                  "cap: a connect carrying an endpoint is invalid");
    stage_refused(small, OL_NET_ACCEPT, receiver, 4, 504, -EINVAL,
                  "cap: an accept carrying payload is invalid");
    stage_refused(small, OL_NET_CONNECT, NULL, 4, 505, -EINVAL,
                  "cap: a connect carrying payload is invalid");
    stage_refused(small, 99, NULL, 0, 506, -EINVAL, "cap: an unknown opcode is invalid");
    stage_refused(small, OL_NET_RECVFROM, receiver, 8, 507, -EBUSY,
                  "cap: the cap keeps reporting EBUSY, not a descriptor error");

    retire_endpoint(receiver);
    teardown(small, small_wake);

    /*
     * Payload budget. A request larger than the whole budget can never be
     * admitted by waiting, so it is a limit refusal (E2BIG); a request that
     * merely does not fit alongside live work is contention (EBUSY).
     */
    {
        void *tight = ol_net_new(4, 16, &error);
        void *ep;
        void *at_budget;
        void *second;
        int tight_wake;

        check(tight != NULL, "cap: a payload-bounded engine was created (error=%d)", error);
        if (tight == NULL) {
            return;
        }
        tight_wake = ol_net_take_wake_fd(tight);
        ep = ol_net_datagram(tight, addr, OL_NET_FAMILY_INET, 0, 0, &error);
        check(ep != NULL, "cap: the datagram endpoint bound (error=%d)", error);
        at_budget = stage(tight, OL_NET_RECVFROM, ep, 16, 601);
        check(at_budget != NULL, "cap: a request exactly at the payload budget staged");
        /* Larger than the entire budget: waiting can never admit it. */
        stage_refused(tight, OL_NET_RECVFROM, ep, 17, 602, -E2BIG,
                      "cap: a single request larger than the whole budget is E2BIG");
        if (at_budget != NULL) {
            /* Fits the budget but not the free part of it right now. */
            stage_refused(tight, OL_NET_RECVFROM, ep, 1, 603, -EBUSY,
                          "cap: a request that does not fit the free budget is contended");
            check(ol_net_free(at_budget) == 0, "cap: the staged request rolled back");
            /* The whole budget is free again, so the same size is admitted. */
            second = stage(tight, OL_NET_RECVFROM, ep, 16, 604);
            check(second != NULL, "cap: rolling back returned exactly its payload budget");
            check(second != NULL && ol_net_free(second) == 0,
                  "cap: the second staged request released its budget");
        }
        retire_endpoint(ep);
        teardown(tight, tight_wake);
    }

    /* An endpoint belongs to one engine and one opcode family. */
    {
        void *a = ol_net_new(4, 64, &error);
        void *b = ol_net_new(4, 64, &error);
        void *a_ep;
        void *b_ep;

        check(a != NULL && b != NULL, "cap: two engines were created for the ownership check");
        if (a != NULL && b != NULL) {
            const int a_fd = ol_net_take_wake_fd(a);
            const int b_fd = ol_net_take_wake_fd(b);

            a_ep = ol_net_datagram(a, addr, OL_NET_FAMILY_INET, 0, 0, &error);
            b_ep = ol_net_datagram(b, addr, OL_NET_FAMILY_INET, 0, 0, &error);
            check(a_ep != NULL && b_ep != NULL, "cap: both engines hold their own endpoint");
            /* Another engine's endpoint and the wrong opcode family refuse. */
            stage_refused(a, OL_NET_RECVFROM, b_ep, 8, 801, -EINVAL,
                          "cap: an endpoint of another engine is invalid");
            stage_refused(a, OL_NET_ACCEPT, a_ep, 0, 802, -EINVAL,
                          "cap: a datagram endpoint cannot accept");
            retire_endpoint(a_ep);
            retire_endpoint(b_ep);
            teardown(a, a_fd);
            teardown(b, b_fd);
        }
    }

    /* A rejected submission keeps ownership, so the caller can roll back. */
    {
        void *engine = ol_net_new(4, 64, &error);
        void *req;
        int wake_fd;

        check(engine != NULL, "cap: the submit-refusal engine was created (error=%d)", error);
        if (engine == NULL) {
            return;
        }
        wake_fd = ol_net_take_wake_fd(engine);
        req = stage(engine, OL_NET_CONNECT, NULL, 0, 701);
        check(req != NULL, "cap: a connect without a target staged");
        check(ol_net_submit(engine, req) == -EINVAL,
              "cap: submitting a connect without a peer is refused with EINVAL");
        check(ol_net_free(req) == 0, "cap: the unsubmitted request rolled back after refusal");
        teardown(engine, wake_fd);
    }
}

/* ------------------------------------------------------------------------- */
/* Ownership: misuse can never reach another request or descriptor           */
/* ------------------------------------------------------------------------- */

/*
 * A staged accept owns an endpoint reference even before submission.
 * A close request cannot release the descriptor until that reference retires.
 */
static void endpoint_free_owns_live_request(void)
{
    int32_t error = 0;
    uint8_t addr[4];
    void *engine;
    void *listener;
    void *staged;
    probe_addr local;
    int wake_fd;
    int listen_port;

    engine = ol_net_new(4, 64 * 1024, &error);
    check(engine != NULL, "ownership: engine created for the endpoint-free window (error=%d)",
          error);
    if (engine == NULL) {
        return;
    }
    wake_fd = ol_net_take_wake_fd(engine);
    octets_v4(addr, "127.0.0.1");
    listener = ol_net_listener(engine, addr, OL_NET_FAMILY_INET, 0, 0, 4, &error);
    check(listener != NULL && wake_fd >= 0, "ownership: listener prepared (error=%d)", error);
    if (listener == NULL || wake_fd < 0) {
        teardown(engine, wake_fd);
        return;
    }
    local = read_addr(listener, OL_NET_ADDR_LOCAL);
    listen_port = local.port;
    struct sockaddr_in original = {.sin_family = AF_INET, .sin_port = htons((uint16_t)listen_port)};
    memcpy(&original.sin_addr, addr, sizeof(original.sin_addr));
    const int witness = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
    check(witness >= 0 && local.count == 4 && listen_port > 0, "ownership: independent bind witness ready");
    /* A staged accept references the endpoint without a native descriptor. */
    staged = stage(engine, OL_NET_ACCEPT, listener, 0, 1101);
    check(staged != NULL, "ownership: accept staged against the listener");
    check(ol_net_endpoint_close(listener) == 0, "ownership: close accepted behind staged request");
    check(ol_net_endpoint_closed(listener) == 0,
          "ownership: a staged reference does not close the endpoint");
    check(ol_net_endpoint_free(listener) == -EBUSY,
          "ownership: a live staged reference keeps the endpoint unfreeable");
    check(bind(witness, (struct sockaddr *)&original, sizeof(original)) == -1 && errno == EADDRINUSE,
          "ownership: kernel still holds the original listening port before request rollback");
    check(read_addr(listener, OL_NET_ADDR_LOCAL).port == listen_port,
          "ownership: refusing the free left the endpoint's address untouched");
    if (staged != NULL) {
        check(ol_net_free(staged) == 0, "ownership: the staged accept rolled back");
    }
    /* The rollback released the only extra reference, so the free is legal now. */
    check(wait_until(ol_net_endpoint_closed, listener), "ownership: original listener closed after rollback");
    check(bind(witness, (struct sockaddr *)&original, sizeof(original)) == 0,
          "ownership: kernel released the original port before freeing the endpoint handle");
    if (witness >= 0) { (void)close(witness); }
    check(ol_net_endpoint_free(listener) == 0, "ownership: the endpoint freed after rollback");
    teardown(engine, wake_fd);
}

/*
 * Two engines, one UDP endpoint and one free request slot each. A foreign
 * request may not enter the receiver's queue or consume the sender's slot.
 * The original owner then receives the peer's exact datagram.
 */
static void cross_engine_requests_are_inert(void)
{
    int32_t error = 0;
    uint8_t addr[4];
    void *first;
    void *second;
    void *first_ep;
    void *second_ep;
    probe_addr local_first;
    probe_addr local_second;
    int first_wake;
    int second_wake;

    octets_v4(addr, "127.0.0.1");
    first = ol_net_new(2, 4096, &error);
    check(first != NULL, "foreign: the first engine was created (error=%d)", error);
    if (first == NULL) {
        return;
    }
    first_wake = ol_net_take_wake_fd(first);
    second = ol_net_new(2, 4096, &error);
    check(second != NULL, "foreign: the second engine was created (error=%d)", error);
    if (second == NULL) {
        teardown(first, first_wake);
        return;
    }
    second_wake = ol_net_take_wake_fd(second);
    if (first_wake < 0 || second_wake < 0) {
        teardown(first, first_wake);
        teardown(second, second_wake);
        return;
    }
    first_ep = ol_net_datagram(first, addr, OL_NET_FAMILY_INET, 0, 0, &error);
    second_ep = ol_net_datagram(second, addr, OL_NET_FAMILY_INET, 0, 0, &error);
    check(first_ep != NULL && second_ep != NULL,
          "foreign: each engine bound its own datagram endpoint (error=%d)", error);
    if (first_ep == NULL || second_ep == NULL) {
        retire_endpoint(first_ep);
        retire_endpoint(second_ep);
        teardown(first, first_wake);
        teardown(second, second_wake);
        return;
    }
    local_first = read_addr(first_ep, OL_NET_ADDR_LOCAL);
    local_second = read_addr(second_ep, OL_NET_ADDR_LOCAL);

    stage_refused(first, OL_NET_RECVFROM, second_ep, 8, 1201, -EINVAL,
                  "foreign: another engine's endpoint is refused as invalid");
    stage_refused(first, OL_NET_SENDTO, second_ep, 8, 1202, -EINVAL,
                  "foreign: another engine's endpoint is refused for a send too");
    stage_refused(first, OL_NET_ACCEPT, first_ep, 0, 1203, -EINVAL,
                  "foreign: a datagram endpoint is not an accept endpoint");
    check(read_addr(first_ep, OL_NET_ADDR_LOCAL).port == local_first.port &&
              read_addr(second_ep, OL_NET_ADDR_LOCAL).port == local_second.port,
          "foreign: neither endpoint's bound port moved");
    check(ol_net_endpoint_closed(first_ep) == 0 && ol_net_endpoint_closed(second_ep) == 0,
          "foreign: neither endpoint was closed by the refused calls");

    /* A real datagram still arrives on the handle both refusals touched. */
    {
        void *req = stage(first, OL_NET_RECVFROM, first_ep, 8, 1206);
        check(req != NULL && ol_net_submit(second, req) == -EINVAL,
              "foreign: submission to the wrong engine was refused");
        check(req != NULL && ol_net_submit(first, req) == 0,
              "foreign: the original remaining slot was still available");
        check(udp_send(second, second_ep, addr, local_first.port, "own", 3, 1207, second_wake),
              "foreign: the peer could still submit on its own engine");
        void *record = take_record(first, first_wake);
        if (record != NULL) {
            check(record == req && ol_net_result_status(record) == 0 && ol_net_result_count(record) == 3 &&
                      memcmp(ol_net_request_buffer(record), "own", 3) == 0 &&
                      read_addr(record, OL_NET_ADDR_PEER).port == local_second.port,
                  "foreign: owner received exactly the peer's three bytes and source");
            check(ol_net_ack(second, record) == -EINVAL && ol_net_ack(first, record) == 0,
                  "foreign: only the receiving engine can return the reservation");
            check(ol_net_free(record) == 0, "foreign: original owner released its record");
        } else {
            check(0, "foreign: missing original completion record");
        }
    }
    retire_endpoint(first_ep);
    retire_endpoint(second_ep);
    teardown(first, first_wake);
    teardown(second, second_wake);
}

/* ------------------------------------------------------------------------- */
/* Quiescence: a taken-but-unacked record is still outstanding                */
/* ------------------------------------------------------------------------- */

typedef struct {
    void *engine;
    int32_t want;
} stage_probe;

static int stage_reaches(void *arg)
{
    const stage_probe *probe = arg;

    return ol_net_exit_stage(probe->engine) >= probe->want;
}

/*
 * A record that was taken but not acknowledged still owns its handle and its
 * native reservation, so the engine is not quiescent. The join manager must
 * therefore not advance the terminal stages before that ack, even though both
 * the active queue and the ready queue are already empty. The old manager
 * waited only on the two queues, which let it publish "joined" while a live
 * handle was still in the caller's hands.
 */
static void quiescence_waits_for_ack(void)
{
    int32_t error = 0;
    uint8_t addr[4];
    void *engine;
    void *receiver;
    void *req;
    void *record;
    void *control;
    probe_addr local;
    int wake_fd;
    stage_probe probe;

    engine = ol_net_new(4, 1024, &error);
    check(engine != NULL, "quiesce: engine created (error=%d)", error);
    if (engine == NULL) {
        return;
    }
    wake_fd = ol_net_take_wake_fd(engine);
    octets_v4(addr, "127.0.0.1");
    receiver = ol_net_datagram(engine, addr, OL_NET_FAMILY_INET, 0, 0, &error);
    check(receiver != NULL && wake_fd >= 0, "quiesce: datagram endpoint bound (error=%d)", error);
    if (receiver == NULL || wake_fd < 0) {
        return;
    }
    local = read_addr(receiver, OL_NET_ADDR_LOCAL);
    check(udp_send(engine, receiver, addr, local.port, "q", 1, 1301, wake_fd),
          "quiesce: one datagram was queued");
    req = stage(engine, OL_NET_RECVFROM, receiver, 8, 1302);
    check(req != NULL && ol_net_submit(engine, req) == 0, "quiesce: the receive was submitted");
    record = take_record(engine, wake_fd);
    check(record == req && ol_net_result_status(record) == 0 && ol_net_result_count(record) == 1,
          "quiesce: the record was taken and is decided (count=%lld)",
          record != NULL ? (long long)ol_net_result_count(record) : -1LL);
    check(record != NULL && ol_net_exit_stage(engine) == OL_NET_EXIT_RUNNING,
          "quiesce: a live engine starts in the running stage");

    control = ol_net_request_shutdown(engine);
    check(control != NULL, "quiesce: shutdown control was handed out");
#ifdef OL_TEST_PROBES
    check(wait_until(ol_test_net_record_fence, engine) && ol_test_net_record_fence(engine) == 1,
          "quiesce: the manager evaluated empty queues and waited for the taken record");
#endif
    check(ol_net_exit_outcome(control) == 0,
          "quiesce: the manager does not join while a taken record is unacknowledged");
    probe.engine = engine;
    check(ol_net_exit_stage(engine) == OL_NET_EXIT_RUNNING,
          "quiesce: the quiescent stage is not published before the ack (stage=%d)",
          ol_net_exit_stage(engine));
    check(ol_net_ack_exit(engine) == -EBUSY,
          "quiesce: the join confirmation is refused while the record is unacked");
    check(record != NULL && ol_net_ack(engine, record) == 0,
          "quiesce: the outstanding record was acknowledged");
    /*
     * An acknowledged but unfreed handle still stores a pointer to this
     * engine, so the terminal confirmation must wait for the free as well.
     * Destroying here would leave the later free locking a retired mutex.
     */
    check(ol_net_ack_exit(engine) == -EBUSY,
          "quiesce: the join confirmation waits for the unfreed acknowledged handle");
    check(ol_net_destroyable(engine) == 0,
          "quiesce: an unfreed acknowledged handle blocks the destroyable stage");
    check(ol_net_destroy(engine) == -EBUSY,
          "quiesce: destroy is refused while an acknowledged handle is still allocated");
    if (record != NULL) {
        check(ol_net_free(record) == 0, "quiesce: the acknowledged record was freed");
    }
    probe.want = OL_NET_EXIT_JOINED;
    check(wait_until(stage_reaches, &probe) == 1,
          "quiesce: only the ack lets the terminal stages advance (stage=%d)",
          ol_net_exit_stage(engine));
    check(wait_until(exit_joined, control) == 1,
          "quiesce: the reactor joined after the ack (outcome=%d)",
          control != NULL ? ol_net_exit_outcome(control) : 0);
    /* The endpoint still holds one slot, so the final confirmation cannot
     * succeed yet: quiescence covers records, not handle ownership. */
    check(ol_net_ack_exit(engine) == -EBUSY,
          "quiesce: the join confirmation still waits for the endpoint handle");
    check(ol_net_endpoint_close(receiver) == 0, "quiesce: the endpoint close accepted");
    check(ol_net_endpoint_free(receiver) == 0, "quiesce: the closed endpoint freed");
    check(ol_net_ack_exit(engine) == 0, "quiesce: the join confirmation was accepted after the ack");
    check(wait_until(destroyable, engine) == 1, "quiesce: the engine became destroyable");
    check(close(wake_fd) == 0, "quiesce: the adopted completion end was released");
    check(ol_net_destroy(engine) == 0, "quiesce: the engine was destroyed");
}

/* ------------------------------------------------------------------------- */
/* Slot reuse, ack ordering and the real exit handshake                      */
/* ------------------------------------------------------------------------- */

static int exit_joined(void *control)
{
    return ol_net_exit_outcome(control) == 1;
}

static int destroyable(void *engine)
{
    return ol_net_destroyable(engine) == 1;
}

static void slot_reuse_and_exit(void)
{
    int32_t error = 0;
    uint8_t addr[4];
    void *engine;
    void *receiver;
    void *a;
    void *b;
    void *c;
    void *record;
    probe_addr local;
    int wake_fd;
    int rport;

    /*
     * Capacity 3 reserves one slot for the endpoint, so exactly two requests
     * fit at once. That makes both facts observable: the third request is
     * refused while two are live, and it is admitted only after an original is
     * acknowledged rather than merely freed.
     */
    engine = ol_net_new(3, 1024 * 1024, &error);
    check(engine != NULL, "reuse: engine created (error=%d)", error);
    if (engine == NULL) {
        return;
    }
    wake_fd = ol_net_take_wake_fd(engine);
    octets_v4(addr, "127.0.0.1");
    receiver = ol_net_datagram(engine, addr, OL_NET_FAMILY_INET, 0, 0, &error);
    check(receiver != NULL && wake_fd >= 0, "reuse: the endpoint took one slot (error=%d)", error);
    if (receiver == NULL || wake_fd < 0) {
        return;
    }
    local = read_addr(receiver, OL_NET_ADDR_LOCAL);
    rport = local.port;

    /* Two datagrams of distinct lengths, sent before the slots are consumed. */
    check(udp_send(engine, receiver, addr, rport, "aaaa", 4, 800, wake_fd),
          "reuse: a 4-byte datagram was queued");
    check(udp_send(engine, receiver, addr, rport, "bb", 2, 801, wake_fd),
          "reuse: a 2-byte datagram was queued");

    a = stage(engine, OL_NET_RECVFROM, receiver, 8, 802);
    b = stage(engine, OL_NET_RECVFROM, receiver, 2, 803);
    check(a != NULL && b != NULL, "reuse: two requests hold both remaining slots");
    stage_refused(engine, OL_NET_RECVFROM, receiver, 8, 804, -EBUSY,
                  "reuse: the third request is refused while two are live");
    check(a != NULL && b != NULL && ol_net_submit(engine, a) == 0 &&
              ol_net_submit(engine, b) == 0,
          "reuse: both requests were submitted");

    /*
     * Each record must carry its own request's data. Identity is proven by the
     * record pointer while both records are still live, so no assertion here
     * depends on what the allocator does after a free.
     */
    {
        int seen_a = 0;
        int seen_b = 0;

        for (int i = 0; i < 2; i++) {
            record = take_record(engine, wake_fd);
            check(record == a || record == b, "reuse: record %d is one of the two live requests",
                  i + 1);
            if (record == a) {
                const char *body = (const char *)ol_net_request_buffer(record);

                check(ol_net_result_status(record) == 0 && ol_net_result_count(record) == 4 &&
                          ol_net_result_value(record) == 4 && body != NULL &&
                          memcmp(body, "aaaa", 4) == 0,
                      "reuse: request A carries exactly its own 4 bytes");
                seen_a = 1;
            } else if (record == b) {
                const char *body = (const char *)ol_net_request_buffer(record);

                check(ol_net_result_status(record) == 0 && ol_net_result_count(record) == 2 &&
                          ol_net_result_value(record) == 2 && body != NULL &&
                          memcmp(body, "bb", 2) == 0,
                      "reuse: request B carries exactly its own 2 bytes");
                seen_b = 1;
            }
        }
        check(seen_a == 1 && seen_b == 1, "reuse: each live request produced exactly one record");
    }

    /* Both records are taken but unacknowledged: the slot is still held. */
    stage_refused(engine, OL_NET_RECVFROM, receiver, 8, 805, -EBUSY,
                  "reuse: taking a record does not free its slot; only an ack does");

    /* Acknowledge one original; only now may its slot be reused. */
    check(no_record(engine, wake_fd, 40) == 1, "reuse: the ready queue is already empty");
    check(ol_net_ack(engine, a) == 0, "reuse: the first original was acknowledged");
    check(ol_net_ack(engine, a) == -EINVAL, "reuse: a second acknowledgement is refused");
    c = stage(engine, OL_NET_RECVFROM, receiver, 8, 806);
    check(c != NULL, "reuse: the slot became reusable only after an ack");
    check(c != NULL && c != b, "reuse: the reused slot is a different live handle than B");
    if (c != NULL) {
        check(ol_net_free(c) == 0, "reuse: the unsubmitted reused request rolled back");
    }
    check(ol_net_free(a) == 0, "reuse: the acknowledged original was freed");
    check(ol_net_ack(engine, b) == 0, "reuse: the second original was acknowledged");
    check(ol_net_free(b) == 0, "reuse: the second original was freed");
    check(no_record(engine, wake_fd, 40) == 1, "reuse: no completion was fabricated by the reuse");

    retire_endpoint(receiver);
    teardown(engine, wake_fd);
}

/* ------------------------------------------------------------------------- */
/* Progress while the command queue is saturated                             */
/* ------------------------------------------------------------------------- */

static void progress_under_load(void)
{
    int32_t error = 0;
    uint8_t addr[4];
    void *engine;
    void *receiver;
    void *requests[8];
    void *send_req;
    probe_addr local;
    int wake_fd;
    int rport;
    int submitted = 0;
    int sends_done = 0;
    int receives_done = 0;

    engine = ol_net_new(16, 1024 * 1024, &error);
    check(engine != NULL, "load: engine created (error=%d)", error);
    if (engine == NULL) {
        return;
    }
    wake_fd = ol_net_take_wake_fd(engine);
    octets_v4(addr, "127.0.0.1");
    receiver = ol_net_datagram(engine, addr, OL_NET_FAMILY_INET, 0, 0, &error);
    check(receiver != NULL && wake_fd >= 0, "load: the datagram endpoint bound (error=%d)", error);
    if (receiver == NULL || wake_fd < 0) {
        return;
    }
    local = read_addr(receiver, OL_NET_ADDR_LOCAL);
    rport = local.port;

    /*
     * Saturate the command channel with receives that cannot complete, then
     * queue one datagram behind them. The completion must still be delivered,
     * and the merged command hints must not have lost a request.
     */
    for (int i = 0; i < 8; i++) {
        void *req = stage(engine, OL_NET_RECVFROM, receiver, 32, 900 + i);

        if (req == NULL) {
            continue;
        }
        if (ol_net_submit(engine, req) != 0) {
            ol_net_free(req);
            continue;
        }
        requests[submitted++] = req;
    }
    check(submitted == 8, "load: %d receives are in flight at once", submitted);

    send_req = stage(engine, OL_NET_SENDTO, receiver, 3, 950);
    check(send_req != NULL, "load: a send was staged behind the burst");
    if (send_req != NULL) {
        ol_net_request_peer(send_req, addr, OL_NET_FAMILY_INET, rport, 0);
        memcpy(ol_net_request_buffer(send_req), "qed", 3);
        check(ol_net_submit(engine, send_req) == 0,
              "load: the datagram was queued behind the saturated command channel");
    }

    /* Collect until the send's record and one real receive have both landed. */
    {
        const int64_t deadline = now_ms() + PROBE_WAIT_MS;

        while ((sends_done < 1 || receives_done < 1) && now_ms() < deadline) {
            void *record = take_record(engine, wake_fd);

            if (record == NULL) {
                continue;
            }
            if (record == send_req) {
                sends_done++;
                check(ol_net_result_status(record) == 0,
                      "load: the queued send completed (status=%d)", ol_net_result_status(record));
                ol_net_ack(engine, record);
                ol_net_free(record);
                continue;
            }
            for (int i = 0; i < submitted; i++) {
                if (requests[i] == record) {
                    if (ol_net_result_status(record) == 0) {
                        receives_done++;
                    }
                    requests[i] = NULL;
                    break;
                }
            }
            ol_net_ack(engine, record);
            ol_net_free(record);
        }
    }
    check(sends_done == 1, "load: the send completed despite the busy command queue");
    check(receives_done == 1, "load: exactly one receive consumed the datagram");
    check(no_record(engine, wake_fd, 40) == 1,
          "load: the remaining receives stayed pending; no completion was fabricated");

    /* Retire the pending receives so the exit handshake can be honest. */
    for (int i = 0; i < submitted; i++) {
        if (requests[i] != NULL) {
            check(ol_net_request_stop(requests[i], OL_NET_CANCELLED) == 1,
                  "load: pending receive %d latched its stop", i + 1);
        }
    }
    {
        int retired = 0;

        for (int i = 0; i < submitted; i++) {
            if (requests[i] == NULL) {
                retired++;
            }
        }
        {
            const int64_t deadline = now_ms() + PROBE_WAIT_MS;

            while (retired < submitted && now_ms() < deadline) {
                void *record = take_record(engine, wake_fd);

                if (record == NULL) {
                    continue;
                }
                for (int i = 0; i < submitted; i++) {
                    if (requests[i] == record) {
                        requests[i] = NULL;
                        retired++;
                        break;
                    }
                }
                ol_net_ack(engine, record);
                ol_net_free(record);
            }
        }
        check(retired == submitted, "load: every submitted receive retired exactly once (%d/%d)",
              retired, submitted);
    }
    retire_endpoint(receiver);
    teardown(engine, wake_fd);
}

/* ------------------------------------------------------------------------- */
/* IPv6 loopback: attempted, or the exact kernel limit reported              */
/* ------------------------------------------------------------------------- */

static void ipv6_loopback(void)
{
    int32_t error = 0;
    uint8_t addr[16];
    void *engine;
    void *listener;
    void *accept_req;
    void *connect_req;
    void *record;
    probe_addr local;
    int wake_fd;
    int accepted_fd = -1;
    int connected_fd = -1;
    int listen_port;
    int probe_fd;
    struct sockaddr_in6 any;

    /* Ask the kernel first, so a refusal is reported as the real limit. */
    probe_fd = socket(AF_INET6, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (probe_fd < 0) {
        printf("LIMIT ipv6: AF_INET6 is unavailable on this kernel (errno=%d %s)\n", errno,
               strerror(errno));
        return;
    }
    memset(&any, 0, sizeof(any));
    any.sin6_family = AF_INET6;
    any.sin6_addr = in6addr_loopback;
    any.sin6_port = 0;
    if (bind(probe_fd, (struct sockaddr *)&any, (socklen_t)sizeof(any)) != 0) {
        printf("LIMIT ipv6: ::1 cannot be bound on this kernel (errno=%d %s)\n", errno,
               strerror(errno));
        close(probe_fd);
        return;
    }
    close(probe_fd);
    if (inet_pton(AF_INET6, "::1", addr) != 1) {
        check(0, "ipv6: the literal did not parse after the kernel bound ::1");
        return;
    }

    engine = ol_net_new(8, 64 * 1024, &error);
    check(engine != NULL, "ipv6: engine created (error=%d)", error);
    if (engine == NULL) {
        return;
    }
    wake_fd = ol_net_take_wake_fd(engine);
    listener = ol_net_listener(engine, addr, OL_NET_FAMILY_INET6, 0, 0, 8, &error);
    if (listener == NULL) {
        check(0, "ipv6: the provider failed to bind ::1 after the kernel proved support (error=%d)", error);
        teardown(engine, wake_fd);
        return;
    }
    local = read_addr(listener, OL_NET_ADDR_LOCAL);
    listen_port = local.port;
    check(local.count == 16 && local.family == OL_NET_FAMILY_INET6 && listen_port > 0,
          "ipv6: the listener reports a 16-octet ::1 address and a port (count=%d port=%d)",
          local.count, listen_port);
    check(local.octets[15] == 1 && local.octets[0] == 0,
          "ipv6: the reported octets are the loopback address");

    accept_req = stage(engine, OL_NET_ACCEPT, listener, 0, 1001);
    check(accept_req != NULL && ol_net_submit(engine, accept_req) == 0, "ipv6: accept submitted");
    connect_req = stage(engine, OL_NET_CONNECT, NULL, 0, 1002);
    check(connect_req != NULL, "ipv6: connect staged");
    check(ol_net_request_peer(connect_req, addr, OL_NET_FAMILY_INET6, listen_port, 0) == 0,
          "ipv6: the connect target was copied as 16 octets + port");
    check(ol_net_submit(engine, connect_req) == 0, "ipv6: connect submitted");

    for (int i = 0; i < 2; i++) {
        record = take_record(engine, wake_fd);
        check(record != NULL, "ipv6: completion %d arrived", i + 1);
        if (record == NULL) {
            break;
        }
        check(ol_net_result_status(record) == 0, "ipv6: %s succeeded (status=%d native=%d)",
              record == accept_req ? "accept" : "connect", ol_net_result_status(record),
              ol_net_result_native(record));
        if (ol_net_result_status(record) == 0) {
            const int fd = ol_net_take_fd(record);

            if (record == accept_req) {
                accepted_fd = fd;
            } else {
                connected_fd = fd;
            }
        }
        ol_net_ack(engine, record);
        ol_net_free(record);
    }
    check(connected_fd >= 0 && accepted_fd >= 0 && connected_fd != accepted_fd,
          "ipv6: ::1 produced two distinct descriptors (dialer=%d accepted=%d)", connected_fd,
          accepted_fd);
    if (connected_fd >= 0 && accepted_fd >= 0) {
        struct pollfd pfd = {.fd = accepted_fd, .events = POLLIN};
        const int64_t deadline = now_ms() + PROBE_WAIT_MS;
        char got[2] = {0};
        int ready = 0;

        check(write(connected_fd, "v6", 2) == 2, "ipv6: the ::1 connection accepted a write");
        while (!ready && now_ms() < deadline) {
            ready = poll(&pfd, 1, (int)(deadline - now_ms())) > 0;
        }
        check(ready == 1 && read(accepted_fd, got, 2) == 2 && memcmp(got, "v6", 2) == 0,
              "ipv6: ::1 delivered the real bytes end to end");
        close(connected_fd);
        close(accepted_fd);
    }
    retire_endpoint(listener);
    teardown(engine, wake_fd);
}

static void connect_failure_case(void *engine, int wake_fd, enum connect_probe_path path, int native, int stop,
                                 int classification)
{
    const uint8_t addr[] = {127, 0, 0, 1};
    void *req = stage(engine, OL_NET_CONNECT, NULL, 0, 1201);

    if (req == NULL) { return; }
    connect_probe_path = path;
    connect_probe_errno = native;
    connect_probe_stop = stop;
    connect_probe_fd = -1;
    connect_probe_queries = 0;
    check(ol_net_result_connect_error(req) == OL_NET_CONNECT_UNCLASSIFIED &&
          ol_net_result_socket_stage(req) == OL_NET_STAGE_NONE &&
          ol_net_request_peer(req, addr, OL_NET_FAMILY_INET, 1, 0) == 0, "connect error: stage before result");
    atomic_store(&connect_probe_request, req);
    if (ol_net_submit(engine, req) != 0) { abort(); }
    void *record = take_record(engine, wake_fd);
    if (record != req) { abort(); }
    atomic_store(&connect_probe_request, NULL);
    const int sites[] = {
        [DIRECT_ERROR] = OL_NET_STAGE_CONNECT, [SOCKET_ERROR] = OL_NET_STAGE_CONNECT,
        [SO_ERROR_QUERY_ERROR] = OL_NET_STAGE_GET_OPTION, [PEER_QUERY_ERROR] = OL_NET_STAGE_GET_PEER,
        [SOCKET_CREATE_ERROR] = OL_NET_STAGE_CREATE
    };
    const int stage = stop ? OL_NET_STAGE_NONE : sites[path];
    check(ol_net_result_status(record) == (stop != 0 ? stop : native) &&
          ol_net_result_socket_stage(record) == stage &&
          ol_net_result_native(record) == native && ol_net_result_count(record) == 0 &&
          ol_net_result_connect_error(record) == classification && ol_net_take_fd(record) == -ENOENT,
          "connect error: provenance=%d errno=%d stop=%d tag=%d", path, native, stop, classification);
    if (path == SOCKET_CREATE_ERROR) {
        check(connect_probe_fd == -1, "connect error: no socket created on setup refusal");
    } else {
        check(connect_probe_fd >= 0 && fcntl(connect_probe_fd, F_GETFD) == -1 && errno == EBADF,
              "connect error: exact socket closed before record acknowledgement");
    }
    check(connect_probe_queries == (path == SOCKET_ERROR ? 2 : path == SO_ERROR_QUERY_ERROR ? 1 : 0),
          "connect error: observed exactly the expected SO_ERROR calls");
    check(ol_net_request_stop(req, OL_NET_CANCELLED) == 0 &&
          ol_net_result_socket_stage(record) == stage &&
          ol_net_result_connect_error(record) == classification, "connect error: a later stop did not alter the result");
    check(ol_net_ack(engine, record) == 0 && ol_net_free(req) == 0, "connect error: generation acknowledged and retired");
}

static void connect_failure_provenance(void)
{
    /* Standalone probe, one request at a time, no other runtime or socket
     * opener during the wrapped calls. The descriptor cannot be recycled
     * before the pre-ack F_GETFD check in connect_failure_case. */
    int32_t error = 0;
    void *engine = ol_net_new(1, 0, &error);
    check(engine != NULL, "connect error: engine initialized (%d)", error);
    if (engine == NULL) { return; }
    int wake_fd = ol_net_take_wake_fd(engine);
    const int cases[][2] = {
        {ECONNREFUSED, OL_NET_CONNECT_REFUSED}, {EHOSTUNREACH, OL_NET_CONNECT_HOST_UNREACHABLE},
        {ENETUNREACH, OL_NET_CONNECT_NETWORK_UNREACHABLE}, {ECONNRESET, OL_NET_CONNECT_RESET},
        {EPIPE, OL_NET_CONNECT_BROKEN_PIPE}, {ETIMEDOUT, OL_NET_CONNECT_TIMED_OUT},
        {EADDRNOTAVAIL, OL_NET_CONNECT_UNCLASSIFIED}
    };
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); ++i) {
        connect_failure_case(engine, wake_fd, DIRECT_ERROR, cases[i][0], 0, cases[i][1]);
        connect_failure_case(engine, wake_fd, SOCKET_ERROR, cases[i][0], 0, cases[i][1]);
    }
    connect_failure_case(engine, wake_fd, SO_ERROR_QUERY_ERROR, ECONNREFUSED, 0, OL_NET_CONNECT_UNCLASSIFIED);
    connect_failure_case(engine, wake_fd, PEER_QUERY_ERROR, ECONNREFUSED, 0, OL_NET_CONNECT_UNCLASSIFIED);
    connect_failure_case(engine, wake_fd, SOCKET_CREATE_ERROR, ECONNREFUSED, 0, OL_NET_CONNECT_UNCLASSIFIED);
    for (int stop = OL_NET_CANCELLED; stop >= OL_NET_CLOSED; --stop) {
        connect_failure_case(engine, wake_fd, DIRECT_ERROR, ECONNREFUSED, stop, OL_NET_CONNECT_UNCLASSIFIED);
        connect_failure_case(engine, wake_fd, SOCKET_ERROR, ECONNREFUSED, stop, OL_NET_CONNECT_UNCLASSIFIED);
    }
    teardown(engine, wake_fd);
}

int main(void)
{
    setvbuf(stdout, NULL, _IOLBF, 0);

    tcp_pair();
    connect_failure_provenance();
    tcp_close_during_accept();
    udp_datagrams();
    udp_cancel_and_timeout();
    admission_limits();
    endpoint_free_owns_live_request();
    cross_engine_requests_are_inert();
    quiescence_waits_for_ack();
    slot_reuse_and_exit();
    progress_under_load();
    ipv6_loopback();

    printf("NETWORK PROBE %s checks=%d failures=%d\n", failures == 0 ? "PASS" : "FAIL", checks,
           failures);
    return failures == 0 ? 0 : 1;
}
