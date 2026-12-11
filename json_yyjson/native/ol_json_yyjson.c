/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
#include "ol_json_yyjson.h"

#include "ol_json_compact.h"
#include "ol_json_buffer.h"
#include "yyjson.h"

#include <limits.h>
#include <inttypes.h>
#include <stddef.h>
#include <stdint.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#if defined(__linux__)
#include <sys/random.h>
#endif

#if defined(_MSC_VER)
#define FY_THREAD_LOCAL __declspec(thread)
#else
#define FY_THREAD_LOCAL _Thread_local
#endif

#if UINTPTR_MAX > UINT64_MAX
#error "FJ yyjson opaque handles require uintptr_t to fit in uint64_t"
#endif

typedef union {
    struct { size_t size; } meta;
    max_align_t alignment;
} FyAllocHeader;

typedef struct {
    uint64_t current;
    uint64_t peak;
    uint64_t total;
} FyAllocStats;

typedef struct {
    uint32_t offset;
    uint32_t length;
} FyRef;

typedef struct {
    uint64_t payload;
    uint32_t aux;
    uint8_t kind;
    uint8_t reserved[3];
} FyNode;

typedef struct {
    FyRef key;
    uint32_t value;
    uint32_t reserved;
} FyObjectEntry;

typedef struct {
    FyNode *nodes;
    uint32_t node_count;
    uint32_t node_capacity;
    uint32_t *array_entries;
    uint32_t array_count;
    uint32_t array_capacity;
    FyObjectEntry *object_entries;
    uint32_t object_count;
    uint32_t object_capacity;
    uint8_t *strings;
    uint32_t string_size;
    uint32_t string_capacity;
    uint64_t persistent_used;
    uint64_t persistent_committed;
    uint32_t root;
    /* Optional original spans packed as (offset << 32) | length by node index. */
    uint64_t *source_spans;
} FyFlatDocument;

typedef struct FyDuplicateSet FyDuplicateSet;

typedef struct {
    uint64_t identity;
    yyjson_doc *yy_doc;
    yyjson_val *root;
    FyFlatDocument *flat;
    FyAllocStats allocator;
    uint64_t validation_scratch_peak;
    uint64_t validation_probes;
    uint64_t validation_max_probe;
    uint64_t validation_probe_histogram[32];
    uint64_t validation_hashes;
    uint64_t validation_fingerprint_matches;
    uint64_t validation_memcmp_calls;
    uint64_t validation_memcmp_bytes;
    uint64_t validation_small_linear_objects;
    uint64_t validation_hashed_objects;
    uint64_t validation_walks;
    uint64_t literal_entries;
    uint64_t literal_bytes;
    uint64_t source_replay_bytes;
    uint64_t source_copy_bytes;
    uint64_t number_safe_ints;
    uint64_t number_raw_required;
    _Atomic uint64_t root_index_bytes;
    _Atomic uint64_t root_index_builds;
    _Atomic uint64_t root_index_probes;
    _Atomic uint64_t root_index_max_probe;
    uint64_t node_count;
    uint64_t object_fields;
    uint64_t array_entries;
    uint64_t string_count;
    uint8_t *literal_source;
    uint64_t literal_source_size;
    /* Preorder (offset,length) source spans of the direct-mode values. */
    uint32_t *source_spans;
    uint32_t source_span_count;
    uint64_t hash_seed;
    FyDuplicateSet *root_index;
    _Atomic(FyDuplicateSet *) root_index_atomic;
    _Atomic uint32_t root_index_build_state; /* 0 idle, 1 building, 2 done */
    uint32_t mode;
    uint32_t flags;
} FyDocument;

typedef struct {
    uint64_t document_identity;
    yyjson_val *container;
    yyjson_val *value;
    yyjson_val *next;
    uint64_t index;
    int valid;
} FyDirectArrayCursor;

typedef struct {
    uint64_t document_identity;
    yyjson_val *container;
    yyjson_val *key;
    yyjson_val *value;
    yyjson_val *next_key;
    uint64_t index;
    int valid;
} FyDirectObjectCursor;

static atomic_uint_fast64_t fy_next_document_identity = 1;
static FY_THREAD_LOCAL FyDirectArrayCursor fy_direct_array_cursor;
static FY_THREAD_LOCAL FyDirectObjectCursor fy_direct_object_cursor;

#if defined(OL_TESTING)
static FY_THREAD_LOCAL uint64_t fy_test_navigation_restarts;
#define FY_RECORD_NAVIGATION_RESTART() (fy_test_navigation_restarts++)
#else
#define FY_RECORD_NAVIGATION_RESTART() ((void)0)
#endif

typedef YjBuffer FyOwnedBuffer;

typedef struct {
    uint8_t *data;
    uint64_t size;
    uint64_t capacity;
    int failed;
} FyBuffer;

struct FyDuplicateSet {
    uint64_t *slots;
    uint32_t capacity;
    uint32_t size;
};

static void *fy_tracked_malloc(void *context, size_t size) {
    FyAllocStats *stats = (FyAllocStats *)context;
    if (size > SIZE_MAX - sizeof(FyAllocHeader)) return NULL;
    FyAllocHeader *header = (FyAllocHeader *)malloc(sizeof(FyAllocHeader) + size);
    if (header == NULL) return NULL;
    header->meta.size = size;
    stats->current += size;
    stats->total += size;
    if (stats->current > stats->peak) stats->peak = stats->current;
    return header + 1;
}

static void *fy_tracked_realloc(void *context, void *pointer,
                                size_t old_size, size_t size) {
    (void)old_size;
    if (pointer == NULL) return fy_tracked_malloc(context, size);
    FyAllocStats *stats = (FyAllocStats *)context;
    FyAllocHeader *old_header = ((FyAllocHeader *)pointer) - 1;
    size_t actual_old = old_header->meta.size;
    if (size > SIZE_MAX - sizeof(FyAllocHeader)) return NULL;
    FyAllocHeader *header = (FyAllocHeader *)realloc(old_header,
        sizeof(FyAllocHeader) + size);
    if (header == NULL) return NULL;
    header->meta.size = size;
    stats->current = stats->current - actual_old + size;
    if (size > actual_old) stats->total += size - actual_old;
    if (stats->current > stats->peak) stats->peak = stats->current;
    return header + 1;
}

static void fy_tracked_free(void *context, void *pointer) {
    if (pointer == NULL) return;
    FyAllocStats *stats = (FyAllocStats *)context;
    FyAllocHeader *header = ((FyAllocHeader *)pointer) - 1;
    stats->current -= header->meta.size;
    free(header);
}

static uint64_t fy_wymix(uint64_t a, uint64_t b) {
#if defined(__SIZEOF_INT128__)
    __uint128_t product = (__uint128_t)a * (__uint128_t)b;
    return (uint64_t)product ^ (uint64_t)(product >> 64);
#else
    uint64_t ah = a >> 32, al = (uint32_t)a;
    uint64_t bh = b >> 32, bl = (uint32_t)b;
    uint64_t high = ah * bh, mid0 = ah * bl, mid1 = al * bh, low = al * bl;
    uint64_t first = low + (mid0 << 32), carry = first < low;
    uint64_t second = first + (mid1 << 32);
    carry += second < first;
    return second ^ (high + (mid0 >> 32) + (mid1 >> 32) + carry);
#endif
}

static uint64_t fy_read64(const uint8_t *data) {
    uint64_t value;
    memcpy(&value, data, sizeof(value));
    return value;
}

static uint64_t fy_hash_seeded(const uint8_t *data, uint32_t length,
                               uint64_t document_seed) {
    const uint64_t s0 = UINT64_C(0xa0761d6478bd642f);
    const uint64_t s1 = UINT64_C(0xe7037ed1a0b428db);
    uint64_t seed = fy_wymix(s0 ^ document_seed, s1) ^ length;
    uint32_t at = 0;
    while (length - at >= 16u) {
        seed = fy_wymix(fy_read64(data + at) ^ s1,
                        fy_read64(data + at + 8u) ^ seed);
        at += 16u;
    }
    uint64_t a = 0, b = 0;
    uint32_t remaining = length - at;
    if (remaining >= 8u) {
        a = fy_read64(data + at);
        memcpy(&b, data + at + remaining - 8u, 8u);
    } else if (remaining != 0) {
        for (uint32_t i = 0; i < remaining; i++) a = (a << 8) | data[at + i];
        b = remaining;
    }
    return fy_wymix(a ^ s0 ^ length, b ^ seed ^ s1);
}

static uint64_t fy_hash(const uint8_t *data, uint32_t length) {
    return fy_hash_seeded(data, length, 0);
}

static uint64_t fy_random_seed(void) {
#if defined(OL_TESTING)
    return UINT64_C(0x4f1bbcdc6762f315);
#elif defined(__linux__)
    uint64_t seed = 0;
    ssize_t count = getrandom(&seed, sizeof(seed), 0);
    if (count == (ssize_t)sizeof(seed) && seed != 0) return seed;
#endif
    FILE *stream = fopen("/dev/urandom", "rb");
    if (stream != NULL) {
        uint64_t seed = 0;
        size_t count = fread(&seed, 1, sizeof(seed), stream);
        fclose(stream);
        if (count == sizeof(seed) && seed != 0) return seed;
    }
    /* Entropy failure is rare; keep parsing correct while reporting a
     * process-specific fallback rather than silently using the old constant. */
    return fy_wymix((uint64_t)(uintptr_t)&stream,
                    UINT64_C(0xd6e8feb86659fd93));
}

static uint32_t fy_fingerprint(uint64_t hash) {
#if defined(OL_WEAK_FINGERPRINT)
    (void)hash;
    return 1u;
#else
    uint32_t value = (uint32_t)(hash ^ (hash >> 32));
    return value == 0 ? 1u : value;
#endif
}

static int fy_raw_int64(const char *text, size_t length, int64_t *out) {
    size_t at = 0;
    int negative = 0;
    uint64_t magnitude = 0;
    if (length == 0) return 0;
    if (text[at] == '-') { negative = 1; at++; }
    if (at == length) return 0;
    for (; at < length; at++) {
        uint8_t c = (uint8_t)text[at];
        if (c < '0' || c > '9') return 0;
        uint32_t digit = c - '0';
        if (magnitude > (UINT64_MAX - digit) / 10u) return 0;
        magnitude = magnitude * 10u + digit;
    }
    uint64_t limit = negative ? (UINT64_C(1) << 63) : (uint64_t)INT64_MAX;
    if (magnitude > limit) return 0;
    if (negative) *out = magnitude == (UINT64_C(1) << 63)
        ? INT64_MIN : -(int64_t)magnitude;
    else *out = (int64_t)magnitude;
    return 1;
}

/* Integer storage cannot retain the sign of -0; numeric conversion still can. */
static int fy_foldable_int64(const char *text, size_t length, int64_t *out) {
    if (length == 2u && text[0] == '-' && text[1] == '0') return 0;
    return fy_raw_int64(text, length, out);
}

static int fy_duplicate_init(FyDuplicateSet *set, size_t count,
                             uint64_t *scratch_peak) {
    if (count <= 8) return 1;
    size_t capacity = 16;
    while (capacity < count * 2u) {
        if (capacity > UINT32_MAX / 2u) return 0;
        capacity *= 2u;
    }
    set->slots = (uint64_t *)calloc(capacity, sizeof(uint64_t));
    if (set->slots == NULL) {
        memset(set, 0, sizeof(*set));
        return 0;
    }
    set->capacity = (uint32_t)capacity;
    uint64_t bytes = capacity * sizeof(uint64_t);
    if (bytes > *scratch_peak) *scratch_peak = bytes;
    return 1;
}

static void fy_duplicate_free(FyDuplicateSet *set) {
    if (set == NULL) return;
    free(set->slots);
    memset(set, 0, sizeof(*set));
}

static void fy_record_probe(FyDocument *document, uint64_t probes, int lookup) {
    if (lookup) {
        atomic_fetch_add_explicit(&document->root_index_probes, probes,
                                  memory_order_relaxed);
        uint64_t current = atomic_load_explicit(&document->root_index_max_probe,
                                                memory_order_relaxed);
        while (probes > current) {
            if (atomic_compare_exchange_weak_explicit(
                    &document->root_index_max_probe, &current, probes,
                    memory_order_relaxed, memory_order_relaxed))
                break;
        }
        return;
    }
    document->validation_probes += probes;
    if (probes > document->validation_max_probe)
        document->validation_max_probe = probes;
    uint32_t bucket = probes >= 32u ? 31u : (uint32_t)probes - 1u;
    document->validation_probe_histogram[bucket]++;
}

