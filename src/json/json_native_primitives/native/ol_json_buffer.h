#ifndef OL_JSON_BUFFER_H
#define OL_JSON_BUFFER_H

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    uint8_t *data;
    uint64_t size;
    uint64_t capacity;
    uint64_t limit; /* zero means unbounded */
    int failed;    /* 1 allocation/representation, 2 configured limit */
} YjBuffer;

static inline void yj_buffer_write(YjBuffer *buffer, const uint8_t *data, uint64_t length) {
    if (buffer->failed || length == 0) return;
    if (buffer->limit && length > buffer->limit - buffer->size) {
        buffer->failed = 2;
        return;
    }
    if (length > SIZE_MAX - buffer->size) {
        buffer->failed = 1;
        return;
    }
    uint64_t required = buffer->size + length;
    if (required > buffer->capacity) {
        uint64_t next = buffer->capacity == 0 ? 256u : buffer->capacity;
        while (next < required) {
            if (next > SIZE_MAX / 2u) { next = required; break; }
            next *= 2u;
        }
        if (buffer->limit && next > buffer->limit) next = buffer->limit;
        void *replacement = realloc(buffer->data, (size_t)next);
        if (replacement == NULL) { buffer->failed = 1; return; }
        buffer->data = (uint8_t *)replacement;
        buffer->capacity = next;
    }
    memcpy(buffer->data + buffer->size, data, (size_t)length);
    buffer->size = required;
}

static inline void yj_buffer_byte(YjBuffer *buffer, uint8_t value) {
    yj_buffer_write(buffer, &value, 1u);
}

#endif
