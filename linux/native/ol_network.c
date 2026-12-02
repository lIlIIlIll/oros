/*
 * Oros Linux native network provider - implementation.
 *
 * Layering:
 *   engine    one reactor thread, an internal command channel, a completion
 *             channel whose read end may be adopted by the caller, a bounded
 *             active-request queue and a bounded ready queue
 *   endpoint  one owned descriptor (TCP listener or UDP socket), its deferred
 *             close state and the address the kernel reported
 *   request   one prepared request: payload, arbitration block, its result and
 *             the socket it may own between attempts and after success
 *
 * All system calls happen on the reactor thread. A permit is claimed on the
 * request's own mutex immediately before a call and released when the call
 * made no progress, so `EAGAIN` and a zero-progress `EINTR` never decide
 * anything. Stop and result arbitrate under that same lock, which is what
 * keeps a stop that wins before the seal from leaking the socket the call just
 * produced.
 *
 * No managed object, address, closure or callback crosses this boundary, and
 * no managed address is ever consulted after submission: the native copy taken
 * by ol_net_request_peer() is the only one the reactor reads.
 */

#define _GNU_SOURCE

#include "ol_network.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <unistd.h>

/* Round timeout bounds a lost wake or a channel fault, never a wait for I/O. */
#define OL_NET_POLL_MS 20

/* Whole-engine cap on request slots; the caller also passes its own. */
#define OL_NET_MAX_REQUESTS (1 << 20)

/* Handle discriminators, so one address entry point reads either handle. */
#define OL_NET_TAG_ENDPOINT 0x4E455031
#define OL_NET_TAG_REQUEST 0x4E455132

static int g_net_trace;

#ifdef OL_TEST_PROBES
/*
 * Qualification-only controls for the completion-channel fault witness. They
 * exist only in the instrumented archive; the shipping build has neither the
 * variables nor the break.
 */
/*
 * 1: the next command-lane write is made to fail, which is how a real hard
 * channel fault is produced. The completion lane is never touched here: the
 * wake a borrowed reader gets must come from `ol_net_latch_fault_locked`.
 */
static _Atomic int test_break_next_command;
static _Atomic int test_break_final_hint;
static _Atomic int test_final_hint_peer_read;
#endif

void ol_net_trace_set(int level) { g_net_trace = level; }

static void ol_ntrace(int level, const char *fmt, ...)
{
    va_list ap;

    if (g_net_trace < level) {
        return;
    }
    flockfile(stderr);
    fputs("[olnet] ", stderr);
    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
    fputc('\n', stderr);
    funlockfile(stderr);
}

struct ol_net_engine;
struct ol_net_endpoint;
struct ol_net_request;

/* One address exactly as the caller supplied or the kernel reported it. */
struct ol_net_addr {
    int present;
    int family;
    int port;
    int32_t scope_id;
    uint8_t octets[16];
};

struct ol_net_request {
    int32_t tag; /* OL_NET_TAG_REQUEST; ol_net_address dispatches on it */
    struct ol_net_engine *engine;
    struct ol_net_endpoint *endpoint;
    struct ol_net_request *q_next;

    int op;
    int64_t size; /* payload bytes: receive capacity or send length */
    int64_t key;
    uint8_t *buf; /* NULL iff size == 0 */

    struct ol_net_addr peer;        /* connect target or datagram destination */
    struct ol_net_addr local_addr;  /* this attempt's own socket */
    struct ol_net_addr result_addr; /* accept peer or datagram source */

    pthread_mutex_t mu;
    int stop_code; /* first latched negative stop, or 0 */
    int claimed;   /* a permit is held; only the reactor thread decides */
    int decided;
    int tried;     /* the reactor attempted at least once */
    int status;
    int64_t count; /* bytes transferred */
    int64_t value; /* full kernel datagram length for RECVFROM */
    int native;    /* errno observed in this generation */
    int fd;        /* in-progress connect socket or a produced socket, or -1 */
    int fd_taken;

    int submitted;
    int acked;
    int taken;     /* the dispatcher took the record; ack requires this */
    int poll_index; /* reactor-side poll entry, -1 when absent this round */
};

struct ol_net_endpoint {
    int32_t tag; /* OL_NET_TAG_ENDPOINT */
    struct ol_net_engine *engine;
    struct ol_net_endpoint *e_next;
    pthread_mutex_t mu;
    int fd;      /* -1 once really closed */
    int kind;    /* OL_NET_ACCEPT for a listener, OL_NET_RECVFROM for datagrams */
    int closing; /* no new request may bind */
    int refs;    /* handle reference plus one per referencing request */
    int poll_index;
    struct ol_net_addr local;
};

/* Native terminal storage that outlives the channels and the reactor thread. */
struct ol_net_exit {
    _Atomic int join_outcome; /* 0 pending, 1 joined, negative errno */
};

struct ol_net_engine {
    pthread_mutex_t mu;
    pthread_cond_t cv;

    struct ol_net_request *q_head;
    struct ol_net_request *q_tail;
    int q_count;     /* submitted, not yet decided */
    int live_count;  /* staged/submitted requests plus endpoint handles */
    /*
     * Allocated request handles, from prepare until free. A handle stays
     * valid (and free() must still work) after its record was acked, so the
     * engine cannot be destroyed on `live_count` alone.
     */
    int handles;
    /* Taken records whose ack has not happened yet. A leak here would let the
     * engine look quiescent while a caller still holds a live handle. */
    int unacked;
#ifdef OL_TEST_PROBES
    int manager_saw_unacked;
    int test_final_hint_armed;
    int test_final_hint_peer;
    int test_retire_started;
#endif
    int64_t payload; /* native payload bytes reserved and not yet acked */

    struct ol_net_request *done_head;
    struct ol_net_request *done_tail;
    int done_count;

    int64_t request_capacity;
    int64_t payload_capacity;

    /* Preallocated poll snapshot: the reactor allocates nothing per round. */
    struct ol_net_request **snapshot;
    struct pollfd *fds;
    int snapshot_cap;
    int fds_cap;

    struct ol_net_endpoint *endpoints;

    int stopping;

    /*
     * Two distinct channels. The command channel is internal and only ever
     * wakes the reactor; the completion channel's read end may be transferred
     * to the caller once, so completion signalling can never be starved by the
     * caller taking the only readable end.
     */
    int cmd[2];
    int out[2];
    int out_taken;
    int armed;          /* a completion hint is outstanding for the current queue */
    int fault;          /* first hard channel error, latched and never cleared */
    int fault_reported; /* the latched error was already handed out once */

    int stage;
    int exit_acked;
    int refs;
    int closed;
    int retired; /* reactor finished: requests decided, descriptors released */

    pthread_t thread;
    struct ol_net_exit *exit;
};

/* ------------------------------------------------------------------------- */
/* Small helpers                                                             */
/* ------------------------------------------------------------------------- */

static int ol_net_op_valid(int op)
{
    return op == OL_NET_CONNECT || op == OL_NET_ACCEPT || op == OL_NET_RECVFROM ||
           op == OL_NET_SENDTO;
}

static int ol_net_op_uses_endpoint(int op) { return op != OL_NET_CONNECT; }

static int ol_net_family_octets(int family)
{
    if (family == OL_NET_FAMILY_INET) {
        return 4;
    }
    if (family == OL_NET_FAMILY_INET6) {
        return 16;
    }
    return -EAFNOSUPPORT;
}

static int ol_net_family_sock(int family)
{
    return family == OL_NET_FAMILY_INET6 ? AF_INET6 : AF_INET;
}

static void ol_net_addr_clear(struct ol_net_addr *a) { memset(a, 0, sizeof(*a)); }

static int ol_net_addr_to_sockaddr(const struct ol_net_addr *a, struct sockaddr_storage *out,
                                   socklen_t *len)
{
    memset(out, 0, sizeof(*out));
    if (a->family == OL_NET_FAMILY_INET) {
        struct sockaddr_in *v4 = (struct sockaddr_in *)out;
        v4->sin_family = AF_INET;
        v4->sin_port = htons((uint16_t)a->port);
        memcpy(&v4->sin_addr, a->octets, 4);
        *len = (socklen_t)sizeof(*v4);
        return 0;
    }
    if (a->family == OL_NET_FAMILY_INET6) {
        struct sockaddr_in6 *v6 = (struct sockaddr_in6 *)out;
        v6->sin6_family = AF_INET6;
        v6->sin6_port = htons((uint16_t)a->port);
        memcpy(&v6->sin6_addr, a->octets, 16);
        v6->sin6_scope_id = (uint32_t)a->scope_id;
        *len = (socklen_t)sizeof(*v6);
        return 0;
    }
    return -EAFNOSUPPORT;
}

/* Keeps only the plain octets and metadata of an address the kernel reported. */
static int ol_net_addr_from_sockaddr(struct ol_net_addr *a, const struct sockaddr *sa,
                                     socklen_t len)
{
    ol_net_addr_clear(a);
    if (sa->sa_family == AF_INET && len >= (socklen_t)sizeof(struct sockaddr_in)) {
        const struct sockaddr_in *v4 = (const struct sockaddr_in *)sa;
        a->present = 1;
        a->family = OL_NET_FAMILY_INET;
        a->port = (int)ntohs(v4->sin_port);
        memcpy(a->octets, &v4->sin_addr, 4);
        return 0;
    }
    if (sa->sa_family == AF_INET6 && len >= (socklen_t)sizeof(struct sockaddr_in6)) {
        const struct sockaddr_in6 *v6 = (const struct sockaddr_in6 *)sa;
        a->present = 1;
        a->family = OL_NET_FAMILY_INET6;
        a->port = (int)ntohs(v6->sin6_port);
        a->scope_id = (int32_t)v6->sin6_scope_id;
        memcpy(a->octets, &v6->sin6_addr, 16);
        return 0;
    }
    return -EAFNOSUPPORT;
}

/* ------------------------------------------------------------------------- */
/* Channels                                                                  */
/* ------------------------------------------------------------------------- */

