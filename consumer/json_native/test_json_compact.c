/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
#include "ol_json_compact.h"

#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static uint64_t parse(const char *json, uint32_t flags, uint32_t *root) {
    uint64_t handle = 0;
    uint32_t error = 0;
    int64_t offset = -1;
    int32_t status = ol_compact_parse((const uint8_t *)json, (int64_t)strlen(json),
                                     flags, 256, &handle, root, &error, &offset);
    assert(status == OL_COMPACT_OK);
    assert(error == OL_COMPACT_OK);
    assert(handle != 0);
    return handle;
}

static void expect_rejected(const uint8_t *json, size_t length, uint32_t flags,
                            uint32_t expected) {
    uint64_t handle = 0;
    uint32_t root = 0, error = 0;
    int64_t offset = -1;
    int32_t status = ol_compact_parse(json, (int64_t)length, flags, 256,
                                     &handle, &root, &error, &offset);
    assert(status == (int32_t)expected);
    assert(error == expected);
    assert(handle == 0);
    assert(offset >= 0 || expected == OL_COMPACT_OUT_OF_MEMORY);
}

static void expect_limit(const char *json, int64_t max_bytes,
                         int64_t max_string_bytes, int64_t max_value_bytes,
                         uint32_t expected) {
    uint64_t handle = 0;
    uint32_t root = 0, error = 0;
    int64_t offset = -1;
    int32_t status = ol_compact_parse_with_limits(
        (const uint8_t *)json, (int64_t)strlen(json), 0, 256,
        max_bytes, max_string_bytes, max_value_bytes,
        &handle, &root, &error, &offset);
    assert(status == (int32_t)expected);
    assert(error == expected);
    assert(handle == 0);
    assert(offset >= 0);
}

static void test_negative_zero_text_and_tape(void) {
    const uint32_t flags[] = {0, OL_COMPACT_REJECT_DUPLICATES,
                              OL_COMPACT_MATERIALIZE_SOURCE};
    const uint8_t expected_tape[] = {'Y', 'J', 'T', '1', OL_COMPACT_NUMBER,
                                    2, 0, 0, 0, '-', '0'};
    for (size_t i = 0; i < sizeof(flags) / sizeof(flags[0]); i++) {
        uint32_t root = 0, kind = 0;
        uint64_t handle = parse("-0", flags[i], &root);
        assert(ol_compact_kind(handle, root, &kind) == OL_COMPACT_OK);
        assert(kind == OL_COMPACT_NUMBER);
        uint8_t text[2];
        uint64_t written = 0;
        assert(ol_compact_copy_text(handle, root, text, sizeof(text), &written) ==
               OL_COMPACT_OK);
        assert(written == sizeof(text) && memcmp(text, "-0", sizeof(text)) == 0);
        uint64_t tape_handle = 0, tape_size = 0;
        assert(ol_compact_export_tape_alloc(handle, &tape_handle, &tape_size) ==
               OL_COMPACT_OK);
        assert(tape_size == sizeof(expected_tape));
        uint8_t tape[sizeof(expected_tape)];
        assert(ol_compact_copy_owned_buffer(tape_handle, tape, sizeof(tape)) ==
               OL_COMPACT_OK);
        assert(memcmp(tape, expected_tape, sizeof(tape)) == 0);
        ol_compact_free_owned_buffer(tape_handle);
        ol_compact_free(handle);
    }
    /* Ordinary integer folding remains available without preserve-number flags. */
    for (int value = -1; value <= 1; value++) {
        const char *text = value == -1 ? "-1" : value == 0 ? "0" : "1";
        uint32_t root = 0, kind = 0;
        uint64_t handle = parse(text, 0, &root);
        int64_t actual = 0;
        assert(ol_compact_kind(handle, root, &kind) == OL_COMPACT_OK);
        assert(kind == OL_COMPACT_INT);
        assert(ol_compact_get_int(handle, root, &actual) == OL_COMPACT_OK);
        assert(actual == value);
        ol_compact_free(handle);
    }
}

