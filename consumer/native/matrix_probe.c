#include "../../linux/native/ol_native.h"

#include <errno.h>
#include <stdatomic.h>
#include <stdint.h>
#include <inttypes.h>
#include <stdio.h>
#include <unistd.h>

/* The qualification archive redirects only these two boundaries. */
void *ol_engine_take_uninstrumented(void *engine);
void *ol_request_new_uninstrumented(void *file, int op, int64_t arg, int64_t size, int64_t key);

enum { M23_IDLE, M23_ARMED, M23_BLOCKED };
static atomic_int m23_state;

void ol_m23_arm(void)
{
    atomic_store(&m23_state, M23_ARMED);
}

void ol_m23_reset(void)
{
    atomic_store(&m23_state, M23_IDLE);
}

int ol_m23_reservations_blocked(void)
{
    return atomic_load(&m23_state) == M23_BLOCKED;
}

void *ol_request_new(void *file, int op, int64_t arg, int64_t size, int64_t key)
{
    void *request = ol_request_new_uninstrumented(file, op, arg, size, key);
    if (request == NULL && errno == ENOMEM && op == OL_OP_READ_AT) {
        int expected = M23_ARMED;
        if (atomic_compare_exchange_strong(&m23_state, &expected, M23_BLOCKED)) {
            fprintf(stderr, "[fault] M23 result reservations blocked key=%" PRId64 "\n", key);
            errno = ENOMEM;
        }
    }
    return request;
}

/* M25 keeps the actual request live while other records still drain normally. */
static _Atomic int64_t m25_key;
static atomic_int m25_withheld;

void ol_m25_arm(int64_t key)
{
    atomic_store(&m25_key, key);
}

int ol_m25_withheld(void)
{
    return atomic_load(&m25_withheld);
}

void *ol_engine_take(void *engine)
{
    for (;;) {
        void *record = ol_engine_take_uninstrumented(engine);
        if (record == NULL) {
            return NULL;
        }
        int64_t key = atomic_load(&m25_key);
        if (key > 0 && ol_request_key(record) == key && atomic_compare_exchange_strong(&m25_key, &key, 0)) {
            /*
             * No ack, no free, no replay: pending ownership stays in the adapter.
             * The leading newline matters: ol_trace writes its prefix, message
             * and newline separately, so this marker must not depend on it
             * finishing a line first. One write() of a short string is atomic
             * against the trace writes on the same descriptor.
             */
            static const char note[] = "\n[fault] M25 original record withheld at native-to-managed boundary\n";
            (void)write(STDERR_FILENO, note, sizeof(note) - 1);
            atomic_store(&m25_withheld, 1);
            continue;
        }
        return record;
    }
}

/*
 * One managed event line, written under the same `FILE` lock the native traces
 * take. Without it a managed line and a concurrent native line interleave, and
 * neither the event order nor its per-key attribution can be read.
 */
void ol_qualification_log(const unsigned char *data, int64_t length)
{
    if (data == NULL || length < 0) {
        return;
    }
    flockfile(stderr);
    (void)fwrite(data, 1, (size_t)length, stderr);
    fputc('\n', stderr);
    fflush(stderr);
    funlockfile(stderr);
}