static int fy_duplicate_find_or_insert(FyDocument *document,
                                       FyDuplicateSet *set,
                                       yyjson_val *key,
                                       int *duplicate) {
    const uint8_t *text = (const uint8_t *)yyjson_get_str(key);
    uint32_t length = (uint32_t)yyjson_get_len(key);
    uint64_t hash = fy_hash_seeded(text, length, document->hash_seed);
    uint32_t fingerprint = fy_fingerprint(hash);
    uint32_t mask = set->capacity - 1u;
    uint32_t slot = (uint32_t)hash & mask;
    uint64_t probes = 0;
    uintptr_t key_address = (uintptr_t)key;
    uintptr_t base_address = (uintptr_t)document->root;
    if (key_address < base_address || key_address - base_address > UINT32_MAX)
        return 0;
    uint32_t key_offset = (uint32_t)(key_address - base_address);
    uint64_t packed = ((uint64_t)fingerprint << 32) | key_offset;
    document->validation_hashes++;
    while (1) {
        probes++;
        uint64_t prior_slot = set->slots[slot];
        if (prior_slot == 0) {
            set->slots[slot] = packed;
            set->size++;
            fy_record_probe(document, probes, 0);
            return 1;
        }
        if ((uint32_t)(prior_slot >> 32) == fingerprint) {
            yyjson_val *prior = (yyjson_val *)(void *)(base_address +
                (uint32_t)prior_slot);
            document->validation_fingerprint_matches++;
            if (yyjson_get_len(prior) == length) {
                document->validation_memcmp_calls++;
                document->validation_memcmp_bytes += length;
                if (length == 0 || memcmp(yyjson_get_str(prior), text, length) == 0) {
                    *duplicate = 1;
                    fy_record_probe(document, probes, 0);
                    return 1;
                }
            }
        }
        slot = (slot + 1u) & mask;
    }
}

static int fy_validate_value(FyDocument *document, yyjson_val *value,
                             int64_t depth, int64_t max_depth,
                             int *duplicate, int *too_deep) {
    if (depth == 0) document->validation_walks++;
    document->node_count++;
    yyjson_type type = yyjson_get_type(value);
    if ((type == YYJSON_TYPE_ARR || type == YYJSON_TYPE_OBJ) && depth >= max_depth) {
        *too_deep = 1;
        return 1;
    }
    if (type == YYJSON_TYPE_STR || type == YYJSON_TYPE_RAW) document->string_count++;
    if (type == YYJSON_TYPE_ARR) {
        size_t index, count;
        yyjson_val *child;
        count = yyjson_arr_size(value);
        document->array_entries += count;
        yyjson_arr_foreach(value, index, count, child) {
            yyjson_type child_type = yyjson_get_type(child);
            if (child_type == YYJSON_TYPE_ARR || child_type == YYJSON_TYPE_OBJ) {
                if (!fy_validate_value(document, child, depth + 1, max_depth,
                                       duplicate, too_deep)) return 0;
            } else {
                document->node_count++;
                if (child_type == YYJSON_TYPE_STR || child_type == YYJSON_TYPE_RAW) {
                    document->string_count++;
                }
            }
        }
        return 1;
    }
    if (type != YYJSON_TYPE_OBJ) return 1;
    size_t count = yyjson_obj_size(value);
    document->object_fields += count;
    FyDuplicateSet set = {0};
    if (!fy_duplicate_init(&set, count, &document->validation_scratch_peak)) return 0;
    if (set.capacity == 0) document->validation_small_linear_objects++;
    else document->validation_hashed_objects++;
    yyjson_obj_iter iter = yyjson_obj_iter_with(value);
    yyjson_val *key;
    uint32_t ordinal = 0;
    while ((key = yyjson_obj_iter_next(&iter)) != NULL) {
        yyjson_val *child = yyjson_obj_iter_get_val(key);
        const uint8_t *text = (const uint8_t *)yyjson_get_str(key);
        uint32_t length = (uint32_t)yyjson_get_len(key);
        if (set.capacity == 0) {
            yyjson_obj_iter prior = yyjson_obj_iter_with(value);
            yyjson_val *prior_key;
            uint32_t prior_ordinal = 0;
            while (prior_ordinal < ordinal &&
                   (prior_key = yyjson_obj_iter_next(&prior)) != NULL) {
                if (yyjson_get_len(prior_key) == length &&
                    (document->validation_memcmp_calls++,
                     document->validation_memcmp_bytes += length,
                     length == 0 || memcmp(yyjson_get_str(prior_key), text, length) == 0)) {
                    *duplicate = 1;
                    break;
                }
                prior_ordinal++;
            }
        } else {
            if (!fy_duplicate_find_or_insert(document, &set, key, duplicate)) {
                fy_duplicate_free(&set);
                return 0;
            }
        }
        if (*duplicate && (document->flags & OL_YYJSON_REJECT_DUPLICATES) != 0) break;
        ordinal++;
        if (!fy_validate_value(document, child, depth + 1, max_depth,
                               duplicate, too_deep)) {
            fy_duplicate_free(&set);
            return 0;
        }
        if (*too_deep) break;
    }
    if (!*duplicate && !*too_deep && value == document->root &&
        (document->flags & OL_YYJSON_RETAIN_ROOT_INDEX) != 0 &&
        set.capacity != 0 && count >= 256u) {
        document->root_index = (FyDuplicateSet *)malloc(sizeof(FyDuplicateSet));
        if (document->root_index == NULL) { fy_duplicate_free(&set); return 0; }
        *document->root_index = set;
        atomic_store_explicit(&document->root_index_atomic,
                              document->root_index, memory_order_release);
        atomic_store_explicit(&document->root_index_bytes,
                              (uint64_t)set.capacity * sizeof(uint64_t),
                              memory_order_release);
        atomic_fetch_add_explicit(&document->root_index_builds, 1,
                                  memory_order_relaxed);
        memset(&set, 0, sizeof(set));
    }
    fy_duplicate_free(&set);
    return 1;
}


typedef struct {
    const uint8_t *input;
    size_t length;
    size_t at;
    FyDocument *document;
    int preserve_all;
    int validate;
    int64_t max_depth;
    int duplicate;
    int too_deep;
} FySourceReplay;

static int fy_is_space(uint8_t c) {
    return c == ' ' || c == '\t' || c == '\n' || c == '\r';
}

static void fy_replay_space(FySourceReplay *replay) {
    while (replay->at < replay->length && fy_is_space(replay->input[replay->at]))
        replay->at++;
}

static int fy_replay_string(FySourceReplay *replay) {
    if (replay->at >= replay->length || replay->input[replay->at] != '"') return 0;
    replay->at++;
    while (replay->at < replay->length) {
        uint8_t c = replay->input[replay->at++];
        if (c == '"') return 1;
        if (c == '\\') {
            if (replay->at >= replay->length) return 0;
            replay->at++;
        }
    }
    return 0;
}

static size_t fy_number_end(const uint8_t *input, size_t length, size_t at) {
    while (at < length) {
        uint8_t c = input[at];
        if (fy_is_space(c) || c == ',' || c == ']' || c == '}') break;
        at++;
    }
    return at;
}

static int fy_ensure_literal_source(FySourceReplay *replay) {
    if (replay->document->literal_source != NULL) return 1;
    if (replay->length == SIZE_MAX) return 0;
    uint8_t *copy = (uint8_t *)malloc(replay->length + 1u);
    if (copy == NULL) return 0;
    memcpy(copy, replay->input, replay->length);
    copy[replay->length] = 0;
    replay->document->literal_source = copy;
    replay->document->literal_source_size = replay->length + 1u;
    replay->document->source_copy_bytes = replay->length + 1u;
    return 1;
}

static size_t fy_decimal_digits(uint64_t magnitude) {
    static const uint64_t powers[] = {
        0, 10, 100, 1000, 10000, 100000, 1000000, 10000000, 100000000,
        1000000000, UINT64_C(10000000000), UINT64_C(100000000000),
        UINT64_C(1000000000000), UINT64_C(10000000000000),
        UINT64_C(100000000000000), UINT64_C(1000000000000000),
        UINT64_C(10000000000000000), UINT64_C(100000000000000000),
        UINT64_C(1000000000000000000), UINT64_C(10000000000000000000)
    };
    unsigned bits = 64u - (unsigned)__builtin_clzll(magnitude | UINT64_C(1));
    /* Across each bit-width interval, the decimal width is either estimate
     * or estimate + 1. Test its only possible power-of-ten boundary. */
    unsigned estimate = (bits * 1233u) >> 12; /* floor(bits * log10(2)) for 1..64 */
    return estimate + (magnitude >= powers[estimate]);
}

static int fy_replay_number(FySourceReplay *replay, yyjson_val *value,
                            int negative) {
    size_t start = replay->at;
    size_t width;
    int safe_int = 0;
    if (yyjson_is_int(value)) {
        /* yyjson already checked the strict grammar: integer tags have no
         * leading zero, fraction or exponent. Only -0 needs its spelling. */
        uint64_t bits = yyjson_get_uint(value);
        uint64_t magnitude = negative ? UINT64_C(0) - bits : bits;
        width = fy_decimal_digits(magnitude) + (size_t)negative;
        safe_int = negative ? magnitude != 0 : magnitude <= (uint64_t)INT64_MAX;
    } else if (yyjson_is_raw(value)) {
        /* BIGNUM_AS_RAW supplies the length of this exact original token. */
        width = yyjson_get_len(value);
    } else {
        width = fy_number_end(replay->input, replay->length, start) - start;
    }
    if (width > replay->length - start) return 0;
    if (safe_int) replay->document->number_safe_ints++;
    else replay->document->number_raw_required++;
    if (replay->preserve_all || !safe_int) {
        if (!fy_ensure_literal_source(replay)) return 0;
        yyjson_set_raw(value, (const char *)replay->document->literal_source + start,
                       width);
        replay->document->literal_entries++;
        replay->document->literal_bytes += width;
    }
    replay->at += width;
    return 1;
}

static int fy_replay_value(FySourceReplay *replay, yyjson_val *value,
                           int64_t depth) {
    fy_replay_space(replay);
    if (replay->at >= replay->length) return 0;
    if (replay->validate) replay->document->node_count++;
    uint8_t c = replay->input[replay->at];
    if (replay->validate && depth >= replay->max_depth &&
        (c == '{' || c == '[')) {
        replay->too_deep = 1;
        return 1;
    }
    if (c == '{') {
        if (!yyjson_is_obj(value)) return 0;
        size_t count = yyjson_obj_size(value);
        if (replay->validate) replay->document->object_fields += count;
        FyDuplicateSet set = {0};
        if (replay->validate) {
            if (!fy_duplicate_init(&set, count,
                                   &replay->document->validation_scratch_peak)) return 0;
            if (set.capacity == 0) replay->document->validation_small_linear_objects++;
            else replay->document->validation_hashed_objects++;
        }
        replay->at++;
        fy_replay_space(replay);
        yyjson_obj_iter iter = yyjson_obj_iter_with(value);
        yyjson_val *key;
        size_t ordinal = 0;
        while ((key = yyjson_obj_iter_next(&iter)) != NULL) {
            if (ordinal != 0) {
                if (replay->at >= replay->length || replay->input[replay->at] != ',') return 0;
                replay->at++; fy_replay_space(replay);
            }
            if (!fy_replay_string(replay)) { fy_duplicate_free(&set); return 0; }
            const uint8_t *text = (const uint8_t *)yyjson_get_str(key);
            uint32_t key_length = (uint32_t)yyjson_get_len(key);
            if (!replay->validate) {
                /* Number replay only; duplicate/depth work is in the separate pass. */
            } else if (set.capacity == 0) {
                yyjson_obj_iter prior = yyjson_obj_iter_with(value);
                yyjson_val *prior_key;
                size_t prior_ordinal = 0;
                while (prior_ordinal < ordinal &&
                       (prior_key = yyjson_obj_iter_next(&prior)) != NULL) {
                    if (yyjson_get_len(prior_key) == key_length &&
                        (replay->document->validation_memcmp_calls++,
                         replay->document->validation_memcmp_bytes += key_length,
                         key_length == 0 || memcmp(yyjson_get_str(prior_key), text,
                                                   key_length) == 0)) {
                        replay->duplicate = 1;
                        break;
                    }
                    prior_ordinal++;
                }
            } else if (!fy_duplicate_find_or_insert(replay->document, &set,
                                                     key, &replay->duplicate)) {
                fy_duplicate_free(&set);
                return 0;
            }
            if (replay->duplicate) { fy_duplicate_free(&set); return 1; }
            fy_replay_space(replay);
            if (replay->at >= replay->length || replay->input[replay->at] != ':') {
                fy_duplicate_free(&set); return 0;
            }
            replay->at++;
            if (!fy_replay_value(replay, yyjson_obj_iter_get_val(key), depth + 1)) {
                fy_duplicate_free(&set); return 0;
            }
            if (replay->too_deep) { fy_duplicate_free(&set); return 1; }
            fy_replay_space(replay);
            ordinal++;
        }
        if (ordinal != count || replay->at >= replay->length ||
            replay->input[replay->at] != '}') { fy_duplicate_free(&set); return 0; }
        replay->at++;
        if (replay->validate && value == replay->document->root &&
            (replay->document->flags & OL_YYJSON_RETAIN_ROOT_INDEX) != 0 &&
            set.capacity != 0 && count >= 256u) {
            replay->document->root_index =
                (FyDuplicateSet *)malloc(sizeof(FyDuplicateSet));
            if (replay->document->root_index == NULL) {
                fy_duplicate_free(&set); return 0;
            }
            *replay->document->root_index = set;
            atomic_store_explicit(&replay->document->root_index_atomic,
                                  replay->document->root_index,
                                  memory_order_release);
            atomic_store_explicit(&replay->document->root_index_bytes,
                                  (uint64_t)set.capacity * sizeof(uint64_t),
                                  memory_order_release);
            atomic_fetch_add_explicit(&replay->document->root_index_builds, 1,
                                      memory_order_relaxed);
            memset(&set, 0, sizeof(set));
        }
        fy_duplicate_free(&set);
        return 1;
    }
    if (c == '[') {
        if (!yyjson_is_arr(value)) return 0;
        if (replay->validate)
            replay->document->array_entries += yyjson_arr_size(value);
        replay->at++;
        fy_replay_space(replay);
        yyjson_arr_iter iter = yyjson_arr_iter_with(value);
        yyjson_val *child;
        size_t ordinal = 0, count = yyjson_arr_size(value);
        while ((child = yyjson_arr_iter_next(&iter)) != NULL) {
            if (ordinal != 0) {
                if (replay->at >= replay->length || replay->input[replay->at] != ',') return 0;
                replay->at++; fy_replay_space(replay);
            }
            if (!fy_replay_value(replay, child, depth + 1)) return 0;
            if (replay->too_deep) return 1;
            fy_replay_space(replay);
            ordinal++;
        }
        if (ordinal != count || replay->at >= replay->length ||
            replay->input[replay->at] != ']') return 0;
        replay->at++;
        return 1;
    }
    if (c == '"') {
        if (replay->validate) replay->document->string_count++;
        return yyjson_is_str(value) && fy_replay_string(replay);
    }
    if (c == 't') { replay->at += 4u; return yyjson_is_true(value); }
    if (c == 'f') { replay->at += 5u; return yyjson_is_false(value); }
    if (c == 'n') { replay->at += 4u; return yyjson_is_null(value); }
    if (c == '-' || (c >= '0' && c <= '9'))
        return fy_replay_number(replay, value, c == '-');
    return 0;
}

