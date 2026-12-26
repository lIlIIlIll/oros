/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
#ifndef OL_JSON_COMPACT_NUMBER_H
#define OL_JSON_COMPACT_NUMBER_H

#include <stddef.h>
#include <stdint.h>

static inline uint64_t yj_skip_digits(const uint8_t *source, uint64_t length, uint64_t p) {
    while (p < length && (uint32_t)(source[p] - '0') <= 9u) p++;
    return p;
}

/* Callers bound this loop so the combined digit count never exceeds 19. */
static inline const uint8_t *yj_fold_digits(const uint8_t *p, const uint8_t *end,
                                           uint64_t *magnitude) {
    for (; p != end; p++) {
        uint32_t digit = (uint32_t)(*p - '0');
        if (digit > 9u) break;
        *magnitude = *magnitude * 10u + digit;
    }
    return p;
}

static inline int yj_pack_integer(uint64_t magnitude, int negative, uint64_t *payload) {
    /* Negative zero needs its original spelling; unsigned subtraction handles INT64_MIN. */
    if (magnitude > (uint64_t)INT64_MAX + negative || (negative && magnitude == 0u))
        return 0;
    *payload = negative ? UINT64_C(0) - magnitude : magnitude;
    return 1;
}

/* Only consume a complete array element representable as a compact integer.
   Nineteen decimal digits fit in uint64_t, so check the signed range once. */
static inline const uint8_t *yj_scan_array_integer(const uint8_t *p, const uint8_t *end,
                                                   uint64_t *payload) {
    if (p == end) return NULL;
    int negative = *p == '-';
    p += negative;
    if (p == end) return NULL;
    uint32_t leading = (uint32_t)(*p++ - '0');
    if (leading > 9u) return NULL;
    uint64_t magnitude = leading;
    if (leading != 0u) {
        const uint8_t *limit = end - p < 18 ? end : p + 18;
        p = yj_fold_digits(p, limit, &magnitude);
    }
    if (p == end || (*p != ',' && *p != ']')) return NULL;
    return yj_pack_integer(magnitude, negative, payload) ? p : NULL;
}

/* Two leading digits are already folded. Nineteen digits fit in uint64_t;
   consume the remaining digits without arithmetic to retain the full lexeme. */
static inline uint64_t yj_scan_integer_tail(const uint8_t *source, uint64_t length,
                                           uint64_t first, int fold, uint64_t *magnitude) {
    uint64_t p = first + 2u;
    if (fold) {
        uint64_t end = length - first < 19u ? length : first + 19u;
        p = (uint64_t)(yj_fold_digits(source + p, source + end, magnitude) - source);
        if (p < end) return p;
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
