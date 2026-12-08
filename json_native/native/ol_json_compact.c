/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
#include "ol_json_compact.h"
#include "ol_json_buffer.h"
#include "ol_json_unicode.h"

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

#if UINTPTR_MAX > UINT64_MAX
#error "OL_Compact opaque handles require uintptr_t to fit in uint64_t"
#endif

#define OL_KEY_OWNED (UINT64_C(1) << 63)
#define OL_KEY_OFFSET_MASK UINT64_C(0x7fffffff)
#define OL_KEY_LENGTH_MASK UINT64_C(0xffffffff)
#define OL_EMPTY_SLOT UINT64_MAX
/* The index builder has always grown in powers of two starting at sixteen. */
#define OL_ARRAY_MAX_ENTRIES (UINT32_MAX / 2u + 1u)
#define OL_ARRAY_INDEXED (OL_COMPACT_ARRAY | 0x80u)
#define OL_LINEAR_DUPLICATE_LIMIT 8u
#define OL_DEFAULT_ARENA_BLOCK (UINT64_C(4) * 1024u * 1024u)
#define OL_SMALL_ARENA_BLOCK (UINT64_C(64) * 1024u)
#define OL_MEDIUM_ARENA_BLOCK (UINT64_C(1) * 1024u * 1024u)
#define OL_LOOKUP_CACHE_SIZE 64u

typedef struct YjArenaBlock {
    struct YjArenaBlock *next;
    uint64_t capacity;
    uint64_t used;
    uint8_t data[];
} YjArenaBlock;

typedef struct {
    YjArenaBlock *head;
    uint64_t used;
    uint64_t committed;
    uint64_t block_size;
} YjArena;

typedef struct {
    uint64_t payload;
    uint32_t aux;
    uint32_t kind;
} YjNode;

_Static_assert(sizeof(YjNode) == 16, "Custom DOM nodes must remain 16 bytes");

typedef struct {
    const uint8_t *data;
    uint32_t length;
    uint32_t reserved;
} YjStringRef;

typedef struct {
    uint8_t kind;
    uint64_t payload;
} YjValue;

typedef struct {
    uint64_t *keys;
    uint8_t *kinds;
    uint64_t *values;
    uint64_t *spans;
    uint32_t size;
    uint32_t capacity;
} YjTempObject;

typedef struct {
    uint32_t *items;
    uint32_t first;
    uint32_t size;
    uint32_t capacity;
} YjTempArray;

typedef struct {
    uint64_t *slots;
    uint32_t capacity;
    uint32_t size;
} YjDuplicateTable;

typedef struct {
    uint64_t hash;
    uint32_t node;
    uint32_t position_plus_one;
    uint32_t key_length;
    uint32_t reserved;
} YjLookupCacheEntry;

typedef struct {
    uint8_t *source;
    uint64_t source_length;
    uint8_t source_owned;
    /* Only typed replay opts into source spans. */
    uint8_t track_spans;
    YjArena arena;
    YjNode *nodes;
    uint32_t node_count;
    uint32_t node_capacity;
    /* Indexed by node ID; only the root and array elements need entries. */
    uint64_t *node_spans;
    uint32_t node_span_capacity;
    uint32_t *array_entries;
    uint32_t array_count;
    uint32_t array_index_count;
    uint32_t array_capacity;
    uint64_t *object_keys;
    uint8_t *object_kinds;
    uint64_t *object_values;
    /* Parallel to object_values, including inline scalar fields. Document-owned
       after promotion from the first temporary object or persistent reserve. */
    uint64_t *object_spans;
    uint32_t object_count;
    uint32_t object_capacity;
    YjStringRef *strings;
    uint32_t string_count;
    uint32_t string_capacity;
    uint64_t scratch_current;
    uint64_t scratch_peak;
    uint64_t duplicate_scratch_peak;
    uint64_t persistent_used;
    uint64_t persistent_committed;
    uint64_t duplicate_lookups;
    uint64_t duplicate_inserts;
    uint64_t duplicate_probes;
    uint64_t duplicate_exact_equalities;
    uint64_t duplicate_rehash_entries;
    uint64_t duplicate_probe_histogram[32];
    uint32_t duplicate_max_probe;
    uint32_t duplicate_grow_count;
    uint32_t duplicate_final_capacity;
    uint32_t duplicate_largest_capacity;
    uint32_t duplicate_final_size;
    uint8_t duplicate_presized;
    uint64_t hash_seed;
    uint32_t root;
    atomic_flag lookup_lock;
    YjLookupCacheEntry lookup_cache[OL_LOOKUP_CACHE_SIZE];
} YjDocument;

typedef struct {
    YjDocument *document;
    uint64_t position;
    uint32_t flags;
    int64_t max_depth;
    uint32_t error_code;
    int64_t error_offset;
    /* Packed offset/length of the most recently completed value when tracking. */
    uint64_t latest_span;
} YjParser;

static int yj_add_overflow_u64(uint64_t a, uint64_t b, uint64_t *out) {
    if (a > UINT64_MAX - b) return 1;
    *out = a + b;
    return 0;
}

static int yj_mul_overflow_u64(uint64_t a, uint64_t b, uint64_t *out) {
    if (a != 0 && b > UINT64_MAX / a) return 1;
    *out = a * b;
    return 0;
}

static uint64_t yj_align8(uint64_t value) {
    return (value + 7u) & ~UINT64_C(7);
}

static void yj_set_error(YjParser *parser, uint32_t code, int64_t offset) {
    if (parser->error_code == OL_COMPACT_OK) {
        parser->error_code = code;
        parser->error_offset = offset;
    }
}

static void yj_scratch_change(YjDocument *document, int64_t delta) {
    if (delta >= 0) {
        document->scratch_current += (uint64_t)delta;
        if (document->scratch_current > document->scratch_peak)
            document->scratch_peak = document->scratch_current;
    } else {
        uint64_t amount = (uint64_t)(-delta);
        document->scratch_current = amount > document->scratch_current
            ? 0 : document->scratch_current - amount;
    }
}

static void *yj_scratch_realloc(YjDocument *document, void *pointer,
                                uint64_t old_bytes, uint64_t new_bytes) {
    if (new_bytes > SIZE_MAX) return NULL;
    void *result = realloc(pointer, (size_t)new_bytes);
    if (result == NULL && new_bytes != 0) return NULL;
    if (new_bytes >= old_bytes) yj_scratch_change(document, (int64_t)(new_bytes - old_bytes));
    else yj_scratch_change(document, -(int64_t)(old_bytes - new_bytes));
    return result;
}

static void yj_scratch_free(YjDocument *document, void *pointer, uint64_t bytes) {
    free(pointer);
    yj_scratch_change(document, -(int64_t)bytes);
}

static void yj_promote_scratch(YjDocument *document, uint64_t bytes) {
    yj_scratch_change(document, -(int64_t)bytes);
    document->persistent_committed += bytes;
}

static void yj_arena_destroy(YjArena *arena) {
    YjArenaBlock *block = arena->head;
    while (block != NULL) {
        YjArenaBlock *next = block->next;
        free(block);
        block = next;
    }
    memset(arena, 0, sizeof(*arena));
}

static void *yj_arena_alloc(YjArena *arena, uint64_t size) {
    size = yj_align8(size == 0 ? 1 : size);
    YjArenaBlock *block = arena->head;
    if (block == NULL || block->capacity - block->used < size) {
        uint64_t capacity = arena->block_size;
        if (capacity < size) capacity = size;
        uint64_t allocation;
        if (yj_add_overflow_u64((uint64_t)offsetof(YjArenaBlock, data), capacity, &allocation) ||
            allocation > SIZE_MAX) return NULL;
        YjArenaBlock *next = (YjArenaBlock *)malloc((size_t)allocation);
        if (next == NULL) return NULL;
        next->next = block;
        next->capacity = capacity;
        next->used = 0;
        arena->head = next;
        arena->committed += allocation;
        block = next;
    }
    void *result = block->data + block->used;
    block->used += size;
    arena->used += size;
    return result;
}

static void yj_document_free(YjDocument *document) {
    if (document == NULL) return;
    if (document->source_owned) free(document->source);
    free(document->nodes);
    free(document->node_spans);
    free(document->array_entries);
    free(document->object_keys);
    free(document->object_kinds);
    free(document->object_values);
    free(document->object_spans);
    free(document->strings);
    yj_arena_destroy(&document->arena);
    free(document);
}

static int yj_reserve(void **storage, uint32_t *capacity, uint32_t required,
                      uint64_t width, YjDocument *document) {
    if (required <= *capacity) return 1;
    uint32_t next = *capacity == 0 ? 16u : *capacity;
    while (next < required) {
        if (next > UINT32_MAX / 2u) { next = required; break; }
        next *= 2u;
    }
    uint64_t bytes;
    if (yj_mul_overflow_u64(next, width, &bytes) || bytes > SIZE_MAX) return 0;
    void *replacement = realloc(*storage, (size_t)bytes);
    if (replacement == NULL) return 0;
    document->persistent_committed += (uint64_t)(next - *capacity) * width;
    *storage = replacement;
    *capacity = next;
    return 1;
}

static uint64_t yj_object_field_width(const YjDocument *document) {
    return 2u * sizeof(uint64_t) + sizeof(uint8_t) +
        (document->track_spans ? sizeof(uint64_t) : 0u);
}

static int yj_reserve_object(YjDocument *document, uint32_t required) {
    if (required <= document->object_capacity) return 1;
    uint32_t old_capacity = document->object_capacity;
    uint32_t next = old_capacity == 0 ? 16u : old_capacity;
    while (next < required) {
        if (next > UINT32_MAX / 2u) { next = required; break; }
        next *= 2u;
    }
    uint64_t keys_bytes, kinds_bytes, values_bytes;
    if (yj_mul_overflow_u64(next, sizeof(uint64_t), &keys_bytes) ||
        yj_mul_overflow_u64(next, sizeof(uint8_t), &kinds_bytes) ||
        yj_mul_overflow_u64(next, sizeof(uint64_t), &values_bytes) ||
        keys_bytes > SIZE_MAX || kinds_bytes > SIZE_MAX || values_bytes > SIZE_MAX) return 0;
    uint64_t added = next - old_capacity;
    uint64_t *keys = (uint64_t *)realloc(document->object_keys, (size_t)keys_bytes);
    if (keys == NULL) return 0;
    document->object_keys = keys;
    document->persistent_committed += added * sizeof(*keys);
    uint8_t *kinds = (uint8_t *)realloc(document->object_kinds, (size_t)kinds_bytes);
    if (kinds == NULL) return 0;
    document->object_kinds = kinds;
    document->persistent_committed += added * sizeof(*kinds);
    uint64_t *values = (uint64_t *)realloc(document->object_values, (size_t)values_bytes);
    if (values == NULL) return 0;
    document->object_values = values;
    document->persistent_committed += added * sizeof(*values);
    if (document->track_spans) {
        uint64_t *spans = (uint64_t *)realloc(document->object_spans, (size_t)keys_bytes);
        if (spans == NULL) return 0;
        document->object_spans = spans;
        document->persistent_committed += added * sizeof(*spans);
    }
    document->object_capacity = next;
    return 1;
}

static int yj_add_string_ref(YjDocument *document, const uint8_t *data,
                             uint32_t length, uint32_t *out_index) {
    if (!yj_reserve((void **)&document->strings, &document->string_capacity,
                    document->string_count + 1u, sizeof(YjStringRef), document)) return 0;
    uint32_t index = document->string_count++;
    document->strings[index].data = data;
    document->strings[index].length = length;
    document->strings[index].reserved = 0;
    document->persistent_used += sizeof(YjStringRef);
    *out_index = index;
    return 1;
}