static int fy_apply_number_semantics(FyDocument *document,
                                     const uint8_t *input, size_t length,
                                     int preserve_all, int64_t max_depth,
                                     int validate, int *duplicate,
                                     int *too_deep) {
    FySourceReplay replay = {input, length, 0, document, preserve_all,
                             validate, max_depth, 0, 0};
    if (validate) document->validation_walks++;
    document->source_replay_bytes = length;
    if (!fy_replay_value(&replay, document->root, 0)) return 0;
    fy_replay_space(&replay);
    *duplicate = replay.duplicate;
    *too_deep = replay.too_deep;
    return (replay.duplicate || replay.too_deep) || replay.at == length;
}


static int fy_reserve(void **items, uint32_t *capacity, uint32_t required,
                      size_t width, FyFlatDocument *document) {
    if (required <= *capacity) return 1;
    uint32_t next = *capacity == 0 ? 16u : *capacity;
    while (next < required) {
        if (next > UINT32_MAX / 2u) { next = required; break; }
        next *= 2u;
    }
    if ((uint64_t)next * width > SIZE_MAX) return 0;
    void *replacement = realloc(*items, (size_t)next * width);
    if (replacement == NULL) return 0;
    document->persistent_committed += (uint64_t)(next - *capacity) * width;
    *items = replacement;
    *capacity = next;
    return 1;
}

static int fy_flat_add_string(FyFlatDocument *document,
                              const uint8_t *text, uint32_t length,
                              FyRef *out) {
    if (UINT32_MAX - document->string_size < length) return 0;
    uint32_t required = document->string_size + length;
    if (!fy_reserve((void **)&document->strings, &document->string_capacity,
                    required, 1u, document)) return 0;
    out->offset = document->string_size;
    out->length = length;
    if (length != 0) memcpy(document->strings + document->string_size, text, length);
    document->string_size = required;
    document->persistent_used += length;
    return 1;
}

static int fy_flat_add_node(FyFlatDocument *document, uint8_t kind,
                            uint64_t payload, uint32_t aux,
                            uint32_t *out) {
    if (!fy_reserve((void **)&document->nodes, &document->node_capacity,
                    document->node_count + 1u, sizeof(FyNode), document)) return 0;
    uint32_t index = document->node_count++;
    document->nodes[index].payload = payload;
    document->nodes[index].aux = aux;
    document->nodes[index].kind = kind;
    memset(document->nodes[index].reserved, 0, sizeof(document->nodes[index].reserved));
    document->persistent_used += sizeof(FyNode);
    *out = index;
    return 1;
}

typedef struct {
    yyjson_val *key;
    yyjson_val *value;
} FySelectedField;

/* Keep the first insertion position while selecting the final decoded key. */
static FySelectedField *fy_select_fields(yyjson_val *object, uint32_t *count, uint64_t seed) {
    uint32_t size = *count;
    if (size == 0 || size > UINT32_MAX / 2u) return NULL;
    uint32_t capacity = 4u;
    while (capacity / 2u < size) {
        if (capacity > UINT32_MAX / 2u) return NULL;
        capacity *= 2u;
    }
    FySelectedField *fields = calloc(size, sizeof(FySelectedField));
    uint32_t *slots = calloc(capacity, sizeof(uint32_t));
    if (fields == NULL || slots == NULL) { free(fields); free(slots); return NULL; }
    yyjson_obj_iter iter = yyjson_obj_iter_with(object);
    yyjson_val *key;
    uint32_t used = 0;
    uint32_t mask = capacity - 1u;
    while ((key = yyjson_obj_iter_next(&iter)) != NULL) {
        size_t len = yyjson_get_len(key);
        const char *text = yyjson_get_str(key);
        uint32_t slot = (uint32_t)fy_hash_seeded((const uint8_t *)text, len, seed) & mask;
        while (slots[slot] != 0) {
            yyjson_val *prior = fields[slots[slot] - 1u].key;
            if (yyjson_get_len(prior) == len && (len == 0 || memcmp(yyjson_get_str(prior), text, len) == 0)) break;
            slot = (slot + 1u) & mask;
        }
        if (slots[slot] == 0) {
            fields[used].key = key;
            slots[slot] = ++used;
        }
        fields[slots[slot] - 1u].value = yyjson_obj_iter_get_val(key);
    }
    free(slots);
    *count = used;
    return fields;
}

typedef struct {
    yyjson_val *value;
    uint32_t offset;
    uint32_t length;
} FySpanEntry;

typedef struct {
    FySpanEntry *entries;
    uint32_t mask;
} FySpanMap;

static const FySpanEntry *fy_span_map_find(const FySpanMap *map, const yyjson_val *value);

static int fy_flat_value_inner(FyFlatDocument *document, yyjson_val *value,
                               uint32_t *out_node, int deduplicate,
                               uint64_t seed, const FySpanMap *spans);

static int fy_flat_value_spanned(FyFlatDocument *document, yyjson_val *value,
                                 uint32_t *out_node, int deduplicate,
                                 uint64_t seed, const FySpanMap *spans) {
    if (!fy_flat_value_inner(document, value, out_node, deduplicate, seed, spans)) return 0;
    if (spans != NULL) {
        const FySpanEntry *entry = fy_span_map_find(spans, value);
        if (entry == NULL) return 0;
        document->source_spans[*out_node] = ((uint64_t)entry->offset << 32) | entry->length;
    }
    return 1;
}

static int fy_flat_value_inner(FyFlatDocument *document, yyjson_val *value,
                               uint32_t *out_node, int deduplicate,
                               uint64_t seed, const FySpanMap *spans) {
    if (yyjson_is_null(value)) return fy_flat_add_node(document, OL_COMPACT_NULL, 0, 0, out_node);
    if (yyjson_is_bool(value)) return fy_flat_add_node(document, OL_COMPACT_BOOL,
        yyjson_get_bool(value) ? 1u : 0u, 0, out_node);
    if (yyjson_is_sint(value) || yyjson_is_uint(value)) {
        int64_t integer;
        if (yyjson_is_sint(value)) integer = yyjson_get_sint(value);
        else {
            uint64_t number = yyjson_get_uint(value);
            if (number > (uint64_t)INT64_MAX) return 0;
            integer = (int64_t)number;
        }
        uint64_t payload;
        memcpy(&payload, &integer, sizeof(payload));
        return fy_flat_add_node(document, OL_COMPACT_INT, payload, 0, out_node);
    }
    if (yyjson_is_raw(value)) {
        const char *raw = yyjson_get_raw(value);
        uint32_t length = (uint32_t)yyjson_get_len(value);
        int64_t integer;
        if (fy_foldable_int64(raw, length, &integer)) {
            uint64_t payload;
            memcpy(&payload, &integer, sizeof(payload));
            return fy_flat_add_node(document, OL_COMPACT_INT, payload, 0, out_node);
        }
        FyRef ref;
        if (!fy_flat_add_string(document, (const uint8_t *)raw, length, &ref)) return 0;
        uint64_t payload = ((uint64_t)ref.offset << 32) | ref.length;
        return fy_flat_add_node(document, OL_COMPACT_NUMBER, payload, 0, out_node);
    }
    if (yyjson_is_str(value)) {
        FyRef ref;
        if (!fy_flat_add_string(document, (const uint8_t *)yyjson_get_str(value),
                                (uint32_t)yyjson_get_len(value), &ref)) return 0;
        uint64_t payload = ((uint64_t)ref.offset << 32) | ref.length;
        return fy_flat_add_node(document, OL_COMPACT_STRING, payload, 0, out_node);
    }
    if (yyjson_is_arr(value)) {
        uint32_t count = (uint32_t)yyjson_arr_size(value);
        uint32_t *local = count == 0 ? NULL : (uint32_t *)malloc((size_t)count * sizeof(uint32_t));
        if (count != 0 && local == NULL) return 0;
        yyjson_arr_iter iter = yyjson_arr_iter_with(value);
        yyjson_val *child;
        uint32_t index = 0;
        while ((child = yyjson_arr_iter_next(&iter)) != NULL) {
            if (!fy_flat_value_spanned(document, child, &local[index++], deduplicate,
                                      seed, spans)) { free(local); return 0; }
        }
        uint32_t start = document->array_count;
        if (!fy_reserve((void **)&document->array_entries, &document->array_capacity,
                        start + count, sizeof(uint32_t), document)) { free(local); return 0; }
        if (count != 0) memcpy(document->array_entries + start, local,
                               (size_t)count * sizeof(uint32_t));
        free(local);
        document->array_count += count;
        document->persistent_used += (uint64_t)count * sizeof(uint32_t);
        return fy_flat_add_node(document, OL_COMPACT_ARRAY, start, count, out_node);
    }
    if (yyjson_is_obj(value)) {
        uint32_t count = (uint32_t)yyjson_obj_size(value);
        FySelectedField *selected = deduplicate && count != 0 ? fy_select_fields(value, &count, seed) : NULL;
        if (deduplicate && count != 0 && selected == NULL) return 0;
        FyObjectEntry *local = count == 0 ? NULL
            : (FyObjectEntry *)malloc((size_t)count * sizeof(FyObjectEntry));
        if (count != 0 && local == NULL) { free(selected); return 0; }
        yyjson_obj_iter iter = yyjson_obj_iter_with(value);
        yyjson_val *key;
        for (uint32_t index = 0; index < count; index++) {
            key = selected != NULL ? selected[index].key : yyjson_obj_iter_next(&iter);
            yyjson_val *child = selected != NULL ? selected[index].value : yyjson_obj_iter_get_val(key);
            if (!fy_flat_add_string(document, (const uint8_t *)yyjson_get_str(key),
                                    (uint32_t)yyjson_get_len(key), &local[index].key) ||
                !fy_flat_value_spanned(document, child, &local[index].value, deduplicate,
                                      seed, spans)) {
                free(local); free(selected); return 0;
            }
            local[index].reserved = 0;
        }
        free(selected);
        uint32_t start = document->object_count;
        if (!fy_reserve((void **)&document->object_entries, &document->object_capacity,
                        start + count, sizeof(FyObjectEntry), document)) { free(local); return 0; }
        if (count != 0) memcpy(document->object_entries + start, local,
                               (size_t)count * sizeof(FyObjectEntry));
        free(local);
        document->object_count += count;
        document->persistent_used += (uint64_t)count * sizeof(FyObjectEntry);
        return fy_flat_add_node(document, OL_COMPACT_OBJECT, start, count, out_node);
    }
    return 0;
}

typedef struct {
    const uint8_t *input;
    size_t length;
    size_t at;
    uint32_t *pairs;
    uint32_t count;
    uint32_t capacity;
    int failed;
} FySpanWalk;

static void fy_span_reserve(FySpanWalk *walk) {
    if (walk->failed) return;
    if (walk->count == walk->capacity) {
        if (walk->capacity > UINT32_MAX / 4u) { walk->failed = 1; return; }
        uint32_t next = walk->capacity == 0 ? 64u : walk->capacity * 2u;
        if ((uint64_t)next * sizeof(uint32_t) * 2u > SIZE_MAX) { walk->failed = 1; return; }
        uint32_t *grown = (uint32_t *)realloc(walk->pairs, (size_t)next * sizeof(uint32_t) * 2u);
        if (grown == NULL) { walk->failed = 1; return; }
        walk->pairs = grown;
        walk->capacity = next;
    }
}

