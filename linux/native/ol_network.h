/*
 * Oros Linux native network provider - C ABI for the managed layer.
 *
 * Scope: bounded, non-blocking TCP connect/accept and UDP send/receive on
 * Linux, driven by one opt-in reactor thread per engine. This layer never
 * resolves names, never owns a managed object and never runs a managed
 * callback: the adapter copies addresses in as raw octets and copies results
 * out as raw octets plus metadata.
 *
 * Contract (see docs/oros/native-io.md and docs/oros/wirestack-interfaces.md):
 *   - Every exported call is a bounded state operation: no I/O wait, no
 *     thread join, no managed memory access.
 *   - One thread owns every system call. Requests live in a bounded queue; the
 *     engine caps the number of active requests and the total native payload
 *     at creation, and refuses staging (-EBUSY) beyond either cap.
 *   - A permit authorizes exactly one attempt. `EAGAIN`/`EWOULDBLOCK` and a
 *     zero-progress `EINTR` spend the permit without deciding; the next
 *     attempt needs a new one. A stop that wins before the permit performs no
 *     system call.
 *   - A stop that wins after the syscall but before the result is sealed
 *     publishes the stop class with the amount actually transferred, and any
 *     descriptor the syscall produced is reclaimed, so no late success leaks.
 *   - Completion and command channels are distinct. A wake byte is a hint,
 *     never a fact: records live in the ready queue, and the arm flag is
 *     cleared only by an observation of an empty queue.
 *   - SIGPIPE can reach neither the reactor nor a caller: both channels are
 *     AF_UNIX stream sockets and every write carries MSG_NOSIGNAL, and the
 *     reactor also blocks SIGPIPE for its whole lifetime.
 *
 * Status domain (see ol_net_result_status):
 *   0            success (the operation completed, possibly a zero-byte
 *                datagram or a zero-length receive)
 *   > 0          the native errno of the operation itself (ECONNREFUSED,
 *                ECONNRESET, ETIMEDOUT, ...)
 *   OL_NET_CANCELLED / OL_NET_TIMEOUT / OL_NET_CLOSED
 *                an Oros stop class: the caller's own stop code, negative.
 *                `ol_net_result_native` keeps the errno observed in the same
 *                generation when one was, so a real error is never lost.
 *   OL_NET_NOT_DECIDED
 *                the request has not been decided yet.
 *
 * Sentinel decisions:
 *   - Functions returning a handle return NULL on failure and, where a
 *     `int32_t *error` out-parameter exists, store the negative errno there
 *     and in errno.
 *   - Functions returning int32_t return 0 for success or a negative errno for
 *     a refused call. These are call failures, never I/O results.
 *   - `ol_net_take_fd` returns the descriptor (which may be 0) or -ENOENT.
 *   - `ol_net_address` returns the octet count (4 or 16) or a negative errno;
 *     a handle that carries no address returns 0.
 */

#ifndef OROS_LINUX_OL_NETWORK_H
#define OROS_LINUX_OL_NETWORK_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Opcodes carried by ol_net_prepare(). */
enum {
    OL_NET_CONNECT = 1, /* TCP connect; creates its own socket (endpoint NULL) */
    OL_NET_ACCEPT = 2,  /* TCP accept on a listener endpoint */
    OL_NET_RECVFROM = 3, /* one UDP datagram receive on a datagram endpoint */
    OL_NET_SENDTO = 4   /* one UDP datagram send on a datagram endpoint */
};

/* Address family selector for raw octet addresses. The octet count must be 4
 * for OL_NET_FAMILY_INET and 16 for OL_NET_FAMILY_INET6. */
#define OL_NET_FAMILY_INET 4
#define OL_NET_FAMILY_INET6 6

/*
 * Stop classes, numerically identical to the stream lane's shared stop domain.
 * `ol_net_request_stop` accepts any negative code and echoes it unchanged, so
 * the adapter may pass its own taxonomy; these three are the supported ones.
 */
#define OL_NET_CANCELLED (-1)
#define OL_NET_TIMEOUT (-2)
#define OL_NET_CLOSED (-3)

/* A request that has not been decided yet, outside the settled domain. */
#define OL_NET_NOT_DECIDED (-4)

/* Staging refusal for a request larger than the whole native payload budget;
 * numeric equal to E2BIG so the header needs no system include. */
#define OL_NET_LIMIT_REFUSED (-7)

/* Address selectors for ol_net_address(). */
#define OL_NET_ADDR_LOCAL 0 /* getsockname of the endpoint or socket */
#define OL_NET_ADDR_PEER 1  /* getpeername, accept peer, connect target, or
                               the source of the received datagram */

/* Exit handshake stages; monotonic, never decreasing (see ol_net_exit_stage). */
enum {
    OL_NET_EXIT_RUNNING = 0,     /* requests and the reactor are live */
    OL_NET_EXIT_QUIESCENT = 1,   /* nothing queued or outstanding, thread live */
    OL_NET_EXIT_JOINED = 2,      /* the reactor thread was actually joined */
    OL_NET_EXIT_DESTROYABLE = 3  /* terminal control state retired */
};

