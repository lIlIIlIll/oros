#include "../../linux/native/ol_native.h"

#include <stdatomic.h>
#include <stdint.h>
#include <unistd.h>

/* validate.sh redirects only the take boundary in the consumer build. */
void *ol_engine_take_uninstrumented(void *engine);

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