/* Reserve this value's preorder slot; its length is filled once the children
 * have been walked. */
static uint32_t fy_span_begin(FySpanWalk *walk, size_t start) {
    fy_span_reserve(walk);
    if (walk->failed) return UINT32_MAX;
    uint32_t index = walk->count++;
    walk->pairs[index * 2u] = (uint32_t)start;
    walk->pairs[index * 2u + 1u] = 0u;
    return index;
}

static void fy_span_end(FySpanWalk *walk, uint32_t index, size_t start, size_t end) {
    if (walk->failed || index == UINT32_MAX) return;
    if (end < start || end - start > UINT32_MAX || start > UINT32_MAX) {
        walk->failed = 1;
        return;
    }
    walk->pairs[index * 2u] = (uint32_t)start;
    walk->pairs[index * 2u + 1u] = (uint32_t)(end - start);
}

static void fy_span_space(FySpanWalk *walk) {
    while (walk->at < walk->length && fy_is_space(walk->input[walk->at])) walk->at++;
}

static int fy_span_string(FySpanWalk *walk) {
    if (walk->at >= walk->length || walk->input[walk->at] != '"') return 0;
    walk->at++;
    while (walk->at < walk->length) {
        uint8_t c = walk->input[walk->at++];
        if (c == '"') return 1;
        if (c == '\\') {
            if (walk->at >= walk->length) return 0;
            walk->at++;
        } else if (c < 0x20u) {
            return 0;
        }
    }
    return 0;
}


static int fy_span_map_init(FySpanMap *map, size_t capacity) {
    if (capacity > UINT32_MAX / 4u) return 0;
    uint32_t size = 8u;
    while (size / 2u < capacity) size *= 2u;
    map->entries = calloc(size, sizeof(FySpanEntry));
    if (map->entries == NULL) return 0;
    map->mask = size - 1u;
    return 1;
}

static uint32_t fy_span_map_slot(const FySpanMap *map, const yyjson_val *value) {
    uint64_t bits = (uint64_t)(uintptr_t)value;
    bits ^= bits >> 33;
    bits *= UINT64_C(0xff51afd7ed558ccd);
    bits ^= bits >> 33;
    return (uint32_t)bits & map->mask;
}

static void fy_span_map_put(FySpanMap *map, yyjson_val *value,
                            uint32_t offset, uint32_t length) {
    uint32_t slot = fy_span_map_slot(map, value);
    while (map->entries[slot].value != NULL) {
        if (map->entries[slot].value == value) {
            map->entries[slot].offset = offset;
            map->entries[slot].length = length;
            return;
        }
        slot = (slot + 1u) & map->mask;
    }
    map->entries[slot].value = value;
    map->entries[slot].offset = offset;
    map->entries[slot].length = length;
}

static const FySpanEntry *fy_span_map_find(const FySpanMap *map, const yyjson_val *value) {
    uint32_t slot = fy_span_map_slot(map, value);
    while (map->entries[slot].value != NULL) {
        if (map->entries[slot].value == value) return &map->entries[slot];
        slot = (slot + 1u) & map->mask;
    }
    return NULL;
}

/* Keep one lexical walk over the admitted source. Direct tape follows DOM
 * preorder; transcode selects the effective LastWins occurrence by identity. */
static int fy_span_value(FySpanWalk *walk, FySpanMap *map, yyjson_val *value) {
    if (walk->at >= walk->length) return 0;
    size_t start = walk->at;
    uint32_t index = map == NULL ? fy_span_begin(walk, start) : 0u;
    if (walk->failed) return 0;
    if (yyjson_is_arr(value)) {
        walk->at++;
        yyjson_arr_iter iter = yyjson_arr_iter_with(value);
        yyjson_val *child;
        size_t ordinal = 0;
        while ((child = yyjson_arr_iter_next(&iter)) != NULL) {
            fy_span_space(walk);
            if (ordinal++ != 0) {
                if (walk->at >= walk->length || walk->input[walk->at] != ',') return 0;
                walk->at++;
                fy_span_space(walk);
            }
            if (!fy_span_value(walk, map, child)) return 0;
        }
        fy_span_space(walk);
        if (walk->at >= walk->length || walk->input[walk->at] != ']') return 0;
        walk->at++;
    } else if (yyjson_is_obj(value)) {
        walk->at++; /* '{' */
        yyjson_obj_iter iter = yyjson_obj_iter_with(value);
        yyjson_val *key;
        size_t ordinal = 0;
        while ((key = yyjson_obj_iter_next(&iter)) != NULL) {
            fy_span_space(walk);
            if (ordinal != 0) {
                if (walk->at >= walk->length || walk->input[walk->at] != ',') return 0;
                walk->at++;
                fy_span_space(walk);
            }
            if (!fy_span_string(walk)) return 0;
            fy_span_space(walk);
            if (walk->at >= walk->length || walk->input[walk->at] != ':') return 0;
            walk->at++;
            fy_span_space(walk);
            if (!fy_span_value(walk, map, yyjson_obj_iter_get_val(key))) return 0;
            ordinal++;
        }
        fy_span_space(walk);
        if (walk->at >= walk->length || walk->input[walk->at] != '}') return 0;
        walk->at++;
    } else {
        uint8_t c = walk->input[walk->at];
        if (c == '"') {
            if (!fy_span_string(walk)) return 0;
        } else if (c == 't') {
            if (walk->length - walk->at < 4u) return 0;
            walk->at += 4;
        } else if (c == 'f') {
            if (walk->length - walk->at < 5u) return 0;
            walk->at += 5;
        } else if (c == 'n') {
            if (walk->length - walk->at < 4u) return 0;
            walk->at += 4;
        } else {
            walk->at = fy_number_end(walk->input, walk->length, walk->at);
        }
    }
    if (walk->at <= start) return 0;
    if (map == NULL) fy_span_end(walk, index, start, walk->at);
    else fy_span_map_put(map, value, (uint32_t)start, (uint32_t)(walk->at - start));
    return !walk->failed;
}

static int32_t fy_collect_spans(FyDocument *document, const uint8_t *input, size_t length,
                                 FySpanMap *map) {
    FySpanWalk walk = {input, length, 0u, NULL, 0u, 0u, 0};
    fy_span_space(&walk);
    int ok = fy_span_value(&walk, map, document->root);
    fy_span_space(&walk);
    if (!ok || walk.at != length || walk.failed) {
        free(walk.pairs);
        return walk.failed ? OL_COMPACT_OUT_OF_MEMORY : OL_COMPACT_PARSE_ERROR;
    }
    document->source_spans = walk.pairs;
    document->source_span_count = walk.count;
    return OL_COMPACT_OK;
}

static int32_t fy_build_flat(FyDocument *document, const uint8_t *input, size_t length,
                              int duplicate) {
    FyFlatDocument *flat = calloc(1, sizeof(FyFlatDocument));
    if (flat == NULL) return OL_COMPACT_OUT_OF_MEMORY;
    document->flat = flat;
    if ((document->flags & OL_YYJSON_SPAN_TAPE) == 0) {
        return fy_flat_value_spanned(flat, document->root, &flat->root, duplicate,
            document->hash_seed, NULL) ? OL_COMPACT_OK : OL_COMPACT_OUT_OF_MEMORY;
    }
    size_t count = yyjson_doc_get_val_count(document->yy_doc);
    if (count > SIZE_MAX / sizeof(uint64_t)) return OL_COMPACT_OUT_OF_MEMORY;
    FySpanMap map = {0};
    if (!fy_span_map_init(&map, count)) return OL_COMPACT_OUT_OF_MEMORY;
    int32_t status = fy_collect_spans(document, input, length, &map);
    if (status == OL_COMPACT_OK) {
        flat->source_spans = malloc(count * sizeof(uint64_t));
        if (flat->source_spans == NULL ||
            !fy_flat_value_spanned(flat, document->root, &flat->root, duplicate,
                                   document->hash_seed, &map)) {
            status = OL_COMPACT_OUT_OF_MEMORY;
        }
    }
    free(map.entries);
    return status;
}

static void fy_flat_free(FyFlatDocument *document) {
    if (document == NULL) return;
    free(document->nodes);
    free(document->array_entries);
    free(document->object_entries);
    free(document->strings);
    free(document->source_spans);
    free(document);
}

static int32_t fy_map_error(uint32_t yy_code) {
    if (yy_code == YYJSON_READ_ERROR_MEMORY_ALLOCATION) return OL_COMPACT_OUT_OF_MEMORY;
    if (yy_code == YYJSON_READ_ERROR_INVALID_STRING) return OL_COMPACT_INVALID_UTF8;
    return OL_COMPACT_PARSE_ERROR;
}

static void fy_free_document(FyDocument *document) {
    if (document == NULL) return;
    if (document->yy_doc != NULL) yyjson_doc_free(document->yy_doc);
    if (document->root_index != NULL) {
        fy_duplicate_free(document->root_index);
        free(document->root_index);
    }
    free(document->literal_source);
    free(document->source_spans);
    fy_flat_free(document->flat);
    free(document);
}

int32_t ol_yyjson_parse(const uint8_t *input, int64_t length,
                       uint32_t flags, int64_t max_depth, uint32_t mode,
                       uint64_t *out_handle, uint32_t *out_error_code,
                       int64_t *out_error_offset) {
    if (out_handle == NULL || out_error_code == NULL || out_error_offset == NULL)
        return OL_COMPACT_PARSE_ERROR;
    *out_handle = 0; *out_error_code = OL_COMPACT_OK; *out_error_offset = -1;
    if (input == NULL || length <= 0 || max_depth <= 0 ||
        (mode != OL_YYJSON_DIRECT && mode != OL_YYJSON_TRANSCODE)) {
        *out_error_code = OL_COMPACT_PARSE_ERROR; *out_error_offset = 0;
        return OL_COMPACT_PARSE_ERROR;
    }
    /* YJT3 encodes both source offsets and lengths as u32. */
    if ((flags & OL_YYJSON_SPAN_TAPE) != 0 && (uint64_t)length > UINT32_MAX) {
        *out_error_code = OL_COMPACT_DOCUMENT_TOO_LARGE;
        *out_error_offset = UINT32_MAX;
        return OL_COMPACT_DOCUMENT_TOO_LARGE;
    }
    FyDocument *document = (FyDocument *)calloc(1, sizeof(FyDocument));
    if (document == NULL) { *out_error_code = OL_COMPACT_OUT_OF_MEMORY; return OL_COMPACT_OUT_OF_MEMORY; }
    do {
        document->identity = atomic_fetch_add_explicit(
            &fy_next_document_identity, 1, memory_order_relaxed);
    } while (document->identity == 0);
    document->mode = mode;
    document->flags = flags;
    document->hash_seed = fy_random_seed();
    int preserve_all = (flags & OL_YYJSON_PRESERVE_NUMBERS) != 0;
    yyjson_alc allocator = {fy_tracked_malloc, fy_tracked_realloc,
                            fy_tracked_free, &document->allocator};
    yyjson_read_err error;
    yyjson_read_flag read_flags = (flags & OL_YYJSON_NUMBER_LEGACY_RAW) != 0
        ? YYJSON_READ_NUMBER_AS_RAW : YYJSON_READ_BIGNUM_AS_RAW;
    document->yy_doc = yyjson_read_opts((char *)(uintptr_t)input, (size_t)length,
                                        read_flags, &allocator, &error);
    if (document->yy_doc == NULL) {
        *out_error_code = (uint32_t)fy_map_error(error.code);
        *out_error_offset = (int64_t)error.pos;
        fy_free_document(document);
        return (int32_t)*out_error_code;
    }
    document->root = yyjson_doc_get_root(document->yy_doc);
    int duplicate = 0, too_deep = 0;
    int reject_duplicates = (flags & OL_YYJSON_REJECT_DUPLICATES) != 0;
    int separate_validation = !reject_duplicates || (flags & OL_YYJSON_NUMBER_LEGACY_RAW) != 0 ||
        (flags & OL_YYJSON_SEPARATE_VALIDATION) != 0;
    if (separate_validation && !fy_validate_value(document, document->root, 0, max_depth, &duplicate, &too_deep)) {
        *out_error_code = OL_COMPACT_OUT_OF_MEMORY;
        fy_free_document(document);
        return OL_COMPACT_OUT_OF_MEMORY;
    }
    if (!too_deep && !(duplicate && reject_duplicates) && (flags & OL_YYJSON_NUMBER_LEGACY_RAW) == 0) {
        int replay_duplicate = 0, replay_depth = 0;
        if (!fy_apply_number_semantics(document, input, (size_t)length, preserve_all,
                                       max_depth, !separate_validation, &replay_duplicate, &replay_depth)) {
            *out_error_code = OL_COMPACT_OUT_OF_MEMORY;
            fy_free_document(document);
            return OL_COMPACT_OUT_OF_MEMORY;
        }
        duplicate |= replay_duplicate;
        too_deep |= replay_depth;
    }
    if ((duplicate && reject_duplicates) || too_deep) {
        uint32_t code = too_deep ? OL_COMPACT_MAX_DEPTH : OL_COMPACT_DUPLICATE_KEY;
        *out_error_code = code;
        *out_error_offset = 0;
        fy_free_document(document);
        return (int32_t)code;
    }
    int32_t span_status = OL_COMPACT_OK;
    if (mode == OL_YYJSON_TRANSCODE || duplicate) {
        document->mode = OL_YYJSON_TRANSCODE;
        span_status = fy_build_flat(document, input, (size_t)length, duplicate);
        if (span_status == OL_COMPACT_OK) {
            yyjson_doc_free(document->yy_doc);
            document->yy_doc = NULL;
            document->root = NULL;
        }
    } else if ((flags & OL_YYJSON_SPAN_TAPE) != 0) {
        span_status = fy_collect_spans(document, input, (size_t)length, NULL);
    }
    if (span_status != OL_COMPACT_OK) {
        *out_error_code = (uint32_t)span_status;
        fy_free_document(document);
        return span_status;
    }
    *out_handle = (uint64_t)(uintptr_t)document;
    return OL_COMPACT_OK;
}