/* Latches the first hard channel error. Called with e->mu held. */
static void ol_net_latch_fault_locked(struct ol_net_engine *e, int error)
{
    if (error == 0 || e->fault != 0) {
        return;
    }
    e->fault = error;
    /*
     * NE06: a broken channel is not just a status. Admission is fenced so no
     * new work is accepted, and the reactor retires what it already holds
     * instead of parking forever on an unreachable wake.
     */
    e->stopping = 1;
    ol_ntrace(3, "channel fault errno=%d", error);
    /*
     * A failed write need not make the reactor's poll return, so the command
     * read end is cut to force it out of that poll.
     */
    if (e->cmd[0] >= 0) {
        (void)shutdown(e->cmd[0], SHUT_RD);
    }
    /*
     * The completion *read* end may already be transferred to the caller's
     * adoption, so it is never closed here: that descriptor is no longer ours.
     * The completion *write* end is still owned by this engine, and shutting
     * only that direction down is what produces a real EOF for the borrowed
     * reader. Without it a caller parked in that read would never wake, because
     * after a fault this thread neither signals nor publishes anything else.
     */
    if (e->out[1] >= 0) {
        (void)shutdown(e->out[1], SHUT_WR);
    }
    pthread_cond_broadcast(&e->cv);
}

/*
 * One wake byte on `fd`. The socket family and MSG_NOSIGNAL mean a dead reader
 * is an EPIPE return, never a SIGPIPE, on whichever thread is calling. EAGAIN
 * means the reader has not consumed the previous hint; the queue is the truth,
 * so that is not a failure. Lock held.
 */
static int ol_net_write_hint_locked(struct ol_net_engine *e, int fd)
{
    const uint8_t hint = 1;
    ssize_t n;

    if (fd < 0) {
        ol_net_latch_fault_locked(e, EBADF);
        return -EBADF;
    }
#ifdef OL_TEST_PROBES
    /*
     * Qualification only, and only on the internal command lane: its write
     * direction is retired once so the next control wake really fails with
     * EPIPE. The completion lane is never touched here, so the fall-through
     * below is the production failure path, and the EOF a borrowed reader
     * observes is produced by `ol_net_latch_fault_locked` alone.
     */
    if (fd == e->cmd[1] &&
        atomic_exchange_explicit(&test_break_next_command, 0, memory_order_acq_rel)) {
        (void)shutdown(fd, SHUT_WR);
    }
#endif
    do {
        n = send(fd, &hint, 1, MSG_NOSIGNAL | MSG_DONTWAIT);
    } while (n < 0 && errno == EINTR);
    if (n == 1) {
        return 0;
    }
    {
        const int error = n == 0 ? EPIPE : errno;

        if (error == EAGAIN || error == EWOULDBLOCK) {
            return 0;
        }
        ol_net_latch_fault_locked(e, error);
        return -error;
    }
}

/* Wakes the reactor: a command was queued or the engine is stopping. */
static int ol_net_cmd_wake_locked(struct ol_net_engine *e)
{
    return ol_net_write_hint_locked(e, e->cmd[1]);
}

/*
 * Signals the completion channel. The hint is written at most once per armed
 * interval: ol_net_take() clears `armed` only after observing an empty queue,
 * so a record queued after that observation always wakes again. Lock held.
 */
static void ol_net_arm_locked(struct ol_net_engine *e)
{
    if (e->armed) {
        return;
    }
    e->armed = 1;
    if (e->out[1] < 0) {
        return;
    }
    (void)ol_net_write_hint_locked(e, e->out[1]);
    pthread_cond_broadcast(&e->cv);
}

/* Moves a decided request from the active queue to the ready queue. */
static void ol_net_post(struct ol_net_engine *e, struct ol_net_request *r)
{
    struct ol_net_request **slot;
    struct ol_net_request *previous = NULL;

    pthread_mutex_lock(&e->mu);
    /* Unlink in the same critical section that publishes: the dispatcher may
     * take, ack and free the record as soon as it is visible. */
    for (slot = &e->q_head; *slot != NULL; previous = *slot, slot = &previous->q_next) {
        if (*slot == r) {
            *slot = r->q_next;
            if (e->q_tail == r) {
                e->q_tail = previous;
            }
            e->q_count--;
            break;
        }
    }
    r->q_next = NULL;
    if (e->done_tail == NULL) {
        e->done_head = r;
    } else {
        e->done_tail->q_next = r;
    }
    e->done_tail = r;
    e->done_count++;
    ol_net_arm_locked(e);
    pthread_mutex_unlock(&e->mu);
}

/* ------------------------------------------------------------------------- */
/* Request arbitration                                                       */
/* ------------------------------------------------------------------------- */

static int ol_net_req_try_claim(struct ol_net_request *r)
{
    int granted;

    pthread_mutex_lock(&r->mu);
    granted = (!r->decided && !r->claimed && r->stop_code == 0);
    if (granted) {
        r->claimed = 1;
    }
    pthread_mutex_unlock(&r->mu);
    return granted;
}

static void ol_net_req_unclaim(struct ol_net_request *r)
{
    pthread_mutex_lock(&r->mu);
    r->claimed = 0;
    pthread_mutex_unlock(&r->mu);
}

static int ol_net_req_take_stop(struct ol_net_request *r)
{
    int code;

    pthread_mutex_lock(&r->mu);
    code = r->stop_code;
    pthread_mutex_unlock(&r->mu);
    return code;
}

/*
 * Settles a request that holds the permit. A stop that latched first wins the
 * class; the result errno is preserved as the native code and the amount stays
 * whatever was really transferred. `value` is the kernel's full datagram
 * length for a receive and equals the amount for anything else. A socket
 * produced by this generation is closed here when the stop wins, so a rejected
 * success cannot leak it and can never be taken afterwards.
 */
static void ol_net_req_seal(struct ol_net_request *r, int status, int64_t count, int64_t value)
{
    struct ol_net_engine *e = r->engine;
    int release_fd = -1;

    pthread_mutex_lock(&r->mu);
    if (r->decided) {
        pthread_mutex_unlock(&r->mu);
        return;
    }
    if (status > 0) {
        r->native = status;
    }
    if (r->stop_code != 0) {
        status = r->stop_code;
        if (r->fd >= 0) {
            release_fd = r->fd;
            r->fd = -1;
        }
    }
    r->status = status;
    r->count = count;
    r->value = value;
    r->claimed = 0;
    r->decided = 1;
    pthread_mutex_unlock(&r->mu);
    if (release_fd >= 0) {
        close(release_fd);
        ol_ntrace(3, "produced socket reclaimed fd=%d", release_fd);
    }
    ol_net_post(e, r);
}

/* The common shape: no separate datagram length. */
static void ol_net_req_finish(struct ol_net_request *r, int status, int64_t count)
{
    ol_net_req_seal(r, status, count, count);
}

/*
 * Decides a request whose endpoint closed underneath it. No system call is
 * made: the descriptor is gone because the caller closed the handle, so the
 * class is Closed rather than a fabricated descriptor error, and any socket an
 * earlier attempt produced is reclaimed by the same seal.
 */
static void ol_net_req_finish_closed(struct ol_net_request *r)
{
    ol_net_req_seal(r, OL_NET_CLOSED, 0, 0);
}

/* Publishes a success whose socket now waits for ol_net_take_fd(). */
static void ol_net_req_finish_socket(struct ol_net_request *r, int fd)
{
    struct sockaddr_storage self;
    socklen_t self_len = (socklen_t)sizeof(self);
    int reclaimed = 0;
    int class = 0;

    if (getsockname(fd, (struct sockaddr *)&self, &self_len) == 0) {
        (void)ol_net_addr_from_sockaddr(&r->local_addr, (struct sockaddr *)&self, self_len);
    }
    pthread_mutex_lock(&r->mu);
    if (r->stop_code != 0 || r->decided) {
        /* A stop that latched first owns this generation; a decided record
         * keeps its own result. Either way the new socket must not escape. */
        class = r->stop_code;
        reclaimed = 1;
    } else {
        r->fd = fd;
        r->claimed = 0;
        r->status = 0;
        r->count = 0;
        r->value = 0;
        r->decided = 1;
    }
    pthread_mutex_unlock(&r->mu);
    if (reclaimed) {
        close(fd);
        ol_ntrace(3, "produced socket reclaimed fd=%d", fd);
        if (class != 0) {
            ol_net_req_finish(r, class, 0);
        }
        return;
    }
    ol_ntrace(3, "produced socket fd=%d key=%lld", fd, (long long)r->key);
    ol_net_post(r->engine, r);
}

/* ------------------------------------------------------------------------- */
/* Attempts (reactor thread only)                                            */
/* ------------------------------------------------------------------------- */

/*
 * TCP connect. The socket is created non-blocking and close-on-exec, so
 * connect() may only report EINPROGRESS or success; the outcome is the
 * socket's own SO_ERROR. A socket still connecting stays on the request and is
 * polled for writability rather than being recreated every round.
 */
