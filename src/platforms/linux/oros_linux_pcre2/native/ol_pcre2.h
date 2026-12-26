#ifndef OL_PCRE2_H
#define OL_PCRE2_H

#include <stdint.h>

/* Public to the adapter only. No input, result array or managed address is retained. */
typedef struct {
    void *program;
    int64_t offset;
    uint32_t match_limit;
    uint32_t depth_limit;
    uint32_t heap_kib;
    uint32_t groups;
} ol_rx_build;

int32_t ol_rx_compile(const uint8_t *pattern, int64_t size, ol_rx_build *build);
int32_t ol_rx_match(void *handle, const uint8_t *subject, int64_t size, int32_t whole,
                    int64_t *pairs, int64_t capacity);
int32_t ol_rx_is_limit(int32_t status);
void ol_rx_free(void *handle);

#endif
