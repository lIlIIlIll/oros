/* Qualification only. Reuse the real libc result gate and count successful
 * submissions separately from attempted submissions. The controller waits
 * without holding the resolver mutex and never polls a scheduler flag. */
#define ol_resolver_submit ol_counted_submit
#include "resolver_retirement.c"
#undef ol_resolver_submit

static int32_t accepted;

int32_t ol_resolver_submit(void *engine, void *request)
{
    int32_t status = ol_counted_submit(engine, request);
    if (status == 0) {
        pthread_mutex_lock(&gate);
        ++accepted;
        pthread_cond_broadcast(&changed);
        pthread_mutex_unlock(&gate);
    }
    return status;
}

int32_t ol_queue_wait_submitted(int32_t target)
{
    struct timespec until;
    if (clock_gettime(CLOCK_REALTIME, &until)) { return 0; }
    until.tv_sec += 5;
    pthread_mutex_lock(&gate);
    int status = 0;
    while (accepted < target && !status) { status = pthread_cond_timedwait(&changed, &gate, &until); }
    int matched = !status && accepted == target;
    pthread_mutex_unlock(&gate);
    return matched;
}
