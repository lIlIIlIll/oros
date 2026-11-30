#define _GNU_SOURCE
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <unistd.h>

struct foreign_call {
    int32_t (*callback)(void);
    int32_t result;
};

static void *run_foreign(void *arg)
{
    struct foreign_call *call = arg;
    call->result = call->callback();
    return NULL;
}

int32_t oros_matrix_call_foreign(int32_t (*callback)(void))
{
    struct foreign_call call = { .callback = callback };
    pthread_t thread;
    int error = pthread_create(&thread, NULL, run_foreign, &call);
    if (error != 0) {
        return -error;
    }
    if (pthread_join(thread, NULL) != 0) {
        abort();
    }
    return call.result;
}

int32_t oros_matrix_worker_tid(void)
{
    return gettid();
}