static int yj_add_node(YjDocument *document, YjValue value, uint32_t aux,
                       uint32_t *out_index) {
    if (!yj_reserve((void **)&document->nodes, &document->node_capacity,
                    document->node_count + 1u, sizeof(YjNode), document)) return 0;
    uint32_t index = document->node_count++;
    document->nodes[index] = (YjNode){value.payload, aux, value.kind};
    document->persistent_used += sizeof(YjNode);
    *out_index = index;
    return 1;
}

static int yj_store_value(YjParser *parser, YjValue value, uint32_t *out_index) {
    YjDocument *document = parser->document;
    if (value.kind == OL_COMPACT_ARRAY || value.kind == OL_COMPACT_OBJECT) {
        *out_index = (uint32_t)value.payload;
    } else if (!yj_add_node(document, value, 0, out_index)) {
        goto oom;
    }
    if (document->track_spans) {
        if (!yj_reserve((void **)&document->node_spans, &document->node_span_capacity,
                        *out_index + 1u, sizeof(*document->node_spans), document)) goto oom;
        document->node_spans[*out_index] = parser->latest_span;
        document->persistent_used += sizeof(*document->node_spans);
    }
    return 1;
oom:
    yj_set_error(parser, OL_COMPACT_OUT_OF_MEMORY, (int64_t)parser->position);
    return 0;
}

static void yj_skip_ws(YjParser *parser) {
    const uint8_t *source = parser->document->source;
    uint64_t length = parser->document->source_length;
    while (parser->position < length) {
        uint8_t c = source[parser->position];
        if (c != ' ' && c != '\t' && c != '\r' && c != '\n') break;
        parser->position++;
    }
}


static uint32_t yj_write_utf8(uint8_t *output, uint32_t at, uint32_t cp) {
    if (cp <= 0x7Fu) output[at++] = (uint8_t)cp;
    else if (cp <= 0x7FFu) {
        output[at++] = (uint8_t)(0xC0u | (cp >> 6));
        output[at++] = (uint8_t)(0x80u | (cp & 0x3Fu));
    } else if (cp <= 0xFFFFu) {
        output[at++] = (uint8_t)(0xE0u | (cp >> 12));
        output[at++] = (uint8_t)(0x80u | ((cp >> 6) & 0x3Fu));
        output[at++] = (uint8_t)(0x80u | (cp & 0x3Fu));
    } else {
        output[at++] = (uint8_t)(0xF0u | (cp >> 18));
        output[at++] = (uint8_t)(0x80u | ((cp >> 12) & 0x3Fu));
        output[at++] = (uint8_t)(0x80u | ((cp >> 6) & 0x3Fu));
        output[at++] = (uint8_t)(0x80u | (cp & 0x3Fu));
    }
    return at;
}

static int yj_parse_string_bytes(YjParser *parser, const uint8_t **out_data,
                                 uint32_t *out_length, int *out_owned) {
    YjDocument *document = parser->document;
    const uint8_t *source = document->source;
    uint64_t length = document->source_length;
    if (parser->position >= length || source[parser->position] != '"') {
        yj_set_error(parser, OL_COMPACT_PARSE_ERROR, (int64_t)parser->position);
        return 0;
    }
    uint64_t start = ++parser->position;
    uint64_t p = start;
    int escaped = 0;
    while (p < length) {
        uint8_t c = source[p];
        if (c == '"') break;
        if (c < 0x20u) {
            yj_set_error(parser, OL_COMPACT_PARSE_ERROR, (int64_t)p); return 0;
        }
        if (c == '\\') { escaped = 1; p++; if (p >= length) break; }
        p++;
    }
    if (p >= length || source[p] != '"') {
        yj_set_error(parser, OL_COMPACT_PARSE_ERROR, (int64_t)(p < length ? p : length));
        return 0;
    }
    uint64_t raw_length = p - start;
    if (raw_length > UINT32_MAX) {
        yj_set_error(parser, OL_COMPACT_DOCUMENT_TOO_LARGE, (int64_t)start); return 0;
    }
    parser->position = p + 1u;
    if (!escaped) {
        uint64_t bad = 0;
        if (!yj_validate_utf8(source + start, raw_length, &bad)) {
            yj_set_error(parser, OL_COMPACT_INVALID_UTF8, (int64_t)(start + bad)); return 0;
        }
        if ((parser->flags & OL_COMPACT_MATERIALIZE_SOURCE) != 0) {
            uint8_t *copy = (uint8_t *)yj_arena_alloc(&document->arena, raw_length + 1u);
            if (copy == NULL) {
                yj_set_error(parser, OL_COMPACT_OUT_OF_MEMORY, (int64_t)start); return 0;
            }
            if (raw_length != 0u) memcpy(copy, source + start, (size_t)raw_length);
            copy[raw_length] = 0;
            *out_data = copy;
            *out_owned = 1;
        } else {
            *out_data = source + start;
            *out_owned = 0;
        }
        *out_length = (uint32_t)raw_length;
        return 1;
    }
    uint8_t *decoded = (uint8_t *)yj_arena_alloc(&document->arena, raw_length + 1u);
    if (decoded == NULL) {
        yj_set_error(parser, OL_COMPACT_OUT_OF_MEMORY, (int64_t)start); return 0;
    }
    uint32_t written = 0;
    uint64_t at = start;
    while (at < p) {
        uint8_t c = source[at++];
        if (c != '\\') { decoded[written++] = c; continue; }
        if (at >= p) { yj_set_error(parser, OL_COMPACT_PARSE_ERROR, (int64_t)at); return 0; }
        uint8_t e = source[at++];
        switch (e) {
            case '"': decoded[written++] = '"'; break;
            case '\\': decoded[written++] = '\\'; break;
            case '/': decoded[written++] = '/'; break;
            case 'b': decoded[written++] = '\b'; break;
            case 'f': decoded[written++] = '\f'; break;
            case 'n': decoded[written++] = '\n'; break;
            case 'r': decoded[written++] = '\r'; break;
            case 't': decoded[written++] = '\t'; break;
            case 'u': {
                uint32_t cp;
                uint64_t escape_at = at;
                if (!yj_read_u16(source, p, &at, &cp)) {
                    yj_set_error(parser, OL_COMPACT_PARSE_ERROR, (int64_t)escape_at); return 0;
                }
                if (cp >= 0xD800u && cp <= 0xDBFFu) {
                    if (at + 2u > p || source[at] != '\\' || source[at + 1u] != 'u') {
                        yj_set_error(parser, OL_COMPACT_PARSE_ERROR, (int64_t)at); return 0;
                    }
                    at += 2u;
                    uint32_t low;
                    if (!yj_read_u16(source, p, &at, &low) || low < 0xDC00u || low > 0xDFFFu) {
                        yj_set_error(parser, OL_COMPACT_PARSE_ERROR, (int64_t)(at >= 4u ? at - 4u : at)); return 0;
                    }
                    cp = 0x10000u + ((cp - 0xD800u) << 10) + (low - 0xDC00u);
                } else if (cp >= 0xDC00u && cp <= 0xDFFFu) {
                    yj_set_error(parser, OL_COMPACT_PARSE_ERROR, (int64_t)escape_at); return 0;
                }
                written = yj_write_utf8(decoded, written, cp);
                break;
            }
            default:
                yj_set_error(parser, OL_COMPACT_PARSE_ERROR, (int64_t)(at - 1u)); return 0;
        }
    }
    uint64_t bad = 0;
    if (!yj_validate_utf8(decoded, written, &bad)) {
        yj_set_error(parser, OL_COMPACT_INVALID_UTF8, (int64_t)start); return 0;
    }
    decoded[written] = 0;
    *out_data = decoded;
    *out_length = written;
    *out_owned = 1;
    return 1;
}

static uint64_t yj_wymix(uint64_t a, uint64_t b) {
#if defined(__SIZEOF_INT128__)
    __uint128_t product = (__uint128_t)a * (__uint128_t)b;
    return (uint64_t)product ^ (uint64_t)(product >> 64);
#else
    uint64_t ah = a >> 32, al = (uint32_t)a;
    uint64_t bh = b >> 32, bl = (uint32_t)b;
    uint64_t high = ah * bh, mid0 = ah * bl, mid1 = al * bh, low = al * bl;
    uint64_t first = low + (mid0 << 32);
    uint64_t carry = first < low;
    uint64_t second = first + (mid1 << 32);
    carry += second < first;
    return second ^ (high + (mid0 >> 32) + (mid1 >> 32) + carry);
#endif
}

static uint64_t yj_read64(const uint8_t *p) {
    uint64_t value;
    memcpy(&value, p, sizeof(value));
    return value;
}

static uint64_t yj_hash(const uint8_t *data, uint32_t length, uint64_t secret) {
    const uint64_t s0 = UINT64_C(0xa0761d6478bd642f);
    const uint64_t s1 = UINT64_C(0xe7037ed1a0b428db);
    uint64_t seed = yj_wymix(s0 ^ secret, s1) ^ length;
    uint32_t at = 0;
    while (length - at >= 16u) {
        seed = yj_wymix(yj_read64(data + at) ^ s1, yj_read64(data + at + 8u) ^ seed);
        at += 16u;
    }
    uint64_t a = 0, b = 0;
    uint32_t remaining = length - at;
    if (remaining >= 8u) {
        a = yj_read64(data + at);
        memcpy(&b, data + at + remaining - 8u, 8u);
    } else if (remaining != 0) {
        for (uint32_t i = 0; i < remaining; i++) a = (a << 8) | data[at + i];
        b = remaining;
    }
    return yj_wymix(a ^ s0 ^ secret ^ length, b ^ seed ^ s1);
}

static uint64_t yj_random_seed(void) {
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
    return yj_wymix((uint64_t)(uintptr_t)&stream,
                    UINT64_C(0xd6e8feb86659fd93));
}

static int yj_key_bytes(YjDocument *document, uint64_t key,
                        const uint8_t **out_data, uint32_t *out_length) {
    if ((key & OL_KEY_OWNED) != 0) {
        uint64_t index = key & ~OL_KEY_OWNED;
        if (index >= document->string_count) return 0;
        *out_data = document->strings[index].data;
        *out_length = document->strings[index].length;
        return 1;
    }
    uint64_t offset = (key >> 32) & OL_KEY_OFFSET_MASK;
    uint64_t length = key & OL_KEY_LENGTH_MASK;
    if (offset > document->source_length || length > document->source_length - offset) return 0;
    *out_data = document->source + offset;
    *out_length = (uint32_t)length;
    return 1;
}

static int yj_make_key(YjParser *parser, const uint8_t *data, uint32_t length,
                       int owned, uint64_t *out_key) {
    YjDocument *document = parser->document;
    if (!owned) {
        uint64_t offset = (uint64_t)(data - document->source);
        if (offset <= OL_KEY_OFFSET_MASK) {
            *out_key = (offset << 32) | length;
            return 1;
        }
    }
    uint32_t index;
    if (!yj_add_string_ref(document, data, length, &index)) {
        yj_set_error(parser, OL_COMPACT_OUT_OF_MEMORY, (int64_t)parser->position); return 0;
    }
    *out_key = OL_KEY_OWNED | index;
    return 1;
}