static void test_array_integer_folding(void) {
    const struct {
        const char *text;
        uint32_t kind;
        int64_t value;
    } cases[] = {
        {"0", OL_COMPACT_INT, 0},
        {"9", OL_COMPACT_INT, 9},
        {"10", OL_COMPACT_INT, 10},
        {"99", OL_COMPACT_INT, 99},
        {"100", OL_COMPACT_INT, 100},
        {"-42", OL_COMPACT_INT, -42},
        {"-100", OL_COMPACT_INT, -100},
        {"999999999999999999", OL_COMPACT_INT, INT64_C(999999999999999999)},
        {"9223372036854775807", OL_COMPACT_INT, INT64_MAX},
        {"-9223372036854775808", OL_COMPACT_INT, INT64_MIN},
        {"9223372036854775808", OL_COMPACT_NUMBER, 0},
        {"-9223372036854775809", OL_COMPACT_NUMBER, 0},
        {"18446744073709551616", OL_COMPACT_NUMBER, 0},
        {"-0", OL_COMPACT_NUMBER, 0},
        {"1.0", OL_COMPACT_NUMBER, 0},
        {"1e+0", OL_COMPACT_NUMBER, 0},
        {"12.5E-1", OL_COMPACT_NUMBER, 0},
        {"99e3", OL_COMPACT_NUMBER, 0}
    };
    const char json[] = "[0,9,10,99,100,-42,-100,999999999999999999,"
                        "9223372036854775807,-9223372036854775808,"
                        "9223372036854775808,-9223372036854775809,"
                        "18446744073709551616,-0,1.0,1e+0,12.5E-1,99e3]";
    const uint32_t flags[] = {0, OL_COMPACT_MATERIALIZE_SOURCE | OL_COMPACT_SPAN_TAPE,
                             OL_COMPACT_PRESERVE_NUMBERS};
    for (size_t mode = 0; mode < sizeof(flags) / sizeof(flags[0]); mode++) {
        uint32_t root;
        uint64_t handle = parse(json, flags[mode], &root);
        for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
            uint32_t node, kind;
            assert(ol_compact_array_get(handle, root, i, &node) == OL_COMPACT_OK);
            assert(ol_compact_kind(handle, node, &kind) == OL_COMPACT_OK);
            assert(kind == ((flags[mode] & OL_COMPACT_PRESERVE_NUMBERS) ?
                            OL_COMPACT_NUMBER : cases[i].kind));
            if (kind == OL_COMPACT_INT) {
                int64_t value;
                assert(ol_compact_get_int(handle, node, &value) == OL_COMPACT_OK);
                assert(value == cases[i].value);
            } else {
                uint8_t text[32];
                uint64_t written;
                assert(ol_compact_copy_text(handle, node, text, sizeof(text), &written) == OL_COMPACT_OK);
                assert(written == strlen(cases[i].text) && memcmp(text, cases[i].text, written) == 0);
            }
        }
        ol_compact_free(handle);
    }
}

static void test_array_prefix_materialized_fallback(void) {
    const char expected[] = "[1,-0,1E+003,[\"x\"],2]";
    char input[sizeof(expected)];
    memcpy(input, expected, sizeof(input));
    uint32_t root;
    uint64_t doc = parse(input, OL_COMPACT_MATERIALIZE_SOURCE, &root);
    memset(input, '!', sizeof(input));
    uint8_t output[sizeof(expected) - 1];
    uint64_t written;
    assert(ol_compact_serialize(doc, output, sizeof(output), &written) == OL_COMPACT_OK);
    assert(written == sizeof(output) && memcmp(output, expected, sizeof(output)) == 0);
    ol_compact_free(doc);
}