static int ol_net_connect_once(struct ol_net_request *r)
{
    if (!ol_net_req_try_claim(r)) {
        const int stop = ol_net_req_take_stop(r);
        if (stop != 0) {
            ol_net_req_finish(r, stop, 0);
            return 1;
        }
        return 0;
    }
    if (r->fd < 0) {
        struct sockaddr_storage target;
        socklen_t target_len;
        int fd;

        if (!r->peer.present) {
            ol_net_req_finish(r, EDESTADDRREQ, 0);
            return 1;
        }
        if (ol_net_addr_to_sockaddr(&r->peer, &target, &target_len) != 0) {
            ol_net_req_finish(r, EAFNOSUPPORT, 0);
            return 1;
        }
        fd = socket(ol_net_family_sock(r->peer.family), SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
        if (fd < 0) {
            ol_net_req_finish(r, errno, 0);
            return 1;
        }
        if (connect(fd, (const struct sockaddr *)&target, target_len) == 0) {
            /* Completed immediately: there is no EINPROGRESS to wait for. */
            ol_net_req_finish_socket(r, fd);
            return 1;
        }
        if (errno != EINPROGRESS && errno != EINTR) {
            const int failure = errno;
            close(fd);
            ol_net_req_finish(r, failure, 0);
            return 1;
        }
        r->fd = fd;
        ol_net_req_unclaim(r);
        ol_ntrace(3, "connect in progress key=%lld fd=%d", (long long)r->key, fd);
        return 0;
    }
    {
        /* A previous attempt is in progress: SO_ERROR is the real outcome. */
        int error = 0;
        socklen_t error_len = (socklen_t)sizeof(error);

        if (getsockopt(r->fd, SOL_SOCKET, SO_ERROR, &error, &error_len) != 0) {
            const int failure = errno;
            const int fd = r->fd;
            r->fd = -1;
            close(fd);
            ol_net_req_finish(r, failure, 0);
            return 1;
        }
        if (error == 0) {
            /*
             * SO_ERROR is not a connection proof: a socket that is still
             * connecting also reports 0. Only a peer the kernel can name is a
             * completed connect, so an unfinished one keeps waiting instead of
             * publishing a success that would fail on first write.
             */
            struct sockaddr_storage peer;
            socklen_t peer_len = (socklen_t)sizeof(peer);

            if (getpeername(r->fd, (struct sockaddr *)&peer, &peer_len) != 0) {
                if (errno == ENOTCONN || errno == EINPROGRESS) {
                    ol_net_req_unclaim(r);
                    return 0;
                }
                {
                    const int failure = errno;
                    const int fd = r->fd;
                    r->fd = -1;
                    close(fd);
                    ol_net_req_finish(r, failure, 0);
                }
                return 1;
            }
            const int fd = r->fd;
            r->fd = -1;
            ol_net_req_finish_socket(r, fd);
            return 1;
        }
        if (error == EINPROGRESS) {
            /* Still connecting: the permit is spent, waiting continues. */
            ol_net_req_unclaim(r);
            return 0;
        }
        {
            const int fd = r->fd;
            r->fd = -1;
            close(fd);
            ol_net_req_finish(r, error, 0);
        }
        return 1;
    }
}

/* TCP accept on a listener endpoint, transferred exactly once. */
static int ol_net_accept_once(struct ol_net_request *r)
{
    struct ol_net_endpoint *ep = r->endpoint;
    struct sockaddr_storage peer;
    socklen_t peer_len = (socklen_t)sizeof(peer);
    int listen_fd;
    int fd;

    if (!ol_net_req_try_claim(r)) {
        const int stop = ol_net_req_take_stop(r);
        if (stop != 0) {
            ol_net_req_finish(r, stop, 0);
            return 1;
        }
        return 0;
    }
    pthread_mutex_lock(&ep->mu);
    listen_fd = ep->fd;
    pthread_mutex_unlock(&ep->mu);
    if (listen_fd < 0) {
        ol_net_req_finish(r, EBADF, 0);
        return 1;
    }
    fd = accept4(listen_fd, (struct sockaddr *)&peer, &peer_len, SOCK_NONBLOCK | SOCK_CLOEXEC);
    if (fd < 0) {
        const int error = errno;
        if (error == EAGAIN || error == EWOULDBLOCK || error == EINTR) {
            /* Zero progress: the permit is spent, a retry needs a new one. */
            ol_net_req_unclaim(r);
            return 0;
        }
        ol_net_req_finish(r, error, 0);
        return 1;
    }
    (void)ol_net_addr_from_sockaddr(&r->result_addr, (struct sockaddr *)&peer, peer_len);
    ol_net_req_finish_socket(r, fd);
    return 1;
}

/*
 * One UDP receive: exactly one recvmsg with MSG_TRUNC, so the kernel reports
 * the full datagram length even when the buffer is shorter. A short copy is a
 * real truncation fact (count < value), not an error; a zero-byte datagram is
 * a genuine success with count == value == 0. One call consumes one datagram.
 */
static int ol_net_recvfrom_once(struct ol_net_request *r)
{
    struct ol_net_endpoint *ep = r->endpoint;
    struct sockaddr_storage from;
    struct iovec iov;
    struct msghdr msg;
    uint8_t scratch;
    ssize_t n;
    int fd;

    if (!ol_net_req_try_claim(r)) {
        const int stop = ol_net_req_take_stop(r);
        if (stop != 0) {
            ol_net_req_finish(r, stop, 0);
            return 1;
        }
        return 0;
    }
    pthread_mutex_lock(&ep->mu);
    fd = ep->fd;
    pthread_mutex_unlock(&ep->mu);
    if (fd < 0) {
        ol_net_req_finish(r, EBADF, 0);
        return 1;
    }
    /* A zero-capacity receive still reports the datagram's true length. */
    iov.iov_base = r->buf != NULL ? (void *)r->buf : (void *)&scratch;
    iov.iov_len = r->size > 0 ? (size_t)r->size : 1;
    memset(&msg, 0, sizeof(msg));
    msg.msg_name = &from;
    msg.msg_namelen = (socklen_t)sizeof(from);
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    n = recvmsg(fd, &msg, MSG_TRUNC);
    if (n < 0) {
        const int error = errno;
        if (error == EAGAIN || error == EWOULDBLOCK || error == EINTR) {
            ol_net_req_unclaim(r);
            return 0;
        }
        ol_net_req_finish(r, error, 0);
        return 1;
    }
    (void)ol_net_addr_from_sockaddr(&r->result_addr, (struct sockaddr *)&from, msg.msg_namelen);
    {
        /* `n` is the full datagram length because of MSG_TRUNC; the copied
         * prefix can never exceed the real buffer, so a zero-capacity receive
         * reports count 0 with the true length in `value`. */
        const int64_t full = (int64_t)n;
        const int64_t copied = full > r->size ? r->size : full;

        ol_net_req_seal(r, 0, copied, full);
        ol_ntrace(3, "recvfrom fd=%d full=%lld copied=%lld", fd, (long long)full,
                  (long long)copied);
        return 1;
    }
}

/*
 * One UDP send: exactly one sendto of the whole prepared payload. A short
 * return is reported as the real amount; nothing is aggregated into a second
 * datagram, and a zero-length datagram is a legal send.
 */
static int ol_net_sendto_once(struct ol_net_request *r)
{
    struct ol_net_endpoint *ep = r->endpoint;
    struct sockaddr_storage target;
    socklen_t target_len;
    ssize_t n;
    int fd;

    if (!ol_net_req_try_claim(r)) {
        const int stop = ol_net_req_take_stop(r);
        if (stop != 0) {
            ol_net_req_finish(r, stop, 0);
            return 1;
        }
        return 0;
    }
    if (!r->peer.present) {
        ol_net_req_finish(r, EDESTADDRREQ, 0);
        return 1;
    }
    if (ol_net_addr_to_sockaddr(&r->peer, &target, &target_len) != 0) {
        ol_net_req_finish(r, EAFNOSUPPORT, 0);
        return 1;
    }
    pthread_mutex_lock(&ep->mu);
    fd = ep->fd;
    pthread_mutex_unlock(&ep->mu);
    if (fd < 0) {
        ol_net_req_finish(r, EBADF, 0);
        return 1;
    }
    n = sendto(fd, r->buf, (size_t)r->size, MSG_NOSIGNAL, (const struct sockaddr *)&target,
               target_len);
    if (n < 0) {
        const int error = errno;
        if (error == EAGAIN || error == EWOULDBLOCK || error == EINTR) {
            ol_net_req_unclaim(r);
            return 0;
        }
        ol_net_req_finish(r, error, 0);
        return 1;
    }
    {
        /* The bytes really left, so the amount is recorded either way; a stop
         * that latched first wins only the class. */
        const int64_t sent = (int64_t)n;

        ol_net_req_seal(r, 0, sent, sent);
        ol_ntrace(3, "sendto fd=%d bytes=%lld", fd, (long long)sent);
        return 1;
    }
}

static int ol_net_attempt(struct ol_net_request *r)
{
    switch (r->op) {
        case OL_NET_CONNECT: return ol_net_connect_once(r);
        case OL_NET_ACCEPT: return ol_net_accept_once(r);
        case OL_NET_RECVFROM: return ol_net_recvfrom_once(r);
        case OL_NET_SENDTO: return ol_net_sendto_once(r);
        default: break;
    }
    ol_net_req_finish(r, EINVAL, 0);
    return 1;
}

/* ------------------------------------------------------------------------- */
/* Reactor                                                                   */
/* ------------------------------------------------------------------------- */

/*
 * Decides a request with no attempt in flight. Used when admission is fenced,
 * so every submitted request still yields exactly one record. A socket kept
 * from an interrupted connect is reclaimed here.
 */
static void ol_net_req_cancel_pending(struct ol_net_request *r, int status)
{
    struct ol_net_engine *e = r->engine;
    int fd;

    pthread_mutex_lock(&r->mu);
    if (r->decided || r->claimed) {
        pthread_mutex_unlock(&r->mu);
        return;
    }
    fd = r->fd;
    r->fd = -1;
    r->status = status;
    r->count = 0;
    r->native = 0;
    r->decided = 1;
    pthread_mutex_unlock(&r->mu);
    if (fd >= 0) {
        close(fd);
    }
    ol_net_post(e, r);
}

static void ol_net_round(struct ol_net_engine *e)
{
    struct pollfd *fds = e->fds;
    struct ol_net_request **pending = e->snapshot;
    int npending = 0;
    int nfds = 0;
    int timeout = -1;
    int stopping = 0;
    int broken = 0;
    int wake_index;

    /* Producers only append. This thread alone unlinks undecided requests, so
     * each copied pointer stays owned here until its own dispatch below. */
    pthread_mutex_lock(&e->mu);
    if (e->stopping && e->q_count == 0) {
        pthread_mutex_unlock(&e->mu);
        return;
    }
    stopping = e->stopping;
    broken = e->fault != 0;
    for (struct ol_net_request *r = e->q_head;
         r != NULL && npending < e->snapshot_cap; r = r->q_next) {
        pending[npending++] = r;
    }
    pthread_mutex_unlock(&e->mu);

    if (stopping || broken) {
        timeout = OL_NET_POLL_MS;
    }

    for (int i = 0; i < npending; i++) {
        struct ol_net_request *r = pending[i];
        short events;

        r->poll_index = -1;
        if (r->op == OL_NET_CONNECT) {
            int fd;

            pthread_mutex_lock(&r->mu);
            fd = r->fd;
            pthread_mutex_unlock(&r->mu);
            if (fd < 0) {
                /* No socket yet: attempt in this round so a fresh request
                 * cannot wait for a readiness event that will never come. */
                timeout = 0;
                continue;
            }
            if (nfds >= e->fds_cap) {
                continue;
            }
            r->poll_index = nfds;
            fds[nfds++] = (struct pollfd){.fd = fd, .events = POLLOUT};
            if (!r->tried) {
                timeout = 0;
            }
            continue;
        }
        {
            struct ol_net_endpoint *ep = r->endpoint;
            int fd;

            pthread_mutex_lock(&ep->mu);
            fd = ep->engine == e ? ep->fd : -1;
            if (ep->closing) {
                /* Closure wins over a further attempt: decide it this round. */
                fd = -1;
            }
            if (ep->poll_index < 0 && fd >= 0 && nfds < e->fds_cap) {
                ep->poll_index = nfds;
                fds[nfds++] = (struct pollfd){.fd = fd};
            }
            r->poll_index = fd >= 0 ? ep->poll_index : -1;
            pthread_mutex_unlock(&ep->mu);
            if (r->poll_index < 0) {
                /* No descriptor to wait on: the dispatch below decides it. */
                timeout = 0;
                continue;
            }
            events = (r->op == OL_NET_RECVFROM || r->op == OL_NET_ACCEPT) ? POLLIN : POLLOUT;
            fds[r->poll_index].events |= (short)(events | POLLERR | POLLHUP | POLLNVAL);
            if (!r->tried) {
                timeout = 0;
            }
        }
    }

    wake_index = nfds;
    if (nfds < e->fds_cap) {
        fds[nfds++] = (struct pollfd){
            .fd = broken ? -1 : e->cmd[0],
            .events = POLLIN,
        };
    }

    {
        const int polled = poll(fds, (nfds_t)nfds, timeout);
        const int poll_failed = polled < 0 && errno != EINTR;

        /*
         * The snapshot above predates a blocking poll. A fence latched while
         * this thread was parked must be visible to this round, otherwise a
         * pending connect or accept could still seal a success after stop.
         */
        pthread_mutex_lock(&e->mu);
        if (e->stopping || e->fault != 0) {
            stopping = 1;
        }
        broken = e->fault != 0;
        pthread_mutex_unlock(&e->mu);

        if (poll_failed) {
            /* A hard poll error is not an I/O result; back off, never spin. */
            (void)poll(NULL, 0, OL_NET_POLL_MS);
        }

        /* Drain the command channel; its byte is only a hint. The drain is
         * bounded so a stream of control wakes cannot starve dispatch. */
        if (wake_index < nfds && fds[wake_index].revents != 0) {
            uint8_t drain[32];
            ssize_t n;
            int rounds = 0;

            do {
                n = recv(fds[wake_index].fd, drain, sizeof(drain), MSG_DONTWAIT);
            } while ((n > 0 || (n < 0 && errno == EINTR)) && ++rounds < 16);
            if (n == 0) {
                pthread_mutex_lock(&e->mu);
                ol_net_latch_fault_locked(e, EPIPE);
                pthread_mutex_unlock(&e->mu);
            } else if (errno != EAGAIN && errno != EWOULDBLOCK) {
                const int error = errno;
                pthread_mutex_lock(&e->mu);
                ol_net_latch_fault_locked(e, error);
                pthread_mutex_unlock(&e->mu);
            }
        }

        for (int i = 0; i < npending; i++) {
            struct ol_net_request *r = pending[i];
            short events = 0;
            int ep_closed = 0;

            if (r->endpoint != NULL) {
                pthread_mutex_lock(&r->endpoint->mu);
                r->endpoint->poll_index = -1;
                ep_closed = r->endpoint->closing || r->endpoint->fd < 0;
                pthread_mutex_unlock(&r->endpoint->mu);
            }
            if (ep_closed) {
                /* The caller closed the handle. No syscall is made, and the
                 * class is Closed rather than a fabricated descriptor error. */
                ol_net_req_finish_closed(r);
                continue;
            }
            if (stopping && ol_net_req_take_stop(r) == 0) {
                ol_net_req_cancel_pending(r, OL_NET_CLOSED);
                continue;
            }
            if (ol_net_req_take_stop(r) != 0) {
                /* One attempt is enough: it publishes the stop class at once. */
                (void)ol_net_attempt(r);
                continue;
            }
            if (r->poll_index >= 0) {
                events = (r->op == OL_NET_RECVFROM || r->op == OL_NET_ACCEPT) ? POLLIN : POLLOUT;
                events |= POLLERR | POLLHUP | POLLNVAL;
                if (poll_failed) {
                    /* A failed poll proves nothing about readiness; guessing
                     * here would let a connect publish a not-yet-connected
                     * socket. Only a latched stop may act on failure. */
                    continue;
                }
                if (r->tried && (fds[r->poll_index].revents & events) == 0) {
                    continue;
                }
            }
            r->tried = 1;
            (void)ol_net_attempt(r);
        }
    }
}

/* Caller holds ep->mu. Publish closed only after the real descriptor release. */
static void ol_net_close_endpoint_locked(struct ol_net_endpoint *ep)
{
    int fd = ep->fd;
    if (fd >= 0) {
        (void)close(fd);
        ep->fd = -1;
        ol_ntrace(3, "endpoint closed fd=%d", fd);
    }
}

/*
 * Retires endpoints whose descriptor is no longer needed. A closing endpoint
 * stays open while a request still references it, so a request admitted before
 * the close is never handed a recycled descriptor number.
 */
static void ol_net_reap_endpoints(struct ol_net_engine *e)
{
    struct ol_net_endpoint *ep;

    pthread_mutex_lock(&e->mu);
    for (ep = e->endpoints; ep != NULL; ep = ep->e_next) {
        pthread_mutex_lock(&ep->mu);
        if ((ep->closing || e->stopping) && ep->refs <= 1) {
            ol_net_close_endpoint_locked(ep);
        }
        pthread_mutex_unlock(&ep->mu);
    }
    pthread_mutex_unlock(&e->mu);
}

/* Final pass: no request can still reference a descriptor. */
static void ol_net_close_all_endpoints(struct ol_net_engine *e)
{
    struct ol_net_endpoint *ep;

    pthread_mutex_lock(&e->mu);
    for (ep = e->endpoints; ep != NULL; ep = ep->e_next) {
        pthread_mutex_lock(&ep->mu);
        ep->closing = 1;
        ol_net_close_endpoint_locked(ep);
        pthread_mutex_unlock(&ep->mu);
    }
    pthread_mutex_unlock(&e->mu);
}

static void *ol_net_reactor_main(void *arg)
{
    struct ol_net_engine *e = arg;
    sigset_t block;

    /*
     * SIGPIPE stays blocked on this thread for its whole life. The channel
     * writes also carry MSG_NOSIGNAL, and sockets handed to the caller are
     * written by the stream lane under its own SIGPIPE policy, so no path here
     * can terminate the process.
     */
    sigemptyset(&block);
    sigaddset(&block, SIGPIPE);
    pthread_sigmask(SIG_BLOCK, &block, NULL);

    for (;;) {
        pthread_mutex_lock(&e->mu);
        if (e->stopping && e->q_count == 0) {
            pthread_mutex_unlock(&e->mu);
            break;
        }
        pthread_mutex_unlock(&e->mu);
        ol_net_reap_endpoints(e);
        ol_net_round(e);
    }
    /* Every submitted request is decided here; descriptors are released. */
    ol_net_close_all_endpoints(e);
    /* Wake a dispatcher parked on the completion channel before leaving. */
    pthread_mutex_lock(&e->mu);
#ifdef OL_TEST_PROBES
    int peer_interrupted = 0;
    if (e->test_final_hint_armed) {
        /* Put the actual final send after the managed pre-join fault sample,
         * and interrupt its real peer rather than injecting an errno. */
        while (!e->test_retire_started) {
            pthread_cond_wait(&e->cv, &e->mu);
        }
        peer_interrupted = shutdown(e->test_final_hint_peer, SHUT_RD) == 0;
    }
#endif
    if (!e->armed) {
        e->armed = 1;
#ifdef OL_TEST_PROBES
        const int hint_status = ol_net_write_hint_locked(e, e->out[1]);
        if (e->test_final_hint_armed) {
            uint8_t byte;
            ssize_t count = recv(e->test_final_hint_peer, &byte, sizeof(byte), MSG_DONTWAIT);
            atomic_store(&test_final_hint_peer_read, peer_interrupted && hint_status == -EPIPE ? (int)count : -2);
        }
#else
        (void)ol_net_write_hint_locked(e, e->out[1]);
#endif
    }
    pthread_mutex_unlock(&e->mu);
    return NULL;
}

/* Native manager: waits for real quiescence, joins, retires control. */
static void *ol_net_reap_main(void *arg)
{
    struct ol_net_engine *e = arg;
    int err;

    pthread_mutex_lock(&e->mu);
    /*
     * Real quiescence, not just an empty queue: a record that was taken but not
     * acknowledged still holds its native reservation and its handle, so the
     * join must wait for that ack exactly as the stream lane does.
     */
    while (!e->stopping || e->q_count != 0 || e->done_count != 0 || e->unacked != 0) {
#ifdef OL_TEST_PROBES
        if (e->stopping && !e->q_count && !e->done_count && e->unacked) {
            e->manager_saw_unacked = 1;
        }
#endif
        pthread_cond_wait(&e->cv, &e->mu);
    }
    e->stage = OL_NET_EXIT_QUIESCENT;
    pthread_mutex_unlock(&e->mu);

    err = pthread_join(e->thread, NULL);

    pthread_mutex_lock(&e->mu);
    if (err == 0) {
        e->stage = OL_NET_EXIT_JOINED;
    }
    atomic_store_explicit(&e->exit->join_outcome, err == 0 ? 1 : -err, memory_order_release);
    if (err == 0) {
        while (!e->exit_acked) {
            pthread_cond_wait(&e->cv, &e->mu);
        }
        free(e->exit);
        e->exit = NULL;
        e->stage = OL_NET_EXIT_DESTROYABLE;
        ol_ntrace(3, "exit control retired");
        pthread_cond_broadcast(&e->cv);
    }
    pthread_mutex_unlock(&e->mu);
    return NULL;
}

/* ------------------------------------------------------------------------- */
/* Engine lifetime                                                           */
/* ------------------------------------------------------------------------- */

static int ol_net_engine_enter(struct ol_net_engine *e)
{
    int ok;

    pthread_mutex_lock(&e->mu);
    ok = !e->closed;
    if (ok) {
        e->refs++;
    }
    pthread_mutex_unlock(&e->mu);
    return ok;
}

static void ol_net_engine_leave(struct ol_net_engine *e)
{
    pthread_mutex_lock(&e->mu);
    e->refs--;
    pthread_mutex_unlock(&e->mu);
}

/* One non-blocking, close-on-exec AF_UNIX stream pair. */
static int ol_net_make_channel(int fds[2])
{
    if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0, fds) != 0) {
        return -errno;
    }
    for (int i = 0; i < 2; i++) {
        const int fd_flags = fcntl(fds[i], F_GETFD, 0);
        const int flags = fcntl(fds[i], F_GETFL, 0);

        if (fd_flags < 0 || fcntl(fds[i], F_SETFD, fd_flags | FD_CLOEXEC) < 0 || flags < 0 ||
            fcntl(fds[i], F_SETFL, flags | O_NONBLOCK) < 0) {
            const int error = -errno;
            close(fds[0]);
            close(fds[1]);
            return error;
        }
    }
    return 0;
}