/* On the first gap, materialize only the indices accumulated so far. */
static int yj_append_array_index(YjParser *parser, YjTempArray *array, uint32_t node) {
    if (array->size >= array->capacity) {
        uint32_t next = array->capacity == 0 ? 16u : array->capacity;
        while (next <= array->size) next *= 2u;
        uint64_t old_bytes = (uint64_t)array->capacity * sizeof(uint32_t);
        uint64_t new_bytes = (uint64_t)next * sizeof(uint32_t);
        uint32_t *indices = (uint32_t *)yj_scratch_realloc(parser->document, array->items, old_bytes, new_bytes);
        if (indices == NULL) {
            yj_set_error(parser, OL_COMPACT_OUT_OF_MEMORY, (int64_t)parser->position);
            return 0;
        }
        if (array->capacity == 0) {
            for (uint32_t i = 0; i < array->size; i++) indices[i] = array->first + i;
        }
        array->items = indices;
        array->capacity = next;
    }
    array->items[array->size] = node;
    return 1;
}

static int yj_temp_array_push(YjParser *parser, YjTempArray *array, uint32_t node) {
    if (array->size == OL_ARRAY_MAX_ENTRIES) {
        yj_set_error(parser, OL_COMPACT_DOCUMENT_TOO_LARGE, (int64_t)parser->position);
        return 0;
    }
    if (array->items != NULL || node != (uint64_t)array->first + array->size) {
        if (array->size == 0) array->first = node;
        else if (!yj_append_array_index(parser, array, node)) return 0;
    }
    array->size++;
    return 1;
}

static int yj_finish_array(YjParser *parser, YjTempArray *array, uint64_t *payload) {
    YjDocument *document = parser->document;
    if (UINT32_MAX - document->array_count < array->size) goto oom;
    uint32_t start = document->array_index_count;
    uint32_t first = array->first;
    if (array->items != NULL) {
        first = start;
        if (document->array_entries == NULL) {
            document->array_entries = array->items;
            document->array_capacity = array->capacity;
            yj_promote_scratch(document, (uint64_t)array->capacity * sizeof(uint32_t));
            array->items = NULL;
        } else {
            if (!yj_reserve((void **)&document->array_entries, &document->array_capacity,
                            start + array->size, sizeof(uint32_t), document)) goto oom;
            memcpy(document->array_entries + start, array->items, (size_t)array->size * sizeof(uint32_t));
        }
        document->array_index_count += array->size;
        document->persistent_used += (uint64_t)array->size * sizeof(uint32_t);
    }
    /* The upper word keeps the former logical index for the traversal checksum. */
    *payload = ((uint64_t)document->array_count << 32) | first;
    document->array_count += array->size;
    return 1;
oom:
    yj_set_error(parser, OL_COMPACT_OUT_OF_MEMORY, (int64_t)parser->position);
    return 0;
}

/* The indexed tag is internal; both storage forms are public arrays. */
static uint8_t yj_public_kind(uint32_t kind) {
    return kind == OL_ARRAY_INDEXED ? OL_COMPACT_ARRAY : (uint8_t)kind;
}

/* Callers have checked the index against the array length. */
static uint32_t yj_array_child(const YjDocument *document, const YjNode *array, uint32_t index) {
    uint32_t position = (uint32_t)array->payload + index;
    return array->kind == OL_ARRAY_INDEXED ? document->array_entries[position] : position;
}

static void yj_temp_object_free(YjDocument *document, YjTempObject *object, uint64_t bytes) {
    free(object->keys);
    free(object->kinds);
    free(object->values);
    free(object->spans);
    yj_scratch_change(document, -(int64_t)bytes);
}

static int yj_temp_object_reserve(YjParser *parser, YjTempObject *object, uint32_t required) {
    if (required <= object->capacity) return 1;
    uint32_t next = object->capacity == 0 ? 16u : object->capacity * 2u;
    while (next < required) {
        if (next > UINT32_MAX / 2u) { next = required; break; }
        next *= 2u;
    }
    YjDocument *document = parser->document;
    uint64_t scratch_before = document->scratch_current;
    uint64_t old_keys = (uint64_t)object->capacity * sizeof(uint64_t);
    uint64_t new_keys = (uint64_t)next * sizeof(uint64_t);
    void *keys = yj_scratch_realloc(document, object->keys, old_keys, new_keys);
    if (keys == NULL) goto oom;
    object->keys = (uint64_t *)keys;
    void *kinds = yj_scratch_realloc(document, object->kinds, object->capacity, next);
    if (kinds == NULL) goto oom;
    object->kinds = (uint8_t *)kinds;
    void *values = yj_scratch_realloc(document, object->values, old_keys, new_keys);
    if (values == NULL) goto oom;
    object->values = (uint64_t *)values;
    if (document->track_spans) {
        void *spans = yj_scratch_realloc(document, object->spans, old_keys, new_keys);
        if (spans == NULL) goto oom;
        object->spans = (uint64_t *)spans;
    }
    object->capacity = next;
    return 1;
oom:
    /* Some reallocations may have succeeded. Release their actual scratch
       footprint, without subtracting scratch still owned by outer objects. */
    yj_temp_object_free(document, object,
        (uint64_t)object->capacity * yj_object_field_width(document) +
        (document->scratch_current - scratch_before));
    *object = (YjTempObject){0};
    yj_set_error(parser, OL_COMPACT_OUT_OF_MEMORY, (int64_t)parser->position);
    return 0;
}

static int yj_key_equal(YjDocument *document, uint64_t left, uint64_t right) {
    const uint8_t *a, *b;
    uint32_t al, bl;
    if (!yj_key_bytes(document, left, &a, &al) || !yj_key_bytes(document, right, &b, &bl)) return 0;
    return al == bl && (al == 0 || memcmp(a, b, al) == 0);
}

static int yj_duplicate_grow(YjParser *parser, YjDuplicateTable *table,
                             YjTempObject *object, uint32_t capacity) {
    uint64_t bytes = (uint64_t)capacity * sizeof(uint64_t);
    uint64_t *slots = (uint64_t *)yj_scratch_realloc(parser->document, NULL, 0, bytes);
    if (slots == NULL) { yj_set_error(parser, OL_COMPACT_OUT_OF_MEMORY, (int64_t)parser->position); return 0; }
    for (uint32_t i = 0; i < capacity; i++) slots[i] = OL_EMPTY_SLOT;
    uint64_t *old = table->slots;
    uint32_t old_capacity = table->capacity;
    table->slots = slots;
    table->capacity = capacity;
    table->size = 0;
    if ((parser->flags & OL_COMPACT_DUPLICATE_STATS) != 0) {
        parser->document->duplicate_grow_count++;
        if (capacity > parser->document->duplicate_largest_capacity)
            parser->document->duplicate_largest_capacity = capacity;
    }
    for (uint32_t position = 0; position < object->size; position++) {
        const uint8_t *data;
        uint32_t length;
        if (!yj_key_bytes(parser->document, object->keys[position], &data, &length)) return 0;
        uint32_t fingerprint = (uint32_t)yj_hash(data, length,
                                                 parser->document->hash_seed);
        uint32_t mask = capacity - 1u;
        uint32_t index = fingerprint & mask;
        uint32_t probes = 1;
        while (table->slots[index] != OL_EMPTY_SLOT) {
            index = (index + 1u) & mask;
            probes++;
        }
        table->slots[index] = ((uint64_t)fingerprint << 32) | position;
        table->size++;
        if ((parser->flags & OL_COMPACT_DUPLICATE_STATS) != 0) {
            parser->document->duplicate_rehash_entries++;
            parser->document->duplicate_probes += probes;
        }
    }
    if (bytes > parser->document->duplicate_scratch_peak)
        parser->document->duplicate_scratch_peak = bytes;
    if (old != NULL) yj_scratch_free(parser->document, old, (uint64_t)old_capacity * sizeof(uint64_t));
    return 1;
}

static int yj_duplicate_should_grow(YjParser *parser, YjDuplicateTable *table) {
    uint64_t next = (uint64_t)table->size + 1u;
    uint64_t capacity = table->capacity;
    if ((parser->flags & OL_COMPACT_DUPLICATE_LOAD_50) != 0)
        return next * 2u >= capacity;
    if ((parser->flags & OL_COMPACT_DUPLICATE_LOAD_625) != 0)
        return next * 8u >= capacity * 5u;
    if ((parser->flags & OL_COMPACT_DUPLICATE_LOAD_875) != 0)
        return next * 8u >= capacity * 7u;
    /* Native malloc does not pay the GC-region penalty of the portable table.
       Growing at 50% keeps the final Flat64 capacity unchanged while sharply
       reducing the long linear-probe tail. */
    return next * 2u >= capacity;
}

static uint32_t yj_duplicate_initial_capacity(YjParser *parser) {
    if ((parser->flags & OL_COMPACT_DUPLICATE_PRESIZE) == 0 ||
        parser->document->source_length < UINT64_C(1) * 1024u * 1024u) return 16u;
    uint64_t estimated = parser->document->source_length / 12u;
    if (estimated < 16u) return 16u;
    uint64_t required = estimated * 4u / 3u + 1u;
    uint32_t capacity = 16u;
    while (capacity < required && capacity <= UINT32_MAX / 2u) capacity *= 2u;
    if (capacity < required) return 16u;
    parser->document->duplicate_presized = 1u;
    return capacity;
}

static void yj_duplicate_record_probe(YjDocument *document, uint32_t probes) {
    document->duplicate_probes += probes;
    if (probes > document->duplicate_max_probe) document->duplicate_max_probe = probes;
    uint32_t bucket = probes >= 32u ? 31u : probes - 1u;
    document->duplicate_probe_histogram[bucket]++;
}

static int yj_duplicate_find(YjParser *parser, YjDuplicateTable *table,
                             YjTempObject *object, uint64_t key,
                             uint32_t *out_position, int *out_found) {
    const uint8_t *data;
    uint32_t length;
    if (!yj_key_bytes(parser->document, key, &data, &length)) return 0;
    if (object->size <= OL_LINEAR_DUPLICATE_LIMIT && table->capacity == 0) {
        int collect_stats = (parser->flags & OL_COMPACT_DUPLICATE_STATS) != 0;
        if (collect_stats) parser->document->duplicate_lookups++;
        uint32_t probes = 0;
        for (uint32_t i = 0; i < object->size; i++) {
            probes++;
            if (yj_key_equal(parser->document, object->keys[i], key)) {
                if (collect_stats) {
                    parser->document->duplicate_exact_equalities++;
                    yj_duplicate_record_probe(parser->document, probes);
                }
                *out_position = i; *out_found = 1; return 1;
            }
        }
        if (collect_stats) {
            if (probes != 0) yj_duplicate_record_probe(parser->document, probes);
            parser->document->duplicate_inserts++;
        }
        *out_found = 0; return 1;
    }
    if (table->capacity == 0 &&
        !yj_duplicate_grow(parser, table, object, yj_duplicate_initial_capacity(parser))) return 0;
    if (yj_duplicate_should_grow(parser, table)) {
        if (table->capacity > UINT32_MAX / 2u ||
            !yj_duplicate_grow(parser, table, object, table->capacity * 2u)) return 0;
    }
    uint32_t fingerprint = (uint32_t)yj_hash(data, length,
                                             parser->document->hash_seed);
    uint32_t mask = table->capacity - 1u;
    uint32_t index = fingerprint & mask;
    uint32_t probes = 0;
    int collect_stats = (parser->flags & OL_COMPACT_DUPLICATE_STATS) != 0;
    if (collect_stats) parser->document->duplicate_lookups++;
    while (1) {
        probes++;
        uint64_t slot = table->slots[index];
        if (slot == OL_EMPTY_SLOT) {
            table->slots[index] = ((uint64_t)fingerprint << 32) | object->size;
            table->size++;
            if (collect_stats) {
                parser->document->duplicate_inserts++;
                yj_duplicate_record_probe(parser->document, probes);
            }
            *out_found = 0;
            return 1;
        }
        uint32_t position = (uint32_t)slot;
        if ((uint32_t)(slot >> 32) == fingerprint && position < object->size &&
            yj_key_equal(parser->document, object->keys[position], key)) {
            if (collect_stats) {
                parser->document->duplicate_exact_equalities++;
                yj_duplicate_record_probe(parser->document, probes);
            }
            *out_position = position; *out_found = 1; return 1;
        }
        index = (index + 1u) & mask;
    }
}

