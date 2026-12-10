/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
#ifndef OL_JSON_COMPACT_NUMBER_H
#define OL_JSON_COMPACT_NUMBER_H

#include <stdint.h>

static inline uint64_t yj_skip_digits(const uint8_t *source, uint64_t length, uint64_t p) {
    while (p < length && (uint32_t)(source[p] - '0') <= 9u) p++;
    return p;
}

/* Two leading digits are already folded. Nineteen digits fit in uint64_t;
   consume the remaining digits without arithmetic to retain the full lexeme. */
static inline uint64_t yj_scan_integer_tail(const uint8_t *source, uint64_t length,
                                           uint64_t first, int fold, uint64_t *magnitude) {
    uint64_t p = first + 2u;
    if (fold) {
        uint64_t end = length - first < 19u ? length : first + 19u;
        while (p < end) {
            uint32_t digit = (uint32_t)(source[p] - '0');
            if (digit > 9u) return p;
            *magnitude = *magnitude * 10u + digit;
            p++;
        }
    }
    return yj_skip_digits(source, length, p);
}

/* Keep the first missing-digit offset in *position on failure. */
static inline int yj_scan_number_suffix(const uint8_t *source, uint64_t length,
                                        uint64_t *position, uint8_t marker) {
    uint64_t p = *position;
    if (marker == '.') {
        uint64_t first = p + 1u;
        p = yj_skip_digits(source, length, first);
        *position = p;
        if (p == first) return 0;
        marker = p < length ? source[p] : 0;
    }
    if (marker == 'e' || marker == 'E') {
        uint64_t first = p + 1u;
        if (first < length && (source[first] == '+' || source[first] == '-')) first++;
        p = yj_skip_digits(source, length, first);
        *position = p;
        return p != first;
    }
    return 1;
}

#endif