static void ol_net_engine_free(struct ol_net_engine *e)
{
    free(e->snapshot);
    free(e->fds);
    free(e->exit);
    free(e);
}

void *ol_net_new(int64_t request_capacity, int64_t payload_capacity, int32_t *error)
{
    struct ol_net_engine *e;
    pthread_attr_t attrs;
    int cmd[2] = {-1, -1};
    int out[2] = {-1, -1};
    int rc;

    if (error != NULL) {
        *error = 0;
    }
    if (request_capacity <= 0 || request_capacity > OL_NET_MAX_REQUESTS || payload_capacity < 0) {
        if (error != NULL) {
            *error = -EINVAL;
        }
        errno = EINVAL;
        return NULL;
    }
    e = calloc(1, sizeof(*e));
    if (e == NULL) {
        if (error != NULL) {
            *error = -ENOMEM;
        }
        errno = ENOMEM;
        return NULL;
    }
    e->request_capacity = request_capacity;
    e->payload_capacity = payload_capacity;
    e->snapshot_cap = (int)request_capacity;
    /* One poll entry per request at most, plus the command channel. */
    e->fds_cap = e->snapshot_cap + 1;
    e->snapshot = calloc((size_t)e->snapshot_cap, sizeof(*e->snapshot));
    e->fds = calloc((size_t)e->fds_cap, sizeof(*e->fds));
    e->exit = calloc(1, sizeof(*e->exit));
    if (e->snapshot == NULL || e->fds == NULL || e->exit == NULL) {
        ol_net_engine_free(e);
        if (error != NULL) {
            *error = -ENOMEM;
        }
        errno = ENOMEM;
        return NULL;
    }
    rc = pthread_mutex_init(&e->mu, NULL);
    if (rc != 0) {
        ol_net_engine_free(e);
        if (error != NULL) {
            *error = -rc;
        }
        errno = rc;
        return NULL;
    }
    rc = pthread_cond_init(&e->cv, NULL);
    if (rc != 0) {
        pthread_mutex_destroy(&e->mu);
        ol_net_engine_free(e);
        if (error != NULL) {
            *error = -rc;
        }
        errno = rc;
        return NULL;
    }
    rc = ol_net_make_channel(cmd);
    if (rc == 0) {
        rc = ol_net_make_channel(out);
    }
    if (rc != 0) {
        if (cmd[0] >= 0) {
            close(cmd[0]);
            close(cmd[1]);
        }
        pthread_cond_destroy(&e->cv);
        pthread_mutex_destroy(&e->mu);
        ol_net_engine_free(e);
        if (error != NULL) {
            *error = rc;
        }
        errno = -rc;
        return NULL;
    }
    e->cmd[0] = cmd[0];
    e->cmd[1] = cmd[1];
    e->out[0] = out[0];
    e->out[1] = out[1];
    atomic_store_explicit(&e->exit->join_outcome, 0, memory_order_relaxed);

    rc = pthread_attr_init(&attrs);
    if (rc == 0) {
        rc = pthread_create(&e->thread, &attrs, ol_net_reactor_main, e);
        pthread_attr_destroy(&attrs);
    }
    if (rc != 0) {
        close(cmd[0]);
        close(cmd[1]);
        close(out[0]);
        close(out[1]);
        pthread_cond_destroy(&e->cv);
        pthread_mutex_destroy(&e->mu);
        ol_net_engine_free(e);
        if (error != NULL) {
            *error = -rc;
        }
        errno = rc;
        return NULL;
    }
    rc = pthread_attr_init(&attrs);
    if (rc == 0) {
        rc = pthread_attr_setdetachstate(&attrs, PTHREAD_CREATE_DETACHED);
        if (rc == 0) {
            pthread_t reaper;
            rc = pthread_create(&reaper, &attrs, ol_net_reap_main, e);
        }
        pthread_attr_destroy(&attrs);
    }
    if (rc != 0) {
        /* Without the manager nothing else can join this reactor. */
        pthread_mutex_lock(&e->mu);
        e->stopping = 1;
        (void)ol_net_cmd_wake_locked(e);
        pthread_mutex_unlock(&e->mu);
        (void)pthread_join(e->thread, NULL);
        close(cmd[0]);
        close(cmd[1]);
        close(out[0]);
        close(out[1]);
        pthread_cond_destroy(&e->cv);
        pthread_mutex_destroy(&e->mu);
        ol_net_engine_free(e);
        if (error != NULL) {
            *error = -rc;
        }
        errno = rc;
        return NULL;
    }
    ol_ntrace(3, "engine started capacity=%lld payload=%lld cmd=%d/%d out=%d/%d",
              (long long)request_capacity, (long long)payload_capacity, cmd[0], cmd[1], out[0],
              out[1]);
    return e;
}

