/*
 * Oros Linux native stream provider - implementation.
 *
 * Layering:
 *   engine    one poll thread, a bounded command queue and a done queue
 *   stream    the non-blocking descriptor, direction state and close-once
 *   request   buffer, the single arbitration block, the permit
 *
 * All system calls happen on the poll thread. A permit is claimed on the
 * request's own mutex immediately before the call and released if the call
 * made no progress, so `EAGAIN` and a zero-progress `EINTR` never decide
 * anything and never need a second admission.
 */

#define _GNU_SOURCE

#include "ol_stream.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define OL_S_POLL_MS 20


/* Statuses that are not errno values, shared with the managed taxonomy. */
#define OL_S_STATUS_WRITE_ZERO (-7)
/* Cause kind marker: an ordinary I/O error, distinct from a stop class. */
#define OL_S_CAUSE_OTHER (-5)

static int g_stream_trace;

void ol_stream_trace_set(int level) { g_stream_trace = level; }

static void ol_strace(int level, const char *fmt, ...)
{
    va_list ap;

    if (g_stream_trace < level) {
        return;
    }
    flockfile(stderr);
    fputs("[olstream] ", stderr);
    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
    fputc('\n', stderr);
    funlockfile(stderr);
}

struct ol_stream_engine;
struct ol_stream;

struct ol_sreq {
    struct ol_stream *stream;
    struct ol_stream_engine *engine;
    struct ol_sreq *q_next;

    int op;
    int64_t size;
    int64_t key;
    uint8_t *buf;
    int owns_buf;

    pthread_mutex_t mu;
    int installed;
    int stop_code; /* first latched stop intent (negative) or 0 */
    int claimed;   /* permit taken; only this thread may decide */
    int decided;
    int status;
    int64_t count;
    int64_t value;

    int submitted;

    /*
     * This generation's causes, sealed before the record can be taken (§5.1).
     * `first_status` is the latched class the caller will see; `first_native`
     * is that cause's own errno (0 for a host-side stop). Up to two later
     * causes keep their own native code and progress and are never folded into
     * the top-level amount.
     */
    int first_status;
    int first_native;
    int later_count;
    int later_kind[2];
    int later_native[2];
    int64_t later_bytes[2];
#ifdef OL_TEST_PROBES
    int test_fd;
    int test_injected;
    int test_buffer_gets;
    int test_replayed;
    int test_ack_count;
    int test_free_refs;
#endif
};

static int ol_sengine_enter(struct ol_stream_engine *e);
static void ol_sengine_leave(struct ol_stream_engine *e);
/* Appends one real later cause. Only called before the record is decided. */
static void ol_sreq_add_later(struct ol_sreq *r, int kind, int native, int64_t bytes);

struct ol_stream {
    struct ol_stream_engine *engine;
    pthread_mutex_t mu;
    int fd;              /* -1 once released */
    int is_socket;       /* send(MSG_NOSIGNAL) instead of write(2) */
    int closing;         /* no new request may bind */
    int closed;          /* the close request completed */
    int write_shutdown;  /* half-close already performed */
    int shutdown_status; /* 0 or a negative errno */
    int64_t released_fd; /* the descriptor number released, or -1 */
    int refs;            /* handle reference plus one per bound request */
#ifdef OL_TEST_PROBES
    struct ol_stream *test_next;
    int64_t test_last_ack_key;
    int64_t test_live_read_key;
    int64_t test_replay_key;
#endif
};

struct ol_stream_engine {
    pthread_mutex_t mu;
    pthread_cond_t cv;

    struct ol_sreq *q_head;
    struct ol_sreq *q_tail;
    int q_count;

    struct ol_sreq *done_head;
    struct ol_sreq *done_tail;
    int done_count;

    int stopping;
    int joined;
    /*
     * Exit handshake stages (§9). `stage` is monotonic so a late reader never
     * sees it move backwards, and each transition is committed under `mu`.
     */
    int stage;
    /* Records taken but not yet acked; the barrier needs this at zero too. */
    int unacked;
    /* Decided records still queued when the engine stopped; dropped on release. */
    int abandoned;
    /* Set when a wake write failed for a reason other than "would block". */
    int notify_broken;
    int wake_pipe[2];
    pthread_t thread;
    int thread_started;
    /*
     * Lifetime accounting for the engine object itself. Every exported call
     * that touches `e` after dropping `mu` holds a reference; `release` sets
     * `closed` and frees only when the count reaches zero. Without this a
     * concurrent `submit` could wake a freed engine (F8).
     */
    int refs;
    int closed;
#ifdef OL_TEST_PROBES
    int64_t probe_idle_rounds;
    int64_t probe_read_poll_rounds;
    int64_t probe_read_calls;
    int64_t probe_last_read_key;
    int64_t probe_last_read_size;
    int64_t probe_last_poll_key;
    int64_t probe_last_poll_size;
#endif
};

#ifdef OL_TEST_PROBES
static pthread_mutex_t g_stream_test_registry_mu = PTHREAD_MUTEX_INITIALIZER;
static struct ol_stream *g_stream_test_streams;
static pthread_mutex_t g_stream_test_records_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_stream_test_records_cv = PTHREAD_COND_INITIALIZER;
static int64_t g_stream_test_record_acks;
static int64_t g_stream_test_record_frees;
static int64_t g_stream_test_record_buffer_gets;
static int64_t g_stream_test_last_buffer_fd = -1;
static int64_t g_stream_test_last_buffer_gets;
static int64_t g_stream_test_live_read_fd = -1;
static int64_t g_stream_test_live_read_key = -1;
static int64_t g_stream_test_submitted_read_fd = -1;
static int64_t g_stream_test_submitted_read_key = -1;
static int64_t g_stream_test_replay_acks;
static int64_t g_stream_test_replay_frees;
static pthread_mutex_t g_stream_test_replay_barrier_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_stream_test_replay_barrier_cv = PTHREAD_COND_INITIALIZER;
static int g_stream_test_replay_barrier_armed;
static int g_stream_test_replay_barrier_reached;
static int g_stream_test_replay_barrier_resumed;

static void ol_test_stream_register(struct ol_stream *s)
{
    pthread_mutex_lock(&g_stream_test_registry_mu);
    s->test_next = g_stream_test_streams;
    g_stream_test_streams = s;
    pthread_mutex_unlock(&g_stream_test_registry_mu);
}

static void ol_test_stream_unregister(struct ol_stream *s)
{
    struct ol_stream **slot;

    pthread_mutex_lock(&g_stream_test_registry_mu);
    for (slot = &g_stream_test_streams; *slot != NULL; slot = &(*slot)->test_next) {
        if (*slot == s) {
            *slot = s->test_next;
            s->test_next = NULL;
            break;
        }
    }
    pthread_mutex_unlock(&g_stream_test_registry_mu);
}

int64_t ol_test_stream_injected_ack_count(void)
{
    int64_t count;

    pthread_mutex_lock(&g_stream_test_records_mu);
    count = g_stream_test_record_acks;
    pthread_mutex_unlock(&g_stream_test_records_mu);
    return count;
}

int64_t ol_test_stream_injected_free_count(void)
{
    int64_t count;

    pthread_mutex_lock(&g_stream_test_records_mu);
    count = g_stream_test_record_frees;
    pthread_mutex_unlock(&g_stream_test_records_mu);
    return count;
}

int64_t ol_test_stream_injected_buffer_get_count(void)
{
    int64_t count;

    pthread_mutex_lock(&g_stream_test_records_mu);
    count = g_stream_test_record_buffer_gets;
    pthread_mutex_unlock(&g_stream_test_records_mu);
    return count;
}

int ol_test_stream_wait_injected_records(int64_t ack_target, int64_t free_target, int timeout_ms)
{
    struct timespec deadline;
    int rc = 0;

    if (ack_target < 0 || free_target < 0 || timeout_ms < 0) {
        return -EINVAL;
    }
    if (clock_gettime(CLOCK_REALTIME, &deadline) != 0) {
        return -errno;
    }
    deadline.tv_sec += timeout_ms / 1000;
    deadline.tv_nsec += (long)(timeout_ms % 1000) * 1000000L;
    if (deadline.tv_nsec >= 1000000000L) {
        deadline.tv_sec++;
        deadline.tv_nsec -= 1000000000L;
    }
    pthread_mutex_lock(&g_stream_test_records_mu);
    while ((g_stream_test_record_acks < ack_target || g_stream_test_record_frees < free_target) && rc == 0) {
        rc = pthread_cond_timedwait(&g_stream_test_records_cv, &g_stream_test_records_mu, &deadline);
    }
    int reached = g_stream_test_record_acks >= ack_target && g_stream_test_record_frees >= free_target;
    pthread_mutex_unlock(&g_stream_test_records_mu);
    if (rc == ETIMEDOUT) {
        return reached ? 1 : 0;
    }
    return rc == 0 ? reached : -rc;
}

int64_t ol_test_stream_last_buffer_gets(int fd)
{
    int64_t count = -ENOENT;

    pthread_mutex_lock(&g_stream_test_records_mu);
    if (g_stream_test_last_buffer_fd == fd) {
        count = g_stream_test_last_buffer_gets;
    }
    pthread_mutex_unlock(&g_stream_test_records_mu);
    return count;
}
int ol_test_stream_wait_live_read(int fd, int timeout_ms)
{
    struct timespec deadline;
    int rc = 0;

    if (timeout_ms < 0) {
        return -EINVAL;
    }
    if (clock_gettime(CLOCK_REALTIME, &deadline) != 0) {
        return -errno;
    }
    deadline.tv_sec += timeout_ms / 1000;
    deadline.tv_nsec += (long)(timeout_ms % 1000) * 1000000L;
    if (deadline.tv_nsec >= 1000000000L) {
        deadline.tv_sec++;
        deadline.tv_nsec -= 1000000000L;
    }
    pthread_mutex_lock(&g_stream_test_records_mu);
    while ((g_stream_test_live_read_fd != fd || g_stream_test_live_read_key < 0 ||
            g_stream_test_submitted_read_fd != fd ||
            g_stream_test_submitted_read_key != g_stream_test_live_read_key) && rc == 0) {
        rc = pthread_cond_timedwait(&g_stream_test_records_cv, &g_stream_test_records_mu, &deadline);
    }
    int reached = g_stream_test_live_read_fd == fd && g_stream_test_live_read_key >= 0 &&
        g_stream_test_submitted_read_fd == fd &&
        g_stream_test_submitted_read_key == g_stream_test_live_read_key;
    pthread_mutex_unlock(&g_stream_test_records_mu);
    if (rc == ETIMEDOUT) {
        return reached ? 1 : 0;
    }
    return rc == 0 ? reached : -rc;
}

int ol_test_stream_replay_next_read(int fd)
{
    struct ol_stream *s;
    int result = -ENOENT;

    if (fd < 0) {
        return -EINVAL;
    }
    pthread_mutex_lock(&g_stream_test_registry_mu);
    for (s = g_stream_test_streams; s != NULL; s = s->test_next) {
        pthread_mutex_lock(&s->mu);
        if (s->fd == fd) {
            if (s->closing) {
                result = -EBADF;
            } else if (s->test_live_read_key < 0) {
                result = -EAGAIN;
            } else {
                int submitted;

                pthread_mutex_lock(&g_stream_test_records_mu);
                submitted = g_stream_test_submitted_read_fd == fd &&
                    g_stream_test_submitted_read_key == s->test_live_read_key;
                pthread_mutex_unlock(&g_stream_test_records_mu);
                if (!submitted) {
                    result = -EAGAIN;
                } else if (s->test_replay_key >= 0) {
                    result = -EBUSY;
                } else {
                    s->test_replay_key = s->test_live_read_key;
                    result = 0;
                }
            }
            pthread_mutex_unlock(&s->mu);
            break;
        }
        pthread_mutex_unlock(&s->mu);
    }
    pthread_mutex_unlock(&g_stream_test_registry_mu);
    return result;
}

