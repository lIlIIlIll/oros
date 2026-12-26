/* Qualification only. The isolated archive redirects the resolver's libc calls
 * here and renames its submit/stop/ack/free definitions. Forward every call.
 * Hold the worker with a real libc list, then the dispatcher before ack.
 * Neither test rendezvous holds a managed pointer, callback or engine lock. */
#define _GNU_SOURCE
#include "ol_resolver.h"
#include <errno.h>
#include <netdb.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <time.h>

static pthread_mutex_t gate = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t changed = PTHREAD_COND_INITIALIZER;
static int waiting;
static int armed;
static _Atomic int32_t submissions, lists, acknowledgements, releases, stop;

int32_t ol_real_submit(void *, void *);
int32_t ol_real_stop(void *, int32_t);
int32_t ol_real_ack(void *, void *);
int32_t ol_real_free(void *);

void ol_retirement_arm(void)
{
    pthread_mutex_lock(&gate);
    if (armed || waiting) { abort(); }
    stop = 0;
    armed = 1;
    pthread_mutex_unlock(&gate);
}

/* Only the qualification controller waits for arrival. A timeout is failure,
 * never evidence that a request was stopped. */
static int32_t await_stage(int stage)
{
    struct timespec until;
    if (clock_gettime(CLOCK_REALTIME, &until)) { return 0; }
    until.tv_sec += 5;
    pthread_mutex_lock(&gate);
    int status = 0;
    while (waiting != stage && !status) { status = pthread_cond_timedwait(&changed, &gate, &until); }
    pthread_mutex_unlock(&gate);
    return status == 0;
}

int32_t ol_retirement_wait(void) { return await_stage(1); }

int32_t ol_retirement_advance_to_ack(void)
{
    pthread_mutex_lock(&gate);
    armed = 2;
    pthread_cond_broadcast(&changed);
    pthread_mutex_unlock(&gate);
    return await_stage(2);
}

static void hold_stage(int stage)
{
    pthread_mutex_lock(&gate);
    if (armed == stage) {
        waiting = stage;
        pthread_cond_broadcast(&changed);
        while (armed == stage) { pthread_cond_wait(&changed, &gate); }
        waiting = 0;
    }
    pthread_mutex_unlock(&gate);
}

void ol_retirement_resume(void)
{
    pthread_mutex_lock(&gate);
    armed = 0;
    pthread_cond_broadcast(&changed);
    pthread_mutex_unlock(&gate);
}

int ol_held_lookup(const char *host, const char *service, const struct addrinfo *hints, struct addrinfo **out)
{
    int status = getaddrinfo(host, service, hints, out);
    int saved = errno;
    if (status == 0 && *out) { hold_stage(1); }
    errno = saved;
    return status;
}

void ol_counted_freeaddrinfo(struct addrinfo *list)
{
    freeaddrinfo(list);
    ++lists;
}

int32_t ol_resolver_submit(void *engine, void *request)
{
    ++submissions;
    return ol_real_submit(engine, request);
}

int32_t ol_resolver_request_stop(void *request, int32_t code)
{
    int32_t result = ol_real_stop(request, code);
    if (result == 1) { stop = code; }
    return result;
}

int32_t ol_resolver_ack(void *engine, void *request)
{
    hold_stage(2);
    int32_t status = ol_real_ack(engine, request);
    if (!status) { ++acknowledgements; }
    return status;
}

int32_t ol_resolver_free(void *request)
{
    int32_t status = ol_real_free(request);
    if (!status) { ++releases; }
    return status;
}

/* Only one request can be live. At the second gate libc storage is already
 * gone but the stopped record still owns the sole admission. */
int32_t ol_retirement_matches(int32_t submitted, int32_t freed_lists, int32_t retired, int32_t reason)
{
    return submissions == submitted && lists == freed_lists && acknowledgements == retired &&
        releases == retired && stop == reason;
}
