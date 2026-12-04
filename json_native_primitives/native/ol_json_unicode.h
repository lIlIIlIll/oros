/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
#ifndef OL_JSON_UNICODE_H
#define OL_JSON_UNICODE_H

#include <stdint.h>

static int yj_validate_utf8(const uint8_t *data, uint64_t length, uint64_t *bad) {
    uint64_t i = 0;
    while (i < length) {
        uint8_t c = data[i];
        if (c < 0x80) { i++; continue; }
        uint32_t cp;
        uint32_t need;
        if (c >= 0xC2 && c <= 0xDF) { cp = c & 0x1Fu; need = 1; }
        else if (c >= 0xE0 && c <= 0xEF) { cp = c & 0x0Fu; need = 2; }
        else if (c >= 0xF0 && c <= 0xF4) { cp = c & 0x07u; need = 3; }
        else { *bad = i; return 0; }
        if (i + need >= length) { *bad = i; return 0; }
        for (uint32_t j = 1; j <= need; j++) {
            uint8_t d = data[i + j];
            if ((d & 0xC0u) != 0x80u) { *bad = i + j; return 0; }
            cp = (cp << 6) | (d & 0x3Fu);
        }
        if ((need == 2 && cp < 0x800u) || (need == 3 && cp < 0x10000u) ||
            (cp >= 0xD800u && cp <= 0xDFFFu) || cp > 0x10FFFFu) {
            *bad = i; return 0;
        }
        i += need + 1u;
    }
    return 1;
}

static int yj_hex(uint8_t c) {
    if (c >= '0' && c <= '9') return (int)(c - '0');
    if (c >= 'a' && c <= 'f') return (int)(c - 'a' + 10);
    if (c >= 'A' && c <= 'F') return (int)(c - 'A' + 10);
    return -1;
}

static int yj_read_u16(const uint8_t *data, uint64_t end, uint64_t *position,
                       uint32_t *out) {
    if (*position + 4u > end) return 0;
    uint32_t value = 0;
    for (uint32_t i = 0; i < 4; i++) {
        int digit = yj_hex(data[*position + i]);
        if (digit < 0) return 0;
        value = (value << 4) | (uint32_t)digit;
    }
    *position += 4u;
    *out = value;
    return 1;
}
#endif