int64_t ol_test_stream_replayed_ack_count(void)
{
    int64_t count;

    pthread_mutex_lock(&g_stream_test_records_mu);
    count = g_stream_test_replay_acks;
    pthread_mutex_unlock(&g_stream_test_records_mu);
    return count;
}

int64_t ol_test_stream_replayed_free_count(void)
{
    int64_t count;

    pthread_mutex_lock(&g_stream_test_records_mu);
    count = g_stream_test_replay_frees;
    pthread_mutex_unlock(&g_stream_test_records_mu);
    return count;
}

int ol_test_stream_wait_replayed_records(int64_t ack_target, int64_t free_target, int timeout_ms)
{
    struct timespec deadline;
    int rc = 0;

    if (ack_target < 0 || free_target < 0 || timeout_ms < 0) {
        return -EINVAL;
    }
    if (clock_gettime(CLOCK_REALTIME, &deadline) != 0) {
        return -errno;
    }
    deadline.tv_sec += timeout_ms / 1000;
    deadline.tv_nsec += (long)(timeout_ms % 1000) * 1000000L;
    if (deadline.tv_nsec >= 1000000000L) {
        deadline.tv_sec++;
        deadline.tv_nsec -= 1000000000L;
    }
    pthread_mutex_lock(&g_stream_test_records_mu);
    while ((g_stream_test_replay_acks < ack_target || g_stream_test_replay_frees < free_target) && rc == 0) {
        rc = pthread_cond_timedwait(&g_stream_test_records_cv, &g_stream_test_records_mu, &deadline);
    }
    int reached = g_stream_test_replay_acks >= ack_target && g_stream_test_replay_frees >= free_target;
    pthread_mutex_unlock(&g_stream_test_records_mu);
    if (rc == ETIMEDOUT) {
        return reached ? 1 : 0;
    }
    return rc == 0 ? reached : -rc;
}

static void ol_test_stream_replay_barrier_pause(struct ol_sreq *r)
{
    pthread_mutex_lock(&g_stream_test_replay_barrier_mu);
    if (g_stream_test_replay_barrier_armed && r->test_replayed && r->test_ack_count > 0) {
        g_stream_test_replay_barrier_reached = 1;
        pthread_cond_broadcast(&g_stream_test_replay_barrier_cv);
        while (!g_stream_test_replay_barrier_resumed) {
            pthread_cond_wait(&g_stream_test_replay_barrier_cv, &g_stream_test_replay_barrier_mu);
        }
        g_stream_test_replay_barrier_armed = 0;
        g_stream_test_replay_barrier_reached = 0;
        g_stream_test_replay_barrier_resumed = 0;
        pthread_cond_broadcast(&g_stream_test_replay_barrier_cv);
    }
    pthread_mutex_unlock(&g_stream_test_replay_barrier_mu);
}

int ol_test_stream_replay_barrier_arm(void)
{
    int rc = 0;

    pthread_mutex_lock(&g_stream_test_replay_barrier_mu);
    if (g_stream_test_replay_barrier_armed) {
        rc = -EBUSY;
    } else {
        g_stream_test_replay_barrier_armed = 1;
        g_stream_test_replay_barrier_reached = 0;
        g_stream_test_replay_barrier_resumed = 0;
    }
    pthread_mutex_unlock(&g_stream_test_replay_barrier_mu);
    return rc;
}

int ol_test_stream_replay_barrier_wait(int timeout_ms)
{
    struct timespec deadline;
    int rc = 0;
    int reached;

    if (timeout_ms < 0) {
        return -EINVAL;
    }
    if (clock_gettime(CLOCK_REALTIME, &deadline) != 0) {
        return -errno;
    }
    deadline.tv_sec += timeout_ms / 1000;
    deadline.tv_nsec += (long)(timeout_ms % 1000) * 1000000L;
    if (deadline.tv_nsec >= 1000000000L) {
        deadline.tv_sec++;
        deadline.tv_nsec -= 1000000000L;
    }
    pthread_mutex_lock(&g_stream_test_replay_barrier_mu);
    while (g_stream_test_replay_barrier_armed && !g_stream_test_replay_barrier_reached && rc == 0) {
        rc = pthread_cond_timedwait(&g_stream_test_replay_barrier_cv,
            &g_stream_test_replay_barrier_mu, &deadline);
    }
    reached = g_stream_test_replay_barrier_reached;
    pthread_mutex_unlock(&g_stream_test_replay_barrier_mu);
    if (rc == ETIMEDOUT) {
        return reached ? 1 : 0;
    }
    return rc == 0 ? reached : -rc;
}

int ol_test_stream_replay_barrier_resume(void)
{
    int rc = 0;

    pthread_mutex_lock(&g_stream_test_replay_barrier_mu);
    if (!g_stream_test_replay_barrier_armed) {
        rc = -EINVAL;
    } else {
        g_stream_test_replay_barrier_resumed = 1;
        pthread_cond_broadcast(&g_stream_test_replay_barrier_cv);
        if (!g_stream_test_replay_barrier_reached) {
            g_stream_test_replay_barrier_armed = 0;
            g_stream_test_replay_barrier_resumed = 0;
            pthread_cond_broadcast(&g_stream_test_replay_barrier_cv);
        }
        while (g_stream_test_replay_barrier_armed && g_stream_test_replay_barrier_reached) {
            pthread_cond_wait(&g_stream_test_replay_barrier_cv, &g_stream_test_replay_barrier_mu);
        }
    }
    pthread_mutex_unlock(&g_stream_test_replay_barrier_mu);
    return rc;
}
#endif
#ifdef OL_TEST_PROBES
/*
 * One deterministic pause point for the standalone exit probe. It is test-only
 * and deliberately separate from the production stop contract.
 */
static pthread_mutex_t g_exit_barrier_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_exit_barrier_cv = PTHREAD_COND_INITIALIZER;
static struct ol_stream_engine *g_exit_barrier_engine;
static int g_exit_barrier_armed;
static int g_exit_barrier_reached;
static int g_exit_barrier_resumed;

static void ol_test_exit_barrier_pause(struct ol_stream_engine *engine)
{
    pthread_mutex_lock(&g_exit_barrier_mu);
    if (g_exit_barrier_engine == engine && g_exit_barrier_armed) {
        g_exit_barrier_reached = 1;
        pthread_cond_broadcast(&g_exit_barrier_cv);
        while (!g_exit_barrier_resumed) {
            pthread_cond_wait(&g_exit_barrier_cv, &g_exit_barrier_mu);
        }
        g_exit_barrier_engine = NULL;
        g_exit_barrier_armed = 0;
        g_exit_barrier_reached = 0;
        g_exit_barrier_resumed = 0;
        pthread_cond_broadcast(&g_exit_barrier_cv);
    }
    pthread_mutex_unlock(&g_exit_barrier_mu);
}

int ol_test_exit_barrier_arm(void *engine)
{
    int rc = 0;

    if (engine == NULL) {
        return -EINVAL;
    }
    pthread_mutex_lock(&g_exit_barrier_mu);
    if (g_exit_barrier_engine != NULL) {
        rc = -EBUSY;
    } else {
        g_exit_barrier_engine = engine;
        g_exit_barrier_armed = 1;
        g_exit_barrier_reached = 0;
        g_exit_barrier_resumed = 0;
    }
    pthread_mutex_unlock(&g_exit_barrier_mu);
    return rc;
}

int ol_test_exit_barrier_reached(void *engine)
{
    int reached;

    pthread_mutex_lock(&g_exit_barrier_mu);
    reached = g_exit_barrier_engine == engine && g_exit_barrier_reached;
    pthread_mutex_unlock(&g_exit_barrier_mu);
    return reached;
}

int ol_test_exit_barrier_resume(void *engine)
{
    int rc = 0;

    pthread_mutex_lock(&g_exit_barrier_mu);
    if (g_exit_barrier_engine != engine || !g_exit_barrier_armed) {
        rc = -EINVAL;
    } else {
        g_exit_barrier_resumed = 1;
        pthread_cond_broadcast(&g_exit_barrier_cv);
    }
    pthread_mutex_unlock(&g_exit_barrier_mu);
    return rc;
}
/*
 * Test-only barrier for a positive result before settlement or EAGAIN before
 * permit retirement, ordering a stop/reset against the real syscall outcome.
 */
static pthread_mutex_t g_write_barrier_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_write_barrier_cv = PTHREAD_COND_INITIALIZER;
static int g_write_barrier_armed;
static int g_write_barrier_reached;
static int g_write_barrier_resumed;
static int64_t g_write_barrier_bytes;
static pthread_mutex_t g_write_zero_mu = PTHREAD_MUTEX_INITIALIZER;
static int g_write_zero_armed;
static int ol_test_write_zero_take(void)
{
    int armed;

    pthread_mutex_lock(&g_write_zero_mu);
    armed = g_write_zero_armed;
    g_write_zero_armed = 0;
    pthread_mutex_unlock(&g_write_zero_mu);
    return armed;
}

int ol_test_write_zero_arm(void)
{
    int rc = 0;

    pthread_mutex_lock(&g_write_zero_mu);
    if (g_write_zero_armed) {
        rc = -EBUSY;
    } else {
        g_write_zero_armed = 1;
    }
    pthread_mutex_unlock(&g_write_zero_mu);
    return rc;
}
static pthread_mutex_t g_stream_shutdown_probe_mu = PTHREAD_MUTEX_INITIALIZER;
static int32_t g_stream_shutdown_probe_calls;
static pthread_mutex_t g_stream_read_barrier_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_stream_read_barrier_cv = PTHREAD_COND_INITIALIZER;
static int g_stream_read_barrier_armed;
static int g_stream_read_barrier_reached;
static int g_stream_read_barrier_resumed;
static int64_t g_stream_read_barrier_bytes;
static pthread_mutex_t g_stream_ack_barrier_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_stream_ack_barrier_cv = PTHREAD_COND_INITIALIZER;
static int g_stream_ack_barrier_armed;
static int g_stream_ack_barrier_reached;
static int g_stream_ack_barrier_resumed;

int32_t ol_test_stream_shutdown_write_calls(void)
{
    int32_t calls;

    pthread_mutex_lock(&g_stream_shutdown_probe_mu);
    calls = g_stream_shutdown_probe_calls;
    pthread_mutex_unlock(&g_stream_shutdown_probe_mu);
    return calls;
}

static void ol_test_stream_probe_idle_round_complete(struct ol_stream_engine *e)
{
    pthread_mutex_lock(&e->mu);
    e->probe_idle_rounds++;
    pthread_cond_broadcast(&e->cv);
    pthread_mutex_unlock(&e->mu);
}

