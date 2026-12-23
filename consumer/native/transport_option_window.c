/* Qualification only. The listener rendezvous precedes native engine locks;
 * the stream rendezvous follows the worker's syscall permit. Never retain a
 * descriptor, address or managed callback beyond the intercepted call. */
#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <stdint.h>
#include <sys/socket.h>
#include <time.h>

enum window_stage { IDLE, ARMED, ENTERED, RELEASED, FAILED };
static pthread_mutex_t gate = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t changed = PTHREAD_COND_INITIALIZER;
static enum window_stage stage;

static int wait_until(enum window_stage target)
{
    struct timespec due;
    if (clock_gettime(CLOCK_REALTIME, &due) != 0) {
        return errno;
    }
    due.tv_sec += 5;
    while (stage != target) {
        if (stage == FAILED) {
            return EIO;
        }
        int status = pthread_cond_timedwait(&changed, &gate, &due);
        if (status != 0) {
            return status;
        }
    }
    return 0;
}

int32_t ol_test_control_arm(void)
{
    pthread_mutex_lock(&gate);
    int status = stage == IDLE ? 0 : EBUSY;
    if (status == 0) {
        stage = ARMED;
    }
    pthread_mutex_unlock(&gate);
    return status;
}

int32_t ol_test_control_await(void)
{
    pthread_mutex_lock(&gate);
    int status = wait_until(ENTERED);
    pthread_mutex_unlock(&gate);
    return status;
}

int32_t ol_test_control_release(void)
{
    pthread_mutex_lock(&gate);
    int status = stage == ENTERED ? 0 : EIO;
    stage = status == 0 ? RELEASED : FAILED;
    pthread_cond_broadcast(&changed);
    pthread_mutex_unlock(&gate);
    return status;
}

static void pause_control(void)
{
    pthread_mutex_lock(&gate);
    if (stage == ARMED) {
        stage = ENTERED;
        pthread_cond_broadcast(&changed);
        stage = wait_until(RELEASED) == 0 ? IDLE : FAILED;
        pthread_cond_broadcast(&changed);
    }
    pthread_mutex_unlock(&gate);
}

extern int32_t ol_real_listener_option(void *, int32_t, int32_t *);

int32_t ol_net_tcp_listener_option_v2(void *endpoint, int32_t tag, int32_t *value)
{
    pause_control();
    return ol_real_listener_option(endpoint, tag, value);
}

int ol_test_stream_get(int fd, int level, int name, void *value, socklen_t *length)
{
    if (level == IPPROTO_TCP && name == TCP_NODELAY) {
        pause_control();
    }
    return getsockopt(fd, level, name, value, length);
}

int ol_test_stream_set(int fd, int level, int name, const void *value, socklen_t length)
{
    if (level == IPPROTO_TCP && name == TCP_NODELAY) {
        pause_control();
    }
    return setsockopt(fd, level, name, value, length);
}
