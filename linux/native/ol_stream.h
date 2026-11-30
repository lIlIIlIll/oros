/*
 * Oros Linux native stream provider - C ABI for the managed layer.
 *
 * Scope: TCP connections and OS pipe endpoints, assembled by the caller who
 * already owns the endpoint. This is not a socket, listener or connect API.
 *
 * Contract (see docs/oros/provider-resource-kinds.md):
 *   - Every exported call is a synchronous, non-blocking FFI entry: bounded
 *     state operations only, never waits for I/O, never calls managed code.
 *   - The descriptor is non-blocking and owned by the caller until the request
 *     that closes it retires.
 *   - One read attempt and one write attempt may be in flight per endpoint.
 *     A permit authorizes exactly one system call; `poll` readiness is not a
 *     permit, and neither is a stop snapshot.
 *   - `EAGAIN` and a zero-progress `EINTR` invalidate that permit without
 *     deciding anything. A positive prefix, real EOF or a terminal error
 *     decides the request with its real amount.
 *   - A stop that wins before the permit makes no system call. A stop that
 *     arrives after the permit is latched but before the result is decided
 *     publishes the stop class with the amount actually transferred.
 */

#ifndef OROS_LINUX_OL_STREAM_H
#define OROS_LINUX_OL_STREAM_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Opcodes carried by ol_stream_request_new(). */
enum {
    OL_SOP_READ = 1,
    OL_SOP_WRITE = 2,
    OL_SOP_SHUTDOWN_WRITE = 3,
    OL_SOP_CLOSE = 4
};

/* Negative statuses produced by stop arbitration, shared with the file lane. */
#define OL_SSTOP_CANCELLED (-1)
#define OL_SSTOP_TIMEOUT   (-2)
#define OL_SSTOP_CLOSED    (-3)

/* A request that has not been decided yet. */
#define OL_SSTATUS_NOT_DECIDED (-4)

/*
 * Creates a stream engine and starts its poll thread. Returns NULL with errno
 * set on failure; no partially published engine is returned.
 */
void *ol_stream_engine_new(void);

/* Adopts an already-connected descriptor. The caller must set O_NONBLOCK. */
void *ol_stream_from_fd(void *engine, int fd);

/*
 * Fixture-only helpers for exercising a real TCP connection without a public
 * connect/listen API. They create listening and connected endpoints on
 * 127.0.0.1 and return their descriptors; the caller owns them. Compiled only
 * into the instrumented build.
 */
#ifdef OL_TEST_PROBES
/* Binds an ephemeral loopback port and starts listening. Returns the fd, or -1. */
int ol_test_tcp_listen(int *out_port);
/* Accepts one pending connection on a listening fd. Returns the fd, or -1. */
int ol_test_tcp_accept(int listen_fd);
/* Connects to 127.0.0.1:port. Returns the connected fd, or -1. */
int ol_test_tcp_connect(int port);
/* Creates a loopback TCP pair; client SO_SNDBUF is limited and peer is blocking. */
int ol_test_tcp_pair(int fds[2], int send_buffer);
int64_t ol_test_tcp_fill_send_buffer(int fd);
/* Closes the peer with SO_LINGER reset semantics. */
int ol_test_tcp_abort_peer(int fd);
/* Reads exactly count bytes, retrying interruption; returns 0 or negative errno. */
int ol_test_tcp_read_exact(int fd, unsigned char *buffer, int64_t count);
/* Returns 1 for EOF, 0 for an extra byte, or negative errno. */
int ol_test_tcp_expect_eof(int fd);
int ol_test_write_zero_arm(void);
/* Pauses a positive result before settlement or EAGAIN before permit retirement. */
int ol_test_write_barrier_arm(void);
int ol_test_write_barrier_wait(int timeout_ms);
int64_t ol_test_write_barrier_bytes(void);
int ol_test_write_barrier_resume(void);
/* Pauses one positive read result before native request settlement. */
int ol_test_stream_read_barrier_arm(void);
int ol_test_stream_read_barrier_wait(int timeout_ms);
int64_t ol_test_stream_read_barrier_bytes(void);
int ol_test_stream_read_barrier_resume(void);
/*
 * Pauses after a positive read's ack has retired native accounting, before
 * the managed dispatcher returns from ack and copies into its destination.
 */