static void ol_test_stream_probe_read_poll(struct ol_stream_engine *e, struct ol_sreq *r)
{
    pthread_mutex_lock(&e->mu);
    e->probe_read_poll_rounds++;
    e->probe_last_poll_key = r->key;
    e->probe_last_poll_size = r->size;
    pthread_mutex_unlock(&e->mu);
}

static void ol_test_stream_probe_read_call(struct ol_sreq *r)
{
    struct ol_stream_engine *e = r->engine;

    pthread_mutex_lock(&e->mu);
    e->probe_read_calls++;
    e->probe_last_read_key = r->key;
    e->probe_last_read_size = r->size;
    pthread_mutex_unlock(&e->mu);
}

int ol_test_stream_read_probe_snapshot(void *engine, struct ol_test_stream_read_probe *probe)
{
    struct ol_stream_engine *e = engine;

    if (e == NULL || probe == NULL) {
        return -EINVAL;
    }
    pthread_mutex_lock(&e->mu);
    probe->idle_rounds = e->probe_idle_rounds;
    probe->read_poll_rounds = e->probe_read_poll_rounds;
    probe->read_calls = e->probe_read_calls;
    probe->last_read_key = e->probe_last_read_key;
    probe->last_read_size = e->probe_last_read_size;
    probe->last_poll_key = e->probe_last_poll_key;
    probe->last_poll_size = e->probe_last_poll_size;
    pthread_mutex_unlock(&e->mu);
    return 0;
}

int ol_test_stream_wait_idle_round(void *engine, int64_t after, int timeout_ms)
{
    struct ol_stream_engine *e = engine;
    struct timespec deadline;
    int rc = 0;
    int reached;

    if (e == NULL || after < 0 || timeout_ms < 0) {
        return -EINVAL;
    }
    if (clock_gettime(CLOCK_REALTIME, &deadline) != 0) {
        return -errno;
    }
    deadline.tv_sec += timeout_ms / 1000;
    deadline.tv_nsec += (long)(timeout_ms % 1000) * 1000000L;
    if (deadline.tv_nsec >= 1000000000L) {
        deadline.tv_sec++;
        deadline.tv_nsec -= 1000000000L;
    }

    pthread_mutex_lock(&e->mu);
    while (e->probe_idle_rounds <= after && rc == 0) {
        rc = pthread_cond_timedwait(&e->cv, &e->mu, &deadline);
    }
    reached = e->probe_idle_rounds > after;
    pthread_mutex_unlock(&e->mu);
    if (reached) {
        return 1;
    }
    if (rc == ETIMEDOUT) {
        return 0;
    }
    return rc == 0 ? 0 : -rc;
}


static void ol_test_write_barrier_pause(int64_t bytes)
{
    pthread_mutex_lock(&g_write_barrier_mu);
    if (g_write_barrier_armed) {
        g_write_barrier_bytes = bytes;
        g_write_barrier_reached = 1;
        pthread_cond_broadcast(&g_write_barrier_cv);
        while (!g_write_barrier_resumed) {
            pthread_cond_wait(&g_write_barrier_cv, &g_write_barrier_mu);
        }
        g_write_barrier_armed = 0;
        g_write_barrier_reached = 0;
        g_write_barrier_resumed = 0;
        g_write_barrier_bytes = 0;
        pthread_cond_broadcast(&g_write_barrier_cv);
    }
    pthread_mutex_unlock(&g_write_barrier_mu);
}

int ol_test_write_barrier_arm(void)
{
    int rc = 0;

    pthread_mutex_lock(&g_write_barrier_mu);
    if (g_write_barrier_armed) {
        rc = -EBUSY;
    } else {
        g_write_barrier_armed = 1;
        g_write_barrier_reached = 0;
        g_write_barrier_resumed = 0;
        g_write_barrier_bytes = 0;
    }
    pthread_mutex_unlock(&g_write_barrier_mu);
    return rc;
}

int ol_test_write_barrier_wait(int timeout_ms)
{
    struct timespec deadline;
    int rc = 0;
    int reached;

    if (timeout_ms < 0) {
        return -EINVAL;
    }
    if (clock_gettime(CLOCK_REALTIME, &deadline) != 0) {
        return -errno;
    }
    deadline.tv_sec += timeout_ms / 1000;
    deadline.tv_nsec += (long)(timeout_ms % 1000) * 1000000L;
    if (deadline.tv_nsec >= 1000000000L) {
        deadline.tv_sec++;
        deadline.tv_nsec -= 1000000000L;
    }

    pthread_mutex_lock(&g_write_barrier_mu);
    while (g_write_barrier_armed && !g_write_barrier_reached && rc == 0) {
        rc = pthread_cond_timedwait(&g_write_barrier_cv, &g_write_barrier_mu, &deadline);
    }
    reached = g_write_barrier_reached;
    pthread_mutex_unlock(&g_write_barrier_mu);
    if (rc == ETIMEDOUT) {
        return reached ? 1 : 0;
    }
    return rc == 0 ? reached : -rc;
}

int64_t ol_test_write_barrier_bytes(void)
{
    int64_t bytes;

    pthread_mutex_lock(&g_write_barrier_mu);
    bytes = g_write_barrier_reached ? g_write_barrier_bytes : -EINVAL;
    pthread_mutex_unlock(&g_write_barrier_mu);
    return bytes;
}

int ol_test_write_barrier_resume(void)
{
    int rc = 0;

    pthread_mutex_lock(&g_write_barrier_mu);
    if (!g_write_barrier_armed) {
        rc = -EINVAL;
    } else {
        g_write_barrier_resumed = 1;
        pthread_cond_broadcast(&g_write_barrier_cv);
        if (!g_write_barrier_reached) {
            g_write_barrier_armed = 0;
            g_write_barrier_resumed = 0;
            g_write_barrier_bytes = 0;
            pthread_cond_broadcast(&g_write_barrier_cv);
        }
        while (g_write_barrier_armed && g_write_barrier_reached) {
            pthread_cond_wait(&g_write_barrier_cv, &g_write_barrier_mu);
        }
    }
    pthread_mutex_unlock(&g_write_barrier_mu);
    return rc;
}

static void ol_test_stream_read_barrier_pause(int64_t bytes)
{
    pthread_mutex_lock(&g_stream_read_barrier_mu);
    if (g_stream_read_barrier_armed) {
        g_stream_read_barrier_bytes = bytes;
        g_stream_read_barrier_reached = 1;
        pthread_cond_broadcast(&g_stream_read_barrier_cv);
        while (!g_stream_read_barrier_resumed) {
            pthread_cond_wait(&g_stream_read_barrier_cv, &g_stream_read_barrier_mu);
        }
        g_stream_read_barrier_armed = 0;
        g_stream_read_barrier_reached = 0;
        g_stream_read_barrier_resumed = 0;
        g_stream_read_barrier_bytes = 0;
        pthread_cond_broadcast(&g_stream_read_barrier_cv);
    }
    pthread_mutex_unlock(&g_stream_read_barrier_mu);
}

int ol_test_stream_read_barrier_arm(void)
{
    int rc = 0;

    pthread_mutex_lock(&g_stream_read_barrier_mu);
    if (g_stream_read_barrier_armed) {
        rc = -EBUSY;
    } else {
        g_stream_read_barrier_armed = 1;
        g_stream_read_barrier_reached = 0;
        g_stream_read_barrier_resumed = 0;
        g_stream_read_barrier_bytes = 0;
    }
    pthread_mutex_unlock(&g_stream_read_barrier_mu);
    return rc;
}

int ol_test_stream_read_barrier_wait(int timeout_ms)
{
    struct timespec deadline;
    int rc = 0;
    int reached;

    if (timeout_ms < 0) {
        return -EINVAL;
    }
    if (clock_gettime(CLOCK_REALTIME, &deadline) != 0) {
        return -errno;
    }
    deadline.tv_sec += timeout_ms / 1000;
    deadline.tv_nsec += (long)(timeout_ms % 1000) * 1000000L;
    if (deadline.tv_nsec >= 1000000000L) {
        deadline.tv_sec++;
        deadline.tv_nsec -= 1000000000L;
    }

    pthread_mutex_lock(&g_stream_read_barrier_mu);
    while (g_stream_read_barrier_armed && !g_stream_read_barrier_reached && rc == 0) {
        rc = pthread_cond_timedwait(&g_stream_read_barrier_cv, &g_stream_read_barrier_mu, &deadline);
    }
    reached = g_stream_read_barrier_reached;
    pthread_mutex_unlock(&g_stream_read_barrier_mu);
    if (rc == ETIMEDOUT) {
        return reached ? 1 : 0;
    }
    return rc == 0 ? reached : -rc;
}

int64_t ol_test_stream_read_barrier_bytes(void)
{
    int64_t bytes;

    pthread_mutex_lock(&g_stream_read_barrier_mu);
    bytes = g_stream_read_barrier_reached ? g_stream_read_barrier_bytes : -EINVAL;
    pthread_mutex_unlock(&g_stream_read_barrier_mu);
    return bytes;
}

int ol_test_stream_read_barrier_resume(void)
{
    int rc = 0;

    pthread_mutex_lock(&g_stream_read_barrier_mu);
    if (!g_stream_read_barrier_armed) {
        rc = -EINVAL;
    } else {
        g_stream_read_barrier_resumed = 1;
        pthread_cond_broadcast(&g_stream_read_barrier_cv);
        if (!g_stream_read_barrier_reached) {
            g_stream_read_barrier_armed = 0;
            g_stream_read_barrier_resumed = 0;
            g_stream_read_barrier_bytes = 0;
            pthread_cond_broadcast(&g_stream_read_barrier_cv);
        }
        while (g_stream_read_barrier_armed && g_stream_read_barrier_reached) {
            pthread_cond_wait(&g_stream_read_barrier_cv, &g_stream_read_barrier_mu);
        }
    }
    pthread_mutex_unlock(&g_stream_read_barrier_mu);
    return rc;
}

static void ol_test_stream_ack_barrier_pause(struct ol_sreq *r)
{
    pthread_mutex_lock(&g_stream_ack_barrier_mu);
    if (g_stream_ack_barrier_armed && r->op == OL_SOP_READ && r->count > 0) {
        g_stream_ack_barrier_reached = 1;
        pthread_cond_broadcast(&g_stream_ack_barrier_cv);
        while (!g_stream_ack_barrier_resumed) {
            pthread_cond_wait(&g_stream_ack_barrier_cv, &g_stream_ack_barrier_mu);
        }
        g_stream_ack_barrier_armed = 0;
        g_stream_ack_barrier_reached = 0;
        g_stream_ack_barrier_resumed = 0;
        pthread_cond_broadcast(&g_stream_ack_barrier_cv);
    }
    pthread_mutex_unlock(&g_stream_ack_barrier_mu);
}

int ol_test_stream_ack_barrier_arm(void)
{
    int rc = 0;

    pthread_mutex_lock(&g_stream_ack_barrier_mu);
    if (g_stream_ack_barrier_armed) {
        rc = -EBUSY;
    } else {
        g_stream_ack_barrier_armed = 1;
        g_stream_ack_barrier_reached = 0;
        g_stream_ack_barrier_resumed = 0;
    }
    pthread_mutex_unlock(&g_stream_ack_barrier_mu);
    return rc;
}

