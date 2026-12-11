/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
#include "ol_json_yyjson.h"
#include "ol_json_compact.h"

#include <inttypes.h>
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static uint64_t parse_ok(const char *text, uint32_t flags, uint32_t mode) {
    uint64_t handle = 0;
    uint32_t error = 0;
    int64_t offset = -1;
    int32_t status = ol_yyjson_parse((const uint8_t *)text, (int64_t)strlen(text),
                                     flags, 256, mode, &handle, &error, &offset);
    if (status != OL_COMPACT_OK) {
        fprintf(stderr, "parse failed status=%d error=%u offset=%lld flags=%u mode=%u text=%s\n",
                status, error, (long long)offset, flags, mode, text);
    }
    assert(status == OL_COMPACT_OK);
    assert(error == OL_COMPACT_OK);
    assert(handle != 0);
    return handle;
}

static void expect_error(const uint8_t *text, size_t length, uint32_t flags,
                         uint32_t expected) {
    uint64_t handle = 0;
    uint32_t error = 0;
    int64_t offset = -1;
    int32_t status = ol_yyjson_parse(text, (int64_t)length, flags, 256,
                                     OL_YYJSON_DIRECT, &handle, &error, &offset);
    assert(status == (int32_t)expected);
    assert(error == expected);
    assert(handle == 0);
    assert(offset >= 0 || expected == OL_COMPACT_OUT_OF_MEMORY);
}

static void expect_limit(const char *text, int64_t max_bytes,
                         int64_t max_string_bytes, int64_t max_value_bytes,
                         uint32_t expected) {
    uint64_t handle = 0;
    uint32_t error = 0;
    int64_t offset = -1;
    int32_t status = ol_yyjson_parse_with_limits(
        (const uint8_t *)text, (int64_t)strlen(text), 0, 256,
        OL_YYJSON_DIRECT, max_bytes, max_string_bytes, max_value_bytes,
        &handle, &error, &offset);
    assert(status == (int32_t)expected);
    assert(error == expected);
    assert(handle == 0);
    assert(offset >= 0);
}

static char *serialize(uint64_t handle, uint64_t *size) {
    uint64_t buffer = 0;
    assert(ol_yyjson_serialize_alloc(handle, &buffer, size) == OL_COMPACT_OK);
    char *text = (char *)malloc((size_t)*size + 1u);
    assert(text != NULL);
    assert(ol_yyjson_copy_owned_buffer(buffer, (uint8_t *)text, *size) == OL_COMPACT_OK);
    text[*size] = '\0';
    ol_yyjson_free_owned_buffer(buffer);
    return text;
}

static void stats36(uint64_t handle, uint64_t stats[36]) {
    memset(stats, 0, 36u * sizeof(uint64_t));
    assert(ol_yyjson_stats(handle, stats, 36) == OL_COMPACT_OK);
}

static int32_t root_lookup_int(uint64_t handle, const char *key,
                               int64_t *out_value, uint32_t *out_found) {
    uint64_t root = 0, value_node = 0;
    int32_t status = ol_yyjson_root(handle, &root);
    if (status != OL_COMPACT_OK) return status;
    status = ol_yyjson_object_lookup(handle, root, (const uint8_t *)key,
                                    strlen(key), &value_node, out_found);
    if (status != OL_COMPACT_OK || *out_found == 0) return status;
    return ol_yyjson_get_int(handle, value_node, out_value);
}

static void test_negative_zero_text_and_tape(void) {
    const uint32_t strategies[] = {0, OL_YYJSON_NUMBER_LEGACY_RAW};
    const uint8_t expected_tape[] = {'Y', 'J', 'T', '1', OL_COMPACT_NUMBER,
                                    2, 0, 0, 0, '-', '0'};
    for (uint32_t mode = OL_YYJSON_DIRECT; mode <= OL_YYJSON_TRANSCODE; mode++) {
        for (size_t i = 0; i < sizeof(strategies) / sizeof(strategies[0]); i++) {
            uint64_t handle = parse_ok("-0", strategies[i], mode);
            uint64_t root = 0;
            uint32_t kind = 0;
            assert(ol_yyjson_root(handle, &root) == OL_COMPACT_OK);
            assert(ol_yyjson_kind(handle, root, &kind) == OL_COMPACT_OK);
            assert(kind == OL_COMPACT_NUMBER);
            uint8_t text[2];
            uint64_t written = 0;
            assert(ol_yyjson_copy_text(handle, root, text, sizeof(text), &written) ==
                   OL_COMPACT_OK);
            assert(written == sizeof(text) && memcmp(text, "-0", sizeof(text)) == 0);
            uint64_t tape_handle = 0, tape_size = 0;
            assert(ol_yyjson_export_tape_alloc(handle, &tape_handle, &tape_size) ==
                   OL_COMPACT_OK);
            assert(tape_size == sizeof(expected_tape));
            uint8_t tape[sizeof(expected_tape)];
            assert(ol_yyjson_copy_owned_buffer(tape_handle, tape, sizeof(tape)) ==
                   OL_COMPACT_OK);
            assert(memcmp(tape, expected_tape, sizeof(tape)) == 0);
            ol_yyjson_free_owned_buffer(tape_handle);
            ol_yyjson_free(handle);
        }
    }
}