int ol_test_stream_ack_barrier_arm(void);
int ol_test_stream_ack_barrier_wait(int timeout_ms);
int ol_test_stream_ack_barrier_resume(void);
/* Test-only count of actual TCP SHUT_WR syscall attempts. */
int32_t ol_test_stream_shutdown_write_calls(void);
/*
 * Test-only observation for the no-prefetch probe. Read poll rounds and
 * syscall lengths are per engine; idle rounds mean neither direction had a
 * queued data request when the poll set was formed.
 */
struct ol_test_stream_read_probe {
    int64_t idle_rounds;
    int64_t read_poll_rounds;
    int64_t read_calls;
    int64_t last_read_key;
    int64_t last_read_size;
    int64_t last_poll_key;
    int64_t last_poll_size;
};
int ol_test_stream_read_probe_snapshot(void *engine, struct ol_test_stream_read_probe *probe);
int ol_test_stream_wait_idle_round(void *engine, int64_t after, int timeout_ms);
/*
 * Creates an OS pipe. Both descriptors come back non-blocking and close-on-exec.
 * Returns 0 on success.
 */
int ol_test_pipe(int fds[2]);
/* Bytes the kernel accepts atomically on one write to this pipe. */
int ol_test_pipe_buf(void);
/*
 * Breaks the engine's wake channel: the read end is closed, so the next wake
 * write fails. The lane must keep delivering queued completions and must not
 * terminate the process.
 */
int ol_test_break_wake(void *engine);
/* 1 after a wake write failed for a reason other than "would block". */
int ol_test_notify_broken(void *engine);

/* Pauses stop after QUIESCENT is published but before the poll thread is joined. */
int ol_test_exit_barrier_arm(void *engine);
int ol_test_exit_barrier_reached(void *engine);
int ol_test_exit_barrier_resume(void *engine);
/* Test-only descriptor observation: 1 open, 0 closed, or a negative errno. */
int ol_test_fd_is_open(int fd);
/* Injects an old-key clone (mode 1) or a same-key foreign record (mode 2). */
int ol_test_stream_inject_record(int fd, int mode);
/* The managed pending key is installed before native submit signals readiness. */
int ol_test_stream_wait_live_read(int fd, int timeout_ms);
int ol_test_stream_wait_injected_records(int64_t ack_target, int64_t free_target, int timeout_ms);
int64_t ol_test_stream_injected_ack_count(void);
int64_t ol_test_stream_injected_free_count(void);
int64_t ol_test_stream_injected_buffer_get_count(void);
int64_t ol_test_stream_last_buffer_gets(int fd);
/* Duplicates the next submitted read record with the same native pointer. */
int ol_test_stream_replay_next_read(int fd);
int64_t ol_test_stream_replayed_ack_count(void);
int64_t ol_test_stream_replayed_free_count(void);
int ol_test_stream_wait_replayed_records(int64_t ack_target, int64_t free_target, int timeout_ms);
int ol_test_stream_replay_barrier_arm(void);
int ol_test_stream_replay_barrier_wait(int timeout_ms);
int ol_test_stream_replay_barrier_resume(void);
#endif

/* Releases the endpoint handle. Returns EBUSY while requests still hold it. */
int ol_stream_release(void *stream);

/*
 * Exit handshake (§9). These are distinct observable stages, not aliases:
 *   QUIESCENT  no decided record remains queued and no request is pending;
 *              business callbacks have finished, the thread has not exited
 *   JOINED     the poll thread has actually been joined by the manager
 *   DESTROYABLE the final control state is retired; only then may the engine
 *              be released
 * The host returning from `shutdown` proves none of them.
 */
enum {
    OL_STREAM_EXIT_RUNNING = 0,
    OL_STREAM_EXIT_QUIESCENT = 1,
    OL_STREAM_EXIT_JOINED = 2,
    OL_STREAM_EXIT_DESTROYABLE = 3
};

/* Highest stage reached; monotonic and never decreases. */
int ol_stream_exit_stage(void *engine);

/*
 * The barrier: 1 once every queued record has been taken and every request
 * acked, while the poll thread is still running. False before that.
 */
int ol_stream_quiescent(void *engine);