static void test_array_number_errors(void) {
    const struct {
        const char *json;
        int64_t offset;
    } cases[] = {{"[-", 1}, {"[-]", 1}, {"[01]", 2}, {"[-01]", 3}, {"[12.]", 4},
                 {"[1.]", 3}, {"[1e+]", 4}, {"[-12E-]", 6}, {"[12", 3}, {"[1 2]", 3},
                 {"[1 \n}", 4}, {"[1 \t", 4}, {"[1,]", 3}, {"[1,-2,3x]", 7},
                 {"[1,2,3e-]", 8}, {"[1,-2,", 6}, {"[1,-2],0", 6}};
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        uint64_t handle = UINT64_MAX;
        uint32_t root = UINT32_MAX, error = OL_COMPACT_OK;
        int64_t offset = -1;
        assert(ol_compact_parse((const uint8_t *)cases[i].json, (int64_t)strlen(cases[i].json),
                                0, 16, &handle, &root, &error, &offset) == OL_COMPACT_PARSE_ERROR);
        assert(handle == 0 && root == 0 && error == OL_COMPACT_PARSE_ERROR && offset == cases[i].offset);
    }
    expect_limit("[0,9223372036854775807]", 0, 0, 22, OL_COMPACT_VALUE_TOO_LARGE);
}

static void test_array_indices_after_nested_value(uint32_t flags) {
    const char json[] = "[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,[17,18],19,[]]";
    uint32_t root, node;
    uint64_t doc = parse(json, flags, &root);
    for (uint32_t i = 0; i <= 16u; i++) {
        int64_t value;
        assert(ol_compact_array_get(doc, root, i, &node) == OL_COMPACT_OK);
        assert(ol_compact_get_int(doc, node, &value) == OL_COMPACT_OK && value == i);
    }
    uint32_t nested;
    int64_t value;
    assert(ol_compact_array_get(doc, root, 17, &nested) == OL_COMPACT_OK);
    assert(ol_compact_array_get(doc, nested, 1, &node) == OL_COMPACT_OK);
    assert(ol_compact_get_int(doc, node, &value) == OL_COMPACT_OK && value == 18);
    assert(ol_compact_array_get(doc, root, 18, &node) == OL_COMPACT_OK);
    assert(ol_compact_get_int(doc, node, &value) == OL_COMPACT_OK && value == 19);
    assert(ol_compact_array_get(doc, root, 19, &nested) == OL_COMPACT_OK);
    assert(ol_compact_array_get(doc, nested, 0, &node) == OL_COMPACT_BOUNDS_ERROR);
    assert(ol_compact_array_get(doc, root, UINT64_MAX, &node) == OL_COMPACT_BOUNDS_ERROR);
    assert(ol_compact_array_get(doc, root, 0, NULL) == OL_COMPACT_BOUNDS_ERROR);
    assert(ol_compact_array_get(doc, node, 0, NULL) == OL_COMPACT_TYPE_ERROR);
    uint8_t output[sizeof(json) - 1];
    uint64_t written;
    assert(ol_compact_serialize(doc, output, sizeof(output), &written) == OL_COMPACT_OK);
    assert(written == sizeof(output) && memcmp(output, json, sizeof(output)) == 0);
    ol_compact_free(doc);
}

static void test_multiple_indexed_arrays(void) {
    const char json[] = "[[[1],2,[3],4],[[5],6,[7],8]]";
    uint32_t root;
    uint64_t doc = parse(json, 0, &root);
    for (uint32_t i = 0; i < 2u; i++) {
        uint32_t mixed, nested, node;
        int64_t value;
        assert(ol_compact_array_get(doc, root, i, &mixed) == OL_COMPACT_OK);
        assert(ol_compact_array_get(doc, mixed, 2, &nested) == OL_COMPACT_OK);
        assert(ol_compact_array_get(doc, nested, 0, &node) == OL_COMPACT_OK);
        assert(ol_compact_get_int(doc, node, &value) == OL_COMPACT_OK && value == 3 + 4 * i);
        assert(ol_compact_array_get(doc, mixed, 3, &node) == OL_COMPACT_OK);
        assert(ol_compact_get_int(doc, node, &value) == OL_COMPACT_OK && value == 4 + 4 * i);
    }
    ol_compact_free(doc);

    doc = parse("[[1],2,[3],4]", 0, &root);
    assert(ol_compact_traversal_checksum(doc) == 6);
    ol_compact_free(doc);
}

