/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
#define yyjson_api static
#include "yyjson.c"

#include "ol_json_scanner.h"

int32_t ol_json_format_float64_array(const double* values, int64_t count,
    uint8_t* output, int64_t outputCap, int64_t outputOffset,
    int64_t* outWritten)
{
    if (values == NULL || output == NULL || outWritten == NULL || count < 0 ||
        outputOffset < 0 || outputOffset > outputCap ||
        outputCap - outputOffset < 2) {
        return OL_JSON_SCAN_ERROR;
    }
    output += outputOffset;
    outputCap -= outputOffset;
    int64_t written = 0;
    output[written++] = '[';
    for (int64_t index = 0; index < count; ++index) {
        if (!isfinite(values[index])) {
            return OL_JSON_SCAN_ERROR;
        }
        if (index > 0) {
            if (written >= outputCap) return OL_JSON_SCAN_CAPACITY;
            output[written++] = ',';
        }
        if (outputCap - written < 40) return OL_JSON_SCAN_CAPACITY;
        u64 bits;
        memcpy(&bits, &values[index], sizeof(bits));
        uint8_t* end = write_f64_raw(output + written, bits, 0);
        written += (int64_t)(end - (output + written));
    }
    if (written >= outputCap) return OL_JSON_SCAN_CAPACITY;
    output[written++] = ']';
    *outWritten = written;
    return OL_JSON_SCAN_OK;
}

int64_t ol_json_format_float64(double value, uint8_t* output,
    int64_t outputCap, int64_t outputOffset)
{
    if (output == NULL || !isfinite(value) || outputOffset < 0 ||
        outputOffset > outputCap || outputCap - outputOffset < 40) {
        return -1;
    }
    u64 bits;
    memcpy(&bits, &value, sizeof(bits));
    uint8_t* start = output + outputOffset;
    uint8_t* end = write_f64_raw(start, bits, 0);
    return (int64_t)(end - start);
}
