#define _GNU_SOURCE
#include "ol_process.h"
#include <errno.h>
#include <pthread.h>
#include <sched.h>
#include <semaphore.h>
#include <signal.h>
#include <spawn.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Each invocation exercises one engine. Only the executable interposes; the
 * normal archive and runner have no dependency on this test. */
static int mutex_attempts, cond_attempts, mutex_live, cond_live, creates, joins;
static int fail_mutex, fail_cond, fail_thread;
static pthread_cond_t *engine_cv;
static _Thread_local int in_shutdown;
static atomic_int retired, action_failure, mask_failure;
static sem_t manager_parked, action_entered, action_release;

static void check(int ok, const char *why)
{
    if (!ok) { fprintf(stderr, "retirement probe failed: %s\n", why); exit(1); }
}

int __real_pthread_mutex_init(pthread_mutex_t *, const pthread_mutexattr_t *);
int __real_pthread_cond_init(pthread_cond_t *, const pthread_condattr_t *);
int __real_pthread_mutex_destroy(pthread_mutex_t *);
int __real_pthread_cond_destroy(pthread_cond_t *);
int __real_pthread_create(pthread_t *, const pthread_attr_t *, void *(*)(void *), void *);
int __real_pthread_join(pthread_t, void **);
int __real_pthread_cond_broadcast(pthread_cond_t *);
int __real_pthread_cond_wait(pthread_cond_t *, pthread_mutex_t *);
int __real_posix_spawn_file_actions_init(posix_spawn_file_actions_t *);