static void test_stats_abi_layout(void) {
    const uint32_t field_count = 2048u;
    const size_t json_capacity = 65536u;
    char *json = (char *)malloc(json_capacity);
    assert(json != NULL);
    size_t length = 0;
    json[length++] = '{';
    for (uint32_t i = 0; i < field_count; i++) {
        int written = snprintf(json + length, json_capacity - length,
                               "%s\"k%u\":%u", i == 0 ? "" : ",", i, i);
        assert(written > 0);
        assert((size_t)written < json_capacity - length);
        length += (size_t)written;
    }
    json[length++] = '}';
    json[length] = '\0';

    uint32_t root = 0;
    uint64_t handle = parse(json, OL_COMPACT_DUPLICATE_STATS |
        OL_COMPACT_DUPLICATE_PRESIZE, &root);

    uint64_t stats[12];
    for (uint32_t i = 0; i < 12u; i++) stats[i] = UINT64_MAX;
    assert(ol_compact_stats(handle, stats, 11u) == OL_COMPACT_BOUNDS_ERROR);
    for (uint32_t i = 0; i < 12u; i++) assert(stats[i] == UINT64_MAX);
    assert(ol_compact_stats(handle, stats, 12u) == OL_COMPACT_OK);
    /* Frozen public ABI positions, independent of implementation slot names. */
    assert(stats[0] == length);
    assert(stats[1] >= stats[3]);
    assert(stats[2] >= stats[1]);
    assert(stats[4] >= stats[3]);
    assert(stats[5] == 0u);
    assert(stats[6] >= stats[5]);
    assert(stats[7] > 0u);
    assert(stats[8] == 1u);
    assert(stats[9] == field_count);
    assert(stats[10] == 0u);
    assert(stats[11] == 0u);

    uint64_t duplicate_stats[16];
    for (uint32_t i = 0; i < 16u; i++) duplicate_stats[i] = UINT64_MAX;
    assert(ol_compact_duplicate_stats(handle, duplicate_stats, 15u) ==
           OL_COMPACT_BOUNDS_ERROR);
    for (uint32_t i = 0; i < 16u; i++) assert(duplicate_stats[i] == UINT64_MAX);
    assert(ol_compact_duplicate_stats(handle, duplicate_stats, 16u) ==
           OL_COMPACT_OK);
    assert(duplicate_stats[0] == field_count);
    assert(duplicate_stats[1] == field_count);
    assert(duplicate_stats[2] >= field_count);
    assert(duplicate_stats[3] == 0u);
    assert(duplicate_stats[4] > 0u);
    assert(duplicate_stats[5] > 0u);
    assert(duplicate_stats[6] >= field_count);
    assert(duplicate_stats[7] >= field_count);
    assert(duplicate_stats[8] >= duplicate_stats[7]);
    assert(duplicate_stats[9] > 0u && duplicate_stats[9] <= duplicate_stats[4]);
    assert(duplicate_stats[10] >= duplicate_stats[9] &&
           duplicate_stats[10] <= duplicate_stats[4]);
    assert(duplicate_stats[11] >= duplicate_stats[10] &&
           duplicate_stats[11] <= duplicate_stats[4]);
    assert(duplicate_stats[12] == field_count);
    assert(duplicate_stats[13] ==
           field_count * 1000000u / duplicate_stats[7]);
    assert(duplicate_stats[14] <= 1u);
    assert(duplicate_stats[15] == 0u);

    ol_compact_free(handle);
    free(json);
}