static int yj_parse_value(YjParser *parser, int64_t depth, YjValue *out);

static int yj_parse_literal(YjParser *parser, const char *literal, uint8_t kind,
                            uint64_t payload, YjValue *out) {
    uint64_t size = strlen(literal);
    if (parser->position + size > parser->document->source_length ||
        memcmp(parser->document->source + parser->position, literal, size) != 0) {
        yj_set_error(parser, OL_COMPACT_PARSE_ERROR, (int64_t)parser->position); return 0;
    }
    parser->position += size;
    out->kind = kind;
    out->payload = payload;
    return 1;
}

/* Fold the bounded integer prefix during scanning; consume a longer token
   without further arithmetic so its complete lexeme can still be retained. */
static uint64_t yj_scan_integer_tail(const YjParser *parser, uint64_t first, uint64_t *magnitude) {
    const uint8_t *source = parser->document->source;
    uint64_t length = parser->document->source_length;
    uint64_t p = first + 1u;
    if ((parser->flags & OL_COMPACT_PRESERVE_NUMBERS) == 0) {
        /* Any prefix of at most nineteen digits fits in uint64_t. */
        uint64_t end = length - first < 19u ? length : first + 19u;
        while (p < end) {
            uint32_t digit = (uint32_t)(source[p] - '0');
            if (digit > 9u) return p;
            *magnitude = *magnitude * 10u + digit;
            p++;
        }
    }
    while (p < length && source[p] >= '0' && source[p] <= '9') p++;
    return p;
}

/* The dispatcher has already read a digit or '-'. */
static int yj_parse_number(YjParser *parser, uint8_t leading, YjValue *out) {
    const uint8_t *source = parser->document->source;
    uint64_t length = parser->document->source_length;
    uint64_t start = parser->position;
    uint64_t digits = start;
    int negative = leading == '-';
    if (negative) {
        if (++digits == length) goto invalid;
        leading = source[digits];
        if (leading < '0' || leading > '9') goto invalid;
    }
    uint64_t p = digits + 1u;
    uint64_t magnitude = leading - '0';
    int fold = (parser->flags & OL_COMPACT_PRESERVE_NUMBERS) == 0;
    int fractional = 0, exponent = 0;
    if (leading == '0') {
        if (p < length && source[p] >= '0' && source[p] <= '9') goto invalid_at_p;
    } else {
        p = yj_scan_integer_tail(parser, digits, &magnitude);
    }
    uint8_t marker = p < length ? source[p] : 0;
    if (marker == '.') {
        fractional = 1; p++;
        if (p >= length || source[p] < '0' || source[p] > '9') goto invalid_at_p;
        do { p++; } while (p < length && source[p] >= '0' && source[p] <= '9');
        marker = p < length ? source[p] : 0;
    }
    if (marker == 'e' || marker == 'E') {
        exponent = 1; p++;
        if (p < length && (source[p] == '+' || source[p] == '-')) p++;
        if (p >= length || source[p] < '0' || source[p] > '9') goto invalid_at_p;
        do { p++; } while (p < length && source[p] >= '0' && source[p] <= '9');
    }
    if (p - start > UINT32_MAX) {
        yj_set_error(parser, OL_COMPACT_DOCUMENT_TOO_LARGE, (int64_t)start); return 0;
    }
    parser->position = p;
    if (fold && !fractional && !exponent && p - digits <= 19u) {
        uint64_t limit = negative ? (UINT64_C(1) << 63) : INT64_MAX;
        /* Preserve the sign of JSON negative zero for floating-point reads. */
        if (magnitude <= limit && !(negative && magnitude == 0)) {
            /* int64_t has a two's-complement representation; no signed overflow for INT64_MIN. */
            out->kind = OL_COMPACT_INT;
            out->payload = negative ? UINT64_C(0) - magnitude : magnitude;
            return 1;
        }
    }
    const uint8_t *number_data = source + start;
    if ((parser->flags & OL_COMPACT_MATERIALIZE_SOURCE) != 0) {
        uint64_t number_length = p - start;
        uint8_t *copy = (uint8_t *)yj_arena_alloc(&parser->document->arena, number_length + 1u);
        if (copy == NULL) {
            yj_set_error(parser, OL_COMPACT_OUT_OF_MEMORY, (int64_t)start); return 0;
        }
        memcpy(copy, number_data, (size_t)number_length);
        copy[number_length] = 0;
        number_data = copy;
    }
    uint32_t index;
    if (!yj_add_string_ref(parser->document, number_data, (uint32_t)(p - start), &index)) {
        yj_set_error(parser, OL_COMPACT_OUT_OF_MEMORY, (int64_t)start); return 0;
    }
    out->kind = OL_COMPACT_NUMBER;
    out->payload = index;
    return 1;
invalid_at_p:
    yj_set_error(parser, OL_COMPACT_PARSE_ERROR, (int64_t)p); return 0;
invalid:
    yj_set_error(parser, OL_COMPACT_PARSE_ERROR, (int64_t)start); return 0;
}

static int yj_parse_array(YjParser *parser, int64_t depth, YjValue *out) {
    if (depth >= parser->max_depth) {
        yj_set_error(parser, OL_COMPACT_MAX_DEPTH, (int64_t)parser->position); return 0;
    }
    parser->position++;
    yj_skip_ws(parser);
    YjTempArray local = {.first = parser->document->node_count};
    if (parser->position < parser->document->source_length &&
        parser->document->source[parser->position] == ']') {
        parser->position++;
    } else {
        while (1) {
            YjValue child;
            uint32_t node;
            if (!yj_parse_value(parser, depth + 1, &child) ||
                !yj_store_value(parser, child, &node) ||
                !yj_temp_array_push(parser, &local, node)) goto fail;
            yj_skip_ws(parser);
            if (parser->position >= parser->document->source_length) {
                yj_set_error(parser, OL_COMPACT_PARSE_ERROR, (int64_t)parser->position); goto fail;
            }
            uint8_t c = parser->document->source[parser->position++];
            if (c == ']') break;
            if (c != ',') { yj_set_error(parser, OL_COMPACT_PARSE_ERROR, (int64_t)(parser->position - 1u)); goto fail; }
            yj_skip_ws(parser);
        }
    }
    uint8_t kind = local.items == NULL ? OL_COMPACT_ARRAY : OL_ARRAY_INDEXED;
    uint64_t payload;
    if (!yj_finish_array(parser, &local, &payload)) goto fail;
    if (local.items != NULL) yj_scratch_free(parser->document, local.items,
        (uint64_t)local.capacity * sizeof(uint32_t));
    YjValue record = {kind, payload};
    uint32_t node;
    if (!yj_add_node(parser->document, record, local.size, &node)) {
        yj_set_error(parser, OL_COMPACT_OUT_OF_MEMORY, (int64_t)parser->position); return 0;
    }
    out->kind = OL_COMPACT_ARRAY;
    out->payload = node;
    return 1;
fail:
    if (local.items != NULL) yj_scratch_free(parser->document, local.items,
        (uint64_t)local.capacity * sizeof(uint32_t));
    return 0;
}

static int yj_parse_object(YjParser *parser, int64_t depth, YjValue *out) {
    if (depth >= parser->max_depth) {
        yj_set_error(parser, OL_COMPACT_MAX_DEPTH, (int64_t)parser->position); return 0;
    }
    parser->position++;
    yj_skip_ws(parser);
    YjTempObject local = {0};
    YjDuplicateTable duplicates = {0};
    if (parser->position < parser->document->source_length &&
        parser->document->source[parser->position] == '}') {
        parser->position++;
    } else {
        while (1) {
            const uint8_t *key_data;
            uint32_t key_length;
            int owned;
            uint64_t key;
            if (!yj_parse_string_bytes(parser, &key_data, &key_length, &owned) ||
                !yj_make_key(parser, key_data, key_length, owned, &key)) goto fail;
            yj_skip_ws(parser);
            if (parser->position >= parser->document->source_length ||
                parser->document->source[parser->position] != ':') {
                yj_set_error(parser, OL_COMPACT_PARSE_ERROR, (int64_t)parser->position); goto fail;
            }
            parser->position++;
            yj_skip_ws(parser);
            YjValue value;
            if (!yj_parse_value(parser, depth + 1, &value)) goto fail;
            uint32_t field = 0;
            int found = 0;
            if (!yj_duplicate_find(parser, &duplicates, &local, key, &field, &found)) goto fail;
            if (found) {
                if ((parser->flags & OL_COMPACT_REJECT_DUPLICATES) != 0) {
                    yj_set_error(parser, OL_COMPACT_DUPLICATE_KEY, (int64_t)parser->position); goto fail;
                }
            } else {
                if (!yj_temp_object_reserve(parser, &local, local.size + 1u)) goto fail;
                field = local.size++;
                local.keys[field] = key;
            }
            local.kinds[field] = value.kind;
            local.values[field] = value.payload;
            if (local.spans != NULL) local.spans[field] = parser->latest_span;
            yj_skip_ws(parser);
            if (parser->position >= parser->document->source_length) {
                yj_set_error(parser, OL_COMPACT_PARSE_ERROR, (int64_t)parser->position); goto fail;
            }
            uint8_t c = parser->document->source[parser->position++];
            if (c == '}') break;
            if (c != ',') { yj_set_error(parser, OL_COMPACT_PARSE_ERROR, (int64_t)(parser->position - 1u)); goto fail; }
            yj_skip_ws(parser);
        }
    }
    if (duplicates.slots != NULL) yj_scratch_free(parser->document, duplicates.slots,
        (uint64_t)duplicates.capacity * sizeof(uint64_t));
    if ((parser->flags & OL_COMPACT_DUPLICATE_STATS) != 0 &&
        duplicates.capacity > parser->document->duplicate_final_capacity) {
        parser->document->duplicate_final_capacity = duplicates.capacity;
        parser->document->duplicate_final_size = duplicates.size;
    }
    duplicates.slots = NULL;
    uint32_t start = parser->document->object_count;
    uint64_t width = yj_object_field_width(parser->document);
    if (parser->document->object_count == 0u && parser->document->object_capacity == 0u &&
        parser->document->object_keys == NULL && local.keys != NULL) {
        /* Transfer ownership (and committed bytes) of all the local columns. */
        parser->document->object_keys = local.keys;
        parser->document->object_kinds = local.kinds;
        parser->document->object_values = local.values;
        parser->document->object_spans = local.spans;
        parser->document->object_count = local.size;
        parser->document->object_capacity = local.capacity;
        yj_promote_scratch(parser->document, (uint64_t)local.capacity * width);
    } else {
        if (UINT32_MAX - parser->document->object_count < local.size ||
            !yj_reserve_object(parser->document, parser->document->object_count + local.size)) {
            yj_set_error(parser, OL_COMPACT_OUT_OF_MEMORY, (int64_t)parser->position); goto fail;
        }
        if (local.size != 0) {
            memcpy(parser->document->object_keys + start, local.keys, (size_t)local.size * sizeof(uint64_t));
            memcpy(parser->document->object_kinds + start, local.kinds, local.size);
            memcpy(parser->document->object_values + start, local.values, (size_t)local.size * sizeof(uint64_t));
            if (local.spans != NULL)
                memcpy(parser->document->object_spans + start, local.spans, (size_t)local.size * sizeof(uint64_t));
        }
        parser->document->object_count += local.size;
        if (local.keys != NULL)
            yj_temp_object_free(parser->document, &local, (uint64_t)local.capacity * width);
    }
    parser->document->persistent_used += (uint64_t)local.size * width;
    YjValue record = {OL_COMPACT_OBJECT, start};
    uint32_t node;
    if (!yj_add_node(parser->document, record, local.size, &node)) {
        yj_set_error(parser, OL_COMPACT_OUT_OF_MEMORY, (int64_t)parser->position); return 0;
    }
    out->kind = OL_COMPACT_OBJECT;
    out->payload = node;
    return 1;
fail:
    if (duplicates.slots != NULL) yj_scratch_free(parser->document, duplicates.slots,
        (uint64_t)duplicates.capacity * sizeof(uint64_t));
    if (local.keys != NULL) yj_temp_object_free(parser->document, &local,
        (uint64_t)local.capacity * yj_object_field_width(parser->document));
    return 0;
}