int ol_test_stream_ack_barrier_wait(int timeout_ms)
{
    struct timespec deadline;
    int rc = 0;
    int reached;

    if (timeout_ms < 0) {
        return -EINVAL;
    }
    if (clock_gettime(CLOCK_REALTIME, &deadline) != 0) {
        return -errno;
    }
    deadline.tv_sec += timeout_ms / 1000;
    deadline.tv_nsec += (long)(timeout_ms % 1000) * 1000000L;
    if (deadline.tv_nsec >= 1000000000L) {
        deadline.tv_sec++;
        deadline.tv_nsec -= 1000000000L;
    }

    pthread_mutex_lock(&g_stream_ack_barrier_mu);
    while (g_stream_ack_barrier_armed && !g_stream_ack_barrier_reached && rc == 0) {
        rc = pthread_cond_timedwait(&g_stream_ack_barrier_cv, &g_stream_ack_barrier_mu, &deadline);
    }
    reached = g_stream_ack_barrier_reached;
    pthread_mutex_unlock(&g_stream_ack_barrier_mu);
    if (rc == ETIMEDOUT) {
        return reached ? 1 : 0;
    }
    return rc == 0 ? reached : -rc;
}

int ol_test_stream_ack_barrier_resume(void)
{
    int rc = 0;

    pthread_mutex_lock(&g_stream_ack_barrier_mu);
    if (!g_stream_ack_barrier_armed) {
        rc = -EINVAL;
    } else {
        g_stream_ack_barrier_resumed = 1;
        pthread_cond_broadcast(&g_stream_ack_barrier_cv);
        if (!g_stream_ack_barrier_reached) {
            g_stream_ack_barrier_armed = 0;
            g_stream_ack_barrier_resumed = 0;
            pthread_cond_broadcast(&g_stream_ack_barrier_cv);
        }
        while (g_stream_ack_barrier_armed && g_stream_ack_barrier_reached) {
            pthread_cond_wait(&g_stream_ack_barrier_cv, &g_stream_ack_barrier_mu);
        }
    }
    pthread_mutex_unlock(&g_stream_ack_barrier_mu);
    return rc;
}

#endif

/* ------------------------------------------------------------------------- */
/* Request                                                                    */
/* ------------------------------------------------------------------------- */

static void ol_sreq_destroy(struct ol_sreq *r)
{
    struct ol_stream *s = r->stream;

    if (r->owns_buf && r->buf != NULL) {
        free(r->buf);
    }
    if (r->installed) {
        pthread_mutex_destroy(&r->mu);
    }
    free(r);
    if (s != NULL) {
        /* The handle reference is dropped separately by the ack path. */
        pthread_mutex_lock(&s->mu);
        s->refs--;
        pthread_mutex_unlock(&s->mu);
    }
}

static int ol_sop_is_data(int op) { return op == OL_SOP_READ || op == OL_SOP_WRITE; }

void *ol_stream_request_new(void *stream, int op, int64_t size, int64_t key)
{
    struct ol_stream *s = stream;
    struct ol_sreq *r;
#ifdef OL_TEST_PROBES
    int test_fd;
#endif

    if (s == NULL || op < OL_SOP_READ || op > OL_SOP_CLOSE) {
        errno = EINVAL;
        return NULL;
    }
    if (ol_sop_is_data(op)) {
        if (size <= 0) {
            errno = EINVAL;
            return NULL;
        }
    } else if (size != 0) {
        errno = EINVAL;
        return NULL;
    }
    pthread_mutex_lock(&s->mu);
    if (s->closing || s->fd < 0) {
        pthread_mutex_unlock(&s->mu);
        errno = EBADF;
        return NULL;
    }
#ifdef OL_TEST_PROBES
    test_fd = s->fd;
#endif
    s->refs++;
    pthread_mutex_unlock(&s->mu);

    r = calloc(1, sizeof(*r));
    if (r == NULL) {
        pthread_mutex_lock(&s->mu);
        s->refs--;
        pthread_mutex_unlock(&s->mu);
        errno = ENOMEM;
        return NULL;
    }
    if (pthread_mutex_init(&r->mu, NULL) != 0) {
        free(r);
        pthread_mutex_lock(&s->mu);
        s->refs--;
        pthread_mutex_unlock(&s->mu);
        errno = ENOMEM;
        return NULL;
    }
    r->installed = 1;
    r->stream = s;
    r->engine = s->engine;
    r->op = op;
    r->size = size;
    r->key = key;
#ifdef OL_TEST_PROBES
    r->test_fd = test_fd;
#endif
    if (ol_sop_is_data(op)) {
        /* One native buffer per request: the managed side copies in, or out. */
        r->buf = malloc((size_t)size);
        if (r->buf == NULL) {
            pthread_mutex_destroy(&r->mu);
            free(r);
            pthread_mutex_lock(&s->mu);
            s->refs--;
            pthread_mutex_unlock(&s->mu);
            errno = ENOMEM;
            return NULL;
        }
        r->owns_buf = 1;
#ifdef OL_TEST_PROBES
    if (op == OL_SOP_READ) {
        pthread_mutex_lock(&s->mu);
        s->test_live_read_key = key;
        pthread_mutex_unlock(&s->mu);
        pthread_mutex_lock(&g_stream_test_records_mu);
        g_stream_test_live_read_fd = test_fd;
        g_stream_test_live_read_key = key;
        g_stream_test_submitted_read_fd = -1;
        g_stream_test_submitted_read_key = -1;
        pthread_cond_broadcast(&g_stream_test_records_cv);
        pthread_mutex_unlock(&g_stream_test_records_mu);
    }
    if (ol_sop_is_data(op)) {
        pthread_mutex_lock(&g_stream_test_records_mu);
        g_stream_test_last_buffer_fd = test_fd;
        g_stream_test_last_buffer_gets = 0;
        pthread_mutex_unlock(&g_stream_test_records_mu);
    }
#endif
    }
    return r;
}

uint8_t *ol_stream_request_buffer(void *request)
{
    struct ol_sreq *r = request;

    if (r == NULL) {
        return NULL;
    }
#ifdef OL_TEST_PROBES
    r->test_buffer_gets++;
    pthread_mutex_lock(&g_stream_test_records_mu);
    if (r->test_injected) {
        g_stream_test_record_buffer_gets++;
    } else {
        g_stream_test_last_buffer_fd = r->test_fd;
        g_stream_test_last_buffer_gets = r->test_buffer_gets;
    }
    pthread_mutex_unlock(&g_stream_test_records_mu);
#endif
    return r->buf;
}

/*
 * Uses a caller-owned destination for a read instead of the internal copy.
 * Only meaningful before submission; a request that already has one in flight
 * must not have its pointer swapped underneath the poll thread.
 */
int ol_stream_request_borrow(void *request, uint8_t *destination)
{
    struct ol_sreq *r = request;

    if (r == NULL || destination == NULL) {
        return -EINVAL;
    }
    if (r->submitted) {
        return -EBUSY;
    }
    if (r->op != OL_SOP_READ) {
        return -EINVAL;
    }
    if (r->owns_buf && r->buf != NULL) {
        free(r->buf);
        r->owns_buf = 0;
    }
    r->buf = destination;
    return 0;
}

int ol_stream_request_stop(void *request, int stop_code)
{
    struct ol_sreq *r = request;
    int applied = 0;

    if (r == NULL) {
        return -EINVAL;
    }
    pthread_mutex_lock(&r->mu);
    if (!r->decided && r->stop_code == 0) {
        r->stop_code = stop_code;
        applied = 1;
    }
    pthread_mutex_unlock(&r->mu);
    return applied;
}

int ol_stream_request_status(void *request)
{
    struct ol_sreq *r = request;
    int status;

    if (r == NULL) {
        return OL_SSTATUS_NOT_DECIDED;
    }
    pthread_mutex_lock(&r->mu);
    status = r->decided ? r->status : OL_SSTATUS_NOT_DECIDED;
    pthread_mutex_unlock(&r->mu);
    return status;
}

static int64_t ol_sreq_read_count(void *request, int which)
{
    struct ol_sreq *r = request;
    int64_t value;

    if (r == NULL) {
        return 0;
    }
    pthread_mutex_lock(&r->mu);
    value = which == 0 ? r->count : r->value;
    pthread_mutex_unlock(&r->mu);
    return value;
}

int ol_stream_request_first_native(void *request)
{
    struct ol_sreq *r = request;
    int native;

    if (r == NULL) {
        return 0;
    }
    pthread_mutex_lock(&r->mu);
    native = r->first_native;
    pthread_mutex_unlock(&r->mu);
    return native;
}

int ol_stream_request_later_count(void *request)
{
    struct ol_sreq *r = request;
    int count;

    if (r == NULL) {
        return 0;
    }
    pthread_mutex_lock(&r->mu);
    count = r->later_count;
    pthread_mutex_unlock(&r->mu);
    return count;
}

int ol_stream_request_later(void *request, int index, int *native, int64_t *bytes)
{
    struct ol_sreq *r = request;
    int rc = 0;

    if (r == NULL || native == NULL || bytes == NULL) {
        return -EINVAL;
    }
    pthread_mutex_lock(&r->mu);
    if (index < 0 || index >= r->later_count) {
        rc = -ERANGE;
    } else {
        *native = r->later_native[index];
        *bytes = r->later_bytes[index];
    }
    pthread_mutex_unlock(&r->mu);
    return rc;
}

int64_t ol_stream_request_key(void *request)
{
    struct ol_sreq *r = request;

    if (r == NULL) {
        return -1;
    }
#ifdef OL_TEST_PROBES
    ol_test_stream_replay_barrier_pause(r);
#endif
    return r->key;
}

int64_t ol_stream_request_count(void *request) { return ol_sreq_read_count(request, 0); }

int64_t ol_stream_request_value(void *request) { return ol_sreq_read_count(request, 1); }

void ol_stream_request_free(void *request)
{
    struct ol_sreq *r = request;

    if (r == NULL) {
        return;
    }
#ifdef OL_TEST_PROBES
    if (r->test_injected) {
        pthread_mutex_lock(&g_stream_test_records_mu);
        g_stream_test_record_frees++;
        pthread_cond_broadcast(&g_stream_test_records_cv);
        pthread_mutex_unlock(&g_stream_test_records_mu);
    }
    /* Keep the real request alive until both synthetic queue entries retire. */
    if (r->test_replayed && r->test_free_refs > 1) {
        r->test_free_refs--;
        return;
    }
    if (r->test_replayed) {
        pthread_mutex_lock(&g_stream_test_records_mu);
        g_stream_test_replay_frees++;
        pthread_cond_broadcast(&g_stream_test_records_cv);
        pthread_mutex_unlock(&g_stream_test_records_mu);
    }
#endif
    ol_sreq_destroy(r);
}

/* ------------------------------------------------------------------------- */
/* Queues                                                                     */
/* ------------------------------------------------------------------------- */

/*
 * Moves a decided request from the pending queue to the done queue in one
 * critical section. Unlinking afterwards was a use-after-free: the caller can
 * take, ack and free the record as soon as it is posted, while the poll thread
 * would still touch `r->q_next` to unlink it.
 */
