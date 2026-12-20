#ifndef OL_ZLIB_H
#define OL_ZLIB_H

#include <stdint.h>

typedef struct {
    void *handle;
    uint32_t consumed;
    uint32_t produced;
} ol_zlib_step_result;

/* One caller owns the handle from Z_OK until end, including failed transfers. */
int32_t ol_zlib_begin(ol_zlib_step_result *result, int32_t window_bits, int32_t encode);
int32_t ol_zlib_step(ol_zlib_step_result *result, const uint8_t *input, uint32_t size,
                     uint8_t *output, uint32_t capacity, int32_t finish);
int32_t ol_zlib_end(ol_zlib_step_result *result);

#endif