static int yj_parse_value_at(YjParser *parser, int64_t depth, YjValue *out) {
    if (parser->position >= parser->document->source_length) {
        yj_set_error(parser, OL_COMPACT_PARSE_ERROR, (int64_t)parser->position); return 0;
    }
    uint8_t c = parser->document->source[parser->position];
    if ((c >= '0' && c <= '9') || c == '-') return yj_parse_number(parser, c, out);
    if (c == 'n') return yj_parse_literal(parser, "null", OL_COMPACT_NULL, 0, out);
    if (c == 't') return yj_parse_literal(parser, "true", OL_COMPACT_BOOL, 1, out);
    if (c == 'f') return yj_parse_literal(parser, "false", OL_COMPACT_BOOL, 0, out);
    if (c == '"') {
        const uint8_t *data;
        uint32_t length, index;
        int owned;
        if (!yj_parse_string_bytes(parser, &data, &length, &owned) ||
            !yj_add_string_ref(parser->document, data, length, &index)) {
            if (parser->error_code == OL_COMPACT_OK)
                yj_set_error(parser, OL_COMPACT_OUT_OF_MEMORY, (int64_t)parser->position);
            return 0;
        }
        out->kind = OL_COMPACT_STRING;
        out->payload = index;
        return 1;
    }
    if (c == '[') return yj_parse_array(parser, depth, out);
    if (c == '{') return yj_parse_object(parser, depth, out);
    yj_set_error(parser, OL_COMPACT_PARSE_ERROR, (int64_t)parser->position);
    return 0;
}

/* Callers skip whitespace while locating a value. Capture the token itself,
   including whitespace inside a container, but not its surrounding gap. */
static int yj_parse_value(YjParser *parser, int64_t depth, YjValue *out) {
    if (!parser->document->track_spans) return yj_parse_value_at(parser, depth, out);
    uint64_t start = parser->position;
    if (!yj_parse_value_at(parser, depth, out)) return 0;
    /* Opt-in parsing admits at most UINT32_MAX source bytes. */
    parser->latest_span = (start << 32) | (parser->position - start);
    return 1;
}

static YjDocument *yj_from_handle(uint64_t handle) {
    return (YjDocument *)(uintptr_t)handle;
}

static int yj_node(YjDocument *document, uint32_t node, YjNode **out) {
    if (document == NULL) return OL_COMPACT_CLOSED;
    if (node >= document->node_count) return OL_COMPACT_BOUNDS_ERROR;
    *out = &document->nodes[node];
    return OL_COMPACT_OK;
}

int32_t ol_compact_parse(const uint8_t *input, int64_t length,
                        uint32_t flags, int64_t max_depth,
                        uint64_t *out_handle, uint32_t *out_root,
                        uint32_t *out_error_code, int64_t *out_error_offset) {
    if (out_handle == NULL || out_root == NULL || out_error_code == NULL || out_error_offset == NULL)
        return OL_COMPACT_PARSE_ERROR;
    *out_handle = 0; *out_root = 0; *out_error_code = OL_COMPACT_OK; *out_error_offset = -1;
    if (input == NULL || length < 0 || max_depth <= 0) {
        *out_error_code = OL_COMPACT_PARSE_ERROR; *out_error_offset = 0; return OL_COMPACT_PARSE_ERROR;
    }
    if ((flags & OL_COMPACT_SPAN_TAPE) != 0 && (uint64_t)length > UINT32_MAX) {
        *out_error_code = OL_COMPACT_DOCUMENT_TOO_LARGE;
        *out_error_offset = UINT32_MAX;
        return OL_COMPACT_DOCUMENT_TOO_LARGE;
    }
    YjDocument *document = (YjDocument *)calloc(1, sizeof(YjDocument));
    if (document == NULL) { *out_error_code = OL_COMPACT_OUT_OF_MEMORY; return OL_COMPACT_OUT_OF_MEMORY; }
    atomic_flag_clear(&document->lookup_lock);
    document->hash_seed = yj_random_seed();
    document->track_spans = (flags & OL_COMPACT_SPAN_TAPE) != 0;
    document->arena.block_size = (uint64_t)length <= UINT64_C(1) * 1024u * 1024u
        ? OL_SMALL_ARENA_BLOCK
        : ((uint64_t)length <= UINT64_C(16) * 1024u * 1024u
            ? OL_MEDIUM_ARENA_BLOCK : OL_DEFAULT_ARENA_BLOCK);
    document->source_length = (uint64_t)length;
    if ((flags & OL_COMPACT_MATERIALIZE_SOURCE) != 0) {
        document->source = (uint8_t *)(uintptr_t)input;
        document->source_owned = 0u;
    } else if (length != 0) {
        document->source = (uint8_t *)malloc((size_t)length);
        if (document->source == NULL) {
            yj_document_free(document); *out_error_code = OL_COMPACT_OUT_OF_MEMORY; return OL_COMPACT_OUT_OF_MEMORY;
        }
        memcpy(document->source, input, (size_t)length);
        document->source_owned = 1u;
    }
    document->persistent_used = document->source_owned ? (uint64_t)length : 0u;
    document->persistent_committed = document->source_owned ? (uint64_t)length : 0u;
    YjParser parser = {document, 0, flags, max_depth, OL_COMPACT_OK, -1, 0};
    YjValue root_value;
    uint32_t root;
    yj_skip_ws(&parser);
    if (!yj_parse_value(&parser, 0, &root_value)) goto error;
    yj_skip_ws(&parser);
    if (parser.position != document->source_length) {
        yj_set_error(&parser, OL_COMPACT_PARSE_ERROR, (int64_t)parser.position); goto error;
    }
    if (!yj_store_value(&parser, root_value, &root)) goto error;
    document->root = root;
    if ((flags & OL_COMPACT_MATERIALIZE_SOURCE) != 0) document->source = NULL;
    *out_handle = (uint64_t)(uintptr_t)document;
    *out_root = root;
    return OL_COMPACT_OK;
error:
    *out_error_code = parser.error_code == OL_COMPACT_OK ? OL_COMPACT_PARSE_ERROR : parser.error_code;
    *out_error_offset = parser.error_offset;
    yj_document_free(document);
    return (int32_t)*out_error_code;
}

int32_t ol_compact_parse_with_limits(const uint8_t *input, int64_t length,
                                  uint32_t flags, int64_t max_depth,
                                  int64_t max_bytes, int64_t max_string_bytes,
                                  int64_t max_value_bytes,
                                  uint64_t *out_handle, uint32_t *out_root,
                                  uint32_t *out_error_code,
                                  int64_t *out_error_offset) {
    int32_t status = ol_json_validate_limits(input, length, max_depth, max_bytes,
        max_string_bytes, max_value_bytes, out_error_code, out_error_offset);
    if (status != OL_COMPACT_OK) {
        if (out_handle != NULL) *out_handle = 0;
        if (out_root != NULL) *out_root = 0;
        return status;
    }
    return ol_compact_parse(input, length, flags, max_depth, out_handle, out_root,
                           out_error_code, out_error_offset);
}

void ol_compact_free(uint64_t handle) { yj_document_free(yj_from_handle(handle)); }

int32_t ol_compact_kind(uint64_t handle, uint32_t node, uint32_t *out_kind) {
    YjNode *value; int result = yj_node(yj_from_handle(handle), node, &value);
    if (result == OL_COMPACT_OK && out_kind != NULL) *out_kind = yj_public_kind(value->kind);
    return result;
}

int32_t ol_compact_size(uint64_t handle, uint32_t node, uint64_t *out_size) {
    YjNode *value; int result = yj_node(yj_from_handle(handle), node, &value);
    if (result != OL_COMPACT_OK) return result;
    if (out_size == NULL) return OL_COMPACT_PARSE_ERROR;
    uint8_t kind = yj_public_kind(value->kind);
    *out_size = (kind == OL_COMPACT_ARRAY || kind == OL_COMPACT_OBJECT) ? value->aux : 0;
    return OL_COMPACT_OK;
}

int32_t ol_compact_get_int(uint64_t handle, uint32_t node, int64_t *out_value) {
    YjNode *value; int result = yj_node(yj_from_handle(handle), node, &value);
    if (result != OL_COMPACT_OK) return result;
    if (value->kind != OL_COMPACT_INT || out_value == NULL) return OL_COMPACT_TYPE_ERROR;
    memcpy(out_value, &value->payload, sizeof(*out_value));
    return OL_COMPACT_OK;
}

int32_t ol_compact_get_bool(uint64_t handle, uint32_t node, uint32_t *out_value) {
    YjNode *value; int result = yj_node(yj_from_handle(handle), node, &value);
    if (result != OL_COMPACT_OK) return result;
    if (value->kind != OL_COMPACT_BOOL || out_value == NULL) return OL_COMPACT_TYPE_ERROR;
    *out_value = value->payload != 0;
    return OL_COMPACT_OK;
}

static int yj_text(YjDocument *document, YjNode *node, const uint8_t **data, uint32_t *length) {
    if (node->kind != OL_COMPACT_STRING && node->kind != OL_COMPACT_NUMBER) return OL_COMPACT_TYPE_ERROR;
    if (node->payload >= document->string_count) return OL_COMPACT_BOUNDS_ERROR;
    *data = document->strings[node->payload].data;
    *length = document->strings[node->payload].length;
    return OL_COMPACT_OK;
}

int32_t ol_compact_get_text_size(uint64_t handle, uint32_t node, uint64_t *out_size) {
    YjDocument *document = yj_from_handle(handle); YjNode *value;
    int result = yj_node(document, node, &value); const uint8_t *data; uint32_t length;
    if (result == OL_COMPACT_OK) result = yj_text(document, value, &data, &length);
    if (result == OL_COMPACT_OK && out_size != NULL) *out_size = length;
    return result;
}