int32_t ol_net_take_wake_fd(void *engine)
{
    struct ol_net_engine *e = engine;
    int fd;

    if (e == NULL || !ol_net_engine_enter(e)) {
        return -EBADF;
    }
    pthread_mutex_lock(&e->mu);
    fd = e->out_taken ? -1 : e->out[0];
    if (fd >= 0) {
#ifdef OL_TEST_PROBES
        if (atomic_exchange(&test_break_final_hint, 0)) {
            int peer = fcntl(fd, F_DUPFD_CLOEXEC, 0);
            if (peer < 0) {
                const int error = -errno;
                pthread_mutex_unlock(&e->mu);
                ol_net_engine_leave(e);
                return error;
            }
            e->test_final_hint_peer = peer;
            e->test_final_hint_armed = 1;
        }
#endif
        e->out[0] = -1;
        e->out_taken = 1;
    }
    pthread_mutex_unlock(&e->mu);
    ol_net_engine_leave(e);
    if (fd < 0) {
        return -EBADF;
    }
    return fd;
}

/* ------------------------------------------------------------------------- */
/* Endpoints                                                                 */
/* ------------------------------------------------------------------------- */

static void *ol_net_open_endpoint(void *engine, const uint8_t *octets, int32_t family, int32_t port,
                                  int32_t scope_id, int32_t backlog, int kind, int32_t *error)
{
    struct ol_net_engine *e = engine;
    struct sockaddr_storage bind_addr;
    struct sockaddr_storage bound;
    struct ol_net_addr requested;
    struct ol_net_endpoint *ep;
    socklen_t bind_len = 0;
    socklen_t bound_len = (socklen_t)sizeof(bound);
    int octets_count;
    int fd;

    if (error != NULL) {
        *error = 0;
    }
    if (e == NULL || octets == NULL) {
        if (error != NULL) {
            *error = -EINVAL;
        }
        errno = EINVAL;
        return NULL;
    }
    octets_count = ol_net_family_octets(family);
    if (octets_count < 0 || port < 0 || port > 65535) {
        if (error != NULL) {
            *error = -EINVAL;
        }
        errno = EINVAL;
        return NULL;
    }
    ol_net_addr_clear(&requested);
    requested.present = 1;
    requested.family = family;
    requested.port = port;
    requested.scope_id = scope_id;
    memcpy(requested.octets, octets, (size_t)octets_count);
    if (ol_net_addr_to_sockaddr(&requested, &bind_addr, &bind_len) != 0) {
        if (error != NULL) {
            *error = -EAFNOSUPPORT;
        }
        errno = EAFNOSUPPORT;
        return NULL;
    }
    if (!ol_net_engine_enter(e)) {
        if (error != NULL) {
            *error = -EBADF;
        }
        errno = EBADF;
        return NULL;
    }
    /* Endpoint handles share the request cap: one handle, one slot. */
    pthread_mutex_lock(&e->mu);
    if (e->stopping || e->closed || e->live_count >= (int)e->request_capacity) {
        pthread_mutex_unlock(&e->mu);
        ol_net_engine_leave(e);
        if (error != NULL) {
            *error = -EBUSY;
        }
        errno = EBUSY;
        return NULL;
    }
    e->live_count++;
    pthread_mutex_unlock(&e->mu);

    fd = socket(ol_net_family_sock(family),
                (kind == OL_NET_ACCEPT ? SOCK_STREAM : SOCK_DGRAM) | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd < 0) {
        const int failure = errno;

        pthread_mutex_lock(&e->mu);
        e->live_count--;
        pthread_cond_broadcast(&e->cv);
        pthread_mutex_unlock(&e->mu);
        ol_net_engine_leave(e);
        if (error != NULL) {
            *error = -failure;
        }
        errno = failure;
        return NULL;
    }
    {
        int on = 1;
        (void)setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, (socklen_t)sizeof(on));
    }
    if (bind(fd, (const struct sockaddr *)&bind_addr, bind_len) != 0 ||
        (kind == OL_NET_ACCEPT && listen(fd, backlog) != 0)) {
        const int failure = errno;

        close(fd);
        pthread_mutex_lock(&e->mu);
        e->live_count--;
        pthread_cond_broadcast(&e->cv);
        pthread_mutex_unlock(&e->mu);
        ol_net_engine_leave(e);
        if (error != NULL) {
            *error = -failure;
        }
        errno = failure;
        return NULL;
    }
    ep = calloc(1, sizeof(*ep));
    if (ep == NULL || pthread_mutex_init(&ep->mu, NULL) != 0) {
        free(ep);
        close(fd);
        pthread_mutex_lock(&e->mu);
        e->live_count--;
        pthread_cond_broadcast(&e->cv);
        pthread_mutex_unlock(&e->mu);
        ol_net_engine_leave(e);
        if (error != NULL) {
            *error = -ENOMEM;
        }
        errno = ENOMEM;
        return NULL;
    }
    ep->tag = OL_NET_TAG_ENDPOINT;
    ep->engine = e;
    ep->fd = fd;
    ep->kind = kind;
    ep->refs = 1;
    ep->poll_index = -1;
    /* The kernel's own view, so an ephemeral port is reported truthfully. */
    if (getsockname(fd, (struct sockaddr *)&bound, &bound_len) != 0 ||
        ol_net_addr_from_sockaddr(&ep->local, (struct sockaddr *)&bound, bound_len) != 0) {
        ol_net_addr_clear(&ep->local);
    }
    pthread_mutex_lock(&e->mu);
    if (e->stopping || e->closed) {
        /*
         * Admission was fenced while this socket was being built. Publishing
         * here would create an endpoint no scan will ever retire, so the
         * socket is released and the slot returned under the same lock.
         */
        pthread_mutex_unlock(&e->mu);
        pthread_mutex_destroy(&ep->mu);
        free(ep);
        close(fd);
        pthread_mutex_lock(&e->mu);
        e->live_count--;
        pthread_cond_broadcast(&e->cv);
        pthread_mutex_unlock(&e->mu);
        ol_net_engine_leave(e);
        if (error != NULL) {
            *error = -ECANCELED;
        }
        errno = ECANCELED;
        return NULL;
    }
    ep->e_next = e->endpoints;
    e->endpoints = ep;
    pthread_mutex_unlock(&e->mu);
    ol_net_engine_leave(e);
    ol_ntrace(3, "endpoint opened fd=%d kind=%d port=%d", fd, kind, ep->local.port);
    return ep;
}