static void test_span_tape(void) {
    char json[560];
    int length = snprintf(json, sizeof(json),
        "%256s{ \"a\": [ 1,%256s{ \"x\": true } ], \"b\": 3 } \t", "", "");
    assert(length == 550);
    const uint8_t yjt1[] = {
        'Y', 'J', 'T', '1',
        OL_COMPACT_OBJECT, 2, 0, 0, 0,
        1, 0, 0, 0, 'a', OL_COMPACT_ARRAY, 2, 0, 0, 0,
        OL_COMPACT_INT, 1, 0, 0, 0, 0, 0, 0, 0,
        OL_COMPACT_OBJECT, 1, 0, 0, 0, 1, 0, 0, 0, 'x', OL_COMPACT_BOOL, 1,
        1, 0, 0, 0, 'b', OL_COMPACT_INT, 3, 0, 0, 0, 0, 0, 0, 0
    };
    const uint8_t yjt3_header[] = {
        'Y', 'J', 'T', '3', 6, 0, 0, 0,
        0x00, 1, 0, 0, 0x24, 1, 0, 0, /* root object */
        0x07, 1, 0, 0, 0x13, 1, 0, 0, /* field array */
        0x09, 1, 0, 0, 1,    0, 0, 0, /* array integer */
        0x0b, 2, 0, 0, 13,   0, 0, 0, /* array object */
        0x12, 2, 0, 0, 4,    0, 0, 0, /* nested field */
        0x21, 2, 0, 0, 1,    0, 0, 0  /* root scalar field */
    };
    for (uint32_t mode = 0; mode <= 1; mode++) {
        uint32_t flags = mode == 0 ? 0 : OL_COMPACT_MATERIALIZE_SOURCE;
        uint32_t root;
        uint64_t plain = parse(json, flags, &root);
        uint64_t opt_in = parse(json, flags | OL_COMPACT_SPAN_TAPE, &root);
        uint64_t handle = UINT64_MAX, size = UINT64_MAX;
        assert(ol_compact_export_span_tape_alloc(plain, &handle, &size) ==
               OL_COMPACT_TYPE_ERROR);
        assert(handle == UINT64_MAX && size == UINT64_MAX);
        assert(ol_compact_export_span_tape_alloc(0, &handle, &size) == OL_COMPACT_CLOSED);
        assert(ol_compact_export_span_tape_alloc(opt_in, NULL, &size) == OL_COMPACT_CLOSED);

        const uint64_t docs[] = {plain, opt_in};
        uint64_t stats[2][12];
        for (size_t i = 0; i < 2; i++) {
            uint8_t bytes[sizeof(yjt1)];
            assert(ol_compact_export_tape_alloc(docs[i], &handle, &size) == OL_COMPACT_OK);
            assert(size == sizeof(bytes));
            assert(ol_compact_copy_owned_buffer(handle, bytes, sizeof(bytes)) == OL_COMPACT_OK);
            assert(memcmp(bytes, yjt1, sizeof(bytes)) == 0);
            ol_compact_free_owned_buffer(handle);
            assert(ol_compact_stats(docs[i], stats[i], 12) == OL_COMPACT_OK);
            assert(stats[i][5] == 0); /* all scratch freed or promoted */
        }
        if (mode == 0) {
            /* This array's two child IDs are consecutive; no index table is needed. */
            assert(stats[0][1] == (uint64_t)length + 4 * 16 + 3 * 17);
            assert(stats[0][2] == (uint64_t)length + 16 * (16 + 17));
            assert(stats[0][10] == 2); /* The logical entry count is unchanged. */
        }
        assert(stats[1][1] == stats[0][1] + 8 * (3 + 3)); /* node and field spans */
        assert(stats[1][2] == stats[0][2] + 8 * (16 + 16)); /* sidecar capacities */
        assert(stats[1][6] == stats[0][6] + 8 * 16); /* local field-span capacity */
        ol_compact_free(plain);

        uint8_t bytes[sizeof(yjt3_header) + sizeof(yjt1) - 4];
        assert(ol_compact_export_span_tape_alloc(opt_in, &handle, &size) == OL_COMPACT_OK);
        ol_compact_free(opt_in);
        assert(size == sizeof(bytes));
        assert(ol_compact_copy_owned_buffer(handle, bytes, sizeof(bytes) - 1) ==
               OL_COMPACT_BOUNDS_ERROR);
        assert(ol_compact_copy_owned_buffer(handle, bytes, sizeof(bytes)) == OL_COMPACT_OK);
        assert(memcmp(bytes, yjt3_header, sizeof(yjt3_header)) == 0);
        assert(memcmp(bytes + sizeof(yjt3_header), yjt1 + 4, sizeof(yjt1) - 4) == 0);
        ol_compact_free_owned_buffer(handle);
    }
}