int32_t ol_compact_copy_text(uint64_t handle, uint32_t node,
                           uint8_t *output, uint64_t output_capacity,
                           uint64_t *out_written) {
    YjDocument *document = yj_from_handle(handle); YjNode *value;
    const uint8_t *data; uint32_t length;
    int result = yj_node(document, node, &value);
    if (result == OL_COMPACT_OK) result = yj_text(document, value, &data, &length);
    if (result != OL_COMPACT_OK) return result;
    if (out_written == NULL) return OL_COMPACT_PARSE_ERROR;
    *out_written = length;
    if (output_capacity < length || (length != 0 && output == NULL)) return OL_COMPACT_BOUNDS_ERROR;
    if (length != 0) memcpy(output, data, length);
    return OL_COMPACT_OK;
}

static int32_t yj_array_get_sparse(const YjDocument *document, const YjNode *array,
                                   uint64_t index, uint32_t *out_node) {
    if (array->kind != OL_ARRAY_INDEXED) return OL_COMPACT_TYPE_ERROR;
    if (index >= array->aux || out_node == NULL) return OL_COMPACT_BOUNDS_ERROR;
    *out_node = yj_array_child(document, array, (uint32_t)index);
    return OL_COMPACT_OK;
}

int32_t ol_compact_array_get(uint64_t handle, uint32_t node,
                           uint64_t index, uint32_t *out_node) {
    YjDocument *document = yj_from_handle(handle); YjNode *value;
    int result = yj_node(document, node, &value);
    if (result != OL_COMPACT_OK) return result;
    if (value->kind != OL_COMPACT_ARRAY) return yj_array_get_sparse(document, value, index, out_node);
    if (index >= value->aux || out_node == NULL) return OL_COMPACT_BOUNDS_ERROR;
    *out_node = (uint32_t)value->payload + (uint32_t)index;
    return OL_COMPACT_OK;
}

static int yj_object_entry(YjDocument *document, YjNode *node, uint64_t index,
                           uint32_t *out_kind, uint64_t *out_payload) {
    if (node->kind != OL_COMPACT_OBJECT) return OL_COMPACT_TYPE_ERROR;
    if (index >= node->aux) return OL_COMPACT_BOUNDS_ERROR;
    uint64_t position = node->payload + index;
    *out_kind = document->object_kinds[position];
    *out_payload = document->object_values[position];
    return OL_COMPACT_OK;
}

int32_t ol_compact_object_entry(uint64_t handle, uint32_t node, uint64_t index,
                              uint32_t *out_value_kind, uint64_t *out_value_payload,
                              uint64_t *out_key_size) {
    YjDocument *document = yj_from_handle(handle); YjNode *value;
    int result = yj_node(document, node, &value);
    if (result != OL_COMPACT_OK || out_value_kind == NULL || out_value_payload == NULL ||
        out_key_size == NULL) return result;
    if (value->kind != OL_COMPACT_OBJECT || index >= value->aux) return OL_COMPACT_BOUNDS_ERROR;
    const uint8_t *key_data; uint32_t key_length;
    if (!yj_key_bytes(document, document->object_keys[value->payload + index], &key_data, &key_length))
        return OL_COMPACT_BOUNDS_ERROR;
    *out_key_size = key_length;
    return yj_object_entry(document, value, index, out_value_kind, out_value_payload);
}

int32_t ol_compact_copy_object_key(uint64_t handle, uint32_t node, uint64_t index,
                                uint8_t *output, uint64_t output_capacity,
                                uint64_t *out_written) {
    YjDocument *document = yj_from_handle(handle); YjNode *value;
    int result = yj_node(document, node, &value);
    if (result != OL_COMPACT_OK) return result;
    if (value->kind != OL_COMPACT_OBJECT || index >= value->aux || out_written == NULL)
        return OL_COMPACT_BOUNDS_ERROR;
    const uint8_t *data; uint32_t length;
    if (!yj_key_bytes(document, document->object_keys[value->payload + index], &data, &length))
        return OL_COMPACT_BOUNDS_ERROR;
    *out_written = length;
    if (output_capacity < length || (length != 0 && output == NULL)) return OL_COMPACT_BOUNDS_ERROR;
    if (length != 0) memcpy(output, data, length);
    return OL_COMPACT_OK;
}

int32_t ol_compact_object_lookup(uint64_t handle, uint32_t node,
                               const uint8_t *key, uint64_t key_length,
                               uint32_t *out_value_kind, uint64_t *out_value_payload,
                               uint32_t *out_found) {
    YjDocument *document = yj_from_handle(handle); YjNode *value;
    int result = yj_node(document, node, &value);
    if (result != OL_COMPACT_OK) return result;
    if (value->kind != OL_COMPACT_OBJECT || key_length > UINT32_MAX ||
        out_value_kind == NULL || out_value_payload == NULL || out_found == NULL ||
        (key_length != 0 && key == NULL)) return OL_COMPACT_TYPE_ERROR;
    uint64_t hash = yj_hash(key, (uint32_t)key_length, document->hash_seed);
    uint32_t cache_index = (uint32_t)(hash ^ node) & (OL_LOOKUP_CACHE_SIZE - 1u);
    while (atomic_flag_test_and_set_explicit(&document->lookup_lock, memory_order_acquire)) { }
    YjLookupCacheEntry cached = document->lookup_cache[cache_index];
    atomic_flag_clear_explicit(&document->lookup_lock, memory_order_release);
    if (cached.position_plus_one != 0u && cached.hash == hash && cached.node == node &&
        cached.key_length == key_length && cached.position_plus_one - 1u < value->aux) {
        uint32_t position = cached.position_plus_one - 1u;
        const uint8_t *data; uint32_t length;
        if (yj_key_bytes(document, document->object_keys[value->payload + position], &data, &length) &&
            length == key_length && (length == 0u || memcmp(data, key, length) == 0)) {
            *out_found = 1;
            return yj_object_entry(document, value, position, out_value_kind, out_value_payload);
        }
    }
    for (uint32_t i = 0; i < value->aux; i++) {
        const uint8_t *data; uint32_t length;
        if (!yj_key_bytes(document, document->object_keys[value->payload + i], &data, &length))
            return OL_COMPACT_BOUNDS_ERROR;
        if (length == key_length && (length == 0 || memcmp(data, key, length) == 0)) {
            YjLookupCacheEntry entry = {hash, node, i + 1u, (uint32_t)key_length, 0u};
            while (atomic_flag_test_and_set_explicit(&document->lookup_lock, memory_order_acquire)) { }
            document->lookup_cache[cache_index] = entry;
            atomic_flag_clear_explicit(&document->lookup_lock, memory_order_release);
            *out_found = 1;
            return yj_object_entry(document, value, i, out_value_kind, out_value_payload);
        }
    }
    *out_found = 0; *out_value_kind = 0; *out_value_payload = 0;
    return OL_COMPACT_OK;
}

int32_t ol_compact_get_string_ref_size(uint64_t handle, uint64_t string_ref,
                                   uint64_t *out_size) {
    YjDocument *document = yj_from_handle(handle);
    if (document == NULL) return OL_COMPACT_CLOSED;
    if (string_ref >= document->string_count || out_size == NULL) return OL_COMPACT_BOUNDS_ERROR;
    *out_size = document->strings[string_ref].length;
    return OL_COMPACT_OK;
}

int32_t ol_compact_copy_string_ref(uint64_t handle, uint64_t string_ref,
                                uint8_t *output, uint64_t output_capacity,
                                uint64_t *out_written) {
    YjDocument *document = yj_from_handle(handle);
    if (document == NULL) return OL_COMPACT_CLOSED;
    if (string_ref >= document->string_count || out_written == NULL) return OL_COMPACT_BOUNDS_ERROR;
    YjStringRef *text = &document->strings[string_ref];
    *out_written = text->length;
    if (output_capacity < text->length || (text->length != 0 && output == NULL))
        return OL_COMPACT_BOUNDS_ERROR;
    if (text->length != 0) memcpy(output, text->data, text->length);
    return OL_COMPACT_OK;
}

uint64_t ol_compact_traversal_checksum(uint64_t handle) {
    YjDocument *document = yj_from_handle(handle);
    if (document == NULL) return 0;
    uint64_t result = 0;
    for (uint32_t i = 0; i < document->node_count; i++) {
        const YjNode *node = &document->nodes[i];
        uint8_t kind = yj_public_kind(node->kind);
        uint64_t payload = kind == OL_COMPACT_ARRAY ? node->payload >> 32 : node->payload;
        result ^= payload ^ node->aux ^ kind;
    }
    for (uint32_t i = 0; i < document->object_count; i++)
        result ^= document->object_keys[i] ^ document->object_values[i] ^ document->object_kinds[i];
    return result & UINT64_C(0x7fffffff);
}

static void yj_serialize_string(YjBuffer *buffer, const uint8_t *data, uint32_t length) {
    static const char hex[] = "0123456789abcdef";
    yj_buffer_byte(buffer, '"');
    for (uint32_t i = 0; i < length; i++) {
        uint8_t c = data[i];
        switch (c) {
            case '"': yj_buffer_write(buffer, (const uint8_t *)"\\\"", 2); break;
            case '\\': yj_buffer_write(buffer, (const uint8_t *)"\\\\", 2); break;
            case '\b': yj_buffer_write(buffer, (const uint8_t *)"\\b", 2); break;
            case '\f': yj_buffer_write(buffer, (const uint8_t *)"\\f", 2); break;
            case '\n': yj_buffer_write(buffer, (const uint8_t *)"\\n", 2); break;
            case '\r': yj_buffer_write(buffer, (const uint8_t *)"\\r", 2); break;
            case '\t': yj_buffer_write(buffer, (const uint8_t *)"\\t", 2); break;
            default:
                if (c < 0x20u) {
                    uint8_t escaped[6] = {'\\', 'u', '0', '0', (uint8_t)hex[c >> 4], (uint8_t)hex[c & 15u]};
                    yj_buffer_write(buffer, escaped, 6);
                } else yj_buffer_byte(buffer, c);
        }
    }
    yj_buffer_byte(buffer, '"');
}