void *ol_net_listener(void *engine, const uint8_t *octets, int32_t family, int32_t port,
                      int32_t scope_id, int32_t backlog, int32_t *error)
{
    if (backlog <= 0) {
        if (error != NULL) {
            *error = -EINVAL;
        }
        errno = EINVAL;
        return NULL;
    }
    return ol_net_open_endpoint(engine, octets, family, port, scope_id, backlog, OL_NET_ACCEPT,
                                error);
}

void *ol_net_datagram(void *engine, const uint8_t *octets, int32_t family, int32_t port,
                      int32_t scope_id, int32_t *error)
{
    return ol_net_open_endpoint(engine, octets, family, port, scope_id, 0, OL_NET_RECVFROM, error);
}

int32_t ol_net_endpoint_close(void *endpoint)
{
    struct ol_net_endpoint *ep = endpoint;
    struct ol_net_engine *e;

    if (ep == NULL || ep->tag != OL_NET_TAG_ENDPOINT) {
        return -EINVAL;
    }
    e = ep->engine;
    /*
     * Pin before the descriptor becomes invisible. Otherwise an observer can
     * see `closed`, free the endpoint, complete the engine teardown and free
     * the engine while this call is still running.
     */
    if (!ol_net_engine_enter(e)) {
        return -EBADF;
    }
    pthread_mutex_lock(&ep->mu);
    ep->closing = 1;
    if (ep->refs <= 1) {
        ol_net_close_endpoint_locked(ep);
    }
    pthread_mutex_unlock(&ep->mu);
    /*
     * A pending request against this endpoint will never see readiness again,
     * so the close must wake the reactor itself; the decision is made there
     * under the request lock and without any system call.
     */
    pthread_mutex_lock(&e->mu);
    (void)ol_net_cmd_wake_locked(e);
    pthread_mutex_unlock(&e->mu);
    ol_net_engine_leave(e);
    return 0;
}

int32_t ol_net_endpoint_closed(void *endpoint)
{
    struct ol_net_endpoint *ep = endpoint;
    struct ol_net_engine *e;
    int closed;

    if (ep == NULL || ep->tag != OL_NET_TAG_ENDPOINT) {
        return 0;
    }
    /*
     * The observation is pinned like every other handle call: a concurrent
     * final teardown may free this block right after a caller's last
     * observation, and reading `ep->mu` unpinned would touch retired memory.
     */
    e = ep->engine;
    if (!ol_net_engine_enter(e)) {
        return 0;
    }
    pthread_mutex_lock(&ep->mu);
    closed = ep->fd < 0;
    pthread_mutex_unlock(&ep->mu);
    ol_net_engine_leave(e);
    return closed;
}

int32_t ol_net_endpoint_free(void *endpoint)
{
    struct ol_net_endpoint *ep = endpoint;
    struct ol_net_engine *e;
    struct ol_net_endpoint **slot;
    int fd = -1;
    int refs;

    if (ep == NULL || ep->tag != OL_NET_TAG_ENDPOINT) {
        return -EINVAL;
    }
    e = ep->engine;
    if (!ol_net_engine_enter(e)) {
        return -EBADF;
    }
    /*
     * Check and unlink in one critical section, in the same order staging uses
     * (engine lock, then endpoint lock). A staged request increments `refs`
     * under the engine lock, so a free that only inspected `refs` earlier could
     * be overtaken: the endpoint would be released while a live request still
     * referenced it. After a successful free the caller no longer has a handle.
     */
    pthread_mutex_lock(&e->mu);
    pthread_mutex_lock(&ep->mu);
    fd = ep->fd;
    refs = ep->refs;
    {
        int found = 0;

        for (slot = &e->endpoints; *slot != NULL; slot = &(*slot)->e_next) {
            if (*slot == ep) {
                found = 1;
                break;
            }
        }
        if (fd >= 0 || refs > 1 || !found) {
            pthread_mutex_unlock(&ep->mu);
            pthread_mutex_unlock(&e->mu);
            ol_net_engine_leave(e);
            return (fd >= 0 || refs > 1) ? -EBUSY : -EINVAL;
        }
        *slot = ep->e_next;
    }
    pthread_mutex_unlock(&ep->mu);
    e->live_count--;
    pthread_cond_broadcast(&e->cv);
    pthread_mutex_unlock(&e->mu);
    ol_net_engine_leave(e);
    pthread_mutex_destroy(&ep->mu);
    free(ep);
    return 0;
}

/* ------------------------------------------------------------------------- */
/* Requests                                                                  */
/* ------------------------------------------------------------------------- */

int64_t ol_net_request_overhead(void) { return (int64_t)sizeof(struct ol_net_request); }

/*
 * Every staging refusal goes through one place so the reported status and the
 * mirrored errno can never disagree. The status is the contract; errno exists
 * only for native debugging.
 */
/* Positive staging refusals; the public header publishes their negatives. */
#define OL_NET_REFUSE_LIMIT 7 /* == E2BIG */

static void *ol_net_prepare_refuse(int32_t *error, int code)
{
    if (error != NULL) {
        *error = -code;
    }
    errno = code;
    return NULL;
}

void *ol_net_prepare(void *engine, int32_t op, void *endpoint, int64_t size, int64_t key,
                     int32_t *error)
{
    struct ol_net_engine *e = engine;
    struct ol_net_endpoint *ep = endpoint;
    struct ol_net_request *r;

    if (error != NULL) {
        *error = 0;
    }
    if (e == NULL || !ol_net_op_valid(op) || size < 0) {
        return ol_net_prepare_refuse(error, EINVAL);
    }
    if (ol_net_op_uses_endpoint(op)) {
        /* Only a datagram operation carries payload bytes. */
        if (ep == NULL || ep->tag != OL_NET_TAG_ENDPOINT) {
            return ol_net_prepare_refuse(error, EINVAL);
        }
        if (op == OL_NET_ACCEPT && size != 0) {
            return ol_net_prepare_refuse(error, EINVAL);
        }
    } else {
        /* Connect produces a descriptor and carries no payload. */
        if (ep != NULL || size != 0) {
            return ol_net_prepare_refuse(error, EINVAL);
        }
    }
    /* Pin the engine before touching the handle: another thread may be
     * freeing that endpoint, and only a pinned engine keeps this call's
     * reference from racing the final teardown. */
    if (!ol_net_engine_enter(e)) {
        return ol_net_prepare_refuse(error, EBADF);
    }
    if (ep != NULL) {
        /*
         * Identity is read under the endpoint's own lock: a caller may stage
         * against a handle of another engine, and a torn read here could admit
         * a request whose endpoint is not this engine's. Refusing leaves both
         * engines untouched, so misuse can never steal another engine's slot.
         */
        int foreign;

        pthread_mutex_lock(&ep->mu);
        foreign = ep->tag != OL_NET_TAG_ENDPOINT || ep->engine != e ||
                  (op == OL_NET_ACCEPT ? ep->kind != OL_NET_ACCEPT : ep->kind != OL_NET_RECVFROM);
        pthread_mutex_unlock(&ep->mu);
        if (foreign) {
            ol_net_engine_leave(e);
            return ol_net_prepare_refuse(error, EINVAL);
        }
    }
    /* The total budget is immutable. Waiting for a slot cannot make an
     * oversized datagram fit; reject it before allocating request storage. */
    if (size > e->payload_capacity) {
        ol_net_engine_leave(e);
        return ol_net_prepare_refuse(error, OL_NET_REFUSE_LIMIT);
    }
    r = calloc(1, sizeof(*r));
    if (r != NULL && pthread_mutex_init(&r->mu, NULL) != 0) {
        free(r);
        r = NULL;
    }
    if (r == NULL) {
        ol_net_engine_leave(e);
        return ol_net_prepare_refuse(error, ENOMEM);
    }
    r->tag = OL_NET_TAG_REQUEST;
    r->engine = e;
    r->op = op;
    r->size = size;
    r->key = key;
    r->fd = -1;
    r->poll_index = -1;

    pthread_mutex_lock(&e->mu);
    if (e->stopping || e->closed) {
        pthread_mutex_unlock(&e->mu);
        pthread_mutex_destroy(&r->mu);
        free(r);
        ol_net_engine_leave(e);
        return ol_net_prepare_refuse(error, ECANCELED);
    }
    /* Subtraction is safe after the permanent limit check above. */
    if (e->live_count >= (int)e->request_capacity || size > e->payload_capacity - e->payload) {
        pthread_mutex_unlock(&e->mu);
        pthread_mutex_destroy(&r->mu);
        free(r);
        ol_net_engine_leave(e);
        return ol_net_prepare_refuse(error, EBUSY);
    }
    if (ep != NULL) {
        /* Bind while the engine lock is held: no close can slip in between. */
        pthread_mutex_lock(&ep->mu);
        const int usable = ep->fd >= 0 && !ep->closing;
        if (usable) {
            ep->refs++;
            r->endpoint = ep;
        }
        pthread_mutex_unlock(&ep->mu);
        if (!usable) {
            pthread_mutex_unlock(&e->mu);
            pthread_mutex_destroy(&r->mu);
            free(r);
            ol_net_engine_leave(e);
            return ol_net_prepare_refuse(error, EBADF);
        }
    }
    e->live_count++;
    e->handles++;
    e->payload += size;
    pthread_mutex_unlock(&e->mu);

    if (size > 0) {
        r->buf = malloc((size_t)size);
        if (r->buf == NULL) {
            pthread_mutex_lock(&e->mu);
            e->live_count--;
            e->payload -= size;
            pthread_cond_broadcast(&e->cv);
            pthread_mutex_unlock(&e->mu);
            if (ep != NULL) {
                pthread_mutex_lock(&ep->mu);
                ep->refs--;
                pthread_mutex_unlock(&ep->mu);
            }
            pthread_mutex_destroy(&r->mu);
            free(r);
            ol_net_engine_leave(e);
            return ol_net_prepare_refuse(error, ENOMEM);
        }
    }
    ol_net_engine_leave(e);
    ol_ntrace(3, "prepared key=%lld op=%d size=%lld", (long long)key, op, (long long)size);
    return r;
}

