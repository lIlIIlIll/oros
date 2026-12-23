/* Qualification only. The controller observes the production admission fence
 * after it returns, without retaining the engine or taking its mutex. */
#include "resolver_queue.c"

void ol_observed_real_stop(void *engine);
static int fenced;
static atomic_int corrupt_family;

int32_t ol_real_result_address(void *, int32_t, uint8_t *, int32_t, int32_t *, int32_t *, int32_t *);

void ol_observation_corrupt_family(void)
{
    corrupt_family = 1;
}

/* Preserve the worker's real bytes, size, port and lifetime. Replace just the
 * returned family once, after the production accessor copied the record. */
int32_t ol_resolver_result_address(void *request, int32_t index, uint8_t *octets, int32_t capacity,
                                   int32_t *family, int32_t *port, int32_t *scope)
{
    int32_t size = ol_real_result_address(request, index, octets, capacity, family, port, scope);
    if (size > 0 && family != NULL && atomic_exchange(&corrupt_family, 0)) {
        *family = 5;
    }
    return size;
}

void ol_resolver_stop(void *engine)
{
    ol_observed_real_stop(engine);
    pthread_mutex_lock(&gate);
    fenced = 1;
    pthread_cond_broadcast(&changed);
    pthread_mutex_unlock(&gate);
}

int32_t ol_observation_wait_fence(void)
{
    struct timespec until;
    if (clock_gettime(CLOCK_REALTIME, &until)) { return 0; }
    until.tv_sec += 5;
    pthread_mutex_lock(&gate);
    int status = 0;
    while (!fenced && !status) { status = pthread_cond_timedwait(&changed, &gate, &until); }
    int reached = !status && fenced;
    pthread_mutex_unlock(&gate);
    return reached;
}