static void ol_sengine_post(struct ol_stream_engine *e, struct ol_sreq *r)
{
    struct ol_sreq **slot;
#ifdef OL_TEST_PROBES
    int replay = 0;
#endif

    pthread_mutex_lock(&e->mu);
#ifdef OL_TEST_PROBES
    if (r->op == OL_SOP_READ && !r->test_injected && r->stream != NULL) {
        struct ol_stream *s = r->stream;

        pthread_mutex_lock(&s->mu);
        if (s->test_replay_key == r->key) {
            s->test_replay_key = -1;
            replay = 1;
        }
        pthread_mutex_unlock(&s->mu);
        if (replay) {
            r->test_replayed = 1;
            r->test_free_refs = 2;
        }
    }
#endif
    for (slot = &e->q_head; *slot != NULL; slot = &(*slot)->q_next) {
        if (*slot == r) {
            *slot = r->q_next;
            if (e->q_tail == r) {
                e->q_tail = NULL;
                for (struct ol_sreq *tail = e->q_head; tail != NULL; tail = tail->q_next) {
                    e->q_tail = tail;
                }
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
    /* A same-pointer replay is test-only and intentionally makes a self-link. */
#ifdef OL_TEST_PROBES
    if (replay) {
        e->done_tail->q_next = r;
        e->done_tail = r;
        e->done_count++;
    }
#endif
    pthread_cond_broadcast(&e->cv);
    pthread_mutex_unlock(&e->mu);
}
#ifdef OL_TEST_PROBES
int ol_test_stream_inject_record(int fd, int mode)
{
    struct ol_stream *s;
    struct ol_stream_engine *e = NULL;
    struct ol_sreq *r = NULL;
    int64_t key = -1;
    int found = 0;
    int pinned = 0;
    int err = -ENOENT;

    if (fd < 0 || (mode != 1 && mode != 2)) {
        return -EINVAL;
    }
    pthread_mutex_lock(&g_stream_test_registry_mu);
    for (s = g_stream_test_streams; s != NULL; s = s->test_next) {
        pthread_mutex_lock(&s->mu);
        if (s->fd == fd) {
            found = 1;
            if (s->closing) {
                err = -EBADF;
            } else {
                key = mode == 1 ? s->test_last_ack_key : s->test_live_read_key;
                err = key < 0 ? -EAGAIN : 0;
                e = s->engine;
            }
            pthread_mutex_unlock(&s->mu);
            break;
        }
        pthread_mutex_unlock(&s->mu);
    }
    if (err == 0 && mode == 2) {
        pthread_mutex_lock(&g_stream_test_records_mu);
        if (g_stream_test_submitted_read_fd != fd ||
            g_stream_test_submitted_read_key != key) {
            err = -EAGAIN;
        }
        pthread_mutex_unlock(&g_stream_test_records_mu);
    }
    if (!found) {
        err = -ENOENT;
    } else if (err == 0 && !ol_sengine_enter(e)) {
        err = -EBADF;
    } else if (err == 0) {
        pinned = 1;
    }
    if (err == 0) {
        r = calloc(1, sizeof(*r));
        if (r == NULL) {
            err = -ENOMEM;
        } else if (pthread_mutex_init(&r->mu, NULL) != 0) {
            free(r);
            r = NULL;
            err = -ENOMEM;
        } else {
            r->installed = 1;
            r->op = OL_SOP_READ;
            r->size = 2;
            r->key = key;
            r->status = 0;
            r->count = 2;
            r->value = 2;
            r->decided = 1;
            r->test_fd = fd;
            r->test_injected = 1;
            r->buf = malloc(2);
            if (r->buf == NULL) {
                ol_sreq_destroy(r);
                r = NULL;
                err = -ENOMEM;
            } else {
                r->buf[0] = mode == 1 ? 'q' : 'x';
                r->buf[1] = mode == 1 ? 'q' : 'x';
                r->owns_buf = 1;
            }
        }
    }
    if (err == 0) {
        pthread_mutex_lock(&s->mu);
        if (s->closing || s->fd != fd ||
            (mode == 1 ? s->test_last_ack_key : s->test_live_read_key) != key) {
            err = -EAGAIN;
        } else {
            s->refs++;
            r->stream = s;
            r->engine = e;
        }
        pthread_mutex_unlock(&s->mu);
    }
    pthread_mutex_unlock(&g_stream_test_registry_mu);
    if (err != 0) {
        if (r != NULL) {
            ol_sreq_destroy(r);
        }
        if (pinned) {
            ol_sengine_leave(e);
        }
        return err;
    }
    ol_sengine_post(e, r);
    ol_sengine_leave(e);
    return 0;
}
#endif

/*
 * The wake is only a hint: completions live in the queue and the poll thread
 * also re-examines it on its round timeout, so a lost wake costs one round and
 * never a record.
 *
 * It must never be able to terminate the process, though. This runs on the
 * caller's thread, not the poll thread, so the poll thread's SIGPIPE mask does
 * not apply. The channel is therefore a socketpair and the write carries
 * MSG_NOSIGNAL, which turns "reader is gone" into an EPIPE return.
 */
/*
 * The wake body. `ol_sengine_wake` takes the engine lock around it;
 * `ol_sengine_wake_locked` is for callers that already hold it — submit does,
 * because the wake's failure must be recorded on the request before the poll
 * thread can decide and seal it.
 */
static int ol_sengine_wake_locked(struct ol_stream_engine *e)
{
    uint8_t byte = 1;
    ssize_t n;
    int err;

    if (e->wake_pipe[1] < 0) {
        /*
         * The channel is gone, not "busy": this is the same fault a failed
         * send reports, so it latches the same way. Returning early here used
         * to leave the latch clear while every wake was already impossible.
         */
        e->notify_broken = 1;
        return -EBADF;
    }
    n = send(e->wake_pipe[1], &byte, 1, MSG_NOSIGNAL);
    if (n >= 0) {
        return 0;
    }
    if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
        /* The channel is alive; the next round drains anyway. */
        return 0;
    }
    err = errno;
    /* Latched under the engine lock; the round timeout still drains. */
    e->notify_broken = 1;
    /* Negative like every other failure return, so callers test one sign. */
    return -err;
}

static int ol_sengine_wake(struct ol_stream_engine *e)
{
    int err;

    pthread_mutex_lock(&e->mu);
    err = ol_sengine_wake_locked(e);
    pthread_mutex_unlock(&e->mu);
    return err;
}

int ol_stream_pending(void *engine)
{
    struct ol_stream_engine *e = engine;
    int count;

    if (e == NULL) {
        return -1;
    }
    pthread_mutex_lock(&e->mu);
    count = e->q_count;
    pthread_mutex_unlock(&e->mu);
    return count;
}

int ol_stream_pending_done(void *engine)
{
    struct ol_stream_engine *e = engine;
    int count;

    if (e == NULL) {
        return -1;
    }
    pthread_mutex_lock(&e->mu);
    count = e->done_count;
    pthread_mutex_unlock(&e->mu);
    return count;
}

int ol_stream_wait(void *engine, int timeout_ms)
{
    struct ol_stream_engine *e = engine;
    struct timespec deadline;

    if (e == NULL) {
        return -EINVAL;
    }
    clock_gettime(CLOCK_MONOTONIC, &deadline);
    deadline.tv_sec += timeout_ms / 1000;
    deadline.tv_nsec += (long)(timeout_ms % 1000) * 1000000L;
    if (deadline.tv_nsec >= 1000000000L) {
        deadline.tv_sec += 1;
        deadline.tv_nsec -= 1000000000L;
    }
    pthread_mutex_lock(&e->mu);
    while (e->done_count == 0 && !e->stopping) {
        if (pthread_cond_timedwait(&e->cv, &e->mu, &deadline) == ETIMEDOUT) {
            pthread_mutex_unlock(&e->mu);
            return 0;
        }
    }
    {
        int ready = e->done_count > 0;
        pthread_mutex_unlock(&e->mu);
        return ready;
    }
}

void *ol_stream_take(void *engine)
{
    struct ol_stream_engine *e = engine;
    struct ol_sreq *r;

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
        e->unacked++;
        r->q_next = NULL;
    }
    pthread_mutex_unlock(&e->mu);
    return r;
}

/*
 * Pins the engine for the duration of one call. Returns 1 on success; 0 when
 * the engine is already closed, in which case the caller must not touch it.
 */
static int ol_sengine_enter(struct ol_stream_engine *e)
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

/* Drops a reference; the last one frees the object. */
static void ol_sengine_leave(struct ol_stream_engine *e)
{
    int destroy;

    pthread_mutex_lock(&e->mu);
    e->refs--;
    destroy = (e->refs == 0 && e->closed);
    pthread_mutex_unlock(&e->mu);
    if (destroy) {
        pthread_cond_destroy(&e->cv);
        pthread_mutex_destroy(&e->mu);
        free(e);
    }
}

int ol_stream_submit(void *engine, void *request)
{
    struct ol_stream_engine *e = engine;
    struct ol_sreq *r = request;

    if (e == NULL || r == NULL) {
        return -EINVAL;
    }
    if (!ol_sengine_enter(e)) {
        return -EBADF;
    }
    pthread_mutex_lock(&e->mu);
    if (e->stopping) {
        pthread_mutex_unlock(&e->mu);
        ol_sengine_leave(e);
        return -ECANCELED;
    }
    pthread_mutex_lock(&r->mu);
    if (r->submitted) {
        pthread_mutex_unlock(&r->mu);
        pthread_mutex_unlock(&e->mu);
        ol_sengine_leave(e);
        return -EBUSY;
    }
    r->submitted = 1;
    pthread_mutex_unlock(&r->mu);
    r->q_next = NULL;
    if (e->q_tail == NULL) {
        e->q_head = r;
    } else {
        e->q_tail->q_next = r;
    }
    e->q_tail = r;
    e->q_count++;
    /*
     * The wake and its attribution happen while the engine lock is still held.
     * Releasing it first would let the poll thread take and decide this request
     * before the wake error was recorded, and a cause appended after the record
     * is sealed would be lost — exactly the unprotected post-enqueue write
     * §5.1 forbids. The send is non-blocking, so holding `mu` here is bounded.
     */
    {
        int wake_error = ol_sengine_wake_locked(e);

        if (wake_error < 0) {
            ol_sreq_add_later(r, OL_S_CAUSE_OTHER, wake_error, 0);
        }
    }
#ifdef OL_TEST_PROBES
    if (r->op == OL_SOP_READ) {
        pthread_mutex_lock(&g_stream_test_records_mu);
        g_stream_test_submitted_read_fd = r->test_fd;
        g_stream_test_submitted_read_key = r->key;
        pthread_cond_broadcast(&g_stream_test_records_cv);
        pthread_mutex_unlock(&g_stream_test_records_mu);
    }
#endif
    pthread_mutex_unlock(&e->mu);
    ol_sengine_leave(e);
    return 0;
}

void ol_stream_ack(void *engine, void *request)
{
    struct ol_stream_engine *e = engine;
    struct ol_sreq *r = request;
    struct ol_stream *s;

    if (r == NULL) {
        return;
    }
    if (e != NULL) {
        pthread_mutex_lock(&e->mu);
        if (e->unacked > 0) {
            e->unacked--;
        }
        pthread_cond_broadcast(&e->cv);
        pthread_mutex_unlock(&e->mu);
    }
#ifdef OL_TEST_PROBES
    if (r->test_injected) {
        pthread_mutex_lock(&g_stream_test_records_mu);
        g_stream_test_record_acks++;
        pthread_cond_broadcast(&g_stream_test_records_cv);
        pthread_mutex_unlock(&g_stream_test_records_mu);
    }
    if (r->test_replayed) {
        if (r->test_ack_count > 0) {
            pthread_mutex_lock(&g_stream_test_records_mu);
            g_stream_test_replay_acks++;
            pthread_cond_broadcast(&g_stream_test_records_cv);
            pthread_mutex_unlock(&g_stream_test_records_mu);
        }
        r->test_ack_count++;
    }
#endif
    s = r->stream;
    if (s != NULL) {
        int refs;
        int closing;
#ifdef OL_TEST_PROBES
        int live_read = 0;
#endif

        pthread_mutex_lock(&s->mu);
#ifdef OL_TEST_PROBES
        if (!r->test_injected && r->op == OL_SOP_READ) {
            s->test_last_ack_key = r->key;
            if (s->test_live_read_key == r->key) {
                s->test_live_read_key = -1;
            }
            live_read = 1;
        }
#endif
        s->refs--;
        refs = s->refs;
        closing = s->closing;
        pthread_mutex_unlock(&s->mu);
        r->stream = NULL;
#ifdef OL_TEST_PROBES
        if (live_read) {
            pthread_mutex_lock(&g_stream_test_records_mu);
            if (g_stream_test_live_read_fd == r->test_fd &&
                g_stream_test_live_read_key == r->key) {
                g_stream_test_live_read_key = -1;
                pthread_cond_broadcast(&g_stream_test_records_cv);
            }
            pthread_mutex_unlock(&g_stream_test_records_mu);
        }
#endif
        /* The handle was already released: this ack is the last owner. */
        if (refs == 0 && closing) {
#ifdef OL_TEST_PROBES
            ol_test_stream_unregister(s);
#endif
            pthread_mutex_destroy(&s->mu);
            free(s);
        }
    }
#ifdef OL_TEST_PROBES
    ol_test_stream_ack_barrier_pause(r);
#endif
}

/* ------------------------------------------------------------------------- */
/* Poll thread                                                                */
/* ------------------------------------------------------------------------- */

/*
 * The permit. A stop and a claim compete on the request's own mutex, so a
 * stop that wins leaves no system call behind and a claim that wins is the
 * only thing that can decide.
 */
static int ol_sreq_try_claim(struct ol_sreq *r)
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

static void ol_sreq_unclaim(struct ol_sreq *r)
{
    pthread_mutex_lock(&r->mu);
    r->claimed = 0;
    pthread_mutex_unlock(&r->mu);
}

/* A stop that arrives after the claim but before the decision still counts. */
static int ol_sreq_take_stop(struct ol_sreq *r)
{
    int code;

    pthread_mutex_lock(&r->mu);
    code = r->stop_code;
    pthread_mutex_unlock(&r->mu);
    return code;
}

int ol_stream_request_decide(void *request, int status, int64_t count)
{
    struct ol_sreq *r = request;

    if (r == NULL) {
        return -EINVAL;
    }
    pthread_mutex_lock(&r->mu);
    if (r->decided || r->claimed) {
        pthread_mutex_unlock(&r->mu);
        return -EBUSY;
    }
    r->status = status;
    r->count = count;
    r->value = count;
    r->decided = 1;
    pthread_mutex_unlock(&r->mu);
    return 0;
}

/* Caller holds r->mu; commits the chosen result fields without posting. */
static void ol_sreq_store_result_locked(struct ol_sreq *r, int status, int64_t count)
{
    /*
     * A success that latched first keeps success and carries no causes.
     * Causes recorded earlier are dropped rather than attached to success.
     */
    if (status == 0) {
        r->later_count = 0;
    }
    r->status = status;
    r->count = count;
    r->value = count;
    r->first_status = status;
    /*
     * The first cause's own errno: a host-side stop has none, so it stays 0.
     * A positive status is an errno and is reported as its own native code.
     */
    r->first_native = (status > 0) ? status : 0;
    r->decided = 1;
}

/* Appends one real later cause while the request is still undecided. */
static void ol_sreq_add_later_locked(struct ol_sreq *r, int kind, int native, int64_t bytes)
{
    if (!r->decided && r->later_count < 2) {
        r->later_kind[r->later_count] = kind;
        r->later_native[r->later_count] = native;
        r->later_bytes[r->later_count] = bytes;
        r->later_count++;
    }
}

/*
 * Seals the record: stop selection, exact amount and ordered later causes are
 * committed under the request lock before the record is posted.
 */
static void ol_sreq_finish(struct ol_sreq *r, int status, int64_t count)
{
    struct ol_stream_engine *e = r->engine;

    pthread_mutex_lock(&r->mu);
    if (r->decided) {
        pthread_mutex_unlock(&r->mu);
        return;
    }
    if (r->stop_code != 0) {
        if (status != 0 && status != r->stop_code) {
            ol_sreq_add_later_locked(r, OL_S_CAUSE_OTHER, status, 0);
        }
        status = r->stop_code;
    }
    ol_sreq_store_result_locked(r, status, count);
    pthread_mutex_unlock(&r->mu);
    ol_sengine_post(e, r);
}

static void ol_sreq_add_later(struct ol_sreq *r, int kind, int native, int64_t bytes)
{
    pthread_mutex_lock(&r->mu);
    ol_sreq_add_later_locked(r, kind, native, bytes);
    pthread_mutex_unlock(&r->mu);
}

/*
 * The stop and I/O result arbitrate in ol_sreq_finish under the same request
 * lock as decided publication; a positive syscall count remains authoritative.
 */
static void ol_sreq_settle(struct ol_sreq *r, int io_status, int64_t count)
{
    ol_sreq_finish(r, io_status, count);
}

/*
 * Reads once. Returns 1 when the request was decided, 0 when it must be
 * retried later, and leaves the request undecided otherwise.
 */
static int ol_stream_read_once(struct ol_sreq *r)
{
    struct ol_stream *s = r->stream;
    int fd;
    ssize_t n;

    if (!ol_sreq_try_claim(r)) {
        int stop = ol_sreq_take_stop(r);
        if (stop != 0) {
            ol_sreq_finish(r, stop, 0);
            return 1;
        }
        return 0;
    }
    pthread_mutex_lock(&s->mu);
    fd = s->fd;
    pthread_mutex_unlock(&s->mu);
    if (fd < 0) {
        ol_sreq_finish(r, -EBADF, 0);
        return 1;
    }
#ifdef OL_TEST_PROBES
    ol_test_stream_probe_read_call(r);
#endif
    n = read(fd, r->buf, (size_t)r->size);
    if (n > 0) {
#ifdef OL_TEST_PROBES
        ol_test_stream_read_barrier_pause((int64_t)n);
#endif
        ol_strace(3, "read fd=%d key=%lld bytes=%lld", fd, (long long)r->key, (long long)n);
        ol_sreq_settle(r, 0, (int64_t)n);
        return 1;
    }
    if (n == 0) {
        /* Real EOF on a stream: a successful zero-length read. */
        ol_sreq_settle(r, 0, 0);
        return 1;
    }
    if (errno == EAGAIN || errno == EWOULDBLOCK) {
        ol_sreq_unclaim(r);
        return 0;
    }
    if (errno == EINTR) {
        /* Zero progress: the permit is spent, a retry needs a new one. */
        ol_sreq_unclaim(r);
        return 0;
    }
    ol_sreq_settle(r, errno, 0);
    return 1;
}

static int ol_stream_write_once(struct ol_sreq *r)
{
    struct ol_stream *s = r->stream;
    int fd;
    int is_socket;
    ssize_t n;

    if (!ol_sreq_try_claim(r)) {
        int stop = ol_sreq_take_stop(r);
        if (stop != 0) {
            ol_sreq_finish(r, stop, 0);
            return 1;
        }
        return 0;
    }
    pthread_mutex_lock(&s->mu);
    fd = s->fd;
    is_socket = s->is_socket;
    pthread_mutex_unlock(&s->mu);
    if (fd < 0) {
        ol_sreq_finish(r, -EBADF, 0);
        return 1;
    }
#ifdef OL_TEST_PROBES
    if (ol_test_write_zero_take()) {
        n = 0;
    } else
#endif
    if (is_socket) {
        /* MSG_NOSIGNAL: a peer reset is an error, never a process signal. */
        n = send(fd, r->buf, (size_t)r->size, MSG_NOSIGNAL);
    } else {
        n = write(fd, r->buf, (size_t)r->size);
    }
    if (n > 0) {
#ifdef OL_TEST_PROBES
        ol_test_write_barrier_pause((int64_t)n);
#endif
        ol_sreq_settle(r, 0, (int64_t)n);
        return 1;
    }
    if (n == 0) {
        /* A non-empty write that accepted nothing is a failure, not success. */
        ol_sreq_settle(r, OL_S_STATUS_WRITE_ZERO, 0);
        return 1;
    }
    if (errno == EAGAIN || errno == EWOULDBLOCK) {
#ifdef OL_TEST_PROBES
        ol_test_write_barrier_pause(-EAGAIN);
#endif
        ol_sreq_unclaim(r);
        return 0;
    }
    if (errno == EINTR) {
        ol_sreq_unclaim(r);
        return 0;
    }
    ol_sreq_settle(r, errno, 0);
    return 1;
}

static void ol_stream_shutdown_write(struct ol_sreq *r)
{
    struct ol_stream *s = r->stream;
    int fd;
    int status = 0;

    if (!ol_sreq_try_claim(r)) {
        int stop = ol_sreq_take_stop(r);
        if (stop != 0) {
            ol_sreq_finish(r, stop, 0);
            return;
        }
        ol_sreq_finish(r, -EBUSY, 0);
        return;
    }
    pthread_mutex_lock(&s->mu);
    fd = s->fd;
    if (fd < 0) {
        pthread_mutex_unlock(&s->mu);
        ol_sreq_finish(r, -EBADF, 0);
        return;
    }
    if (!s->write_shutdown) {
        if (s->is_socket) {
#ifdef OL_TEST_PROBES
            pthread_mutex_lock(&g_stream_shutdown_probe_mu);
            g_stream_shutdown_probe_calls++;
            pthread_mutex_unlock(&g_stream_shutdown_probe_mu);
#endif
            status = shutdown(fd, SHUT_WR) == 0 ? 0 : -errno;
            if (status == 0) {
                s->write_shutdown = 1;
            }
        } else {
            /*
             * A pipe has no half-close syscall: releasing the write end this
             * binding owns is the half-close. The descriptor is released once,
             * by whichever of shutdown or close runs first.
             */
            close(fd);
            s->fd = -1;
            s->released_fd = fd;
            s->write_shutdown = 1;
            status = 0;
        }
        s->shutdown_status = status;
    } else {
        /* Repeating the half-close must not repeat the syscall. */
        status = s->shutdown_status;
    }
    pthread_mutex_unlock(&s->mu);
    ol_sreq_settle(r, status, 0);
}

static void ol_stream_close(struct ol_sreq *r)
{
    struct ol_stream *s = r->stream;
    int status = 0;

    pthread_mutex_lock(&s->mu);
    s->closing = 1;
    if (!s->closed) {
        if (s->fd >= 0) {
            int fd = s->fd;

            s->fd = -1;
            if (close(fd) < 0) {
                status = -errno;
            }
            s->released_fd = fd;
        }
        s->closed = 1;
    }
    pthread_mutex_unlock(&s->mu);
    ol_sreq_settle(r, status, 0);
}

/* Takes the first not-yet-claimed request of one direction from the queue. */
static struct ol_sreq *ol_sengine_peek(struct ol_stream_engine *e, int op)
{
    struct ol_sreq *r;

    pthread_mutex_lock(&e->mu);
    for (r = e->q_head; r != NULL; r = r->q_next) {
        if (r->op == op) {
            break;
        }
    }
    pthread_mutex_unlock(&e->mu);
    return r;
}

/*
 * One poll round. Readiness only says "try"; the permit is still required and
 * is taken inside the read/write helper immediately before the call.
 */
static void ol_sengine_round(struct ol_stream_engine *e)
{
    struct ol_sreq *rd = ol_sengine_peek(e, OL_SOP_READ);
    struct ol_sreq *wr = ol_sengine_peek(e, OL_SOP_WRITE);
    struct pollfd fds[3];
    int nfds = 0;
    int timeout = OL_S_POLL_MS;

    /*
     * With no data request there is nothing to poll for except the wake
     * channel, but returning immediately would spin the poll thread at 100%
     * CPU (measured: three idle engines used ~3 s CPU per second of wall
     * time). Block on the wake channel alone instead, for the same bounded
     * round timeout that a busy engine uses.
     */
    if (rd == NULL && wr == NULL) {
        if (e->wake_pipe[0] >= 0) {
            struct pollfd idle;

            idle.fd = e->wake_pipe[0];
            idle.events = POLLIN;
            idle.revents = 0;
            (void)poll(&idle, 1, timeout);
        } else {
            /* A broken channel must not spin either. */
            usleep((useconds_t)timeout * 1000);
        }
#ifdef OL_TEST_PROBES
        ol_test_stream_probe_idle_round_complete(e);
#endif
        return;
    }

    if (rd != NULL) {
        pthread_mutex_lock(&rd->stream->mu);
        fds[nfds].fd = rd->stream->fd;
        pthread_mutex_unlock(&rd->stream->mu);
        fds[nfds].events = POLLIN;
        fds[nfds].revents = 0;
        nfds++;
#ifdef OL_TEST_PROBES
        ol_test_stream_probe_read_poll(e, rd);
#endif
    }
    if (wr != NULL) {
        pthread_mutex_lock(&wr->stream->mu);
        fds[nfds].fd = wr->stream->fd;
        pthread_mutex_unlock(&wr->stream->mu);
        fds[nfds].events = POLLOUT;
        fds[nfds].revents = 0;
        nfds++;
    }
    fds[nfds].fd = e->wake_pipe[0];
    fds[nfds].events = POLLIN;
    fds[nfds].revents = 0;
    if (fds[nfds].fd < 0) {
        /* The channel is gone; the round timeout keeps the queue draining. */
        fds[nfds].fd = -1;
    }
    nfds++;

    (void)poll(fds, (nfds_t)nfds, timeout);

    /* Drain the wake pipe; its byte is only a hint. */
    if (e->wake_pipe[0] >= 0) {
        uint8_t drain[32];

        while (read(e->wake_pipe[0], drain, sizeof(drain)) > 0) {
        }
    }

    /* Posted requests unlink themselves; nothing is touched afterwards. */
    if (rd != NULL) { (void)ol_stream_read_once(rd); }
    if (wr != NULL) { (void)ol_stream_write_once(wr); }
}

/* Control operations run once, in submission order. */
static void ol_sengine_control(struct ol_stream_engine *e)
{
    struct ol_sreq *r;

    for (;;) {
        pthread_mutex_lock(&e->mu);
        for (r = e->q_head; r != NULL; r = r->q_next) {
            if (r->op == OL_SOP_SHUTDOWN_WRITE || r->op == OL_SOP_CLOSE) {
                break;
            }
        }
        pthread_mutex_unlock(&e->mu);
        if (r == NULL) {
            return;
        }
        if (r->op == OL_SOP_SHUTDOWN_WRITE) {
            ol_stream_shutdown_write(r);
        } else {
            ol_stream_close(r);
        }
    }
}

static void *ol_stream_poll_main(void *arg)
{
    struct ol_stream_engine *e = arg;
    sigset_t block;
    sigset_t previous;

    /*
     * A pipe write with no reader raises SIGPIPE. Blocking it in this thread
     * keeps the failure an EPIPE return, which is the I/O result the contract
     * requires; the process-wide disposition is left untouched.
     */
    sigemptyset(&block);
    sigaddset(&block, SIGPIPE);
    pthread_sigmask(SIG_BLOCK, &block, &previous);

    for (;;) {
        pthread_mutex_lock(&e->mu);
        if (e->stopping && e->q_count == 0) {
            pthread_mutex_unlock(&e->mu);
            break;
        }
        pthread_mutex_unlock(&e->mu);
        ol_sengine_control(e);
        ol_sengine_round(e);
    }
    ol_sengine_wake(e);
    pthread_sigmask(SIG_SETMASK, &previous, NULL);
    return NULL;
}

/* ------------------------------------------------------------------------- */
/* Engine                                                                     */
/* ------------------------------------------------------------------------- */

void *ol_stream_engine_new(void)
{
    struct ol_stream_engine *e;

    e = calloc(1, sizeof(*e));
    if (e == NULL) {
        return NULL;
    }
    if (pthread_mutex_init(&e->mu, NULL) != 0) {
        free(e);
        errno = ENOMEM;
        return NULL;
    }
    if (pthread_cond_init(&e->cv, NULL) != 0) {
        pthread_mutex_destroy(&e->mu);
        free(e);
        errno = ENOMEM;
        return NULL;
    }
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, e->wake_pipe) != 0) {
        pthread_cond_destroy(&e->cv);
        pthread_mutex_destroy(&e->mu);
        free(e);
        return NULL;
    }
    for (int i = 0; i < 2; i++) {
        int flags = fcntl(e->wake_pipe[i], F_GETFD, 0);

        (void)fcntl(e->wake_pipe[i], F_SETFD, flags | FD_CLOEXEC);
        flags = fcntl(e->wake_pipe[i], F_GETFL, 0);
        (void)fcntl(e->wake_pipe[i], F_SETFL, flags | O_NONBLOCK);
    }
    e->joined = 0;
    if (pthread_create(&e->thread, NULL, ol_stream_poll_main, e) != 0) {
        close(e->wake_pipe[0]);
        close(e->wake_pipe[1]);
        pthread_cond_destroy(&e->cv);
        pthread_mutex_destroy(&e->mu);
        free(e);
        errno = ENOMEM;
        return NULL;
    }
    e->thread_started = 1;
    return e;
}