static void yj_serialize_node(YjDocument *document, uint32_t node_index, YjBuffer *buffer) {
    if (buffer->failed || node_index >= document->node_count) { buffer->failed = 1; return; }
    YjNode *node = &document->nodes[node_index];
    switch (yj_public_kind(node->kind)) {
        case OL_COMPACT_NULL: yj_buffer_write(buffer, (const uint8_t *)"null", 4); break;
        case OL_COMPACT_BOOL:
            if (node->payload) yj_buffer_write(buffer, (const uint8_t *)"true", 4);
            else yj_buffer_write(buffer, (const uint8_t *)"false", 5);
            break;
        case OL_COMPACT_INT: {
            int64_t value; char text[32]; int count = 0; memcpy(&value, &node->payload, sizeof(value));
            uint64_t magnitude = value < 0 ? (uint64_t)(-(value + 1)) + 1u : (uint64_t)value;
            do { text[count++] = (char)('0' + magnitude % 10u); magnitude /= 10u; } while (magnitude != 0);
            if (value < 0) text[count++] = '-';
            while (count != 0) yj_buffer_byte(buffer, (uint8_t)text[--count]);
            break;
        }
        case OL_COMPACT_NUMBER: {
            YjStringRef *text = &document->strings[node->payload];
            yj_buffer_write(buffer, text->data, text->length); break;
        }
        case OL_COMPACT_STRING: {
            YjStringRef *text = &document->strings[node->payload];
            yj_serialize_string(buffer, text->data, text->length); break;
        }
        case OL_COMPACT_ARRAY:
            yj_buffer_byte(buffer, '[');
            for (uint32_t i = 0; i < node->aux; i++) {
                if (i != 0) yj_buffer_byte(buffer, ',');
                yj_serialize_node(document, yj_array_child(document, node, i), buffer);
            }
            yj_buffer_byte(buffer, ']');
            break;
        case OL_COMPACT_OBJECT:
            yj_buffer_byte(buffer, '{');
            for (uint32_t i = 0; i < node->aux; i++) {
                if (i != 0) yj_buffer_byte(buffer, ',');
                uint64_t position = node->payload + i;
                const uint8_t *key; uint32_t key_length;
                if (!yj_key_bytes(document, document->object_keys[position], &key, &key_length)) { buffer->failed = 1; return; }
                yj_serialize_string(buffer, key, key_length);
                yj_buffer_byte(buffer, ':');
                YjValue inline_value = {document->object_kinds[position], document->object_values[position]};
                if (inline_value.kind == OL_COMPACT_ARRAY || inline_value.kind == OL_COMPACT_OBJECT) {
                    yj_serialize_node(document, (uint32_t)inline_value.payload, buffer);
                } else {
                    switch (inline_value.kind) {
                        case OL_COMPACT_NULL: yj_buffer_write(buffer, (const uint8_t *)"null", 4); break;
                        case OL_COMPACT_BOOL: yj_buffer_write(buffer, (const uint8_t *)(inline_value.payload ? "true" : "false"), inline_value.payload ? 4 : 5); break;
                        case OL_COMPACT_INT: {
                            int64_t v; char t[32]; int n = 0; memcpy(&v, &inline_value.payload, 8);
                            uint64_t m = v < 0 ? (uint64_t)(-(v + 1)) + 1u : (uint64_t)v;
                            do { t[n++] = (char)('0' + m % 10u); m /= 10u; } while (m != 0);
                            if (v < 0) t[n++] = '-';
                            while (n) yj_buffer_byte(buffer, (uint8_t)t[--n]);
                            break;
                        }
                        case OL_COMPACT_NUMBER: { YjStringRef *s = &document->strings[inline_value.payload]; yj_buffer_write(buffer, s->data, s->length); break; }
                        case OL_COMPACT_STRING: { YjStringRef *s = &document->strings[inline_value.payload]; yj_serialize_string(buffer, s->data, s->length); break; }
                        default: buffer->failed = 1;
                    }
                }
            }
            yj_buffer_byte(buffer, '}');
            break;
        default: buffer->failed = 1;
    }
}

int32_t ol_compact_serialize(uint64_t handle, uint8_t *output,
                            uint64_t output_capacity, uint64_t *out_written) {
    YjDocument *document = yj_from_handle(handle);
    if (document == NULL || out_written == NULL) return OL_COMPACT_CLOSED;
    YjBuffer buffer = {0};
    yj_serialize_node(document, document->root, &buffer);
    if (buffer.failed) { free(buffer.data); return OL_COMPACT_OUT_OF_MEMORY; }
    *out_written = buffer.size;
    if (output == NULL || output_capacity < buffer.size) { free(buffer.data); return OL_COMPACT_BOUNDS_ERROR; }
    if (buffer.size != 0) memcpy(output, buffer.data, (size_t)buffer.size);
    free(buffer.data);
    return OL_COMPACT_OK;
}

int32_t ol_compact_serialize_alloc(uint64_t handle, uint64_t *out_buffer_handle,
                                 uint64_t *out_size) {
    YjDocument *document = yj_from_handle(handle);
    if (document == NULL || out_buffer_handle == NULL || out_size == NULL) return OL_COMPACT_CLOSED;
    *out_buffer_handle = 0u;
    *out_size = 0u;
    YjBuffer *buffer = (YjBuffer *)calloc(1u, sizeof(YjBuffer));
    if (buffer == NULL) return OL_COMPACT_OUT_OF_MEMORY;
    yj_serialize_node(document, document->root, buffer);
    if (buffer->failed) {
        free(buffer->data);
        free(buffer);
        return OL_COMPACT_OUT_OF_MEMORY;
    }
    *out_size = buffer->size;
    *out_buffer_handle = (uint64_t)(uintptr_t)buffer;
    return OL_COMPACT_OK;
}

static void yj_tape_u32(YjBuffer *buffer, uint32_t value) {
    uint8_t bytes[4] = {
        (uint8_t)value, (uint8_t)(value >> 8),
        (uint8_t)(value >> 16), (uint8_t)(value >> 24)
    };
    yj_buffer_write(buffer, bytes, sizeof(bytes));
}

static void yj_tape_u64(YjBuffer *buffer, uint64_t value) {
    uint8_t bytes[8];
    for (uint32_t i = 0; i < 8u; i++) bytes[i] = (uint8_t)(value >> (i * 8u));
    yj_buffer_write(buffer, bytes, sizeof(bytes));
}

static void yj_tape_value(YjDocument *document, YjValue value, YjBuffer *buffer);

static YjValue yj_node_value(const YjNode *stored, uint32_t node) {
    uint8_t kind = yj_public_kind(stored->kind);
    return (YjValue){kind,
        (kind == OL_COMPACT_ARRAY || kind == OL_COMPACT_OBJECT)
            ? node : stored->payload};
}

static void yj_tape_node(YjDocument *document, uint32_t node, YjBuffer *buffer) {
    if (node >= document->node_count) { buffer->failed = 1; return; }
    yj_tape_value(document, yj_node_value(&document->nodes[node], node), buffer);
}

static void yj_tape_value(YjDocument *document, YjValue value, YjBuffer *buffer) {
    yj_buffer_byte(buffer, value.kind);
    switch (value.kind) {
        case OL_COMPACT_NULL: break;
        case OL_COMPACT_BOOL: yj_buffer_byte(buffer, value.payload != 0u); break;
        case OL_COMPACT_INT: yj_tape_u64(buffer, value.payload); break;
        case OL_COMPACT_NUMBER:
        case OL_COMPACT_STRING: {
            if (value.payload >= document->string_count) { buffer->failed = 1; return; }
            YjStringRef *text = &document->strings[value.payload];
            yj_tape_u32(buffer, text->length);
            yj_buffer_write(buffer, text->data, text->length);
            break;
        }
        case OL_COMPACT_ARRAY: {
            if (value.payload >= document->node_count) { buffer->failed = 1; return; }
            YjNode *array = &document->nodes[value.payload];
            yj_tape_u32(buffer, array->aux);
            for (uint32_t i = 0; i < array->aux; i++)
                yj_tape_node(document, yj_array_child(document, array, i), buffer);
            break;
        }
        case OL_COMPACT_OBJECT: {
            if (value.payload >= document->node_count) { buffer->failed = 1; return; }
            YjNode *object = &document->nodes[value.payload];
            yj_tape_u32(buffer, object->aux);
            for (uint32_t i = 0; i < object->aux; i++) {
                uint64_t position = object->payload + i;
                const uint8_t *key; uint32_t key_length;
                if (!yj_key_bytes(document, document->object_keys[position], &key, &key_length)) {
                    buffer->failed = 1; return;
                }
                yj_tape_u32(buffer, key_length);
                yj_buffer_write(buffer, key, key_length);
                YjValue child = {document->object_kinds[position], document->object_values[position]};
                yj_tape_value(document, child, buffer);
            }
            break;
        }
        default: buffer->failed = 1;
    }
}

typedef struct {
    uint64_t *packed;
    uint32_t count;
    uint32_t capacity;
} YjSpanList;

static int yj_span_list_add(YjSpanList *list, uint64_t packed) {
    if (list->count == list->capacity) {
        if (list->count == UINT32_MAX) return 0;
        uint32_t next = list->capacity == 0 ? 64u :
            (list->capacity <= UINT32_MAX / 2u ? list->capacity * 2u : UINT32_MAX);
        uint64_t bytes = (uint64_t)next * sizeof(*list->packed);
        if (bytes > SIZE_MAX) return 0;
        uint64_t *grown = (uint64_t *)realloc(list->packed, (size_t)bytes);
        if (grown == NULL) return 0;
        list->packed = grown;
        list->capacity = next;
    }
    list->packed[list->count++] = packed;
    return 1;
}

// Emit the YJT1 value stream in preorder while recording each value's original
// source span, then write the YJT3 header and table ahead of the payload.
static void yj_tape_value_spanned(YjDocument *document, YjValue value,
                                  YjBuffer *buffer, YjSpanList *spans, uint64_t packed) {
    if (buffer->failed) return;
    if (!yj_span_list_add(spans, packed)) { buffer->failed = 1; return; }
    yj_buffer_byte(buffer, value.kind);
    switch (value.kind) {
        case OL_COMPACT_NULL: break;
        case OL_COMPACT_BOOL: yj_buffer_byte(buffer, value.payload != 0u); break;
        case OL_COMPACT_INT: yj_tape_u64(buffer, value.payload); break;
        case OL_COMPACT_NUMBER:
        case OL_COMPACT_STRING: {
            if (value.payload >= document->string_count) { buffer->failed = 1; return; }
            YjStringRef *text = &document->strings[value.payload];
            yj_tape_u32(buffer, text->length);
            yj_buffer_write(buffer, text->data, text->length);
            break;
        }
        case OL_COMPACT_ARRAY: {
            if (value.payload >= document->node_count) { buffer->failed = 1; return; }
            YjNode *array = &document->nodes[value.payload];
            yj_tape_u32(buffer, array->aux);
            for (uint32_t i = 0; i < array->aux; i++) {
                uint32_t child = yj_array_child(document, array, i);
                if (child >= document->node_count) { buffer->failed = 1; return; }
                yj_tape_value_spanned(document, yj_node_value(&document->nodes[child], child),
                    buffer, spans, document->node_spans[child]);
            }
            break;
        }
        case OL_COMPACT_OBJECT: {
            if (value.payload >= document->node_count) { buffer->failed = 1; return; }
            YjNode *object = &document->nodes[value.payload];
            yj_tape_u32(buffer, object->aux);
            for (uint32_t i = 0; i < object->aux; i++) {
                uint64_t position = object->payload + i;
                const uint8_t *key; uint32_t key_length;
                if (!yj_key_bytes(document, document->object_keys[position], &key, &key_length)) {
                    buffer->failed = 1; return;
                }
                yj_tape_u32(buffer, key_length);
                yj_buffer_write(buffer, key, key_length);
                yj_tape_value_spanned(document,
                    (YjValue){document->object_kinds[position], document->object_values[position]},
                    buffer, spans, document->object_spans[position]);
            }
            break;
        }
        default: buffer->failed = 1;
    }
}