/*
 * Creates an engine and starts exactly one reactor thread.
 * `request_capacity` bounds active requests (prepared until acked) and the
 * number of endpoints; `payload_capacity` bounds the sum of native request
 * payload bytes. Returns NULL and stores a negative errno in *error (and
 * errno) on failure; no partially published engine is returned.
 */
void *ol_net_new(int64_t request_capacity, int64_t payload_capacity, int32_t *error);

/*
 * Transfers ownership of the completion-channel read end exactly once.
 * The descriptor is a non-blocking, close-on-exec AF_UNIX stream socket end;
 * the engine keeps only the write end and never reads it. After the transfer
 * this call returns -EBADF. Adoption is the caller's job (a qualified
 * LinuxStreamEngine reserved for completion control).
 */
int32_t ol_net_take_wake_fd(void *engine);

/*
 * Creates a listening TCP socket bound to the given raw address (port 0 asks
 * the kernel for an ephemeral port) and starts listening with `backlog`.
 * Returns NULL and stores a negative errno on failure.
 */
void *ol_net_listener(void *engine, const uint8_t *octets, int32_t family, int32_t port,
                      int32_t scope_id, int32_t backlog, int32_t *error);

/*
 * Creates a bound UDP socket on the given raw address (port 0 = ephemeral).
 * Returns NULL and stores a negative errno on failure.
 */
void *ol_net_datagram(void *engine, const uint8_t *octets, int32_t family, int32_t port,
                      int32_t scope_id, int32_t *error);

/*
 * Requests endpoint closure. With no request in flight the descriptor is
 * closed here; otherwise closure is deferred until the last original request
 * referencing the endpoint is decided, and `ol_net_endpoint_closed` turns 1
 * exactly when the descriptor is really gone. Idempotent; 0 or negative errno.
 */
int32_t ol_net_endpoint_close(void *endpoint);

/* 1 once the endpoint's descriptor has been closed, 0 otherwise. */
int32_t ol_net_endpoint_closed(void *endpoint);

/*
 * Frees a closed endpoint handle. Refuses with -EBUSY while the descriptor is
 * still open or a request still references it. After success the pointer is
 * invalid; the owner must exclude further calls on it.
 */
int32_t ol_net_endpoint_free(void *endpoint);

/*
 * Copies the raw IP octets of `handle` (endpoint or request) for `which` into
 * `octets` and writes the metadata. `capacity` must hold 4 or 16 octets.
 * Returns the octet count, 0 when that address was never recorded, or a
 * negative errno (-EINVAL bad handle/selector, -ERANGE short buffer).
 */
int32_t ol_net_address(void *handle, int32_t which, uint8_t *octets, int32_t capacity,
                       int32_t *family, int32_t *port, int32_t *scope_id);

/* Native authority and handle storage for one request, excluding payload. */
int64_t ol_net_request_overhead(void);

/* Diagnostic tracing to stderr; level 0 is silent. Not a public data path. */
void ol_net_trace_set(int level);

/*
 * Stages one request. `size` is the payload bytes (receive buffer capacity or
 * send length; 0 is legal and means a zero-byte datagram receive probe or an
 * empty datagram send, and is mandatory for CONNECT/ACCEPT). `endpoint` must
 * be NULL for CONNECT and the matching endpoint for the other opcodes.
 *
 * The reservation is taken here, and the exact refusal is reported through
 * *error so the managed side never has to guess and never reads a stale errno
 * from another thread. *error is 0 together with a non-NULL handle, or one of:
 *   -EINVAL    invalid staging: bad opcode, negative size, endpoint required
 *              or forbidden for this opcode, payload where none is allowed, an
 *              endpoint owned by another engine, or an endpoint of the wrong
 *              family for the opcode (a datagram endpoint cannot accept).
 *   -EBUSY     contention: the request cap is full, or the request fits the
 *              payload budget but not its free part right now. Only this code
 *              maps to a capacity-class Busy, and waiting can resolve it.
 *   -E2BIG     the request is larger than the entire payload budget, so no
 *              amount of waiting can admit it. Maps to a limit refusal
 *              (Oros LimitExceeded), never to Busy.
 *   -ECANCELED admission fenced by ol_net_stop or engine closure;
 *   -EBADF     closed engine, or an invalid/closing endpoint handle;
 *   -ENOMEM    native allocation failure, never a capacity refusal.
 * On any failure the caller owns nothing. errno is mirrored for native
 * debugging only and is not part of the contract.
 */
void *ol_net_prepare(void *engine, int32_t op, void *endpoint, int64_t size, int64_t key,
                     int32_t *error);

/*
 * Copies the peer/source address for CONNECT and SENDTO from raw octets.
 * Only valid before submission; returns 0 or a negative errno. The native
 * copy is what the reactor uses, so no managed address crosses the poll.
 */