static void test_modes_and_numbers(void) {
    const char *text = "{\"min\":-9223372036854775808,\"max\":9223372036854775807,"
                       "\"overflow\":9223372036854775808,\"decimal\":1.2300,\"exp\":1E-3,"
                       "\"s\":\"普通😀\",\"a\":[true,null]}";
    for (uint32_t mode = OL_YYJSON_DIRECT; mode <= OL_YYJSON_TRANSCODE; mode++) {
        uint64_t handle = parse_ok(text, OL_YYJSON_PRESERVE_NUMBERS, mode);
        uint64_t root = 0, root_size = 0;
        assert(ol_yyjson_root(handle, &root) == OL_COMPACT_OK);
        assert(ol_yyjson_size(handle, root, &root_size) == OL_COMPACT_OK);
        assert(root_size == 7);
        int64_t value = 0;
        uint32_t found = 0;
        assert(root_lookup_int(handle, "min", &value, &found) == OL_COMPACT_OK);
        assert(found == 1 && value == INT64_MIN);
        uint64_t size = 0;
        char *written = serialize(handle, &size);
        assert(strstr(written, "1.2300") != NULL);
        assert(strstr(written, "1E-3") != NULL);
        free(written);
        assert(ol_yyjson_traversal_checksum(handle) != 0);
        ol_yyjson_free(handle);
    }
}

static void test_number_strategies(void) {
    const char *mixed = "[0,-0,-9223372036854775808,9223372036854775807,"
                        "9223372036854775808,1.2300,1E-3]";
    uint64_t selective = parse_ok(mixed, 0, OL_YYJSON_DIRECT);
    uint64_t stats[36];
    stats36(selective, stats);
    assert(stats[21] == 4); /* negative zero, overflow, decimal, exponent */
    assert(stats[22] == strlen("-0") + strlen("9223372036854775808") +
                        strlen("1.2300") + strlen("1E-3"));
    assert(stats[24] == strlen(mixed) + 1u);
    assert(stats[25] == 3 && stats[26] == 4);
    uint64_t written_size = 0;
    char *written = serialize(selective, &written_size);
    assert(strstr(written, "9223372036854775808") != NULL);
    assert(strstr(written, "1.2300") != NULL);
    assert(strstr(written, "1E-3") != NULL);
    free(written);
    ol_yyjson_free(selective);

    uint64_t preserve = parse_ok(mixed, OL_YYJSON_PRESERVE_NUMBERS, OL_YYJSON_DIRECT);
    stats36(preserve, stats);
    assert(stats[21] == 7 && stats[24] == strlen(mixed) + 1u);
    written = serialize(preserve, &written_size);
    assert(strstr(written, "[0,-0,") != NULL);
    free(written);
    ol_yyjson_free(preserve);

    uint64_t all_int = parse_ok("[1,2,3,-4]", 0, OL_YYJSON_DIRECT);
    stats36(all_int, stats);
    assert(stats[11] == 0 && stats[24] == 0);
    ol_yyjson_free(all_int);
    char dense[2048];
    size_t dense_at = 0;
    dense[dense_at++] = '[';
    for (int i = 0; i < 256; i++) {
        if (i != 0) dense[dense_at++] = ',';
        dense[dense_at++] = '1';
    }
    dense[dense_at++] = ']';
    dense[dense_at] = '\0';
    uint64_t dispatched = parse_ok(dense, 0, OL_YYJSON_DIRECT);
    stats36(dispatched, stats);
    assert(stats[11] == 0 && stats[8] == 256);
    ol_yyjson_free(dispatched);

    dense[dense_at - 2] = '2';
    dense[dense_at - 1] = '.';
    dense[dense_at++] = '5';
    dense[dense_at++] = ']';
    dense[dense_at] = '\0';
    dispatched = parse_ok(dense, 0, OL_YYJSON_DIRECT);
    stats36(dispatched, stats);
    assert(stats[10] == OL_YYJSON_DIRECT && stats[21] == 1);
    written = serialize(dispatched, &written_size);
    assert(strcmp(written, dense) == 0);
    free(written);
    ol_yyjson_free(dispatched);

    uint64_t huge_exponent = parse_ok("1844674e07370", 0, OL_YYJSON_DIRECT);
    written = serialize(huge_exponent, &written_size);
    assert(strcmp(written, "1844674e07370") == 0);
    free(written);
    ol_yyjson_free(huge_exponent);

    uint64_t preserved_negative_zero = parse_ok("-0",
        OL_YYJSON_NUMBER_LEGACY_RAW,
        OL_YYJSON_DIRECT);
    written = serialize(preserved_negative_zero, &written_size);
    assert(strcmp(written, "-0") == 0);
    free(written);
    ol_yyjson_free(preserved_negative_zero);
}