int32_t ol_yyjson_parse_with_limits(const uint8_t *input, int64_t length,
                                 uint32_t flags, int64_t max_depth,
                                 uint32_t mode, int64_t max_bytes,
                                 int64_t max_string_bytes,
                                 int64_t max_value_bytes,
                                 uint64_t *out_handle,
                                 uint32_t *out_error_code,
                                 int64_t *out_error_offset) {
    /* Admit only representable span input before the string/value limit walk.
       Preserve smaller document limits and let validation reject negatives. */
    if ((flags & OL_YYJSON_SPAN_TAPE) != 0 &&
        (max_bytes == 0 || max_bytes > UINT32_MAX)) max_bytes = UINT32_MAX;
    int32_t status = ol_json_validate_limits(input, length, max_depth, max_bytes,
        max_string_bytes, max_value_bytes, out_error_code, out_error_offset);
    if (status != OL_COMPACT_OK) {
        if (out_handle != NULL) *out_handle = 0;
        return status;
    }
    return ol_yyjson_parse(input, length, flags, max_depth, mode, out_handle,
                          out_error_code, out_error_offset);
}

void ol_yyjson_free(uint64_t handle) {
    fy_free_document((FyDocument *)(uintptr_t)handle);
}

static uint64_t fy_direct_checksum(yyjson_val *value) {
    if (yyjson_is_null(value)) return 1;
    if (yyjson_is_bool(value)) return yyjson_get_bool(value) ? 3 : 5;
    if (yyjson_is_raw(value)) {
        const uint8_t *text = (const uint8_t *)yyjson_get_raw(value);
        uint32_t length = (uint32_t)yyjson_get_len(value);
        return fy_hash(text, length) ^ length;
    }
    if (yyjson_is_str(value)) {
        const uint8_t *text = (const uint8_t *)yyjson_get_str(value);
        uint32_t length = (uint32_t)yyjson_get_len(value);
        return fy_hash(text, length) ^ length;
    }
    uint64_t result = yyjson_get_len(value);
    if (yyjson_is_arr(value)) {
        yyjson_arr_iter iter = yyjson_arr_iter_with(value);
        yyjson_val *child;
        while ((child = yyjson_arr_iter_next(&iter)) != NULL)
            result ^= fy_direct_checksum(child);
    } else if (yyjson_is_obj(value)) {
        yyjson_obj_iter iter = yyjson_obj_iter_with(value);
        yyjson_val *key;
        while ((key = yyjson_obj_iter_next(&iter)) != NULL) {
            result ^= fy_hash((const uint8_t *)yyjson_get_str(key),
                              (uint32_t)yyjson_get_len(key));
            result ^= fy_direct_checksum(yyjson_obj_iter_get_val(key));
        }
    }
    return result;
}

static uint64_t fy_flat_checksum(FyFlatDocument *document) {
    uint64_t result = 0;
    for (uint32_t i = 0; i < document->node_count; i++)
        result ^= document->nodes[i].payload ^ document->nodes[i].aux ^ document->nodes[i].kind;
    for (uint32_t i = 0; i < document->object_count; i++)
        result ^= document->object_entries[i].value ^ document->object_entries[i].key.offset;
    return result;
}

uint64_t ol_yyjson_traversal_checksum(uint64_t handle) {
    FyDocument *document = (FyDocument *)(uintptr_t)handle;
    if (document == NULL) return 0;
    if (document->flat != NULL) return fy_flat_checksum(document->flat);
    return fy_direct_checksum(document->root);
}

static int fy_value_int64(yyjson_val *value, int64_t *out);

static int32_t fy_direct_kind(yyjson_val *value, uint32_t *out_kind) {
    if (value == NULL || out_kind == NULL) return OL_COMPACT_TYPE_ERROR;
    if (yyjson_is_null(value)) *out_kind = OL_COMPACT_NULL;
    else if (yyjson_is_bool(value)) *out_kind = OL_COMPACT_BOOL;
    else if (yyjson_is_sint(value)) *out_kind = OL_COMPACT_INT;
    else if (yyjson_is_uint(value)) {
        *out_kind = yyjson_get_uint(value) <= (uint64_t)INT64_MAX
            ? OL_COMPACT_INT : OL_COMPACT_NUMBER;
    } else if (yyjson_is_raw(value)) {
        int64_t integer;
        *out_kind = fy_foldable_int64(yyjson_get_raw(value), yyjson_get_len(value),
                                 &integer)
            ? OL_COMPACT_INT : OL_COMPACT_NUMBER;
    } else if (yyjson_is_num(value)) *out_kind = OL_COMPACT_NUMBER;
    else if (yyjson_is_str(value)) *out_kind = OL_COMPACT_STRING;
    else if (yyjson_is_arr(value)) *out_kind = OL_COMPACT_ARRAY;
    else if (yyjson_is_obj(value)) *out_kind = OL_COMPACT_OBJECT;
    else return OL_COMPACT_TYPE_ERROR;
    return OL_COMPACT_OK;
}

static FyNode *fy_flat_node(FyDocument *document, uint64_t node) {
    if (document == NULL || document->flat == NULL || node > UINT32_MAX ||
        (uint32_t)node >= document->flat->node_count) return NULL;
    return &document->flat->nodes[(uint32_t)node];
}

static yyjson_val *fy_direct_node(FyDocument *document, uint64_t node) {
    if (document == NULL || document->flat != NULL || node == 0) return NULL;
    return (yyjson_val *)(uintptr_t)node;
}

static int32_t fy_direct_text(yyjson_val *value, const uint8_t **out_text,
                              uint64_t *out_size, char scratch[64]) {
    if (value == NULL || out_text == NULL || out_size == NULL)
        return OL_COMPACT_TYPE_ERROR;
    if (yyjson_is_str(value)) {
        *out_text = (const uint8_t *)yyjson_get_str(value);
        *out_size = yyjson_get_len(value);
        return OL_COMPACT_OK;
    }
    if (yyjson_is_raw(value)) {
        *out_text = (const uint8_t *)yyjson_get_raw(value);
        *out_size = yyjson_get_len(value);
        return OL_COMPACT_OK;
    }
    int length = -1;
    if (yyjson_is_sint(value))
        length = snprintf(scratch, 64, "%" PRId64, yyjson_get_sint(value));
    else if (yyjson_is_uint(value))
        length = snprintf(scratch, 64, "%" PRIu64, yyjson_get_uint(value));
    else if (yyjson_is_real(value))
        length = snprintf(scratch, 64, "%.17g", yyjson_get_real(value));
    if (length < 0 || length >= 64) return OL_COMPACT_TYPE_ERROR;
    *out_text = (const uint8_t *)scratch;
    *out_size = (uint64_t)length;
    return OL_COMPACT_OK;
}

int32_t ol_yyjson_root(uint64_t handle, uint64_t *out_node) {
    FyDocument *document = (FyDocument *)(uintptr_t)handle;
    if (document == NULL) return OL_COMPACT_CLOSED;
    if (out_node == NULL) return OL_COMPACT_PARSE_ERROR;
    if (document->flat != NULL)
        *out_node = document->flat->root;
    else
        *out_node = (uint64_t)(uintptr_t)document->root;
    return OL_COMPACT_OK;
}

int32_t ol_yyjson_kind(uint64_t handle, uint64_t node, uint32_t *out_kind) {
    FyDocument *document = (FyDocument *)(uintptr_t)handle;
    if (document == NULL) return OL_COMPACT_CLOSED;
    if (out_kind == NULL) return OL_COMPACT_PARSE_ERROR;
    if (document->flat != NULL) {
        FyNode *value = fy_flat_node(document, node);
        if (value == NULL) return OL_COMPACT_BOUNDS_ERROR;
        *out_kind = value->kind;
        return OL_COMPACT_OK;
    }
    return fy_direct_kind(fy_direct_node(document, node), out_kind);
}

int32_t ol_yyjson_size(uint64_t handle, uint64_t node, uint64_t *out_size) {
    FyDocument *document = (FyDocument *)(uintptr_t)handle;
    if (document == NULL) return OL_COMPACT_CLOSED;
    if (out_size == NULL) return OL_COMPACT_PARSE_ERROR;
    if (document->flat != NULL) {
        FyNode *value = fy_flat_node(document, node);
        if (value == NULL) return OL_COMPACT_BOUNDS_ERROR;
        *out_size = value->kind == OL_COMPACT_ARRAY || value->kind == OL_COMPACT_OBJECT
            ? value->aux : 0;
        return OL_COMPACT_OK;
    }
    yyjson_val *value = fy_direct_node(document, node);
    if (value == NULL) return OL_COMPACT_BOUNDS_ERROR;
    *out_size = yyjson_is_arr(value) || yyjson_is_obj(value)
        ? yyjson_get_len(value) : 0;
    return OL_COMPACT_OK;
}

int32_t ol_yyjson_get_int(uint64_t handle, uint64_t node, int64_t *out_value) {
    FyDocument *document = (FyDocument *)(uintptr_t)handle;
    if (document == NULL) return OL_COMPACT_CLOSED;
    if (out_value == NULL) return OL_COMPACT_PARSE_ERROR;
    if (document->flat != NULL) {
        FyNode *value = fy_flat_node(document, node);
        if (value == NULL) return OL_COMPACT_BOUNDS_ERROR;
        if (value->kind != OL_COMPACT_INT) return OL_COMPACT_TYPE_ERROR;
        memcpy(out_value, &value->payload, sizeof(*out_value));
        return OL_COMPACT_OK;
    }
    return fy_value_int64(fy_direct_node(document, node), out_value)
        ? OL_COMPACT_OK : OL_COMPACT_TYPE_ERROR;
}

int32_t ol_yyjson_get_bool(uint64_t handle, uint64_t node, uint32_t *out_value) {
    FyDocument *document = (FyDocument *)(uintptr_t)handle;
    if (document == NULL) return OL_COMPACT_CLOSED;
    if (out_value == NULL) return OL_COMPACT_PARSE_ERROR;
    if (document->flat != NULL) {
        FyNode *value = fy_flat_node(document, node);
        if (value == NULL) return OL_COMPACT_BOUNDS_ERROR;
        if (value->kind != OL_COMPACT_BOOL) return OL_COMPACT_TYPE_ERROR;
        *out_value = value->payload != 0;
        return OL_COMPACT_OK;
    }
    yyjson_val *value = fy_direct_node(document, node);
    if (value == NULL) return OL_COMPACT_BOUNDS_ERROR;
    if (!yyjson_is_bool(value)) return OL_COMPACT_TYPE_ERROR;
    *out_value = yyjson_get_bool(value) ? 1u : 0u;
    return OL_COMPACT_OK;
}

int32_t ol_yyjson_get_text_size(uint64_t handle, uint64_t node,
                             uint64_t *out_size) {
    FyDocument *document = (FyDocument *)(uintptr_t)handle;
    if (document == NULL) return OL_COMPACT_CLOSED;
    if (out_size == NULL) return OL_COMPACT_PARSE_ERROR;
    if (document->flat != NULL) {
        FyNode *value = fy_flat_node(document, node);
        if (value == NULL) return OL_COMPACT_BOUNDS_ERROR;
        if (value->kind != OL_COMPACT_STRING && value->kind != OL_COMPACT_NUMBER)
            return OL_COMPACT_TYPE_ERROR;
        *out_size = (uint32_t)value->payload;
        return OL_COMPACT_OK;
    }
    const uint8_t *text;
    char scratch[64];
    return fy_direct_text(fy_direct_node(document, node), &text, out_size,
                          scratch);
}

int32_t ol_yyjson_copy_text(uint64_t handle, uint64_t node,
                          uint8_t *output, uint64_t output_capacity,
                          uint64_t *out_written) {
    FyDocument *document = (FyDocument *)(uintptr_t)handle;
    if (document == NULL) return OL_COMPACT_CLOSED;
    if (out_written == NULL || (output_capacity != 0 && output == NULL))
        return OL_COMPACT_PARSE_ERROR;
    const uint8_t *text = NULL;
    uint64_t length = 0;
    char scratch[64];
    if (document->flat != NULL) {
        FyNode *value = fy_flat_node(document, node);
        if (value == NULL) return OL_COMPACT_BOUNDS_ERROR;
        if (value->kind != OL_COMPACT_STRING && value->kind != OL_COMPACT_NUMBER)
            return OL_COMPACT_TYPE_ERROR;
        length = (uint32_t)value->payload;
        text = document->flat->strings + (uint32_t)(value->payload >> 32);
    } else {
        int32_t status = fy_direct_text(fy_direct_node(document, node), &text,
                                        &length, scratch);
        if (status != OL_COMPACT_OK) return status;
    }
    if (output_capacity < length) return OL_COMPACT_BOUNDS_ERROR;
    if (length != 0) memcpy(output, text, (size_t)length);
    *out_written = length;
    return OL_COMPACT_OK;
}