int __wrap_pthread_mutex_init(pthread_mutex_t *m, const pthread_mutexattr_t *a)
{
    if (++mutex_attempts == fail_mutex) return EAGAIN;
    int rc = __real_pthread_mutex_init(m, a);
    mutex_live += rc == 0;
    return rc;
}
int __wrap_pthread_cond_init(pthread_cond_t *c, const pthread_condattr_t *a)
{
    if (++cond_attempts == 1) engine_cv = c;
    if (cond_attempts == fail_cond) return EAGAIN;
    int rc = __real_pthread_cond_init(c, a);
    cond_live += rc == 0;
    return rc;
}
int __wrap_pthread_mutex_destroy(pthread_mutex_t *m)
{
    check(mutex_live > 0, "mutex destroyed without initialization");
    int rc = __real_pthread_mutex_destroy(m);
    mutex_live -= rc == 0;
    return rc;
}
int __wrap_pthread_cond_destroy(pthread_cond_t *c)
{
    check(cond_live > 0, "condition destroyed without initialization");
    int rc = __real_pthread_cond_destroy(c);
    cond_live -= rc == 0;
    return rc;
}
int __wrap_pthread_create(pthread_t *t, const pthread_attr_t *a, void *(*fn)(void *), void *arg)
{
    if (fail_thread && creates == 1) return EAGAIN;
    int rc = __real_pthread_create(t, a, fn, arg);
    creates += rc == 0;
    return rc;
}
int __wrap_pthread_join(pthread_t t, void **ret)
{
    int rc = __real_pthread_join(t, ret);
    joins += rc == 0;
    return rc;
}
int __wrap_pthread_cond_broadcast(pthread_cond_t *c)
{
    if (in_shutdown && c == engine_cv) atomic_store(&retired, 1);
    return __real_pthread_cond_broadcast(c);
}
int __wrap_pthread_cond_wait(pthread_cond_t *c, pthread_mutex_t *m)
{
    /* Called with the engine mutex: after shutdown's real broadcast, and
     * only when the manager has actually evaluated its exit predicate. */
    if (c == engine_cv && atomic_load(&retired)) sem_post(&manager_parked);
    return __real_pthread_cond_wait(c, m);
}
static void await(sem_t *gate)
{
    while (sem_wait(gate) != 0) check(errno == EINTR, "waiting on probe gate");
}
int __real_pthread_sigmask(int, const sigset_t *, sigset_t *);
int __wrap_pthread_sigmask(int how, const sigset_t *set, sigset_t *old)
{
    if (how == SIG_SETMASK && set == NULL && atomic_exchange(&mask_failure, 0)) {
        errno = EACCES; /* pthread functions report their failure by return value. */
        return EAGAIN;
    }
    return __real_pthread_sigmask(how, set, old);
}
int __wrap_posix_spawn_file_actions_init(posix_spawn_file_actions_t *actions)
{
    if (atomic_exchange(&action_failure, 0)) {
        sem_post(&action_entered);
        await(&action_release);
        return ENOMEM;
    }
    return __real_posix_spawn_file_actions_init(actions);
}
static void finish(void *engine, void *confirmation)
{
    int outcome;
    while ((outcome = ol_proc_exit_outcome(confirmation)) == 0) sched_yield();
    check(outcome == 1 && ol_proc_ack_exit(engine) == 0, "joined before acknowledgement");
    while (!ol_proc_destroyable(engine)) sched_yield();
    check(ol_proc_destroy(engine) == 0, "manager actually exited");
}
int main(int argc, char **argv)
{
    check(argc == 2, "one case required");
    const char *mode = argv[1];
    if (strcmp(mode, "slot-mutex") == 0) fail_mutex = 3; /* engine + slot 0 succeeded */
    if (strcmp(mode, "slot-cond") == 0) fail_cond = 4;   /* two engine CVs + slot 0 succeeded */
    fail_thread = strcmp(mode, "slot-thread") == 0;
    check(sem_init(&manager_parked, 0, 0) == 0 && sem_init(&action_entered, 0, 0) == 0 &&
          sem_init(&action_release, 0, 0) == 0, "probe gates");
    int32_t error = 0;
    void *engine = ol_proc_new(3, 4096, &error);
    if (fail_mutex || fail_cond || fail_thread) {
        check(!engine && error == -EAGAIN && creates == 1 && joins == creates &&
              !mutex_live && !cond_live, "rollback only the initialized prefix and original thread");
        printf("init-failure=%s errno=%d mutex-live=%d cond-live=%d created=%d joined=%d\n",
               mode, -error, mutex_live, cond_live, creates, joins);
        return 0;
    }
    check(engine && !error, "create real process engine");
    void *p = ol_proc_plan_new(engine, 7, 1, 20, 1, &error);
    check(p && !error, "reserve last plan");
    if (!strcmp(mode, "final-plan")) {
        in_shutdown = 1;
        void *confirmation = ol_proc_request_shutdown(engine);
        in_shutdown = 0;
        await(&manager_parked);
        check(ol_proc_exit_outcome(confirmation) == 0 && ol_proc_ack_exit(engine) == -EBUSY,
              "a parked manager did not bypass the plan");
        check(ol_proc_plan_free(p) == 0, "free last real plan");
        finish(engine, confirmation);
        puts("last-plan=held manager=parked ack=EBUSY freed=1 joined=1 destroyed=1");
    } else {
        int stop_first = !strcmp(mode, "stop-first");
        int mask_error = !strcmp(mode, "mask-error");
        check(stop_first || mask_error || !strcmp(mode, "error-first"), "unknown case");
        const uint8_t path[] = "/bin/true";
        check(ol_proc_stage_prepare(p, 0, 1, 0) == 0 &&
              ol_proc_stage_set(p, 0, OL_PROC_PATH, 0, path, sizeof(path) - 1) == 0 &&
              ol_proc_stage_set(p, 0, OL_PROC_ARGUMENT, 0, path, sizeof(path) - 1) == 0, "prepare literal child");
        atomic_store(mask_error ? &mask_failure : &action_failure, 1);
        check(ol_proc_submit(p) == 0, "submit for unclaimed preparation");
        if (!mask_error) {
            await(&action_entered);
            if (stop_first) ol_proc_stop_admission(engine);
            sem_post(&action_release);
        }
        int64_t record[4];
        int taken;
        while ((taken = ol_proc_take(engine, record)) == 0) sched_yield();
        check(taken == 1 && record[0] == 7 && record[1] == OL_PROC_LAUNCH && record[2] == 0 &&
              record[3] == (mask_error ? EAGAIN : stop_first ? -ECANCELED : ENOMEM) && ol_test_proc_spawn_calls() == 0,
              "first lock decision determines the result without a spawn");
        if (!stop_first) ol_proc_stop_admission(engine);
        check(ol_proc_plan_free(p) == 0, "retire failed plan");
        finish(engine, ol_proc_request_shutdown(engine));
        printf("stage=%s launch=%ld index=0 spawn=0\n", mode, (long)record[3]);
    }
    check(!mutex_live && !cond_live && joins == creates, "all original synchronization resources released");
    return 0;
}