static void test_replay_decimal_width(void) {
    char text[4096] = "[0";
    size_t length = 2;
    /* Exercise both sides of every signed decimal digit-width transition. */
    for (uint64_t power = 1; power <= UINT64_C(1000000000000000000); power *= 10) {
        for (uint64_t n = power - 1; n <= power + 1; n++) {
            int bytes = snprintf(text + length, sizeof(text) - length,
                                 ",%" PRIu64 ",-%" PRIu64, n, n);
            assert(bytes > 0 && (size_t)bytes < sizeof(text) - length);
            length += (size_t)bytes;
        }
    }
    const char tail[] = ",-9223372036854775808,9223372036854775807,"
        "-9223372036854775809,9223372036854775808,9999999999999999999,"
        "10000000000000000000,18446744073709551615,18446744073709551616,"
        "-0.00,0e+20,1E-999,1e999]";
    assert(sizeof(tail) <= sizeof(text) - length);
    memcpy(text + length, tail, sizeof(tail));
    length += sizeof(tail) - 1;
    for (uint32_t mode = OL_YYJSON_DIRECT; mode <= OL_YYJSON_TRANSCODE; mode++) {
        const uint32_t flags[] = {0, OL_YYJSON_REJECT_DUPLICATES,
                                 OL_YYJSON_REJECT_DUPLICATES | OL_YYJSON_PRESERVE_NUMBERS};
        for (size_t i = 0; i < sizeof(flags) / sizeof(flags[0]); i++) {
            uint64_t handle = parse_ok(text, flags[i], mode);
            uint64_t stats[36];
            stats36(handle, stats);
            assert(stats[25] == 116 && stats[26] == 11);
            assert(stats[21] == (i == 2 ? 127 : 11));
            uint64_t size;
            char *written = serialize(handle, &size);
            assert(size == length && memcmp(written, text, length) == 0);
            free(written);
            ol_yyjson_free(handle);
        }
    }
    uint64_t handle = parse_ok(" \r[-9223372036854775808\t,\n"
                               "1.00 ,18446744073709551616,\r-0 ]\n",
                               OL_YYJSON_REJECT_DUPLICATES, OL_YYJSON_DIRECT);
    uint64_t size;
    char *written = serialize(handle, &size);
    assert(strcmp(written, "[-9223372036854775808,1.00,18446744073709551616,-0]") == 0);
    free(written);
    ol_yyjson_free(handle);
}

static char *make_large_object(size_t fields) {
    size_t capacity = fields * 32u + 2u;
    char *text = (char *)malloc(capacity);
    assert(text != NULL);
    size_t at = 0;
    text[at++] = '{';
    for (size_t i = 0; i < fields; i++) {
        int count = snprintf(text + at, capacity - at, "%s\"k%zu\":%zu",
                             i == 0 ? "" : ",", i, i);
        assert(count > 0); at += (size_t)count;
    }
    text[at++] = '}'; text[at] = '\0';
    return text;
}