void *ol_stream_from_fd(void *engine, int fd)
{
    struct ol_stream_engine *e = engine;
    struct ol_stream *s;
    int type = 0;
    socklen_t length = sizeof(type);
    int flags;

    if (e == NULL || fd < 0) {
        errno = EINVAL;
        return NULL;
    }
    flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0) {
        return NULL;
    }
    /* The descriptor must be non-blocking: this provider never blocks a thread. */
    if ((flags & O_NONBLOCK) == 0 && fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0) {
        return NULL;
    }
    s = calloc(1, sizeof(*s));
    if (s == NULL) {
        errno = ENOMEM;
        return NULL;
    }
    if (pthread_mutex_init(&s->mu, NULL) != 0) {
        free(s);
        errno = ENOMEM;
        return NULL;
    }
    s->engine = e;
    s->fd = fd;
    s->released_fd = -1;
    s->refs = 1;
    s->is_socket = getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &length) == 0;
#ifdef OL_TEST_PROBES
    s->test_last_ack_key = -1;
    s->test_live_read_key = -1;
    s->test_replay_key = -1;
    ol_test_stream_register(s);
    pthread_mutex_lock(&g_stream_test_records_mu);
    g_stream_test_live_read_fd = fd;
    g_stream_test_live_read_key = -1;
    pthread_mutex_unlock(&g_stream_test_records_mu);