static void test_span_parse_failures(void) {
    const char malformed[] = "{\"a\":1,";
    const char duplicate[] = "{\"a\":{\"x\":1},\"\\u0061\":2}";
    const char trailing[] = "{\"a\":1}!";
    expect_rejected((const uint8_t *)malformed, sizeof(malformed) - 1,
                    OL_COMPACT_SPAN_TAPE, OL_COMPACT_PARSE_ERROR);
    expect_rejected((const uint8_t *)duplicate, sizeof(duplicate) - 1,
                    OL_COMPACT_SPAN_TAPE | OL_COMPACT_REJECT_DUPLICATES,
                    OL_COMPACT_DUPLICATE_KEY);
    expect_rejected((const uint8_t *)trailing, sizeof(trailing) - 1,
                    OL_COMPACT_SPAN_TAPE, OL_COMPACT_PARSE_ERROR);
}

static void test_span_source_limit(void) {
    /* The opted-in ceiling must reject at entry. The unflagged, borrowed
       comparison rejects the invalid first token without inspecting more. */
    const uint8_t input = '!';
    const int64_t too_large = (int64_t)UINT32_MAX + 1;
    uint64_t handle = UINT64_MAX;
    uint32_t root = UINT32_MAX, error = OL_COMPACT_OK;
    int64_t offset = -1;
    assert(ol_compact_parse(&input, too_large, OL_COMPACT_SPAN_TAPE, 256,
               &handle, &root, &error, &offset) == OL_COMPACT_DOCUMENT_TOO_LARGE);
    assert(handle == 0 && root == 0);
    assert(error == OL_COMPACT_DOCUMENT_TOO_LARGE && offset == UINT32_MAX);

    const struct {
        uint32_t flags;
        int64_t length, max_bytes, max_string_bytes, offset;
        uint32_t expected;
    } cases[] = {
        {OL_COMPACT_SPAN_TAPE, too_large, 0, 0, UINT32_MAX, OL_COMPACT_DOCUMENT_TOO_LARGE},
        {OL_COMPACT_SPAN_TAPE, too_large, 0, 1, UINT32_MAX, OL_COMPACT_DOCUMENT_TOO_LARGE},
        {OL_COMPACT_SPAN_TAPE, too_large, 12, 0, 12, OL_COMPACT_DOCUMENT_TOO_LARGE},
        {OL_COMPACT_SPAN_TAPE, too_large, 0, -1, 0, OL_COMPACT_PARSE_ERROR},
        {OL_COMPACT_SPAN_TAPE, UINT32_MAX, 0, 0, 0, OL_COMPACT_PARSE_ERROR},
        {0, too_large, 0, 0, 0, OL_COMPACT_PARSE_ERROR}
    };
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        handle = UINT64_MAX;
        root = UINT32_MAX;
        error = OL_COMPACT_OK;
        offset = -1;
        assert(ol_compact_parse_with_limits(&input, cases[i].length,
                   cases[i].flags | OL_COMPACT_MATERIALIZE_SOURCE, 256,
                   cases[i].max_bytes, cases[i].max_string_bytes, 0,
                   &handle, &root, &error, &offset) == (int32_t)cases[i].expected);
        assert(handle == 0 && root == 0);
        assert(error == cases[i].expected && offset == cases[i].offset);
    }
}

