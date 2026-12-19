#define _GNU_SOURCE

#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <time.h>
#include <sys/stat.h>
#include <unistd.h>

/* Linked only by validate.sh, which redirects the provider calls. */
enum { INTERRUPT_READ = 1, INTERRUPT_WRITE = 2, FAIL_CLOSE = 3, ZERO_WRITE = 4, HOLD_COMMIT = 5 };

static atomic_int next_fault;
static atomic_int entered;
static atomic_int close_fd = -1;
static atomic_int close_attempts;
static pthread_mutex_t gate = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t resumed = PTHREAD_COND_INITIALIZER;
static int released;

/* The consumer arms one fault at a time, with all earlier requests retired. */
void ol_p1_arm(int fault)
{
    pthread_mutex_lock(&gate);
    released = 0;
    pthread_mutex_unlock(&gate);
    atomic_store(&entered, 0);
    atomic_store(&close_fd, -1);
    atomic_store(&close_attempts, 0);
    atomic_store(&next_fault, fault);
}

void ol_probe_zero_next_write(void)
{
    atomic_store(&next_fault, ZERO_WRITE);
}

int ol_p1_entered(void)
{
    return atomic_load(&entered);
}

void ol_p1_release(void)
{
    pthread_mutex_lock(&gate);
    released = 1;
    pthread_cond_signal(&resumed);
    pthread_mutex_unlock(&gate);
}

int ol_p1_close_attempts(void)
{
    return atomic_load(&close_attempts);
}

int ol_p1_eio(void)
{
    return EIO;
}

/* Observe the actual commit before allowing the wrapper to return. */
int ol_probe_renameat(int from, const char *source, int to, const char *target)
{
    int rc = renameat(from, source, to, target);
    int fault = HOLD_COMMIT;
    if (rc == 0 && atomic_compare_exchange_strong(&next_fault, &fault, 0)) {
        pthread_mutex_lock(&gate);
        atomic_store(&entered, 1);
        pthread_cond_broadcast(&resumed);
        while (!released) { pthread_cond_wait(&resumed, &gate); }
        pthread_mutex_unlock(&gate);
    }
    return rc;
}

int ol_p1_await_commit(void)
{
    struct timespec deadline;
    if (clock_gettime(CLOCK_REALTIME, &deadline)) { return 0; }
    deadline.tv_sec += 4;
    pthread_mutex_lock(&gate);
    int rc = 0;
    while (!atomic_load(&entered) && !rc) { rc = pthread_cond_timedwait(&resumed, &gate, &deadline); }
    int observed = atomic_load(&entered);
    pthread_mutex_unlock(&gate);
    return observed;
}

static int interrupt_once(int fault)
{
    if (!atomic_compare_exchange_strong(&next_fault, &fault, 0)) {
        return 0;
    }
    pthread_mutex_lock(&gate);
    atomic_store(&entered, 1);
    while (!released) {
        pthread_cond_wait(&resumed, &gate);
    }
    pthread_mutex_unlock(&gate);
    errno = EINTR;
    return 1;
}

ssize_t ol_probe_pread(int fd, void *buf, size_t len, off_t off)
{
    return interrupt_once(INTERRUPT_READ) ? -1 : pread(fd, buf, len, off);
}

ssize_t ol_probe_pwrite(int fd, const void *buf, size_t len, off_t off)
{
    int fault = ZERO_WRITE;

    if (atomic_load(&next_fault) == ZERO_WRITE && atomic_compare_exchange_strong(&next_fault, &fault, 0)) {
        return 0;
    }
    return interrupt_once(INTERRUPT_WRITE) ? -1 : pwrite(fd, buf, len, off);
}

int ol_probe_close(int fd)
{
    struct stat st;
    int fault = FAIL_CLOSE;

    /* No sockets or notification pipes: fault the bound regular file's close. */
    if (atomic_load(&next_fault) == FAIL_CLOSE && fstat(fd, &st) == 0 && S_ISREG(st.st_mode) &&
        atomic_compare_exchange_strong(&next_fault, &fault, 0)) {
        atomic_store(&close_fd, fd);
        atomic_fetch_add(&close_attempts, 1);
        if (close(fd) == 0) {
            errno = EIO;
        }
        return -1;
    }
    if (fd == atomic_load(&close_fd)) {
        atomic_fetch_add(&close_attempts, 1);
    }
    return close(fd);
}