#endif
    return s;
}

/*
 * Drops the handle reference. The object survives until every request that was
 * created against it has been acked, so a close that runs first cannot free the
 * descriptor state out from under a request that is still retiring.
 */
int ol_stream_release(void *stream)
{
    struct ol_stream *s = stream;
    int refs;

    if (s == NULL) {
        return 0;
    }
    pthread_mutex_lock(&s->mu);
    s->closing = 1;
    if (s->refs > 0) { s->refs--; }
    refs = s->refs;
    pthread_mutex_unlock(&s->mu);
    if (refs != 0) {
        /* Requests still hold it; each ack drops one and the last frees it. */
        return -EBUSY;
    }
#ifdef OL_TEST_PROBES
    ol_test_stream_unregister(s);
#endif
    pthread_mutex_destroy(&s->mu);
    free(s);
    return 0;
}

int ol_stream_shutdown_result(void *stream)
{
    struct ol_stream *s = stream;
    int status;

    if (s == NULL) {
        return -EINVAL;
    }
    pthread_mutex_lock(&s->mu);
    status = s->shutdown_status;
    pthread_mutex_unlock(&s->mu);
    return status;
}

int64_t ol_stream_released_fd(void *stream)
{
    struct ol_stream *s = stream;
    int64_t released;

    if (s == NULL) {
        return -1;
    }
    pthread_mutex_lock(&s->mu);
    released = s->released_fd;
    pthread_mutex_unlock(&s->mu);
    return released;
}

int ol_stream_exit_stage(void *engine)
{
    struct ol_stream_engine *e = engine;
    int stage;

    if (e == NULL) {
        return OL_STREAM_EXIT_RUNNING;
    }
    pthread_mutex_lock(&e->mu);
    stage = e->stage;
    pthread_mutex_unlock(&e->mu);
    return stage;
}

int ol_stream_quiescent(void *engine)
{
    struct ol_stream_engine *e = engine;
    int ready;

    if (e == NULL) {
        return 0;
    }
    /*
     * A predicate, not a transition: a caller may observe a quiet instant and
     * then submit again, so latching a monotonic stage here would report
     * QUIESCENT for an engine that is busy. The stage is published by `stop`,
     * which is the point where the engine has actually stopped admitting.
     */
    pthread_mutex_lock(&e->mu);
    ready = (e->q_count == 0 && e->done_count == 0 && e->unacked == 0);
    pthread_mutex_unlock(&e->mu);
    return ready;
}

int ol_stream_engine_joined(void *engine)
{
    struct ol_stream_engine *e = engine;

    if (e == NULL) {
        return 0;
    }
    pthread_mutex_lock(&e->mu);
    {
        int joined = e->joined;
        pthread_mutex_unlock(&e->mu);
        return joined;
    }
}

