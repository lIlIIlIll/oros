/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
#include "ol_json_compact_storage.h"

#include <string.h>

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
    const YjDocument *document = yj_from_handle(handle);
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

static uint64_t yj_duplicate_percentile(const YjDocument *document, uint64_t numerator,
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
    const YjDocument *document = yj_from_handle(handle);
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

