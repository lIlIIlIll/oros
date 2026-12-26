/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
#ifndef OL_JSON_YYJSON_H
#define OL_JSON_YYJSON_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

enum {
    OL_YYJSON_DIRECT = 0,
    OL_YYJSON_TRANSCODE = 1
};

enum {
    OL_YYJSON_REJECT_DUPLICATES = 1u,
    OL_YYJSON_PRESERVE_NUMBERS = 2u,
    /* Qualification controls for the compact number/index strategies. */
    OL_YYJSON_NUMBER_LEGACY_RAW = 8u,
    OL_YYJSON_RETAIN_ROOT_INDEX = 16u,
    OL_YYJSON_LAZY_ROOT_INDEX = 32u,
    /* Force separate validation where a fused walk would otherwise be allowed. */
    OL_YYJSON_SEPARATE_VALIDATION = 64u,
    /* Opt in to retaining per-value source spans for the YJT3 span tape. */
    OL_YYJSON_SPAN_TAPE = 128u
};

/*
 * Optional yyjson 0.12.0 semantic adapter. Parsing borrows input only for the
 * duration of this coarse call. The returned handle owns either the yyjson DOM
 * (direct mode) or a transcode-owned POD document (transcode mode).
 */
int32_t ol_yyjson_parse(const uint8_t *input, int64_t length,
                       uint32_t flags, int64_t max_depth, uint32_t mode,
                       uint64_t *out_handle, uint32_t *out_error_code,
                       int64_t *out_error_offset);
/* Additive resource-limited entry point. Zero limits mean unlimited. */
int32_t ol_yyjson_parse_with_limits(const uint8_t *input, int64_t length,
                                 uint32_t flags, int64_t max_depth,
                                 uint32_t mode, int64_t max_bytes,
                                 int64_t max_string_bytes,
                                 int64_t max_value_bytes,
                                 uint64_t *out_handle,
                                 uint32_t *out_error_code,
                                 int64_t *out_error_offset);
void ol_yyjson_free(uint64_t handle);

uint64_t ol_yyjson_traversal_checksum(uint64_t handle);
/* Generic read-only value ABI. A node token is document-local and remains
 * valid only while the document handle is open. */
int32_t ol_yyjson_root(uint64_t handle, uint64_t *out_node);
int32_t ol_yyjson_kind(uint64_t handle, uint64_t node, uint32_t *out_kind);
int32_t ol_yyjson_size(uint64_t handle, uint64_t node, uint64_t *out_size);
int32_t ol_yyjson_get_int(uint64_t handle, uint64_t node, int64_t *out_value);
int32_t ol_yyjson_get_bool(uint64_t handle, uint64_t node, uint32_t *out_value);
int32_t ol_yyjson_get_text_size(uint64_t handle, uint64_t node,
                             uint64_t *out_size);
int32_t ol_yyjson_copy_text(uint64_t handle, uint64_t node,
                          uint8_t *output, uint64_t output_capacity,
                          uint64_t *out_written);
int32_t ol_yyjson_array_get(uint64_t handle, uint64_t node, uint64_t index,
                          uint64_t *out_node);
int32_t ol_yyjson_object_entry(uint64_t handle, uint64_t node, uint64_t index,
                             uint64_t *out_value_node,
                             uint64_t *out_key_size);
int32_t ol_yyjson_copy_object_key(uint64_t handle, uint64_t node,
                               uint64_t index, uint8_t *output,
                               uint64_t output_capacity,
                               uint64_t *out_written);
int32_t ol_yyjson_object_lookup(uint64_t handle, uint64_t node,
                              const uint8_t *key, uint64_t key_length,
                              uint64_t *out_value_node,
                              uint32_t *out_found);

int32_t ol_yyjson_serialize_alloc(uint64_t handle,
                                uint64_t *out_buffer_handle,
                                uint64_t *out_size);
/* Matching-version typed-stream bridge using the shared YJT1 preorder tape. */
int32_t ol_yyjson_export_tape_alloc(uint64_t handle,
                                 uint64_t *out_buffer_handle,
                                 uint64_t *out_size);
/* Additive YJT3 export; same layout as ol_compact_export_span_tape_alloc. */
int32_t ol_yyjson_export_span_tape_alloc(uint64_t handle,
                                      uint64_t *out_buffer_handle,
                                      uint64_t *out_size);
int32_t ol_yyjson_encode_tape_alloc(const uint8_t *tape, uint64_t tape_length,
                                 const uint8_t *newline, uint64_t newline_length,
                                 const uint8_t *indent, uint64_t indent_length,
                                 uint32_t use_space_after_separators,
                                 uint32_t html_safe, int64_t max_depth,
                                 int64_t max_bytes, uint64_t *out_buffer_handle,
                                 uint64_t *out_size, uint32_t *out_error_code);
int32_t ol_yyjson_copy_owned_buffer(uint64_t buffer_handle,
                                 uint8_t *output,
                                 uint64_t output_capacity);
void ol_yyjson_free_owned_buffer(uint64_t buffer_handle);

/* stats[0..35]: allocator current/peak/total, validation scratch peak,
 * persistent used/committed, node/object/array/string counts, mode, fallback,
 * validation/index/number-strategy counters. */
int32_t ol_yyjson_stats(uint64_t handle, uint64_t *stats, uint64_t capacity);

#if defined(OL_TESTING)
void ol_yyjson_test_reset_navigation_restarts(void);
uint64_t ol_yyjson_test_navigation_restarts(void);
/* Test-only proof that the adapter is bound to its vendored yyjson build. */
uint32_t ol_yyjson_test_vendored_version(void);
#endif

#ifdef __cplusplus
}
#endif

#endif