static yyjson_val *fy_direct_array_entry(FyDocument *document,
                                         yyjson_val *value,
                                         uint64_t index) {
    size_t count = yyjson_arr_size(value);
    if (index >= count || index > SIZE_MAX) return NULL;
    FyDirectArrayCursor *cursor = &fy_direct_array_cursor;
    yyjson_val *entry = NULL;
    if (cursor->valid && cursor->document_identity == document->identity &&
        cursor->container == value) {
        if (index == cursor->index) return cursor->value;
        if (index == cursor->index + 1u) entry = cursor->next;
    }
    if (entry == NULL) {
        FY_RECORD_NAVIGATION_RESTART();
        entry = yyjson_arr_get(value, (size_t)index);
    }
    if (entry == NULL) return NULL;
    cursor->document_identity = document->identity;
    cursor->container = value;
    cursor->value = entry;
    cursor->next = index + 1u < count ? unsafe_yyjson_get_next(entry) : NULL;
    cursor->index = index;
    cursor->valid = 1;
    return entry;
}

int32_t ol_yyjson_array_get(uint64_t handle, uint64_t node, uint64_t index,
                          uint64_t *out_node) {
    FyDocument *document = (FyDocument *)(uintptr_t)handle;
    if (document == NULL) return OL_COMPACT_CLOSED;
    if (out_node == NULL) return OL_COMPACT_PARSE_ERROR;
    if (document->flat != NULL) {
        FyNode *value = fy_flat_node(document, node);
        if (value == NULL) return OL_COMPACT_BOUNDS_ERROR;
        if (value->kind != OL_COMPACT_ARRAY) return OL_COMPACT_TYPE_ERROR;
        if (index >= value->aux) return OL_COMPACT_BOUNDS_ERROR;
        *out_node = document->flat->array_entries[(uint32_t)value->payload +
                                                   (uint32_t)index];
        return OL_COMPACT_OK;
    }
    yyjson_val *value = fy_direct_node(document, node);
    if (value == NULL) return OL_COMPACT_BOUNDS_ERROR;
    if (!yyjson_is_arr(value)) return OL_COMPACT_TYPE_ERROR;
    yyjson_val *child = fy_direct_array_entry(document, value, index);
    if (child == NULL) return OL_COMPACT_BOUNDS_ERROR;
    *out_node = (uint64_t)(uintptr_t)child;
    return OL_COMPACT_OK;
}

static yyjson_val *fy_direct_object_entry(FyDocument *document,
                                          yyjson_val *value, uint64_t index,
                                          yyjson_val **out_key) {
    if (value == NULL || !yyjson_is_obj(value) || index >= yyjson_obj_size(value))
        return NULL;
    FyDirectObjectCursor *cursor = &fy_direct_object_cursor;
    yyjson_val *key = NULL;
    yyjson_val *entry = NULL;
    if (cursor->valid && cursor->document_identity == document->identity &&
        cursor->container == value) {
        if (index == cursor->index) {
            *out_key = cursor->key;
            return cursor->value;
        }
        if (index == cursor->index + 1u) key = cursor->next_key;
    }
    if (key == NULL) {
        FY_RECORD_NAVIGATION_RESTART();
        key = unsafe_yyjson_get_first(value);
        for (uint64_t current = 0; current < index; current++)
            key = unsafe_yyjson_get_next(key + 1);
    }
    if (key == NULL) return NULL;
    entry = yyjson_obj_iter_get_val(key);
    cursor->document_identity = document->identity;
    cursor->container = value;
    cursor->key = key;
    cursor->value = entry;
    cursor->next_key = index + 1u < yyjson_obj_size(value)
        ? unsafe_yyjson_get_next(entry) : NULL;
    cursor->index = index;
    cursor->valid = 1;
    *out_key = key;
    return entry;
}

int32_t ol_yyjson_object_entry(uint64_t handle, uint64_t node, uint64_t index,
                             uint64_t *out_value_node,
                             uint64_t *out_key_size) {
    FyDocument *document = (FyDocument *)(uintptr_t)handle;
    if (document == NULL) return OL_COMPACT_CLOSED;
    if (out_value_node == NULL || out_key_size == NULL) return OL_COMPACT_PARSE_ERROR;
    *out_value_node = 0;
    if (document->flat != NULL) {
        FyNode *value = fy_flat_node(document, node);
        if (value == NULL) return OL_COMPACT_BOUNDS_ERROR;
        if (value->kind != OL_COMPACT_OBJECT) return OL_COMPACT_TYPE_ERROR;
        if (index >= value->aux) return OL_COMPACT_BOUNDS_ERROR;
        FyObjectEntry *entry = &document->flat->object_entries[
            (uint32_t)value->payload + (uint32_t)index];
        *out_value_node = entry->value;
        *out_key_size = entry->key.length;
        return OL_COMPACT_OK;
    }
    yyjson_val *key = NULL;
    yyjson_val *value = fy_direct_object_entry(document,
                                               fy_direct_node(document, node),
                                               index, &key);
    if (value == NULL) return OL_COMPACT_BOUNDS_ERROR;
    *out_value_node = (uint64_t)(uintptr_t)value;
    *out_key_size = yyjson_get_len(key);
    return OL_COMPACT_OK;
}

int32_t ol_yyjson_copy_object_key(uint64_t handle, uint64_t node,
                               uint64_t index, uint8_t *output,
                               uint64_t output_capacity,
                               uint64_t *out_written) {
    FyDocument *document = (FyDocument *)(uintptr_t)handle;
    if (document == NULL) return OL_COMPACT_CLOSED;
    if (out_written == NULL || (output_capacity != 0 && output == NULL))
        return OL_COMPACT_PARSE_ERROR;
    const uint8_t *text = NULL;
    uint64_t length = 0;
    if (document->flat != NULL) {
        FyNode *value = fy_flat_node(document, node);
        if (value == NULL) return OL_COMPACT_BOUNDS_ERROR;
        if (value->kind != OL_COMPACT_OBJECT) return OL_COMPACT_TYPE_ERROR;
        if (index >= value->aux) return OL_COMPACT_BOUNDS_ERROR;
        FyObjectEntry *entry = &document->flat->object_entries[
            (uint32_t)value->payload + (uint32_t)index];
        text = document->flat->strings + entry->key.offset;
        length = entry->key.length;
    } else {
        yyjson_val *key = NULL;
        if (fy_direct_object_entry(document, fy_direct_node(document, node),
                                   index, &key) == NULL)
            return OL_COMPACT_BOUNDS_ERROR;
        text = (const uint8_t *)yyjson_get_str(key);
        length = yyjson_get_len(key);
    }
    if (output_capacity < length) return OL_COMPACT_BOUNDS_ERROR;
    if (length != 0) memcpy(output, text, (size_t)length);
    *out_written = length;
    return OL_COMPACT_OK;
}

static int fy_build_root_index_locked(FyDocument *document) {
    if (document->root == NULL || !yyjson_is_obj(document->root)) return 0;
    size_t count = yyjson_obj_size(document->root);
    if (count < 256u) return 1;
    FyDuplicateSet *set = (FyDuplicateSet *)calloc(1, sizeof(FyDuplicateSet));
    if (set == NULL || !fy_duplicate_init(set, count, &document->validation_scratch_peak)) {
        free(set);
        return 0;
    }
    yyjson_obj_iter iter = yyjson_obj_iter_with(document->root);
    yyjson_val *key;
    int duplicate = 0;
    while ((key = yyjson_obj_iter_next(&iter)) != NULL) {
        if (!fy_duplicate_find_or_insert(document, set, key, &duplicate) || duplicate) {
            fy_duplicate_free(set); free(set); return 0;
        }
    }
    document->root_index = set;
    atomic_store_explicit(&document->root_index_atomic, set,
                          memory_order_release);
    atomic_store_explicit(&document->root_index_bytes,
                          (uint64_t)set->capacity * sizeof(uint64_t),
                          memory_order_release);
    atomic_fetch_add_explicit(&document->root_index_builds, 1,
                              memory_order_relaxed);
    return 1;
}

/* Single-flight lazy root-index builder. One thread builds while concurrent
 * lookups observe the published index; an ineligible document (small or
 * duplicate-free failure) settles the state without an index so later
 * lookups take the linear path deterministically. */
static int fy_build_root_index(FyDocument *document) {
    uint32_t state = atomic_load_explicit(&document->root_index_build_state,
                                          memory_order_acquire);
    if (state == 2u) return 1;
    if (state == 1u) {
        while (atomic_load_explicit(&document->root_index_build_state,
                                    memory_order_acquire) == 1u) {
            /* Builder in progress; publish happens with release semantics. */
        }
        return 1;
    }
    uint32_t expected = 0u;
    if (!atomic_compare_exchange_strong_explicit(
            &document->root_index_build_state, &expected, 1u,
            memory_order_acq_rel, memory_order_acquire))
        return fy_build_root_index(document);
    if (document->root == NULL || !yyjson_is_obj(document->root)) {
        atomic_store_explicit(&document->root_index_build_state, 2u,
                              memory_order_release);
        return 0;
    }
    if (yyjson_obj_size(document->root) < 256u) {
        atomic_store_explicit(&document->root_index_build_state, 2u,
                              memory_order_release);
        return 1;
    }
    int result = fy_build_root_index_locked(document);
    atomic_store_explicit(&document->root_index_build_state, 2u,
                          memory_order_release);
    return result;
}

static yyjson_val *fy_index_lookup(FyDocument *document,
                                   const uint8_t *key, uint32_t length) {
    FyDuplicateSet *set = atomic_load_explicit(&document->root_index_atomic,
                                               memory_order_acquire);
    if (set == NULL || set->capacity == 0) return NULL;
    uint64_t hash = fy_hash_seeded(key, length, document->hash_seed);
    uint32_t fingerprint = fy_fingerprint(hash);
    uint32_t mask = set->capacity - 1u;
    uint32_t slot = (uint32_t)hash & mask;
    uint64_t probes = 0;
    uintptr_t base_address = (uintptr_t)document->root;
    while (1) {
        probes++;
        uint64_t prior_slot = set->slots[slot];
        if (prior_slot == 0) { fy_record_probe(document, probes, 1); return NULL; }
        yyjson_val *prior = (yyjson_val *)(void *)(base_address +
            (uint32_t)prior_slot);
        if ((uint32_t)(prior_slot >> 32) == fingerprint &&
            yyjson_get_len(prior) == length &&
            (length == 0 || memcmp(yyjson_get_str(prior), key, length) == 0)) {
            fy_record_probe(document, probes, 1);
            return yyjson_obj_iter_get_val(prior);
        }
        slot = (slot + 1u) & mask;
    }
}

static int fy_value_int64(yyjson_val *value, int64_t *out) {
    if (yyjson_is_raw(value))
        return fy_raw_int64(yyjson_get_raw(value), yyjson_get_len(value), out);
    if (yyjson_is_sint(value)) { *out = yyjson_get_sint(value); return 1; }
    if (yyjson_is_uint(value)) {
        uint64_t number = yyjson_get_uint(value);
        if (number <= (uint64_t)INT64_MAX) { *out = (int64_t)number; return 1; }
    }
    return 0;
}

int32_t ol_yyjson_object_lookup(uint64_t handle, uint64_t node,
                              const uint8_t *key, uint64_t key_length,
                              uint64_t *out_value_node,
                              uint32_t *out_found) {
    FyDocument *document = (FyDocument *)(uintptr_t)handle;
    if (document == NULL) return OL_COMPACT_CLOSED;
    if (key_length > SIZE_MAX || (key_length != 0 && key == NULL) ||
        out_value_node == NULL || out_found == NULL)
        return OL_COMPACT_TYPE_ERROR;
    *out_value_node = 0;
    if (document->flat != NULL) {
        FyFlatDocument *flat = document->flat;
        FyNode *value = fy_flat_node(document, node);
        if (value == NULL) return OL_COMPACT_BOUNDS_ERROR;
        if (value->kind != OL_COMPACT_OBJECT) return OL_COMPACT_TYPE_ERROR;
        for (uint32_t i = 0; i < value->aux; i++) {
            FyObjectEntry *entry = &flat->object_entries[value->payload + i];
            if (entry->key.length == key_length &&
                (key_length == 0 || memcmp(flat->strings + entry->key.offset, key,
                                           (size_t)key_length) == 0)) {
                *out_value_node = entry->value;
                *out_found = 1;
                return OL_COMPACT_OK;
            }
        }
        *out_found = 0;
        return OL_COMPACT_OK;
    }
    yyjson_val *object = fy_direct_node(document, node);
    if (object == NULL) return OL_COMPACT_BOUNDS_ERROR;
    if (!yyjson_is_obj(object)) return OL_COMPACT_TYPE_ERROR;
    if ((document->flags & OL_YYJSON_LAZY_ROOT_INDEX) != 0 &&
        object == document->root &&
        atomic_load_explicit(&document->root_index_atomic,
                             memory_order_acquire) == NULL &&
        yyjson_obj_size(object) >= 256u && !fy_build_root_index(document))
        return OL_COMPACT_OUT_OF_MEMORY;
    yyjson_val *value;
    FyDuplicateSet *index = atomic_load_explicit(&document->root_index_atomic,
                                                 memory_order_acquire);
    if (object != document->root || index == NULL)
        value = yyjson_obj_getn(object, (const char *)key, (size_t)key_length);
    else
        value = fy_index_lookup(document, key, (uint32_t)key_length);
    if (value == NULL) { *out_found = 0; return OL_COMPACT_OK; }
    *out_value_node = (uint64_t)(uintptr_t)value;
    *out_found = 1;
    return OL_COMPACT_OK;
}