int32_t ol_compact_export_span_tape_alloc(uint64_t handle, uint64_t *out_buffer_handle,
                                      uint64_t *out_size) {
    YjDocument *document = yj_from_handle(handle);
    if (document == NULL || out_buffer_handle == NULL || out_size == NULL)
        return OL_COMPACT_CLOSED;
    if (document->root >= document->node_count) return OL_COMPACT_BOUNDS_ERROR;
    if (!document->track_spans) return OL_COMPACT_TYPE_ERROR;
    YjBuffer payload = {0};
    YjSpanList spans = {0};
    uint32_t root = document->root;
    yj_tape_value_spanned(document, yj_node_value(&document->nodes[root], root),
        &payload, &spans, document->node_spans[root]);
    if (payload.failed || spans.count == 0) {
        free(payload.data); free(spans.packed);
        return payload.failed == 2 ? OL_COMPACT_VALUE_TOO_LARGE : OL_COMPACT_OUT_OF_MEMORY;
    }
    YjBuffer *buffer = (YjBuffer *)calloc(1u, sizeof(YjBuffer));
    if (buffer == NULL) { free(payload.data); free(spans.packed); return OL_COMPACT_OUT_OF_MEMORY; }
    yj_buffer_write(buffer, (const uint8_t *)"YJT3", 4u);
    yj_tape_u32(buffer, spans.count);
    for (uint32_t i = 0; i < spans.count; i++) {
        /* YJT3 uses little-endian u32s, independent of host byte order. */
        yj_tape_u32(buffer, (uint32_t)(spans.packed[i] >> 32));
        yj_tape_u32(buffer, (uint32_t)spans.packed[i]);
    }
    yj_buffer_write(buffer, payload.data, payload.size);
    free(payload.data);
    free(spans.packed);
    if (buffer->failed) {
        uint32_t error = buffer->failed == 2 ? OL_COMPACT_VALUE_TOO_LARGE : OL_COMPACT_OUT_OF_MEMORY;
        free(buffer->data); free(buffer); return (int32_t)error;
    }
    *out_buffer_handle = (uint64_t)(uintptr_t)buffer;
    *out_size = buffer->size;
    return OL_COMPACT_OK;
}

int32_t ol_compact_export_tape_alloc(uint64_t handle, uint64_t *out_buffer_handle,
                                  uint64_t *out_size) {
    YjDocument *document = yj_from_handle(handle);
    if (document == NULL || out_buffer_handle == NULL || out_size == NULL)
        return OL_COMPACT_CLOSED;
    YjBuffer *buffer = (YjBuffer *)calloc(1u, sizeof(YjBuffer));
    if (buffer == NULL) return OL_COMPACT_OUT_OF_MEMORY;
    yj_buffer_write(buffer, (const uint8_t *)"YJT1", 4u);
    yj_tape_node(document, document->root, buffer);
    if (buffer->failed) {
        free(buffer->data); free(buffer); return OL_COMPACT_OUT_OF_MEMORY;
    }
    *out_buffer_handle = (uint64_t)(uintptr_t)buffer;
    *out_size = buffer->size;
    return OL_COMPACT_OK;
}


int32_t ol_compact_copy_owned_buffer(uint64_t buffer_handle, uint8_t *output,
                                  uint64_t output_capacity) {
    YjBuffer *buffer = (YjBuffer *)(uintptr_t)buffer_handle;
    if (buffer == NULL) return OL_COMPACT_CLOSED;
    if ((buffer->size != 0u && output == NULL) || output_capacity < buffer->size) {
        return OL_COMPACT_BOUNDS_ERROR;
    }
    if (buffer->size != 0u) memcpy(output, buffer->data, (size_t)buffer->size);
    return OL_COMPACT_OK;
}

void ol_compact_free_owned_buffer(uint64_t buffer_handle) {
    YjBuffer *buffer = (YjBuffer *)(uintptr_t)buffer_handle;
    if (buffer == NULL) return;
    free(buffer->data);
    free(buffer);
}

enum {
    OL_COMPACT_STATS_SOURCE_BYTES = 0,
    OL_COMPACT_STATS_PERSISTENT_USED = 1,
    OL_COMPACT_STATS_PERSISTENT_COMMITTED = 2,
    OL_COMPACT_STATS_ARENA_USED = 3,
    OL_COMPACT_STATS_ARENA_COMMITTED = 4,
    OL_COMPACT_STATS_SCRATCH_CURRENT = 5,
    OL_COMPACT_STATS_SCRATCH_PEAK = 6,
    OL_COMPACT_STATS_DUPLICATE_SCRATCH_PEAK = 7,
    OL_COMPACT_STATS_NODES = 8,
    OL_COMPACT_STATS_OBJECT_FIELDS = 9,
    OL_COMPACT_STATS_ARRAY_ENTRIES = 10,
    OL_COMPACT_STATS_STRING_REFS = 11,
    OL_COMPACT_STATS_COUNT = 12
};

enum {
    OL_COMPACT_DUPLICATE_STATS_LOOKUPS = 0,
    OL_COMPACT_DUPLICATE_STATS_INSERTS = 1,
    OL_COMPACT_DUPLICATE_STATS_PROBES = 2,
    OL_COMPACT_DUPLICATE_STATS_EXACT_EQUALITIES = 3,
    OL_COMPACT_DUPLICATE_STATS_MAX_PROBE = 4,
    OL_COMPACT_DUPLICATE_STATS_GROW_COUNT = 5,
    OL_COMPACT_DUPLICATE_STATS_REHASHED_ENTRIES = 6,
    OL_COMPACT_DUPLICATE_STATS_FINAL_CAPACITY = 7,
    OL_COMPACT_DUPLICATE_STATS_LARGEST_CAPACITY = 8,
    OL_COMPACT_DUPLICATE_STATS_P50_PROBE = 9,
    OL_COMPACT_DUPLICATE_STATS_P95_PROBE = 10,
    OL_COMPACT_DUPLICATE_STATS_P99_PROBE = 11,
    OL_COMPACT_DUPLICATE_STATS_OCCUPIED = 12,
    OL_COMPACT_DUPLICATE_STATS_LOAD_PPM = 13,
    OL_COMPACT_DUPLICATE_STATS_PRESIZED = 14,
    OL_COMPACT_DUPLICATE_STATS_RESERVED = 15,
    OL_COMPACT_DUPLICATE_STATS_COUNT = 16
};

int32_t ol_compact_stats(uint64_t handle, uint64_t *stats, uint64_t capacity) {
    YjDocument *document = yj_from_handle(handle);
    if (document == NULL) return OL_COMPACT_CLOSED;
    if (stats == NULL || capacity < OL_COMPACT_STATS_COUNT)
        return OL_COMPACT_BOUNDS_ERROR;
    uint64_t values[OL_COMPACT_STATS_COUNT] = {
        [OL_COMPACT_STATS_SOURCE_BYTES] =
            document->source_owned ? document->source_length : 0u,
        [OL_COMPACT_STATS_PERSISTENT_USED] =
            document->persistent_used + document->arena.used,
        [OL_COMPACT_STATS_PERSISTENT_COMMITTED] =
            document->persistent_committed + document->arena.committed,
        [OL_COMPACT_STATS_ARENA_USED] = document->arena.used,
        [OL_COMPACT_STATS_ARENA_COMMITTED] = document->arena.committed,
        [OL_COMPACT_STATS_SCRATCH_CURRENT] = document->scratch_current,
        [OL_COMPACT_STATS_SCRATCH_PEAK] = document->scratch_peak,
        [OL_COMPACT_STATS_DUPLICATE_SCRATCH_PEAK] =
            document->duplicate_scratch_peak,
        [OL_COMPACT_STATS_NODES] = document->node_count,
        [OL_COMPACT_STATS_OBJECT_FIELDS] = document->object_count,
        [OL_COMPACT_STATS_ARRAY_ENTRIES] = document->array_count,
        [OL_COMPACT_STATS_STRING_REFS] = document->string_count
    };
    memcpy(stats, values, sizeof(values));
    return OL_COMPACT_OK;
}

static uint64_t yj_duplicate_percentile(YjDocument *document, uint64_t numerator,
                                        uint64_t denominator) {
    uint64_t total = 0;
    for (uint32_t i = 0; i < 32u; i++) total += document->duplicate_probe_histogram[i];
    if (total == 0) return 0;
    uint64_t target = (total * numerator + denominator - 1u) / denominator;
    uint64_t seen = 0;
    for (uint32_t i = 0; i < 32u; i++) {
        seen += document->duplicate_probe_histogram[i];
        if (seen >= target) return i == 31u ? document->duplicate_max_probe : i + 1u;
    }
    return document->duplicate_max_probe;
}

int32_t ol_compact_duplicate_stats(uint64_t handle, uint64_t *stats,
                                 uint64_t capacity) {
    YjDocument *document = yj_from_handle(handle);
    if (document == NULL) return OL_COMPACT_CLOSED;
    if (stats == NULL || capacity < OL_COMPACT_DUPLICATE_STATS_COUNT)
        return OL_COMPACT_BOUNDS_ERROR;
    stats[OL_COMPACT_DUPLICATE_STATS_LOOKUPS] = document->duplicate_lookups;
    stats[OL_COMPACT_DUPLICATE_STATS_INSERTS] = document->duplicate_inserts;
    stats[OL_COMPACT_DUPLICATE_STATS_PROBES] = document->duplicate_probes;
    stats[OL_COMPACT_DUPLICATE_STATS_EXACT_EQUALITIES] =
        document->duplicate_exact_equalities;
    stats[OL_COMPACT_DUPLICATE_STATS_MAX_PROBE] = document->duplicate_max_probe;
    stats[OL_COMPACT_DUPLICATE_STATS_GROW_COUNT] =
        document->duplicate_grow_count;
    stats[OL_COMPACT_DUPLICATE_STATS_REHASHED_ENTRIES] =
        document->duplicate_rehash_entries;
    stats[OL_COMPACT_DUPLICATE_STATS_FINAL_CAPACITY] =
        document->duplicate_final_capacity;
    stats[OL_COMPACT_DUPLICATE_STATS_LARGEST_CAPACITY] =
        document->duplicate_largest_capacity;
    stats[OL_COMPACT_DUPLICATE_STATS_P50_PROBE] =
        yj_duplicate_percentile(document, 1u, 2u);
    stats[OL_COMPACT_DUPLICATE_STATS_P95_PROBE] =
        yj_duplicate_percentile(document, 95u, 100u);
    stats[OL_COMPACT_DUPLICATE_STATS_P99_PROBE] =
        yj_duplicate_percentile(document, 99u, 100u);
    stats[OL_COMPACT_DUPLICATE_STATS_OCCUPIED] = document->duplicate_final_size;
    stats[OL_COMPACT_DUPLICATE_STATS_LOAD_PPM] =
        document->duplicate_final_capacity == 0 ? 0 :
        (uint64_t)document->duplicate_final_size * UINT64_C(1000000) /
          document->duplicate_final_capacity;
    stats[OL_COMPACT_DUPLICATE_STATS_PRESIZED] = document->duplicate_presized;
    stats[OL_COMPACT_DUPLICATE_STATS_RESERVED] = 0;
    return OL_COMPACT_OK;
}

#if defined(OL_TESTING)
uint64_t ol_compact_noop(uint64_t value) { return value + 1u; }

int32_t ol_compact_scalar_probe(uint64_t value, uint64_t *out_value) {
    if (out_value == NULL) return OL_COMPACT_PARSE_ERROR;
    *out_value = value ^ UINT64_C(0x9e3779b97f4a7c15);
    return OL_COMPACT_OK;
}

int32_t ol_compact_copy_probe(const uint8_t *input, uint64_t length,
                            uint64_t iterations, uint64_t *out_checksum) {
    if ((input == NULL && length != 0u) || out_checksum == NULL) return OL_COMPACT_PARSE_ERROR;
    if (length > (uint64_t)SIZE_MAX) return OL_COMPACT_DOCUMENT_TOO_LARGE;
    uint64_t checksum = 0u;
    for (uint64_t i = 0u; i < iterations; i++) {
        uint8_t *copy = length == 0u ? NULL : (uint8_t *)malloc((size_t)length);
        if (length != 0u && copy == NULL) return OL_COMPACT_OUT_OF_MEMORY;
        if (length != 0u) {
            memcpy(copy, input, (size_t)length);
            checksum ^= copy[(i * UINT64_C(1315423911)) % length];
        }
        free(copy);
    }
    *out_checksum = checksum;
    return OL_COMPACT_OK;
}
#endif