static void test_lookup_index_modes(void) {
    char *text = make_large_object(512);
    uint64_t stats[36];
    int64_t value = 0;
    uint32_t found = 0;
    uint64_t retained = parse_ok(text, OL_YYJSON_RETAIN_ROOT_INDEX, OL_YYJSON_DIRECT);
    stats36(retained, stats);
    assert(stats[27] != 0 && stats[28] == 1);
    assert(root_lookup_int(retained, "k511", &value, &found) == OL_COMPACT_OK);
    assert(found == 1 && value == 511);
    assert(root_lookup_int(retained, "absent", &value, &found) == OL_COMPACT_OK);
    assert(found == 0);
    ol_yyjson_free(retained);

    uint64_t lazy = parse_ok(text, OL_YYJSON_LAZY_ROOT_INDEX, OL_YYJSON_DIRECT);
    stats36(lazy, stats);
    assert(stats[28] == 0);
    assert(root_lookup_int(lazy, "k256", &value, &found) == OL_COMPACT_OK);
    assert(found == 1 && value == 256);
    stats36(lazy, stats);
    assert(stats[28] == 1 && stats[27] != 0);
    ol_yyjson_free(lazy);
    free(text);
}

static void test_sequential_navigation_reuses_direct_cursors(void) {
    char *text = make_large_object(512);
    uint64_t handle = parse_ok(text, 0, OL_YYJSON_DIRECT);
    uint64_t root = 0;
    assert(ol_yyjson_root(handle, &root) == OL_COMPACT_OK);
    ol_yyjson_test_reset_navigation_restarts();
    for (uint64_t index = 0; index < 512; index++) {
        uint64_t value = 0, key_size = 0, written = 0;
        char key[32];
        assert(ol_yyjson_object_entry(handle, root, index, &value, &key_size) == OL_COMPACT_OK);
        assert(key_size < sizeof(key));
        assert(ol_yyjson_copy_object_key(handle, root, index, (uint8_t *)key,
                                       sizeof(key), &written) == OL_COMPACT_OK);
        assert(written == key_size);
    }
    assert(ol_yyjson_test_navigation_restarts() == 1);
    ol_yyjson_free(handle);
    free(text);

    handle = parse_ok("[[0],[1],[2],[3],[4],[5],[6],[7]]", 0,
                      OL_YYJSON_DIRECT);
    assert(ol_yyjson_root(handle, &root) == OL_COMPACT_OK);
    ol_yyjson_test_reset_navigation_restarts();
    for (uint64_t index = 0; index < 8; index++) {
        uint64_t child = 0;
        assert(ol_yyjson_array_get(handle, root, index, &child) == OL_COMPACT_OK);
        assert(child != 0);
    }
    assert(ol_yyjson_test_navigation_restarts() == 1);
    ol_yyjson_free(handle);
}

static void test_duplicates(void) {
    const char *duplicate = "{\"a\":1,\"\\u0061\":2}";
    uint64_t handle = parse_ok(duplicate, 0, OL_YYJSON_DIRECT);
    int64_t value = 0;
    uint32_t found = 0;
    assert(root_lookup_int(handle, "a", &value, &found) == OL_COMPACT_OK);
    assert(found == 1 && value == 2);
    uint64_t size = 0;
    char *written = serialize(handle, &size);
    assert(strcmp(written, "{\"a\":2}") == 0);
    free(written);
    uint64_t stats[12] = {0};
    assert(ol_yyjson_stats(handle, stats, 12) == OL_COMPACT_OK);
    assert(stats[10] == OL_YYJSON_TRANSCODE);
    ol_yyjson_free(handle);
    expect_error((const uint8_t *)duplicate, strlen(duplicate),
                 OL_YYJSON_REJECT_DUPLICATES, OL_COMPACT_DUPLICATE_KEY);
    const char *nested = "[0,{\"a\":1,\"\\u0061\":2}]";
    expect_error((const uint8_t *)nested, strlen(nested),
                 OL_YYJSON_REJECT_DUPLICATES | OL_YYJSON_SEPARATE_VALIDATION,
                 OL_COMPACT_DUPLICATE_KEY);
}