static int fy_buffer_reserve(FyBuffer *buffer, uint64_t extra) {
    if (extra > UINT64_MAX - buffer->size) return 0;
    uint64_t required = buffer->size + extra;
    if (required <= buffer->capacity) return 1;
    uint64_t next = buffer->capacity == 0 ? 256u : buffer->capacity;
    while (next < required) {
        if (next > UINT64_MAX / 2u) { next = required; break; }
        next *= 2u;
    }
    if (next > SIZE_MAX) return 0;
    void *replacement = realloc(buffer->data, (size_t)next);
    if (replacement == NULL) return 0;
    buffer->data = (uint8_t *)replacement;
    buffer->capacity = next;
    return 1;
}

static void fy_buffer_write(FyBuffer *buffer, const void *data, uint64_t length) {
    if (buffer->failed || !fy_buffer_reserve(buffer, length)) { buffer->failed = 1; return; }
    if (length != 0) memcpy(buffer->data + buffer->size, data, (size_t)length);
    buffer->size += length;
}

static void fy_buffer_byte(FyBuffer *buffer, uint8_t value) {
    fy_buffer_write(buffer, &value, 1);
}

static void fy_tape_u32(FyBuffer *buffer, uint32_t value) {
    uint8_t bytes[4];
    for (uint32_t i = 0; i < 4u; i++) bytes[i] = (uint8_t)(value >> (i * 8u));
    fy_buffer_write(buffer, bytes, 4u);
}

static void fy_tape_u64(FyBuffer *buffer, uint64_t value) {
    uint8_t bytes[8];
    for (uint32_t i = 0; i < 8u; i++) bytes[i] = (uint8_t)(value >> (i * 8u));
    fy_buffer_write(buffer, bytes, 8u);
}

static void fy_tape_text(FyBuffer *buffer, const uint8_t *text, uint32_t length) {
    fy_tape_u32(buffer, length);
    fy_buffer_write(buffer, text, length);
}

static void fy_direct_tape_value(yyjson_val *value, FyBuffer *buffer) {
    if (yyjson_is_null(value)) { fy_buffer_byte(buffer, OL_COMPACT_NULL); return; }
    if (yyjson_is_bool(value)) {
        fy_buffer_byte(buffer, OL_COMPACT_BOOL);
        fy_buffer_byte(buffer, yyjson_get_bool(value) ? 1u : 0u);
        return;
    }
    if (yyjson_is_sint(value)) {
        fy_buffer_byte(buffer, OL_COMPACT_INT);
        fy_tape_u64(buffer, (uint64_t)yyjson_get_sint(value));
        return;
    }
    if (yyjson_is_uint(value)) {
        uint64_t number = yyjson_get_uint(value);
        if (number <= (uint64_t)INT64_MAX) {
            fy_buffer_byte(buffer, OL_COMPACT_INT);
            fy_tape_u64(buffer, number);
        } else {
            char text[32];
            int length = snprintf(text, sizeof(text), "%" PRIu64, number);
            fy_buffer_byte(buffer, OL_COMPACT_NUMBER);
            fy_tape_text(buffer, (const uint8_t *)text, (uint32_t)length);
        }
        return;
    }
    if (yyjson_is_raw(value)) {
        fy_buffer_byte(buffer, OL_COMPACT_NUMBER);
        fy_tape_text(buffer, (const uint8_t *)yyjson_get_raw(value),
                     (uint32_t)yyjson_get_len(value));
        return;
    }
    if (yyjson_is_real(value)) {
        char text[32];
        int length = snprintf(text, sizeof(text), "%.17g", yyjson_get_real(value));
        fy_buffer_byte(buffer, OL_COMPACT_NUMBER);
        fy_tape_text(buffer, (const uint8_t *)text, (uint32_t)length);
        return;
    }
    if (yyjson_is_str(value)) {
        fy_buffer_byte(buffer, OL_COMPACT_STRING);
        fy_tape_text(buffer, (const uint8_t *)yyjson_get_str(value),
                     (uint32_t)yyjson_get_len(value));
        return;
    }
    if (yyjson_is_arr(value)) {
        fy_buffer_byte(buffer, OL_COMPACT_ARRAY);
        fy_tape_u32(buffer, (uint32_t)yyjson_arr_size(value));
        yyjson_arr_iter iter = yyjson_arr_iter_with(value);
        yyjson_val *child;
        while ((child = yyjson_arr_iter_next(&iter)) != NULL)
            fy_direct_tape_value(child, buffer);
        return;
    }
    fy_buffer_byte(buffer, OL_COMPACT_OBJECT);
    fy_tape_u32(buffer, (uint32_t)yyjson_obj_size(value));
    yyjson_obj_iter iter = yyjson_obj_iter_with(value);
    yyjson_val *key;
    while ((key = yyjson_obj_iter_next(&iter)) != NULL) {
        fy_tape_text(buffer, (const uint8_t *)yyjson_get_str(key),
                     (uint32_t)yyjson_get_len(key));
        fy_direct_tape_value(yyjson_obj_iter_get_val(key), buffer);
    }
}

static void fy_flat_tape_value(FyFlatDocument *document, uint32_t node_index,
                               FyBuffer *buffer) {
    FyNode *node = &document->nodes[node_index];
    fy_buffer_byte(buffer, node->kind);
    if (node->kind == OL_COMPACT_NULL) return;
    if (node->kind == OL_COMPACT_BOOL) { fy_buffer_byte(buffer, node->payload ? 1u : 0u); return; }
    if (node->kind == OL_COMPACT_INT) { fy_tape_u64(buffer, node->payload); return; }
    if (node->kind == OL_COMPACT_NUMBER || node->kind == OL_COMPACT_STRING) {
        uint32_t offset = (uint32_t)(node->payload >> 32);
        fy_tape_text(buffer, document->strings + offset, (uint32_t)node->payload);
        return;
    }
    fy_tape_u32(buffer, node->aux);
    if (node->kind == OL_COMPACT_ARRAY) {
        for (uint32_t i = 0; i < node->aux; i++)
            fy_flat_tape_value(document, document->array_entries[node->payload + i], buffer);
        return;
    }
    for (uint32_t i = 0; i < node->aux; i++) {
        FyObjectEntry *entry = &document->object_entries[node->payload + i];
        fy_tape_text(buffer, document->strings + entry->key.offset, entry->key.length);
        fy_flat_tape_value(document, entry->value, buffer);
    }
}

static void fy_flat_tape_spans(const FyFlatDocument *document, uint32_t index,
                               FyBuffer *buffer) {
    if (buffer->failed) return;
    uint64_t span = document->source_spans[index];
    fy_tape_u32(buffer, (uint32_t)(span >> 32));
    fy_tape_u32(buffer, (uint32_t)span);
    const FyNode *node = &document->nodes[index];
    if (node->kind == OL_COMPACT_ARRAY) {
        for (uint32_t i = 0; i < node->aux; i++)
            fy_flat_tape_spans(document, document->array_entries[node->payload + i], buffer);
    } else if (node->kind == OL_COMPACT_OBJECT) {
        for (uint32_t i = 0; i < node->aux; i++)
            fy_flat_tape_spans(document, document->object_entries[node->payload + i].value, buffer);
    }
}

static void fy_write_escaped(FyBuffer *buffer, const uint8_t *text, uint32_t length) {
    static const char hex[] = "0123456789abcdef";
    fy_buffer_byte(buffer, '"');
    for (uint32_t i = 0; i < length; i++) {
        uint8_t c = text[i];
        if (c == '"' || c == '\\') {
            fy_buffer_byte(buffer, '\\'); fy_buffer_byte(buffer, c);
        } else if (c == '\b') fy_buffer_write(buffer, "\\b", 2);
        else if (c == '\f') fy_buffer_write(buffer, "\\f", 2);
        else if (c == '\n') fy_buffer_write(buffer, "\\n", 2);
        else if (c == '\r') fy_buffer_write(buffer, "\\r", 2);
        else if (c == '\t') fy_buffer_write(buffer, "\\t", 2);
        else if (c < 0x20) {
            char escape[6] = {'\\', 'u', '0', '0', hex[c >> 4], hex[c & 15]};
            fy_buffer_write(buffer, escape, 6);
        } else fy_buffer_byte(buffer, c);
    }
    fy_buffer_byte(buffer, '"');
}

static void fy_flat_serialize_value(FyFlatDocument *document, uint32_t node_index,
                                    FyBuffer *buffer) {
    FyNode *node = &document->nodes[node_index];
    if (node->kind == OL_COMPACT_NULL) { fy_buffer_write(buffer, "null", 4); return; }
    if (node->kind == OL_COMPACT_BOOL) {
        fy_buffer_write(buffer, node->payload ? "true" : "false", node->payload ? 4 : 5); return;
    }
    if (node->kind == OL_COMPACT_INT) {
        char text[32];
        int64_t value; memcpy(&value, &node->payload, sizeof(value));
        int length = snprintf(text, sizeof(text), "%lld", (long long)value);
        fy_buffer_write(buffer, text, (uint64_t)length); return;
    }
    if (node->kind == OL_COMPACT_NUMBER || node->kind == OL_COMPACT_STRING) {
        uint32_t offset = (uint32_t)(node->payload >> 32);
        uint32_t length = (uint32_t)node->payload;
        if (node->kind == OL_COMPACT_NUMBER)
            fy_buffer_write(buffer, document->strings + offset, length);
        else fy_write_escaped(buffer, document->strings + offset, length);
        return;
    }
    if (node->kind == OL_COMPACT_ARRAY) {
        fy_buffer_byte(buffer, '[');
        for (uint32_t i = 0; i < node->aux; i++) {
            if (i != 0) fy_buffer_byte(buffer, ',');
            fy_flat_serialize_value(document, document->array_entries[node->payload + i], buffer);
        }
        fy_buffer_byte(buffer, ']'); return;
    }
    fy_buffer_byte(buffer, '{');
    for (uint32_t i = 0; i < node->aux; i++) {
        if (i != 0) fy_buffer_byte(buffer, ',');
        FyObjectEntry *entry = &document->object_entries[node->payload + i];
        fy_write_escaped(buffer, document->strings + entry->key.offset, entry->key.length);
        fy_buffer_byte(buffer, ':');
        fy_flat_serialize_value(document, entry->value, buffer);
    }
    fy_buffer_byte(buffer, '}');
}

int32_t ol_yyjson_serialize_alloc(uint64_t handle,
                                uint64_t *out_buffer_handle,
                                uint64_t *out_size) {
    FyDocument *document = (FyDocument *)(uintptr_t)handle;
    if (document == NULL) return OL_COMPACT_CLOSED;
    if (out_buffer_handle == NULL || out_size == NULL) return OL_COMPACT_PARSE_ERROR;
    FyOwnedBuffer *owned = (FyOwnedBuffer *)calloc(1, sizeof(FyOwnedBuffer));
    if (owned == NULL) return OL_COMPACT_OUT_OF_MEMORY;
    if (document->flat == NULL) {
        size_t size = 0;
        char *text = yyjson_write(document->yy_doc, YYJSON_WRITE_NOFLAG, &size);
        if (text == NULL) { free(owned); return OL_COMPACT_OUT_OF_MEMORY; }
        owned->data = (uint8_t *)text;
        owned->size = size;
    } else {
        FyBuffer buffer = {0};
        fy_flat_serialize_value(document->flat, document->flat->root, &buffer);
        if (buffer.failed) { free(buffer.data); free(owned); return OL_COMPACT_OUT_OF_MEMORY; }
        owned->data = buffer.data;
        owned->size = buffer.size;
    }
    *out_buffer_handle = (uint64_t)(uintptr_t)owned;
    *out_size = owned->size;
    return OL_COMPACT_OK;
}