/* 1 after the poll thread has exited. */
int ol_stream_engine_joined(void *engine);

/*
 * Stops admission, waits for the barrier, joins the poll thread and reports
 * JOINED. The engine object stays valid so the stage can be read; release it
 * with `ol_stream_engine_release`.
 */
int ol_stream_engine_stop(void *engine);

/*
 * Confirms the final control state can be retired: registry empty, every credit
 * returned, thread joined. Sets DESTROYABLE and returns 1 only on success; 0
 * while work is outstanding. The stage stays readable until release.
 */
int ol_stream_engine_ready_to_release(void *engine);

/*
 * Retires the engine's resources: closes the wake channel and marks the block
 * closed so later calls are refused. Refused unless `ready_to_release` already
 * succeeded. The block itself stays allocated, because another thread may be
 * entering an exported call with the old pointer.
 */
int ol_stream_engine_release(void *engine);

/*
 * Frees the engine block. Only valid after `release`, and only when the caller
 * can prove no other thread holds the pointer — the contract is "destroy is the
 * last call". Returns 0 or -EBUSY.
 */
int ol_stream_engine_destroy(void *engine);

/* Convenience for callers that need no intermediate observation. */
int ol_stream_engine_free(void *engine);

/* Requests waiting in the bounded queue. */
int ol_stream_pending(void *engine);

/* Decided requests waiting to be taken. */
int ol_stream_pending_done(void *engine);

/*
 * Blocks the calling thread until a completion is available or `timeout_ms`
 * elapses. Returns 1 when at least one record is queued, 0 on timeout, a
 * negative errno on failure. This is the dispatcher's wait, not a wake hint:
 * the record is still taken from the queue, so a spurious return costs one
 * extra `ol_stream_take()` and never loses or duplicates a record.
 */
int ol_stream_wait(void *engine, int timeout_ms);

/*
 * Creates a request. `size` must be positive for read and write, zero for the
 * two control operations. Returns NULL with errno set; ownership stays here.
 */
void *ol_stream_request_new(void *stream, int op, int64_t size, int64_t key);

/* Native buffer for this request; valid until the request handle is freed. */
uint8_t *ol_stream_request_buffer(void *request);

/* Uses that buffer as the read destination instead of an internal copy. */
int ol_stream_request_borrow(void *request, uint8_t *destination);

int ol_stream_request_stop(void *request, int stop_code);

/*
 * Decides an owned request from values the manager already knows, without
 * waiting for an attempt. Used when submission is refused after the host has
 * delegated the request, so the authority still yields exactly one result.
 * Returns 0, or -EBUSY if the request was already decided or claimed.
 */
int ol_stream_request_decide(void *request, int status, int64_t count);
int ol_stream_request_status(void *request);

/* Caller-supplied key, so a record can be matched to its admission. */
int64_t ol_stream_request_key(void *request);

/*
 * The sealed causes of this generation (§5.1). Valid once the request has been
 * decided and before it is acked; each later cause keeps its own errno and
 * progress and is never part of the top-level amount.
 */
int ol_stream_request_first_native(void *request);
int ol_stream_request_later_count(void *request);
/* Returns 0 and writes the cause, or -ERANGE past the end. */
int ol_stream_request_later(void *request, int index, int *native, int64_t *bytes);
int64_t ol_stream_request_count(void *request);
int64_t ol_stream_request_value(void *request);

/* Submits an owned request; a non-zero return leaves ownership with the caller. */
int ol_stream_submit(void *engine, void *request);

/* Takes the next decided request, or NULL when the queue is empty. */
void *ol_stream_take(void *engine);

/* Releases native accounting exactly once; request buffer remains until free. */
void ol_stream_ack(void *engine, void *request);

/* Frees a request handle; only valid after it has been acked or never submitted. */
void ol_stream_request_free(void *request);

/* `shutdown(SHUT_WR)` result for a half-closed endpoint: 0 or a negative errno. */
int ol_stream_shutdown_result(void *stream);

/* Bytes actually released by this endpoint's close: 0 until it runs. */
int64_t ol_stream_released_fd(void *stream);

void ol_stream_trace_set(int level);

#ifdef __cplusplus
}
#endif

#endif /* OROS_LINUX_OL_STREAM_H */