static void test_array_validation_counts_scalars_and_preserves_depth(void) {
    const char *text = "[null,true,7,\"text\",18446744073709551616,[\"child\"],{\"key\":-0.500}]";
    uint64_t handle = parse_ok(text, 0, OL_YYJSON_DIRECT);
    uint64_t stats[36];
    stats36(handle, stats);
    assert(stats[6] == 10u); /* root, seven entries, one nested array item, one object value */
    assert(stats[7] == 1u);
    assert(stats[8] == 8u);
    assert(stats[9] == 3u); /* two strings and the oversized raw number */
    uint64_t size = 0;
    char *written = serialize(handle, &size);
    assert(size == strlen(text) && strcmp(written, text) == 0);
    free(written);
    ol_yyjson_free(handle);

    const struct {
        const char *text;
        int64_t max_depth;
        int32_t result;
    } cases[] = {
        /* Depth counts containers only: scalars do not consume a level. */
        {"[]", 1, OL_COMPACT_OK},
        {"[0]", 1, OL_COMPACT_OK},
        {"[[0]]", 1, OL_COMPACT_MAX_DEPTH},
        {"[1,[]]", 2, OL_COMPACT_OK},
        {"[1,[true]]", 2, OL_COMPACT_OK},
        {"[1,[true]]", 1, OL_COMPACT_MAX_DEPTH},
        {"[1,[true]]", 3, OL_COMPACT_OK}
    };
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        uint32_t error = OL_COMPACT_OK;
        int64_t offset = -1;
        assert(ol_yyjson_parse((const uint8_t *)cases[i].text, (int64_t)strlen(cases[i].text),
                              0, cases[i].max_depth, OL_YYJSON_DIRECT, &handle, &error, &offset)
               == cases[i].result);
        assert(error == (uint32_t)cases[i].result);
        if (error == OL_COMPACT_OK) {
            assert(handle != 0);
            ol_yyjson_free(handle);
        } else {
            assert(handle == 0 && offset == 0);
        }
    }
}

static void test_errors(void) {
    static const uint8_t invalid_utf8[] = {'{','"','x','"',':','"',0xff,'"','}'};
    expect_error(invalid_utf8, sizeof(invalid_utf8), 0, OL_COMPACT_INVALID_UTF8);
    expect_error((const uint8_t *)"[01]", 4, 0, OL_COMPACT_PARSE_ERROR);
    expect_error((const uint8_t *)"[1]x", 4, 0, OL_COMPACT_PARSE_ERROR);
    expect_error((const uint8_t *)"[1", 2, 0, OL_COMPACT_PARSE_ERROR);
    expect_limit("{\"a\":1}", 6, 0, 0, OL_COMPACT_DOCUMENT_TOO_LARGE);
    expect_limit("\"\\u4E2D\"", 0, 2, 0, OL_COMPACT_STRING_TOO_LARGE);
    expect_limit("{\"a\":[1,2]}", 0, 0, 10, OL_COMPACT_VALUE_TOO_LARGE);
}

static void test_span_source_limit(void) {
    /* Admission must reject without reading beyond this single byte,
       even when the configured limits would normally require a scan. */
    const uint8_t input = ' ';
    const int64_t too_large = (int64_t)UINT32_MAX + 1;
    const uint32_t modes[] = {OL_YYJSON_DIRECT, OL_YYJSON_TRANSCODE};
    const struct {
        uint32_t flags;
        int64_t max_bytes, max_string_bytes, offset;
        uint32_t expected;
    } cases[] = {
        {OL_YYJSON_SPAN_TAPE, 0, 0, UINT32_MAX, OL_COMPACT_DOCUMENT_TOO_LARGE},
        {OL_YYJSON_SPAN_TAPE, 0, 1, UINT32_MAX, OL_COMPACT_DOCUMENT_TOO_LARGE},
        {OL_YYJSON_SPAN_TAPE, too_large, 1, UINT32_MAX, OL_COMPACT_DOCUMENT_TOO_LARGE},
        {OL_YYJSON_SPAN_TAPE, 12, 1, 12, OL_COMPACT_DOCUMENT_TOO_LARGE},
        {OL_YYJSON_SPAN_TAPE, -1, 1, 0, OL_COMPACT_PARSE_ERROR},
        {0, 12, 1, 12, OL_COMPACT_DOCUMENT_TOO_LARGE}
    };
    for (size_t mode = 0; mode < sizeof(modes) / sizeof(modes[0]); mode++) {
        uint64_t handle = UINT64_MAX;
        uint32_t error = OL_COMPACT_OK;
        int64_t offset = -1;
        assert(ol_yyjson_parse(&input, too_large, OL_YYJSON_SPAN_TAPE, 256, modes[mode],
                   &handle, &error, &offset) == OL_COMPACT_DOCUMENT_TOO_LARGE);
        assert(handle == 0 && error == OL_COMPACT_DOCUMENT_TOO_LARGE && offset == UINT32_MAX);
        for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
            handle = UINT64_MAX;
            error = OL_COMPACT_OK;
            offset = -1;
            assert(ol_yyjson_parse_with_limits(&input, too_large, cases[i].flags, 256,
                       modes[mode], cases[i].max_bytes, cases[i].max_string_bytes, 0,
                       &handle, &error, &offset) == (int32_t)cases[i].expected);
            assert(handle == 0 && error == cases[i].expected && offset == cases[i].offset);
        }
    }
}