int32_t ol_yyjson_export_span_tape_alloc(uint64_t handle,
                                      uint64_t *out_buffer_handle,
                                      uint64_t *out_size) {
    FyDocument *document = (FyDocument *)(uintptr_t)handle;
    if (document == NULL) return OL_COMPACT_CLOSED;
    if (out_buffer_handle == NULL || out_size == NULL) return OL_COMPACT_PARSE_ERROR;
    const FyFlatDocument *flat = document->flat;
    if ((flat == NULL && document->source_spans == NULL) ||
        (flat != NULL && flat->source_spans == NULL)) return OL_COMPACT_TYPE_ERROR;
    FyBuffer buffer = {0};
    fy_buffer_write(&buffer, "YJT3", 4u);
    if (flat != NULL) {
        fy_tape_u32(&buffer, flat->node_count);
        fy_flat_tape_spans(flat, flat->root, &buffer);
        fy_flat_tape_value(document->flat, flat->root, &buffer);
    } else {
        fy_tape_u32(&buffer, document->source_span_count);
        for (uint32_t i = 0; i < document->source_span_count; i++) {
            fy_tape_u32(&buffer, document->source_spans[i * 2u]);
            fy_tape_u32(&buffer, document->source_spans[i * 2u + 1u]);
        }
        fy_direct_tape_value(document->root, &buffer);
    }
    if (buffer.failed) { free(buffer.data); return OL_COMPACT_OUT_OF_MEMORY; }
    FyOwnedBuffer *owned = (FyOwnedBuffer *)calloc(1, sizeof(FyOwnedBuffer));
    if (owned == NULL) { free(buffer.data); return OL_COMPACT_OUT_OF_MEMORY; }
    owned->data = buffer.data;
    owned->size = buffer.size;
    *out_buffer_handle = (uint64_t)(uintptr_t)owned;
    *out_size = owned->size;
    return OL_COMPACT_OK;
}

int32_t ol_yyjson_export_tape_alloc(uint64_t handle,
                                 uint64_t *out_buffer_handle,
                                 uint64_t *out_size) {
    FyDocument *document = (FyDocument *)(uintptr_t)handle;
    if (document == NULL) return OL_COMPACT_CLOSED;
    if (out_buffer_handle == NULL || out_size == NULL) return OL_COMPACT_PARSE_ERROR;
    FyBuffer tape = {0};
    fy_buffer_write(&tape, "YJT1", 4u);
    if (document->flat == NULL) fy_direct_tape_value(document->root, &tape);
    else fy_flat_tape_value(document->flat, document->flat->root, &tape);
    if (tape.failed) { free(tape.data); return OL_COMPACT_OUT_OF_MEMORY; }
    FyOwnedBuffer *owned = (FyOwnedBuffer *)calloc(1, sizeof(FyOwnedBuffer));
    if (owned == NULL) { free(tape.data); return OL_COMPACT_OUT_OF_MEMORY; }
    owned->data = tape.data;
    owned->size = tape.size;
    *out_buffer_handle = (uint64_t)(uintptr_t)owned;
    *out_size = owned->size;
    return OL_COMPACT_OK;
}

int32_t ol_yyjson_encode_tape_alloc(const uint8_t *tape, uint64_t tape_length,
                                 const uint8_t *newline, uint64_t newline_length,
                                 const uint8_t *indent, uint64_t indent_length,
                                 uint32_t use_space_after_separators,
                                 uint32_t html_safe, int64_t max_depth,
                                 int64_t max_bytes, uint64_t *out_buffer_handle,
                                 uint64_t *out_size, uint32_t *out_error_code) {
    return ol_stream_encode_tape_alloc(tape, tape_length, newline, newline_length,
        indent, indent_length, use_space_after_separators, html_safe, max_depth,
        max_bytes, out_buffer_handle, out_size, out_error_code);
}

int32_t ol_yyjson_copy_owned_buffer(uint64_t buffer_handle,
                                 uint8_t *output,
                                 uint64_t output_capacity) {
    FyOwnedBuffer *buffer = (FyOwnedBuffer *)(uintptr_t)buffer_handle;
    if (buffer == NULL) return OL_COMPACT_CLOSED;
    if (output_capacity < buffer->size || (buffer->size != 0 && output == NULL))
        return OL_COMPACT_BOUNDS_ERROR;
    if (buffer->size != 0) memcpy(output, buffer->data, (size_t)buffer->size);
    return OL_COMPACT_OK;
}

void ol_yyjson_free_owned_buffer(uint64_t buffer_handle) {
    FyOwnedBuffer *buffer = (FyOwnedBuffer *)(uintptr_t)buffer_handle;
    if (buffer == NULL) return;
    free(buffer->data);
    free(buffer);
}

static uint64_t fy_validation_percentile(FyDocument *document,
                                         uint64_t numerator,
                                         uint64_t denominator) {
    uint64_t total = 0;
    for (uint32_t i = 0; i < 32u; i++) total += document->validation_probe_histogram[i];
    if (total == 0) return 0;
    uint64_t target = (total * numerator + denominator - 1u) / denominator;
    uint64_t seen = 0;
    for (uint32_t i = 0; i < 32u; i++) {
        seen += document->validation_probe_histogram[i];
        if (seen >= target) return i == 31u ? document->validation_max_probe : i + 1u;
    }
    return document->validation_max_probe;
}

enum {
    OL_YYJSON_STATS_ALLOCATOR_CURRENT = 0,
    OL_YYJSON_STATS_ALLOCATOR_PEAK = 1,
    OL_YYJSON_STATS_ALLOCATOR_TOTAL_REQUESTED = 2,
    OL_YYJSON_STATS_VALIDATION_SCRATCH_PEAK = 3,
    OL_YYJSON_STATS_PERSISTENT_USED = 4,
    OL_YYJSON_STATS_PERSISTENT_COMMITTED = 5,
    OL_YYJSON_STATS_NODES = 6,
    OL_YYJSON_STATS_OBJECT_FIELDS = 7,
    OL_YYJSON_STATS_ARRAY_ENTRIES = 8,
    OL_YYJSON_STATS_STRINGS = 9,
    OL_YYJSON_STATS_MODE = 10,
    OL_YYJSON_STATS_CUSTOM_FALLBACK = 11,
    OL_YYJSON_STATS_MIN_COUNT = 12,
    OL_YYJSON_STATS_VALIDATION_PROBES = 12,
    OL_YYJSON_STATS_VALIDATION_MAX_PROBE = 13,
    OL_YYJSON_STATS_VALIDATION_COUNT = 14,
    OL_YYJSON_STATS_VALIDATION_HASHES = 14,
    OL_YYJSON_STATS_VALIDATION_FINGERPRINT_MATCHES = 15,
    OL_YYJSON_STATS_VALIDATION_MEMCMP_CALLS = 16,
    OL_YYJSON_STATS_VALIDATION_MEMCMP_BYTES = 17,
    OL_YYJSON_STATS_VALIDATION_SMALL_LINEAR_OBJECTS = 18,
    OL_YYJSON_STATS_VALIDATION_HASHED_OBJECTS = 19,
    OL_YYJSON_STATS_VALIDATION_WALKS = 20,
    OL_YYJSON_STATS_LITERAL_ENTRIES = 21,
    OL_YYJSON_STATS_LITERAL_BYTES = 22,
    OL_YYJSON_STATS_SOURCE_REPLAY_BYTES = 23,
    OL_YYJSON_STATS_SOURCE_COPY_BYTES = 24,
    OL_YYJSON_STATS_SAFE_INT_NUMBERS = 25,
    OL_YYJSON_STATS_RAW_REQUIRED_NUMBERS = 26,
    OL_YYJSON_STATS_ROOT_INDEX_BYTES = 27,
    OL_YYJSON_STATS_ROOT_INDEX_BUILDS = 28,
    OL_YYJSON_STATS_ROOT_INDEX_PROBES = 29,
    OL_YYJSON_STATS_ROOT_INDEX_MAX_PROBE = 30,
    OL_YYJSON_STATS_VALIDATION_P50_PROBE = 31,
    OL_YYJSON_STATS_VALIDATION_P95_PROBE = 32,
    OL_YYJSON_STATS_VALIDATION_P99_PROBE = 33,
    OL_YYJSON_STATS_LITERAL_SOURCE_SIZE = 34,
    OL_YYJSON_STATS_FLAGS = 35,
    OL_YYJSON_STATS_FULL_COUNT = 36
};

int32_t ol_yyjson_stats(uint64_t handle, uint64_t *stats, uint64_t capacity) {
    FyDocument *document = (FyDocument *)(uintptr_t)handle;
    if (document == NULL) return OL_COMPACT_CLOSED;
    if (stats == NULL || capacity < OL_YYJSON_STATS_MIN_COUNT)
        return OL_COMPACT_BOUNDS_ERROR;
    stats[OL_YYJSON_STATS_ALLOCATOR_CURRENT] = document->allocator.current;
    stats[OL_YYJSON_STATS_ALLOCATOR_PEAK] = document->allocator.peak;
    stats[OL_YYJSON_STATS_ALLOCATOR_TOTAL_REQUESTED] = document->allocator.total;
    stats[OL_YYJSON_STATS_VALIDATION_SCRATCH_PEAK] =
        document->validation_scratch_peak;
    stats[OL_YYJSON_STATS_PERSISTENT_USED] = document->flat == NULL
        ? document->allocator.current : document->flat->persistent_used;
    stats[OL_YYJSON_STATS_PERSISTENT_COMMITTED] = document->flat == NULL
        ? document->allocator.current : document->flat->persistent_committed;
    stats[OL_YYJSON_STATS_NODES] = document->node_count;
    stats[OL_YYJSON_STATS_OBJECT_FIELDS] = document->object_fields;
    stats[OL_YYJSON_STATS_ARRAY_ENTRIES] = document->array_entries;
    stats[OL_YYJSON_STATS_STRINGS] = document->string_count;
    stats[OL_YYJSON_STATS_MODE] = document->mode;
    stats[OL_YYJSON_STATS_CUSTOM_FALLBACK] = 0;
    if (capacity >= OL_YYJSON_STATS_VALIDATION_COUNT) {
        stats[OL_YYJSON_STATS_VALIDATION_PROBES] = document->validation_probes;
        stats[OL_YYJSON_STATS_VALIDATION_MAX_PROBE] =
            document->validation_max_probe;
    }
    if (capacity >= OL_YYJSON_STATS_FULL_COUNT) {
        stats[OL_YYJSON_STATS_VALIDATION_HASHES] = document->validation_hashes;
        stats[OL_YYJSON_STATS_VALIDATION_FINGERPRINT_MATCHES] =
            document->validation_fingerprint_matches;
        stats[OL_YYJSON_STATS_VALIDATION_MEMCMP_CALLS] =
            document->validation_memcmp_calls;
        stats[OL_YYJSON_STATS_VALIDATION_MEMCMP_BYTES] =
            document->validation_memcmp_bytes;
        stats[OL_YYJSON_STATS_VALIDATION_SMALL_LINEAR_OBJECTS] =
            document->validation_small_linear_objects;
        stats[OL_YYJSON_STATS_VALIDATION_HASHED_OBJECTS] =
            document->validation_hashed_objects;
        stats[OL_YYJSON_STATS_VALIDATION_WALKS] = document->validation_walks;
        stats[OL_YYJSON_STATS_LITERAL_ENTRIES] = document->literal_entries;
        stats[OL_YYJSON_STATS_LITERAL_BYTES] = document->literal_bytes;
        stats[OL_YYJSON_STATS_SOURCE_REPLAY_BYTES] = document->source_replay_bytes;
        stats[OL_YYJSON_STATS_SOURCE_COPY_BYTES] = document->source_copy_bytes;
        stats[OL_YYJSON_STATS_SAFE_INT_NUMBERS] = document->number_safe_ints;
        stats[OL_YYJSON_STATS_RAW_REQUIRED_NUMBERS] =
            document->number_raw_required;
        stats[OL_YYJSON_STATS_ROOT_INDEX_BYTES] = atomic_load_explicit(
            &document->root_index_bytes, memory_order_relaxed);
        stats[OL_YYJSON_STATS_ROOT_INDEX_BUILDS] = atomic_load_explicit(
            &document->root_index_builds, memory_order_relaxed);
        stats[OL_YYJSON_STATS_ROOT_INDEX_PROBES] = atomic_load_explicit(
            &document->root_index_probes, memory_order_relaxed);
        stats[OL_YYJSON_STATS_ROOT_INDEX_MAX_PROBE] = atomic_load_explicit(
            &document->root_index_max_probe, memory_order_relaxed);
        stats[OL_YYJSON_STATS_VALIDATION_P50_PROBE] =
            fy_validation_percentile(document, 1u, 2u);
        stats[OL_YYJSON_STATS_VALIDATION_P95_PROBE] =
            fy_validation_percentile(document, 95u, 100u);
        stats[OL_YYJSON_STATS_VALIDATION_P99_PROBE] =
            fy_validation_percentile(document, 99u, 100u);
        stats[OL_YYJSON_STATS_LITERAL_SOURCE_SIZE] = document->literal_source_size;
        stats[OL_YYJSON_STATS_FLAGS] = document->flags;
    }
    return OL_COMPACT_OK;
}

#if defined(OL_TESTING)
void ol_yyjson_test_reset_navigation_restarts(void) {
    fy_test_navigation_restarts = 0;
}

uint64_t ol_yyjson_test_navigation_restarts(void) {
    return fy_test_navigation_restarts;
}

uint32_t ol_yyjson_test_vendored_version(void) {
    return yyjson_version();
}
#endif