int main(void) {
    test_negative_zero_text_and_tape();
    test_array_integer_folding();
    test_array_prefix_materialized_fallback();
    test_array_number_errors();
    test_array_indices_after_nested_value(0);
    test_array_indices_after_nested_value(OL_COMPACT_SPAN_TAPE);
    test_multiple_indexed_arrays();
    test_stats_abi_layout();
    test_span_tape();
    test_span_parse_failures();
    test_span_source_limit();
    uint32_t root;
    uint64_t handle = parse(
        "{\"a\":1,\"b\":[true,null,\"x\",-9223372036854775808,1.5],"
        "\"unicode\":\"\xE4\xB8\xAD\xF0\x9F\x98\x80\"}", 0, &root);
    uint32_t kind;
    uint64_t size;
    assert(ol_compact_kind(handle, root, &kind) == 0 && kind == OL_COMPACT_OBJECT);
    assert(ol_compact_size(handle, root, &size) == 0 && size == 3);
    uint32_t value_kind, found;
    uint64_t payload;
    assert(ol_compact_object_lookup(handle, root, (const uint8_t *)"a", 1,
                                  &value_kind, &payload, &found) == 0);
    assert(found == 1 && value_kind == OL_COMPACT_INT && (int64_t)payload == 1);
    uint64_t written = 0;
    assert(ol_compact_serialize(handle, NULL, 0, &written) == OL_COMPACT_BOUNDS_ERROR);
    uint8_t *serialized = (uint8_t *)malloc((size_t)written);
    assert(ol_compact_serialize(handle, serialized, written, &written) == 0);
    uint64_t roundtrip = 0;
    uint32_t roundtrip_root = 0, error = 0;
    int64_t offset = -1;
    assert(ol_compact_parse(serialized, (int64_t)written, 0, 256,
                           &roundtrip, &roundtrip_root, &error, &offset) == 0);
    free(serialized);
    ol_compact_free(roundtrip);
    ol_compact_free(handle);

    handle = parse("{\"plain\":\"value\",\"number\":1.5,\"escaped\":\"a\\u0062\"}",
                   OL_COMPACT_MATERIALIZE_SOURCE, &root);
    assert(ol_compact_object_lookup(handle, root, (const uint8_t *)"plain", 5,
                                  &value_kind, &payload, &found) == 0 && found == 1);
    uint64_t owned_buffer = 0, owned_size = 0;
    assert(ol_compact_serialize_alloc(handle, &owned_buffer, &owned_size) == 0);
    serialized = (uint8_t *)malloc((size_t)owned_size);
    assert(ol_compact_copy_owned_buffer(owned_buffer, serialized, owned_size) == 0);
    ol_compact_free_owned_buffer(owned_buffer);
    free(serialized);
    ol_compact_free(handle);

    handle = parse("{\"a\":1,\"\\u0061\":2}", 0, &root);
    assert(ol_compact_size(handle, root, &size) == 0 && size == 1);
    assert(ol_compact_object_lookup(handle, root, (const uint8_t *)"a", 1,
                                  &value_kind, &payload, &found) == 0);
    assert(found == 1 && value_kind == OL_COMPACT_INT && (int64_t)payload == 2);
    ol_compact_free(handle);

    const char *duplicate = "{\"a\":1,\"\\u0061\":2}";
    expect_rejected((const uint8_t *)duplicate, strlen(duplicate),
                    OL_COMPACT_REJECT_DUPLICATES, OL_COMPACT_DUPLICATE_KEY);
    expect_rejected((const uint8_t *)"[01]", 4, 0, OL_COMPACT_PARSE_ERROR);
    expect_rejected((const uint8_t *)"[1.]", 4, 0, OL_COMPACT_PARSE_ERROR);
    expect_rejected((const uint8_t *)"\"\\uD800\"", 8, 0, OL_COMPACT_PARSE_ERROR);
    const uint8_t bad_utf8[] = {'"', 0xC0, 0xAF, '"'};
    expect_rejected(bad_utf8, sizeof(bad_utf8), 0, OL_COMPACT_INVALID_UTF8);
    expect_limit("{\"a\":1}", 6, 0, 0, OL_COMPACT_DOCUMENT_TOO_LARGE);
    expect_limit("\"\\u4E2D\"", 0, 2, 0, OL_COMPACT_STRING_TOO_LARGE);
    expect_limit("{\"a\":[1,2]}", 0, 0, 10, OL_COMPACT_VALUE_TOO_LARGE);
    return 0;
}
