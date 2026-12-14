/* Qualification-only wrappers: never allow an erroneous concurrent call to
 * reach the legacy native handle. The winning calls still use the real archive. */
#define _POSIX_C_SOURCE 200809L
#include "oros_http_files.h"

#include <assert.h>
#include <errno.h>
#include <pthread.h>
#include <stdint.h>
#include <time.h>

#define WRITE_CALL 1
#define PREPARE_CALL 2
#define PUBLISH_CALL 3
#define ABORT_CALL 4
#define SEALED_WAIT 5
#define FOLLOWER_WAIT 6
#define ABORT_COMPLETED 7
#define PREPARE_COMPLETED 8
#define BEGIN_CALL 9
#define EVENT_COUNT 10

static pthread_mutex_t gate = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t changed = PTHREAD_COND_INITIALIZER;
static int counts[EVENT_COUNT];
static int active;
static int parked;
static int released;
static int overlaps;

void ol_http_upload_reset(int op)
{
    pthread_mutex_lock(&gate);
    assert(active == 0 && ((op >= WRITE_CALL && op <= ABORT_CALL) || op == PREPARE_COMPLETED));
    for (int i = 0; i < EVENT_COUNT; ++i) { counts[i] = 0; }
    parked = op;
    released = 0;
    overlaps = 0;
    pthread_mutex_unlock(&gate);
}

void ol_http_upload_mark(int event)
{
    assert(event == SEALED_WAIT || event == FOLLOWER_WAIT);
    pthread_mutex_lock(&gate);
    counts[event]++;
    pthread_cond_broadcast(&changed);
    pthread_mutex_unlock(&gate);
}

int ol_http_upload_await(int event)
{
    struct timespec end;
    assert(clock_gettime(CLOCK_REALTIME, &end) == 0);
    end.tv_sec += 5;
    pthread_mutex_lock(&gate);
    while (counts[event] == 0) {
        int rc = pthread_cond_timedwait(&changed, &gate, &end);
        if (rc != 0) { pthread_mutex_unlock(&gate); return rc; }
    }
    pthread_mutex_unlock(&gate);
    return 0;
}

int ol_http_upload_count(int event)
{
    pthread_mutex_lock(&gate);
    int number = event == 0 ? overlaps : counts[event];
    pthread_mutex_unlock(&gate);
    return number;
}

void ol_http_upload_release(void)
{
    pthread_mutex_lock(&gate);
    released = 1;
    pthread_cond_broadcast(&changed);
    pthread_mutex_unlock(&gate);
}

static int enter(int operation)
{
    pthread_mutex_lock(&gate);
    counts[operation]++;
    if (active != 0) {
        overlaps++;
        pthread_mutex_unlock(&gate);
        return 0;
    }
    active = operation;
    pthread_cond_broadcast(&changed);
    while (parked == operation && !released) { pthread_cond_wait(&changed, &gate); }
    pthread_mutex_unlock(&gate);
    return 1;
}

static void leave(int operation)
{
    pthread_mutex_lock(&gate);
    assert(active == operation);
    if (operation == ABORT_CALL) { counts[ABORT_COMPLETED]++; }
    active = 0;
    pthread_mutex_unlock(&gate);
}

int32_t __real_oros_http_files_upload_write(uint64_t, const uint8_t *, uint64_t, int64_t *);
int32_t __real_oros_http_files_upload_prepare(uint64_t, int64_t *);

int32_t __real_oros_http_files_upload_begin(void *, const uint8_t *, uint64_t, uint64_t, uint64_t *, int64_t *);

int32_t __wrap_oros_http_files_upload_begin(void *lease, const uint8_t *name, uint64_t size,
    uint64_t maximum, uint64_t *handle, int64_t *error)
{
    pthread_mutex_lock(&gate);
    counts[BEGIN_CALL]++;
    pthread_mutex_unlock(&gate);
    return __real_oros_http_files_upload_begin(lease, name, size, maximum, handle, error);
}
int32_t __real_oros_http_files_upload_publish(uint64_t, int64_t *);
void __real_oros_http_files_upload_abort(uint64_t);

int32_t __wrap_oros_http_files_upload_write(uint64_t owner, const uint8_t *bytes, uint64_t size, int64_t *error)
{
    if (!enter(WRITE_CALL)) { return OROS_HTTP_FILES_SYSTEM_FAILURE; }
    int32_t rc = __real_oros_http_files_upload_write(owner, bytes, size, error);
    leave(WRITE_CALL);
    return rc;
}

int32_t __wrap_oros_http_files_upload_prepare(uint64_t owner, int64_t *error)
{
    if (!enter(PREPARE_CALL)) { return OROS_HTTP_FILES_SYSTEM_FAILURE; }
    int32_t rc = __real_oros_http_files_upload_prepare(owner, error);
    if (rc == OROS_HTTP_FILES_OK) {
        pthread_mutex_lock(&gate);
        counts[PREPARE_COMPLETED]++;
        pthread_cond_broadcast(&changed);
        while (parked == PREPARE_COMPLETED && !released) { pthread_cond_wait(&changed, &gate); }
        pthread_mutex_unlock(&gate);
    }
    leave(PREPARE_CALL);
    return rc;
}

int32_t __wrap_oros_http_files_upload_publish(uint64_t owner, int64_t *error)
{
    if (!enter(PUBLISH_CALL)) { return OROS_HTTP_FILES_SYSTEM_FAILURE; }
    int32_t rc = __real_oros_http_files_upload_publish(owner, error);
    leave(PUBLISH_CALL);
    return rc;
}

void __wrap_oros_http_files_upload_abort(uint64_t owner)
{
    if (!enter(ABORT_CALL)) { return; }
    __real_oros_http_files_upload_abort(owner);
    leave(ABORT_CALL);
}