int32_t ol_net_request_peer(void *request, const uint8_t *octets, int32_t family, int32_t port,
                            int32_t scope_id);

/* Native payload for this request; NULL when size is 0. Valid until free. */
uint8_t *ol_net_request_buffer(void *request);

/*
 * Submits a prepared request. A non-zero return (-EBUSY already submitted,
 * -ECANCELED fenced or endpoint closing, -EINVAL missing peer) leaves
 * ownership with the caller, which must roll back with ol_net_free.
 */
int32_t ol_net_submit(void *engine, void *request);

/* Latches the first negative stop code; 1 if applied, 0 if already decided or
 * already stopped, -EINVAL for a NULL request. Never blocks. */
int32_t ol_net_request_stop(void *request, int32_t stop_code);

/*
 * Takes the next decided request, or NULL when the ready queue is empty. The
 * empty observation also clears the arm flag under the same lock producers
 * arm under, so a record queued after it always wakes again.
 */
void *ol_net_take(void *engine);

/*
 * Returns the first hard channel error as a negative errno exactly once, or 0.
 * The condition stays latched internally; a fault never discards a queued
 * record, so callers keep taking until the queue is empty.
 */
int32_t ol_net_take_fault(void *engine);

/* Decided status in the domain documented above. */
int32_t ol_net_result_status(void *request);

/*
 * Bytes actually transferred: the copied prefix for RECVFROM, the sent length
 * for SENDTO, 0 for CONNECT/ACCEPT and for any failed attempt.
 */
int64_t ol_net_result_count(void *request);

/*
 * The kernel's full datagram length for RECVFROM (>= count, larger than count
 * on MSG_TRUNC truncation); equal to count for SENDTO; 0 otherwise.
 */
int64_t ol_net_result_value(void *request);

/* The native errno observed in this generation, or 0 if none. */
int32_t ol_net_result_native(void *request);

/*
 * Transfers the socket produced by a successful CONNECT/ACCEPT exactly once.
 * The descriptor comes back non-blocking and close-on-exec. Returns -ENOENT
 * when the request holds no descriptor (not decided, not successful, already
 * taken, or a success reclaimed by a winning stop). An untaken descriptor is
 * closed by ol_net_ack.
 */
int32_t ol_net_take_fd(void *request);

/* Following ol_net_take, returns the request's admission and payload exactly once. */
int32_t ol_net_ack(void *engine, void *request);

/*
 * Frees a request handle. Before submission this also rolls the reservation
 * back; after ack it only releases handle storage.
 * Refuses (-EBUSY) while submitted but not acked.
 */
int32_t ol_net_free(void *request);

/*
 * Fences admission and propagates OL_NET_CLOSED to every queued request;
 * endpoints are marked for closure. Submitted work is still dispatched and
 * decided once. Idempotent and non-blocking.
 */
void ol_net_stop(void *engine);

/*
 * Independent join control, so the caller can wait for the reactor thread
 * without joining it. The returned block outlives the engine until ack_exit.
 */
void *ol_net_request_shutdown(void *engine);

/* 0 while the reactor has not been joined, 1 once joined, negative errno. */
int32_t ol_net_exit_outcome(void *exit_control);

/* Highest stage reached; see the enum above. */
int32_t ol_net_exit_stage(void *engine);

/*
 * Confirms the joined terminal state: everything was taken, acked and no call
 * is in flight. 0 on success, -EBUSY otherwise.
 */
int32_t ol_net_ack_exit(void *engine);

/*
 * 1 only when the engine block may be destroyed: terminal stage reached, no
 * endpoint handle left, no request reservation left, no call in flight.
 */
int32_t ol_net_destroyable(void *engine);

/*
 * Retires the channels and frees the engine. Refuses with -EBUSY unless
 * ol_net_destroyable already reported 1. This is the last call on the handle.
 */
int32_t ol_net_destroy(void *engine);

#ifdef OL_TEST_PROBES
int64_t ol_test_net_completed_destroys(void);
/* 1: manager waited for outstanding ack alone; -1: already quiescent; 0: neither. */
int ol_test_net_record_fence(void *engine);

/*
 * Hard-channel-fault witness, qualification build only.
 *
 * `ol_test_net_break_next_command` retires the internal command lane's write
 * direction once, so the next control wake genuinely fails and the production
 * fault latch runs. The completion lane is untouched: the EOF a borrowed reader
 * then reports is produced by the production path, never by this hook.
 *
 * None of these exist in a shipping archive: the whole block is compiled only
 * with OL_TEST_PROBES, and no production header path names it.
 */
void ol_test_net_break_next_command(void);

/* Observes a real final send after managed retirement and its real peer EOF. */
void ol_test_net_arm_final_hint_fault(void);
int32_t ol_test_net_final_hint_peer_read(void);
#endif

#ifdef __cplusplus
}
#endif

#endif /* OROS_LINUX_OL_NETWORK_H */