int32_t ol_net_request_peer(void *request, const uint8_t *octets, int32_t family, int32_t port,
                            int32_t scope_id)
{
    struct ol_net_request *r = request;
    int octets_count;

    if (r == NULL || r->tag != OL_NET_TAG_REQUEST || octets == NULL) {
        return -EINVAL;
    }
    octets_count = ol_net_family_octets(family);
    if (octets_count < 0 || port < 0 || port > 65535) {
        return -EINVAL;
    }
    pthread_mutex_lock(&r->mu);
    if (r->submitted || r->decided) {
        pthread_mutex_unlock(&r->mu);
        return -EBUSY;
    }
    if (r->op != OL_NET_CONNECT && r->op != OL_NET_SENDTO) {
        pthread_mutex_unlock(&r->mu);
        return -EINVAL;
    }
    ol_net_addr_clear(&r->peer);
    r->peer.present = 1;
    r->peer.family = family;
    r->peer.port = port;
    r->peer.scope_id = scope_id;
    memcpy(r->peer.octets, octets, (size_t)octets_count);
    pthread_mutex_unlock(&r->mu);
    return 0;
}

uint8_t *ol_net_request_buffer(void *request)
{
    struct ol_net_request *r = request;

    if (r == NULL || r->tag != OL_NET_TAG_REQUEST) {
        return NULL;
    }
    return r->buf;
}

int32_t ol_net_submit(void *engine, void *request)
{
    struct ol_net_engine *e = engine;
    struct ol_net_request *r = request;
    int64_t trace_key;
    int trace_op;

    if (e == NULL || r == NULL || r->tag != OL_NET_TAG_REQUEST || r->engine != e) {
        return -EINVAL;
    }
    if (!ol_net_engine_enter(e)) {
        return -EBADF;
    }
    pthread_mutex_lock(&e->mu);
    pthread_mutex_lock(&r->mu);
    if (e->stopping || e->closed) {
        pthread_mutex_unlock(&r->mu);
        pthread_mutex_unlock(&e->mu);
        ol_net_engine_leave(e);
        return -ECANCELED;
    }
    if (r->submitted) {
        pthread_mutex_unlock(&r->mu);
        pthread_mutex_unlock(&e->mu);
        ol_net_engine_leave(e);
        return -EBUSY;
    }
    if ((r->op == OL_NET_CONNECT || r->op == OL_NET_SENDTO) && !r->peer.present) {
        pthread_mutex_unlock(&r->mu);
        pthread_mutex_unlock(&e->mu);
        ol_net_engine_leave(e);
        return -EINVAL;
    }
    if (r->endpoint != NULL) {
        struct ol_net_endpoint *ep = r->endpoint;
        int usable;

        pthread_mutex_lock(&ep->mu);
        usable = ep->fd >= 0 && !ep->closing;
        pthread_mutex_unlock(&ep->mu);
        if (!usable) {
            pthread_mutex_unlock(&r->mu);
            pthread_mutex_unlock(&e->mu);
            ol_net_engine_leave(e);
            return -ECANCELED;
        }
    }
    r->submitted = 1;
    r->q_next = NULL;
    if (e->q_tail == NULL) {
        e->q_head = r;
    } else {
        e->q_tail->q_next = r;
    }
    e->q_tail = r;
    e->q_count++;
    /* The wake happens before the reactor can decide and seal this request. */
    (void)ol_net_cmd_wake_locked(e);
    trace_key = r->key;
    trace_op = r->op;
    pthread_mutex_unlock(&r->mu);
    pthread_mutex_unlock(&e->mu);
    ol_net_engine_leave(e);
    ol_ntrace(3, "submit key=%lld op=%d", (long long)trace_key, trace_op);
    return 0;
}

int32_t ol_net_request_stop(void *request, int32_t stop_code)
{
    struct ol_net_request *r = request;
    struct ol_net_engine *e;
    int applied = 0;

    if (r == NULL || r->tag != OL_NET_TAG_REQUEST || stop_code >= 0) {
        return -EINVAL;
    }
    e = r->engine;
    pthread_mutex_lock(&e->mu);
    pthread_mutex_lock(&r->mu);
    if (!r->decided && r->stop_code == 0) {
        r->stop_code = stop_code;
        applied = 1;
        if (r->submitted) {
            (void)ol_net_cmd_wake_locked(e);
        }
    }
    pthread_mutex_unlock(&r->mu);
    pthread_mutex_unlock(&e->mu);
    ol_ntrace(3, "stop offer key=%lld status=%d won=%d", (long long)r->key, stop_code, applied);
    return applied;
}

void *ol_net_take(void *engine)
{
    struct ol_net_engine *e = engine;
    struct ol_net_request *r;

    if (e == NULL) {
        return NULL;
    }
    pthread_mutex_lock(&e->mu);
    r = e->done_head;
    if (r != NULL) {
        e->done_head = r->q_next;
        if (e->done_head == NULL) {
            e->done_tail = NULL;
        }
        e->done_count--;
        r->q_next = NULL;
        pthread_mutex_lock(&r->mu);
        r->taken = 1;
        pthread_mutex_unlock(&r->mu);
        e->unacked++;
        /* The hint still covers a non-empty queue; disarm so the last record
         * of this batch arms again after the empty observation. */
        if (e->done_head == NULL) {
            e->armed = 0;
        }
    } else {
        /* Re-arm only after a genuinely empty observation, under the same lock
         * the producers arm under: a record queued after this always wakes. */
        e->armed = 0;
    }
    pthread_mutex_unlock(&e->mu);
    return r;
}

/*
 * Returns and consumes the report of the first hard channel error as a
 * negative errno, or 0. The latch itself stays set for the engine's lifetime,
 * so the channel is never mistaken for healthy afterwards, while repeated
 * polls do not repeat the report and no queued record is ever discarded.
 */
int32_t ol_net_take_fault(void *engine)
{
    struct ol_net_engine *e = engine;
    int fault;

    if (e == NULL) {
        return 0;
    }
    pthread_mutex_lock(&e->mu);
    fault = e->fault_reported ? 0 : e->fault;
    if (fault != 0) {
        e->fault_reported = 1;
    }
    pthread_mutex_unlock(&e->mu);
    return fault > 0 ? -fault : fault;
}

int32_t ol_net_result_status(void *request)
{
    struct ol_net_request *r = request;
    int status;

    if (r == NULL || r->tag != OL_NET_TAG_REQUEST) {
        return OL_NET_NOT_DECIDED;
    }
    pthread_mutex_lock(&r->mu);
    status = r->decided ? r->status : OL_NET_NOT_DECIDED;
    pthread_mutex_unlock(&r->mu);
    return status;
}

int64_t ol_net_result_count(void *request)
{
    struct ol_net_request *r = request;
    int64_t count;

    if (r == NULL || r->tag != OL_NET_TAG_REQUEST) {
        return 0;
    }
    pthread_mutex_lock(&r->mu);
    count = r->decided ? r->count : 0;
    pthread_mutex_unlock(&r->mu);
    return count;
}

int64_t ol_net_result_value(void *request)
{
    struct ol_net_request *r = request;
    int64_t value;

    if (r == NULL || r->tag != OL_NET_TAG_REQUEST) {
        return 0;
    }
    pthread_mutex_lock(&r->mu);
    value = r->decided ? r->value : 0;
    pthread_mutex_unlock(&r->mu);
    return value;
}

int32_t ol_net_result_native(void *request)
{
    struct ol_net_request *r = request;
    int native;

    if (r == NULL || r->tag != OL_NET_TAG_REQUEST) {
        return 0;
    }
    pthread_mutex_lock(&r->mu);
    native = r->native;
    pthread_mutex_unlock(&r->mu);
    return native;
}

int32_t ol_net_take_fd(void *request)
{
    struct ol_net_request *r = request;
    int fd;

    if (r == NULL || r->tag != OL_NET_TAG_REQUEST) {
        return -EINVAL;
    }
    pthread_mutex_lock(&r->mu);
    if (!r->decided || r->fd < 0 || r->fd_taken) {
        pthread_mutex_unlock(&r->mu);
        return -ENOENT;
    }
    fd = r->fd;
    r->fd = -1;
    r->fd_taken = 1;
    pthread_mutex_unlock(&r->mu);
    ol_ntrace(3, "fd transferred key=%lld fd=%d", (long long)r->key, fd);
    return fd;
}

int32_t ol_net_ack(void *engine, void *request)
{
    struct ol_net_engine *e = engine;
    struct ol_net_request *r = request;
    struct ol_net_endpoint *ep;
    int64_t payload;
    int fd;

    if (e == NULL || r == NULL || r->tag != OL_NET_TAG_REQUEST || r->engine != e) {
        return -EINVAL;
    }
    ep = r->endpoint;
    pthread_mutex_lock(&e->mu);
    pthread_mutex_lock(&r->mu);
    /*
     * A record must be taken before it is acknowledged. The reactor seals a
     * request and then queues it, so allowing ack first would let the caller
     * ack, free and unlock while the record still sits in the ready queue.
     */
    if (r->acked || !r->submitted || !r->decided || !r->taken) {
        pthread_mutex_unlock(&r->mu);
        pthread_mutex_unlock(&e->mu);
        return -EINVAL;
    }
    r->acked = 1;
    e->unacked--;
    payload = r->size;
    fd = r->fd;
    r->fd = -1;
    pthread_mutex_unlock(&r->mu);
    e->live_count--;
    e->payload -= payload;
    pthread_cond_broadcast(&e->cv);
    if (ep != NULL) {
        int closing;

        /* Held under e->mu: the endpoint cannot be freed while referenced. */
        pthread_mutex_lock(&ep->mu);
        ep->refs--;
        closing = ep->closing && ep->refs <= 1;
        pthread_mutex_unlock(&ep->mu);
        if (closing) {
            /* The last request retired: the reactor may now finish the close,
             * and it has to be told because its poll is already parked. */
            (void)ol_net_cmd_wake_locked(e);
        }
    }
    pthread_mutex_unlock(&e->mu);
    if (fd >= 0) {
        /* A socket nobody took retires with the original request. */
        close(fd);
    }
    ol_ntrace(3, "acked key=%lld", (long long)r->key);
    return 0;
}