static void test_close_loop(void) {
    for (int i = 0; i < 1000; i++) {
        uint64_t direct = parse_ok("{\"x\":1}", 0, OL_YYJSON_DIRECT);
        uint64_t transcode = parse_ok("{\"x\":1}", 0, OL_YYJSON_TRANSCODE);
        ol_yyjson_free(direct);
        ol_yyjson_free(transcode);
    }
}
static void test_stats_prefix_abi_layout(void) {
    const char *text = "[9223372036854775808,1.2300,1E-3]";
    uint64_t handle = parse_ok(text, 0, OL_YYJSON_DIRECT);
    uint64_t stats[36];

    for (uint32_t i = 0; i < 36u; i++) stats[i] = UINT64_MAX;
    assert(ol_yyjson_stats(handle, stats, 11u) == OL_COMPACT_BOUNDS_ERROR);
    for (uint32_t i = 0; i < 36u; i++) assert(stats[i] == UINT64_MAX);

    assert(ol_yyjson_stats(handle, stats, 12u) == OL_COMPACT_OK);
    /* Frozen public ABI positions, independent of implementation slot names. */
    assert(stats[0] > 0u);
    assert(stats[1] >= stats[0]);
    assert(stats[2] >= stats[1]);
    assert(stats[3] == 0u);
    assert(stats[4] > 0u);
    assert(stats[5] >= stats[4]);
    assert(stats[6] == 4u);
    assert(stats[7] == 0u);
    assert(stats[8] == 3u);
    assert(stats[9] == 0u);
    assert(stats[10] == OL_YYJSON_DIRECT);
    assert(stats[11] == 0u);
    for (uint32_t i = 12u; i < 36u; i++) assert(stats[i] == UINT64_MAX);

    for (uint32_t i = 0; i < 36u; i++) stats[i] = UINT64_MAX;
    assert(ol_yyjson_stats(handle, stats, 14u) == OL_COMPACT_OK);
    assert(stats[12] == 0u);
    assert(stats[13] == 0u);
    for (uint32_t i = 14u; i < 36u; i++) assert(stats[i] == UINT64_MAX);

    for (uint32_t i = 0; i < 36u; i++) stats[i] = UINT64_MAX;
    assert(ol_yyjson_stats(handle, stats, 36u) == OL_COMPACT_OK);
    assert(stats[20] == 1u);
    assert(stats[21] == 3u);
    assert(stats[22] == strlen("9223372036854775808") +
                        strlen("1.2300") + strlen("1E-3"));
    assert(stats[23] == strlen(text));
    assert(stats[24] == strlen(text) + 1u);
    assert(stats[25] == 0u);
    assert(stats[26] == 3u);
    for (uint32_t i = 27u; i <= 33u; i++) assert(stats[i] == 0u);
    assert(stats[34] == strlen(text) + 1u);
    assert(stats[35] == 0u);

    uint64_t written_size = 0;
    char *written = serialize(handle, &written_size);
    assert(strcmp(written, text) == 0);
    free(written);
    ol_yyjson_free(handle);
}

int main(void) {
    test_negative_zero_text_and_tape();
    test_replay_decimal_width();
    test_stats_prefix_abi_layout();
    test_modes_and_numbers();
    test_number_strategies();
    test_lookup_index_modes();
    test_sequential_navigation_reuses_direct_cursors();
    test_duplicates();
    test_array_validation_counts_scalars_and_preserves_depth();
    test_errors();
    test_span_source_limit();
    test_close_loop();
    puts("yjson yyjson targeted tests passed");
    return 0;
}
