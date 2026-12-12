/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
#ifndef OL_JSON_REFLECT_SCANNER_H
#define OL_JSON_REFLECT_SCANNER_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define OL_JSON_SCAN_OK 0
#define OL_JSON_SCAN_FALLBACK 1
#define OL_JSON_SCAN_CAPACITY 2
#define OL_JSON_SCAN_ERROR (-1)

#define OL_JSON_SCAN_VALIDATE_STRINGS 1u

#define OL_JSON_ACCEL_PROBE_V1 0x594A0101u

/* Verifies the native primitive bundle ABI before runtime freeze. */
uint32_t ol_json_probe_v1(void);

uint32_t ol_json_simd_caps(void);

/*
 * Parses one already validated JSON number token. `start` and `tokenLength`
 * must describe a range inside `input[0..len)`, and tokenLength is limited to
 * 256 bytes. Invalid bounds or token text return NaN. The caller must provide
 * external synchronization if the input storage is shared.
 */
double ol_json_parse_double(
    const uint8_t* input, int64_t len, int64_t start, int64_t tokenLength);

int32_t ol_json_skip_value(
    const uint8_t* input, int64_t len, int64_t start, uint32_t flags,
    int64_t* outEnd, int64_t* outError);

int32_t ol_json_scan_tape(
    const uint8_t* input, int64_t len, int64_t start, uint32_t flags,
    uint64_t* tokens, int64_t tokenCap,
    int64_t* outNext, int64_t* outError);

int32_t ol_json_scan_string(
    const uint8_t* input, int64_t len, int64_t start, uint32_t flags,
    int64_t* outEnd, int64_t* outError);

int32_t ol_json_decode_string(
    const uint8_t* input, int64_t len, int64_t start, uint32_t flags,
    uint8_t* output, int64_t outputCap,
    int64_t* outEnd, int64_t* outWritten, int64_t* outError);

/* Writes one complete quoted JSON string token into caller-owned storage. */
int32_t ol_json_escape_string(
    const uint8_t* input, int64_t len, uint8_t htmlSafe,
    uint8_t* output, int64_t outputCap, int64_t* outWritten);

/* Formats one compact JSON array from caller-owned contiguous Int64 values. */
int32_t ol_json_format_int64_array(
    const int64_t* values, int64_t count,
    uint8_t* output, int64_t outputCap, int64_t outputOffset,
    int64_t* outWritten);

/* Formats one compact JSON array from caller-owned contiguous Float64 values. */
int32_t ol_json_format_float64_array(
    const double* values, int64_t count,
    uint8_t* output, int64_t outputCap, int64_t outputOffset,
    int64_t* outWritten);

/* Formats one finite Float64 directly into caller-owned output storage. */
int64_t ol_json_format_float64(
    double value, uint8_t* output, int64_t outputCap, int64_t outputOffset);

/* Validates and converts one complete JSON Int64 array in a single call. */
int32_t ol_json_parse_int64_array(
    const uint8_t* input, int64_t len, int64_t start,
    int64_t* values, int64_t valueCap,
    int64_t* outEnd, int64_t* outCount, int64_t* outError);

int32_t ol_json_scan_object_fields(
    const uint8_t* input, int64_t len, int64_t start, uint32_t flags,
    uint64_t* fields, int64_t fieldCap,
    int64_t* outEnd, int64_t* outError);

int32_t ol_json_scan_array_elements(
    const uint8_t* input, int64_t len, int64_t start, uint32_t flags,
    uint64_t* elements, int64_t elementCap,
    int64_t* outEnd, int64_t* outError);

/*
 * Scans a numeric-array segment in bulk. `start` points at the next number or
 * the closing bracket (the opening bracket is consumed by the caller). Each
 * token occupies four words: start, end, small unsigned magnitude, flags.
 * Flags: bit 0 negative, bit 1 exponent, bit 2 small-unscaled-valid, and bits
 * 8..39 fractional scale. The function consumes the following comma and
 * whitespace when another chunk is required, so `outNext` is resumable without
 * rescanning. On OL_JSON_SCAN_FALLBACK, completed numeric tokens are committed,
 * `outNext` points at the first byte of the unconsumed non-numeric value, and
 * the generic parser can continue without reading the numeric prefix again.
 * Invalid number-shaped input returns OL_JSON_SCAN_ERROR, never FALLBACK.
 * `outDone` is one only after consuming the closing bracket.
 */
int32_t ol_json_scan_numeric_array_chunk(
    const uint8_t* input, int64_t len, int64_t start, uint32_t flags,
    uint64_t* tokens, int64_t tokenCap,
    int64_t* outNext, int64_t* outCount, int64_t* outDone, int64_t* outError);

/*
 * Finds number tokens across arbitrary JSON structure in a bounded input page.
 * The caller owns and reuses `tokens`; every token uses the same four-word
 * layout as ol_json_scan_numeric_array_chunk. Strings are skipped with
 * quote and escape awareness. Grammar and DOM construction remain with the caller.
 */
int32_t ol_json_scan_numeric_tape(
    const uint8_t* input, int64_t len, int64_t start, int64_t pageBytes,
    uint32_t flags, uint64_t* tokens, int64_t tokenCap,
    int64_t* outNext, int64_t* outCount, int64_t* outError);

#ifdef __cplusplus
}
#endif

#endif
