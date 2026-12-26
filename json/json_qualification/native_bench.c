#define _POSIX_C_SOURCE 200809L
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#ifdef OROS_NATIVE_BENCH
#include "ol_json_compact.h"
#include "ol_json_yyjson.h"
#define C_PARSE ol_compact_parse
#define C_FREE ol_compact_free
#define C_SIZE ol_compact_size
#define C_AT ol_compact_array_get
#define C_INT ol_compact_get_int
#define Y_PARSE ol_yyjson_parse
#define Y_FREE ol_yyjson_free
#define Y_ROOT ol_yyjson_root
#define Y_SIZE ol_yyjson_size
#define Y_AT ol_yyjson_array_get
#define Y_INT ol_yyjson_get_int
#define DIRECT OL_YYJSON_DIRECT
#else
#include "yjson_compact.h"
#include "yjson_yyjson.h"
#define C_PARSE YJ_Compact_Parse
#define C_FREE YJ_Compact_Free
#define C_SIZE YJ_Compact_Size
#define C_AT YJ_Compact_ArrayGet
#define C_INT YJ_Compact_GetInt
#define Y_PARSE YJ_Yyjson_Parse
#define Y_FREE YJ_Yyjson_Free
#define Y_ROOT YJ_Yyjson_Root
#define Y_SIZE YJ_Yyjson_Size
#define Y_AT YJ_Yyjson_ArrayGet
#define Y_INT YJ_Yyjson_GetInt
#define DIRECT YJ_YYJSON_DIRECT
#endif

static void require(int success) {
    if (!success) {
        fputs("native benchmark: invalid input or unequal native work\n", stderr);
        exit(1);
    }
}

typedef uint64_t (*work)(const uint8_t *, int64_t);

static uint64_t custom(const uint8_t *bytes, int64_t length) {
    uint64_t doc, size, hash = UINT64_C(14695981039346656037);
    uint32_t root, error;
    int64_t offset;
    require(C_PARSE(bytes, length, 0, 16, &doc, &root, &error, &offset) == 0);
    require(C_SIZE(doc, root, &size) == 0 && size == 4096);
    for (uint64_t i = 0; i < size; i++) {
        uint32_t node;
        int64_t value;
        require(C_AT(doc, root, i, &node) == 0);
        require(C_INT(doc, node, &value) == 0);
        hash = (hash ^ (uint64_t)value) * UINT64_C(1099511628211);
    }
    C_FREE(doc);
    return hash;
}

static uint64_t yyjson(const uint8_t *bytes, int64_t length) {
    uint64_t doc, root, size, hash = UINT64_C(14695981039346656037);
    uint32_t error;
    int64_t offset;
    require(Y_PARSE(bytes, length, 0, 16, DIRECT, &doc, &error, &offset) == 0);
    require(Y_ROOT(doc, &root) == 0);
    require(Y_SIZE(doc, root, &size) == 0 && size == 4096);
    for (uint64_t i = 0; i < size; i++) {
        uint64_t node;
        int64_t value;
        require(Y_AT(doc, root, i, &node) == 0);
        require(Y_INT(doc, node, &value) == 0);
        hash = (hash ^ (uint64_t)value) * UINT64_C(1099511628211);
    }
    Y_FREE(doc);
    return hash;
}

static uint64_t ns(void) {
    struct timespec time;
    require(clock_gettime(CLOCK_MONOTONIC, &time) == 0);
    return (uint64_t)time.tv_sec * UINT64_C(1000000000) + (uint64_t)time.tv_nsec;
}

int main(int argc, char **argv) {
    require(argc == 4);
    const work run = strcmp(argv[1], "custom-parse") == 0 ? custom : yyjson;
    require(run == custom || strcmp(argv[1], "yyjson-parse") == 0);
    char *end;
    const uint64_t repetitions = strtoull(argv[3], &end, 10);
    require(repetitions > 0 && *end == '\0');
    FILE *input = fopen(argv[2], "rb");
    require(input != NULL && fseek(input, 0, SEEK_END) == 0);
    const long length = ftell(input);
    require(length > 0 && length < 128 * 1024 && fseek(input, 0, SEEK_SET) == 0);
    uint8_t *bytes = malloc((size_t)length);
    require(bytes != NULL && fread(bytes, 1, (size_t)length, input) == (size_t)length);
    require(fclose(input) == 0);
    const uint64_t guard = custom(bytes, length);
    require(guard == yyjson(bytes, length));
    for (int i = 0; i < 8; i++) require(run(bytes, length) == guard);
    uint64_t combined = 0;
    const uint64_t start = ns();
    for (uint64_t i = 0; i < repetitions; i++) combined += run(bytes, length);
    const uint64_t elapsed = ns() - start;
    free(bytes);
    printf("%s\t%" PRIu64 "\t%" PRIu64 "\t%" PRIu64 "\t%" PRIu64 "\n",
           argv[1], repetitions, elapsed, guard, combined);
    return 0;
}