int ol_stream_engine_stop(void *engine)
{
    struct ol_stream_engine *e = engine;

    if (e == NULL) {
        return 0;
    }
    /*
     * Stop admission first, then wait for the barrier. The other order
     * deadlocks: an in-flight request can only be retired by the stop that
     * follows, so a barrier taken first would never be satisfied.
     */
    pthread_mutex_lock(&e->mu);
    e->stopping = 1;
    pthread_mutex_unlock(&e->mu);
    ol_sengine_wake(e);
    /*
     * The barrier waits for work that can still change: requests not yet
     * decided, and records not yet consumed. A record that is decided and
     * queued is already final — waiting for the caller to pick it up would
     * block forever whenever a caller stops after abandoning its handle, which
     * is exactly the hang this used to have. Those records are dropped in
     * `release` and counted as abandoned.
     */
    for (;;) {
        int ready;

        pthread_mutex_lock(&e->mu);
        ready = (e->q_count == 0 && e->unacked == 0);
        if (ready && e->stage < OL_STREAM_EXIT_QUIESCENT) {
            e->stage = OL_STREAM_EXIT_QUIESCENT;
            e->abandoned = e->done_count;
        }
        pthread_mutex_unlock(&e->mu);
#ifdef OL_TEST_PROBES
        if (ready) {
            ol_test_exit_barrier_pause(e);
        }
#endif
        if (ready) {
            break;
        }
        usleep(1000);
    }
    if (e->thread_started) {
        pthread_join(e->thread, NULL);
        e->thread_started = 0;
    }
    pthread_mutex_lock(&e->mu);
    e->joined = 1;
    if (e->stage < OL_STREAM_EXIT_JOINED) {
        e->stage = OL_STREAM_EXIT_JOINED;
    }
    pthread_mutex_unlock(&e->mu);
    return 0;
}

int ol_stream_engine_ready_to_release(void *engine)
{
    struct ol_stream_engine *e = engine;
    int ready;

    if (e == NULL) {
        return 0;
    }
    /*
     * Same rule as the barrier: a decided record still queued is final and is
     * abandoned rather than waited for, so it does not block release.
     */
    pthread_mutex_lock(&e->mu);
    ready = e->joined && e->q_count == 0 && e->unacked == 0;
    if (ready) {
        e->abandoned = e->done_count;
        if (e->stage < OL_STREAM_EXIT_DESTROYABLE) {
            e->stage = OL_STREAM_EXIT_DESTROYABLE;
        }
    }
    pthread_mutex_unlock(&e->mu);
    return ready;
}

int ol_stream_engine_release(void *engine)
{
    struct ol_stream_engine *e = engine;
    int stage;

    if (e == NULL) {
        return 0;
    }
    pthread_mutex_lock(&e->mu);
    stage = e->stage;
    pthread_mutex_unlock(&e->mu);
    /*
     * Release requires the explicit destroyable confirmation: freeing on a
     * merely joined engine would skip the evidence the contract asks for.
     */
    if (stage < OL_STREAM_EXIT_DESTROYABLE) {
        return -EBUSY;
    }
    /* The read end may already be gone: the wake-break fixture closes it. */
    if (e->wake_pipe[0] >= 0) {
        close(e->wake_pipe[0]);
    }
    if (e->wake_pipe[1] >= 0) {
        close(e->wake_pipe[1]);
    }
    /*
     * The engine block itself is never freed.
     *
     * A caller can enter an exported function with a valid pointer and be
     * descheduled before taking its reference, so reference counting alone
     * cannot close the window — that is exactly the use-after-free F8 shows.
     * Per native-io.md §10 the provider's native state lives for the process
     * lifetime, so this retires the resources and marks the block closed while
     * leaving its mutex and flags valid. Callers that arrive afterwards see
     * `closed` and are refused instead of dereferencing freed memory.
     */
    pthread_mutex_lock(&e->mu);
    e->closed = 1;
    pthread_cond_destroy(&e->cv);
    pthread_mutex_unlock(&e->mu);
    return 0;
}

int ol_stream_engine_destroy(void *engine)
{
    struct ol_stream_engine *e = engine;
    int closed;
    int refs;

    if (e == NULL) {
        return 0;
    }
    pthread_mutex_lock(&e->mu);
    closed = e->closed;
    refs = e->refs;
    pthread_mutex_unlock(&e->mu);
    /*
     * Destroy is the caller's promise that no other thread can still reach this
     * pointer. It still refuses while a call is in flight, so a caller that
     * breaks that promise gets an error instead of a use-after-free.
     */
    if (!closed || refs != 0) {
        return -EBUSY;
    }
    pthread_mutex_destroy(&e->mu);
    free(e);
    return 0;
}

/*
 * Stop, confirm, release. The confirmation is performed here rather than left
 * to the caller: this entry has always meant "run the whole handshake", and a
 * caller that wants to observe the stages calls the three steps itself.
 */
int ol_stream_engine_free(void *engine)
{
    int rc = ol_stream_engine_stop(engine);

    if (rc != 0) {
        return rc;
    }
    if (!ol_stream_engine_ready_to_release(engine)) {
        return -EBUSY;
    }
    rc = ol_stream_engine_release(engine);
    if (rc != 0) {
        return rc;
    }
    return ol_stream_engine_destroy(engine);
}

/* ------------------------------------------------------------------------- */
/* Fixture TCP helpers (instrumented builds only)                             */
/* ------------------------------------------------------------------------- */

#ifdef OL_TEST_PROBES
int ol_test_tcp_listen(int *out_port)
{
    struct sockaddr_in address;
    socklen_t length = sizeof(address);
    int fd;
    int one = 1;

    if (out_port == NULL) {
        return -1;
    }
    fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        return -1;
    }
    (void)setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    memset(&address, 0, sizeof(address));
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    address.sin_port = 0;
    if (bind(fd, (struct sockaddr *)&address, sizeof(address)) != 0) {
        close(fd);
        return -1;
    }
    if (listen(fd, 1) != 0) {
        close(fd);
        return -1;
    }
    if (getsockname(fd, (struct sockaddr *)&address, &length) != 0) {
        close(fd);
        return -1;
    }
    *out_port = (int)ntohs(address.sin_port);
    return fd;
}

int ol_test_tcp_accept(int listen_fd)
{
    int fd;

    do {
        fd = accept(listen_fd, NULL, NULL);
    } while (fd < 0 && errno == EINTR);
    if (fd < 0) {
        return -1;
    }
    (void)fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK);
    return fd;
}

int ol_test_pipe(int fds[2])
{
    int raw[2];

    if (fds == NULL) {
        return -EINVAL;
    }
    if (pipe2(raw, O_CLOEXEC | O_NONBLOCK) != 0) {
        return -errno;
    }
    fds[0] = raw[0];
    fds[1] = raw[1];
    return 0;
}

int ol_test_pipe_buf(void) { return PIPE_BUF; }

int ol_test_break_wake(void *engine)
{
    struct ol_stream_engine *e = engine;
    int write_fd;

    if (e == NULL) {
        return -EINVAL;
    }
    /*
     * Only the write end goes away. Closing the read end as well would race the
     * poll thread, which reads `wake_pipe[0]` outside the engine lock: the
     * descriptor could be closed while `poll` still holds the number. Removing
     * the writer is enough to make every wake fail deterministically, and the
     * reader stays valid until `release`, where nothing else can be polling it.
     */
    pthread_mutex_lock(&e->mu);
    write_fd = e->wake_pipe[1];
    e->wake_pipe[1] = -1;
    pthread_mutex_unlock(&e->mu);
    if (write_fd < 0) {
        return -EALREADY;
    }
    close(write_fd);
    return 0;
}

int ol_test_notify_broken(void *engine)
{
    struct ol_stream_engine *e = engine;
    int broken;

    if (e == NULL) {
        return -EINVAL;
    }
    pthread_mutex_lock(&e->mu);
    broken = e->notify_broken;
    pthread_mutex_unlock(&e->mu);
    return broken;
}

int ol_test_tcp_connect(int port)
{
    struct sockaddr_in address;
    int fd;

    fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        return -1;
    }
    memset(&address, 0, sizeof(address));
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    address.sin_port = htons((uint16_t)port);
    if (connect(fd, (struct sockaddr *)&address, sizeof(address)) != 0) {
        close(fd);
        return -1;
    }
    (void)fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK);
    return fd;
}
int ol_test_tcp_pair(int fds[2], int send_buffer)
{
    int listener = -1;
    int client = -1;
    int peer = -1;
    int port;
    int flags;
    int rc = -EIO;

    if (fds == NULL || send_buffer <= 0) {
        return -EINVAL;
    }
    listener = ol_test_tcp_listen(&port);
    if (listener < 0) {
        rc = errno == 0 ? -EIO : -errno;
        goto fail;
    }
    client = ol_test_tcp_connect(port);
    if (client < 0) {
        rc = errno == 0 ? -EIO : -errno;
        goto fail;
    }
    peer = ol_test_tcp_accept(listener);
    if (peer < 0) {
        rc = errno == 0 ? -EIO : -errno;
        goto fail;
    }
    if (setsockopt(client, SOL_SOCKET, SO_SNDBUF, &send_buffer, sizeof(send_buffer)) != 0) {
        rc = -errno;
        goto fail;
    }
    flags = fcntl(peer, F_GETFL, 0);
    if (flags < 0 || fcntl(peer, F_SETFL, flags & ~O_NONBLOCK) != 0) {
        rc = -errno;
        goto fail;
    }
    close(listener);
    fds[0] = client;
    fds[1] = peer;
    return 0;

fail:
    if (listener >= 0) {
        close(listener);
    }
    if (client >= 0) {
        close(client);
    }
    if (peer >= 0) {
        close(peer);
    }
    return rc;
}

int64_t ol_test_tcp_fill_send_buffer(int fd)
{
    uint8_t bytes[16384];
    int64_t total = 0;
    const int64_t limit = INT64_C(64) * 1024 * 1024;

    if (fd < 0) {
        return -EINVAL;
    }
    memset(bytes, 0x61, sizeof(bytes));
    while (total < limit) {
        ssize_t n = send(fd, bytes, sizeof(bytes), MSG_NOSIGNAL);
        if (n > 0) {
            total += (int64_t)n;
        } else if (n == 0) {
            return -EIO;
        } else if (errno == EINTR) {
            continue;
        } else if (errno == EAGAIN || errno == EWOULDBLOCK) {
            return total;
        } else {
            return -errno;
        }
    }
    return -ENOBUFS;
}

int ol_test_tcp_abort_peer(int fd)
{
    struct linger reset = {1, 0};

    if (fd < 0) {
        return -EINVAL;
    }
    if (setsockopt(fd, SOL_SOCKET, SO_LINGER, &reset, sizeof(reset)) != 0) {
        return -errno;
    }
    return close(fd) == 0 ? 0 : -errno;
}

int ol_test_tcp_read_exact(int fd, unsigned char *buffer, int64_t count)
{
    int64_t offset = 0;

    if (fd < 0 || count < 0 || (count > 0 && buffer == NULL)) {
        return -EINVAL;
    }
    if ((uint64_t)count > (uint64_t)SIZE_MAX) {
        return -EOVERFLOW;
    }
    while (offset < count) {
        ssize_t n = read(fd, buffer + (size_t)offset, (size_t)(count - offset));
        if (n > 0) {
            offset += (int64_t)n;
        } else if (n == 0) {
            return -EPIPE;
        } else if (errno != EINTR) {
            return -errno;
        }
    }
    return 0;
}

int ol_test_tcp_expect_eof(int fd)
{
    unsigned char byte;
    ssize_t n;

    if (fd < 0) {
        return -EINVAL;
    }
    do {
        n = read(fd, &byte, sizeof(byte));
    } while (n < 0 && errno == EINTR);
    if (n == 0) {
        return 1;
    }
    if (n > 0) {
        return 0;
    }
    return -errno;
}


int ol_test_fd_is_open(int fd)
{
    if (fd < 0) {
        return -EINVAL;
    }
    if (fcntl(fd, F_GETFD) >= 0) {
        return 1;
    }
    return errno == EBADF ? 0 : -errno;
}
#endif /* OL_TEST_PROBES */
