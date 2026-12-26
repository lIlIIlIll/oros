/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
#ifndef OL_JSON_COMPACT_H
#define OL_JSON_COMPACT_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

enum {
    OL_COMPACT_OK = 0,
    OL_COMPACT_PARSE_ERROR = 1,
    OL_COMPACT_INVALID_UTF8 = 2,
    OL_COMPACT_MAX_DEPTH = 3,
    OL_COMPACT_DUPLICATE_KEY = 4,
    OL_COMPACT_OUT_OF_MEMORY = 5,
    OL_COMPACT_DOCUMENT_TOO_LARGE = 6,
    OL_COMPACT_CLOSED = 7,
    OL_COMPACT_TYPE_ERROR = 8,
    OL_COMPACT_BOUNDS_ERROR = 9,
    OL_COMPACT_STRING_TOO_LARGE = 10,
    OL_COMPACT_VALUE_TOO_LARGE = 11
};

enum {
    OL_COMPACT_NULL = 0,
    OL_COMPACT_BOOL = 1,
    OL_COMPACT_INT = 2,
    OL_COMPACT_NUMBER = 3,
    OL_COMPACT_STRING = 4,
    OL_COMPACT_ARRAY = 5,
    OL_COMPACT_OBJECT = 6
};

enum {
    OL_COMPACT_REJECT_DUPLICATES = 1u,
    OL_COMPACT_PRESERVE_NUMBERS = 2u,
    OL_COMPACT_MATERIALIZE_SOURCE = 4u,
    OL_COMPACT_DUPLICATE_LOAD_50 = 8u,
    OL_COMPACT_DUPLICATE_LOAD_625 = 16u,
    OL_COMPACT_DUPLICATE_LOAD_875 = 32u,
    OL_COMPACT_DUPLICATE_PRESIZE = 64u,
    OL_COMPACT_DUPLICATE_STATS = 128u,
    /* Opt in to retaining per-field source spans for the YJT3 span tape. */
    OL_COMPACT_SPAN_TAPE = 256u
};

/*
 * All handles are process-local opaque uintptr_t values represented as
 * uint64_t.  The ABI is intentionally additive to the existing scanner ABI.
 * Parsing borrows input only for this call and copies it before returning.
 */
int32_t ol_compact_parse(const uint8_t *input, int64_t length,
                        uint32_t flags, int64_t max_depth,
                        uint64_t *out_handle, uint32_t *out_root,
                        uint32_t *out_error_code, int64_t *out_error_offset);
/* Additive resource-limited entry point. Zero limits mean unlimited. */
int32_t ol_compact_parse_with_limits(const uint8_t *input, int64_t length,
                                  uint32_t flags, int64_t max_depth,
                                  int64_t max_bytes, int64_t max_string_bytes,
                                  int64_t max_value_bytes,
                                  uint64_t *out_handle, uint32_t *out_root,
                                  uint32_t *out_error_code,
                                  int64_t *out_error_offset);

/* Allocation-free validation bridge shared by native JSON backends. */
int32_t ol_json_validate_limits(const uint8_t *input, int64_t length,
                              int64_t max_depth, int64_t max_bytes,
                              int64_t max_string_bytes,
                              int64_t max_value_bytes,
                              uint32_t *out_error_code,
                              int64_t *out_error_offset);
void ol_compact_free(uint64_t handle);

int32_t ol_compact_kind(uint64_t handle, uint32_t node, uint32_t *out_kind);
int32_t ol_compact_size(uint64_t handle, uint32_t node, uint64_t *out_size);
int32_t ol_compact_get_int(uint64_t handle, uint32_t node, int64_t *out_value);
int32_t ol_compact_get_bool(uint64_t handle, uint32_t node, uint32_t *out_value);
int32_t ol_compact_get_text_size(uint64_t handle, uint32_t node, uint64_t *out_size);
int32_t ol_compact_copy_text(uint64_t handle, uint32_t node,
                           uint8_t *output, uint64_t output_capacity,
                           uint64_t *out_written);