int32_t ol_net_free(void *request)
{
    struct ol_net_request *r = request;
    struct ol_net_engine *e;
    struct ol_net_endpoint *ep;
    int fd;
    int submitted;
    int acked;

    if (r == NULL || r->tag != OL_NET_TAG_REQUEST) {
        return -EINVAL;
    }
    e = r->engine;
    ep = r->endpoint;
    pthread_mutex_lock(&e->mu);
    pthread_mutex_lock(&r->mu);
    submitted = r->submitted;
    acked = r->acked;
    fd = -1;
    /* A submitted request that was not acked still owns its state. Refusing
     * here must not disturb the descriptor the reactor may still be using. */
    if (submitted && !acked) {
        pthread_mutex_unlock(&r->mu);
        pthread_mutex_unlock(&e->mu);
        return -EBUSY;
    }
    fd = r->fd;
    r->fd = -1;
    pthread_mutex_unlock(&r->mu);
    if (!submitted) {
        /* Roll the staging reservation back exactly once. */
        e->live_count--;
        e->payload -= r->size;
        pthread_cond_broadcast(&e->cv);
    }
    e->handles--;
    if (!submitted && ep != NULL) {
        int closing;

        pthread_mutex_lock(&ep->mu);
        ep->refs--;
        closing = ep->closing && ep->refs <= 1;
        pthread_mutex_unlock(&ep->mu);
        if (closing) {
            (void)ol_net_cmd_wake_locked(e);
        }
    }
    pthread_cond_broadcast(&e->cv);
    pthread_mutex_unlock(&e->mu);
    if (fd >= 0) {
        close(fd);
    }
    pthread_mutex_destroy(&r->mu);
    if (r->buf != NULL) {
        free(r->buf);
    }
    free(r);
    return 0;
}

/* ------------------------------------------------------------------------- */
/* Address reporting                                                         */
/* ------------------------------------------------------------------------- */

/*
 * One entry point, two handle kinds. Both handles begin with a discriminator
 * of this module's own making, so a live handle is dispatched safely. `which`
 * selects the local socket address or the peer/source address; the result is
 * plain IP octets plus [length, port, scopeId], never a sockaddr.
 */
int32_t ol_net_address(void *handle, int32_t which, uint8_t *octets, int32_t capacity,
                       int32_t *family, int32_t *port, int32_t *scope_id)
{
    struct ol_net_addr addr;
    int count;

    if (handle == NULL || octets == NULL ||
        (which != OL_NET_ADDR_LOCAL && which != OL_NET_ADDR_PEER)) {
        return -EINVAL;
    }
    memset(&addr, 0, sizeof(addr));
    {
        const int32_t tag = *(const int32_t *)handle;

        if (tag == OL_NET_TAG_ENDPOINT) {
            struct ol_net_endpoint *ep = handle;

            pthread_mutex_lock(&ep->mu);
            addr = ep->local;
            pthread_mutex_unlock(&ep->mu);
        } else if (tag == OL_NET_TAG_REQUEST) {
            struct ol_net_request *r = handle;

            pthread_mutex_lock(&r->mu);
            if (which == OL_NET_ADDR_LOCAL) {
                addr = r->local_addr;
            } else {
                addr = r->result_addr.present ? r->result_addr : r->peer;
            }
            pthread_mutex_unlock(&r->mu);
        } else {
            return -EINVAL;
        }
    }
    if (!addr.present) {
        if (family != NULL) {
            *family = 0;
        }
        if (port != NULL) {
            *port = 0;
        }
        if (scope_id != NULL) {
            *scope_id = 0;
        }
        return 0;
    }
    count = ol_net_family_octets(addr.family);
    if (count < 0) {
        return -EAFNOSUPPORT;
    }
    if (capacity < count) {
        return -ERANGE;
    }
    memcpy(octets, addr.octets, (size_t)count);
    if (family != NULL) {
        *family = addr.family;
    }
    if (port != NULL) {
        *port = addr.port;
    }
    if (scope_id != NULL) {
        *scope_id = addr.scope_id;
    }
    return count;
}

/* ------------------------------------------------------------------------- */
/* Stop and exit handshake                                                   */
/* ------------------------------------------------------------------------- */

void ol_net_stop(void *engine)
{
    struct ol_net_engine *e = engine;
    struct ol_net_endpoint *ep;

    if (e == NULL) {
        return;
    }
    pthread_mutex_lock(&e->mu);
    e->stopping = 1;
    for (ep = e->endpoints; ep != NULL; ep = ep->e_next) {
        pthread_mutex_lock(&ep->mu);
        ep->closing = 1;
        pthread_mutex_unlock(&ep->mu);
    }
    (void)ol_net_cmd_wake_locked(e);
    pthread_cond_broadcast(&e->cv);
    pthread_mutex_unlock(&e->mu);
    ol_ntrace(3, "admission fenced");
}

void *ol_net_request_shutdown(void *engine)
{
    struct ol_net_engine *e = engine;
    void *control;

    if (e == NULL) {
        return NULL;
    }
    ol_net_stop(engine);
    pthread_mutex_lock(&e->mu);
#ifdef OL_TEST_PROBES
    if (e->test_final_hint_armed) {
        e->test_retire_started = 1;
        pthread_cond_broadcast(&e->cv);
    }
#endif
    control = e->exit;
    pthread_mutex_unlock(&e->mu);
    return control;
}

int32_t ol_net_exit_outcome(void *exit_control)
{
    struct ol_net_exit *state = exit_control;

    if (state == NULL) {
        return -EINVAL;
    }
    return atomic_load_explicit(&state->join_outcome, memory_order_acquire);
}

int32_t ol_net_exit_stage(void *engine)
{
    struct ol_net_engine *e = engine;
    int stage;

    if (e == NULL) {
        return OL_NET_EXIT_RUNNING;
    }
    pthread_mutex_lock(&e->mu);
    stage = e->stage;
    pthread_mutex_unlock(&e->mu);
    return stage;
}

#ifdef OL_TEST_PROBES
/*
 * Qualification only: makes the next completion-lane write break its reader and
 * so the next control wake fails with EPIPE and the production fault latch runs.
 * The completion lane is deliberately untouched: the EOF the caller's adopted
 * reader sees must come from the production path, not from this hook.
 */
void ol_test_net_break_next_command(void)
{
    atomic_store_explicit(&test_break_next_command, 1, memory_order_relaxed);
}

void ol_test_net_arm_final_hint_fault(void)
{
    atomic_store(&test_final_hint_peer_read, -3);
    atomic_store(&test_break_final_hint, 1);
}

int32_t ol_test_net_final_hint_peer_read(void)
{
    return atomic_load(&test_final_hint_peer_read);
}

int ol_test_net_record_fence(void *engine)
{
    struct ol_net_engine *e = engine;
    pthread_mutex_lock(&e->mu);
    const int result = e->stage >= OL_NET_EXIT_QUIESCENT ? -1 : e->manager_saw_unacked;
    pthread_mutex_unlock(&e->mu);
    return result;
}
#endif

int32_t ol_net_ack_exit(void *engine)
{
    struct ol_net_engine *e = engine;

    if (e == NULL) {
        return -EINVAL;
    }
    pthread_mutex_lock(&e->mu);
    /* Observing the join proves none of the rest. */
    /*
     * `handles` is part of the condition on purpose. An acked-but-unfreed
     * request still owns a block that stores a pointer to this engine, and
     * ol_net_free() must be able to take e->mu one last time. Confirming the
     * join while such a block exists would let destroy() retire the engine
     * underneath that free.
     */
    if (e->stage != OL_NET_EXIT_JOINED || e->exit_acked != 0 || e->q_count != 0 ||
        e->done_count != 0 || e->unacked != 0 || e->live_count != 0 || e->handles != 0 ||
        e->refs != 0) {
        pthread_mutex_unlock(&e->mu);
        return -EBUSY;
    }
    e->exit_acked = 1;
    pthread_cond_broadcast(&e->cv);
    pthread_mutex_unlock(&e->mu);
    return 0;
}

int32_t ol_net_destroyable(void *engine)
{
    struct ol_net_engine *e = engine;
    int ready;

    if (e == NULL) {
        return 0;
    }
    pthread_mutex_lock(&e->mu);
    /* The terminal stage, every handle gone and no call in flight. */
    ready = e->stage >= OL_NET_EXIT_DESTROYABLE && e->refs == 0 && e->endpoints == NULL &&
            e->live_count == 0 && e->unacked == 0 && e->handles == 0;
    pthread_mutex_unlock(&e->mu);
    return ready;
}

int32_t ol_net_destroy(void *engine)
{
    struct ol_net_engine *e = engine;
    int cmd_read;
    int cmd_write;
    int out_read;
    int out_write;

    if (e == NULL) {
        return 0;
    }
    pthread_mutex_lock(&e->mu);
    if (e->stage < OL_NET_EXIT_DESTROYABLE || e->refs != 0 || e->closed ||
        e->endpoints != NULL || e->live_count != 0 || e->handles != 0) {
        pthread_mutex_unlock(&e->mu);
        return -EBUSY;
    }
    e->closed = 1;
    cmd_read = e->cmd[0];
    cmd_write = e->cmd[1];
    out_read = e->out[0];
    out_write = e->out[1];
    e->cmd[0] = -1;
    e->cmd[1] = -1;
    e->out[0] = -1;
    e->out[1] = -1;
    pthread_mutex_unlock(&e->mu);
    if (cmd_read >= 0) {
        close(cmd_read);
    }
    if (cmd_write >= 0) {
        close(cmd_write);
    }
    /* A transferred read end belongs to the caller's adoption, not to us. */
    if (out_read >= 0) {
        close(out_read);
    }
    if (out_write >= 0) {
        close(out_write);
    }
#ifdef OL_TEST_PROBES
    if (e->test_final_hint_armed) {
        close(e->test_final_hint_peer);
    }
#endif
    pthread_cond_destroy(&e->cv);
    pthread_mutex_destroy(&e->mu);
    ol_net_engine_free(e);
    return 0;
}
