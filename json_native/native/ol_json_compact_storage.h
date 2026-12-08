/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
#ifndef OL_JSON_COMPACT_STORAGE_H
#define OL_JSON_COMPACT_STORAGE_H

#include "ol_json_compact.h"

#include <stdatomic.h>
#include <stdint.h>

/* Private to the Custom DOM implementation and its read-only statistics. */

#define OL_LOOKUP_CACHE_SIZE 64u

#if UINTPTR_MAX > UINT64_MAX
#error "OL_Compact opaque handles require uintptr_t to fit in uint64_t"
#endif

typedef struct {
    struct YjArenaBlock *head;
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

static inline YjDocument *yj_from_handle(uint64_t handle) {
    return (YjDocument *)(uintptr_t)handle;
}

#endif