int32_t ol_compact_array_get(uint64_t handle, uint32_t node,
                           uint64_t index, uint32_t *out_node);
int32_t ol_compact_object_entry(uint64_t handle, uint32_t node, uint64_t index,
                              uint32_t *out_value_kind, uint64_t *out_value_payload,
                              uint64_t *out_key_size);
int32_t ol_compact_copy_object_key(uint64_t handle, uint32_t node, uint64_t index,
                                uint8_t *output, uint64_t output_capacity,
                                uint64_t *out_written);
int32_t ol_compact_object_lookup(uint64_t handle, uint32_t node,
                               const uint8_t *key, uint64_t key_length,
                               uint32_t *out_value_kind, uint64_t *out_value_payload,
                               uint32_t *out_found);
int32_t ol_compact_get_string_ref_size(uint64_t handle, uint64_t string_ref,
                                   uint64_t *out_size);
int32_t ol_compact_copy_string_ref(uint64_t handle, uint64_t string_ref,
                                uint8_t *output, uint64_t output_capacity,
                                uint64_t *out_written);

uint64_t ol_compact_traversal_checksum(uint64_t handle);
int32_t ol_compact_serialize(uint64_t handle, uint8_t *output,
                            uint64_t output_capacity, uint64_t *out_written);
int32_t ol_compact_serialize_alloc(uint64_t handle, uint64_t *out_buffer_handle,
                                 uint64_t *out_size);
int32_t ol_compact_export_tape_alloc(uint64_t handle, uint64_t *out_buffer_handle,
                                  uint64_t *out_size);
/* Additive YJT3 export: 4-byte "YJT3", LE u32 span count, count pairs of
 * (LE u32 source offset, LE u32 source length) in value preorder, then the
 * unchanged YJT1 value payload. Field names carry no span. */
int32_t ol_compact_export_span_tape_alloc(uint64_t handle,
                                      uint64_t *out_buffer_handle,
                                      uint64_t *out_size);
/* Matching-version typed-stream bridge. The tape is the YJT1 preorder format
 * produced by ol_compact_export_tape_alloc and the core JsonStreamTapeWriter. */
int32_t ol_stream_encode_tape_alloc(const uint8_t *tape, uint64_t tape_length,
                                 const uint8_t *newline, uint64_t newline_length,
                                 const uint8_t *indent, uint64_t indent_length,
                                 uint32_t use_space_after_separators,
                                 uint32_t html_safe, int64_t max_depth,
                                 int64_t max_bytes, uint64_t *out_buffer_handle,
                                 uint64_t *out_size, uint32_t *out_error_code);
int32_t ol_compact_copy_owned_buffer(uint64_t buffer_handle, uint8_t *output,
                                  uint64_t output_capacity);
void ol_compact_free_owned_buffer(uint64_t buffer_handle);

/* stats[0..11]: source, persistent used/committed, arena used/committed,
 * scratch current/peak, duplicate scratch peak, node count, object fields,
 * array entries, string refs. */
int32_t ol_compact_stats(uint64_t handle, uint64_t *stats, uint64_t capacity);

/* duplicate_stats[0..15]: lookups, inserts, probes, exact equalities,
 * max probe, grow count, rehashed entries, final/largest capacity,
 * p50/p95/p99 probe, occupied slots, load ppm, presized, reserved. */
int32_t ol_compact_duplicate_stats(uint64_t handle, uint64_t *stats,
                                 uint64_t capacity);

#ifdef OL_TESTING
/* Credential-free FFI cost probes used only by the benchmark runner. */
uint64_t ol_compact_noop(uint64_t value);
int32_t ol_compact_scalar_probe(uint64_t value, uint64_t *out_value);
int32_t ol_compact_copy_probe(const uint8_t *input, uint64_t length,
                            uint64_t iterations, uint64_t *out_checksum);
#endif

#ifdef __cplusplus
}
#endif

#endif
