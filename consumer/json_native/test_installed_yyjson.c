#include "ol_json_yyjson.h"

#include <stdint.h>
#include <stdio.h>
#include <string.h>

#ifdef OL_COLINK
#include "yyjson.h"
extern uint32_t ol_vendor_yyjson_version(void);
#endif

int main(void) {
    static const uint8_t input[] = "18446744073709551616.00e1000000000";
    uint8_t output[sizeof(input)] = {0};
    uint64_t handle = 0;
    uint64_t root = 0;
    uint64_t written = 0;
    uint32_t error = 0;
    int64_t offset = 0;
#ifdef OL_COLINK
    if (yyjson_version() != 0x000b01u || ol_vendor_yyjson_version() != 0x000c00u) {
        fputs("two independently bound yyjson versions required\n", stderr);
        return 1;
    }
    yyjson_doc *prior = yyjson_read("[42]", 4, 0);
    if (prior == NULL || yyjson_get_int(yyjson_arr_get_first(yyjson_doc_get_root(prior))) != 42) {
        yyjson_doc_free(prior);
        return 1;
    }
    yyjson_doc_free(prior);
#endif
    if (ol_yyjson_parse(input, sizeof(input) - 1, OL_YYJSON_PRESERVE_NUMBERS, 16, OL_YYJSON_DIRECT,
                        &handle, &error, &offset) != 0) {
        fprintf(stderr, "installed yyjson rejected a valid number: %u at %lld\n", error, (long long)offset);
        return 1;
    }
    int result = ol_yyjson_root(handle, &root) == 0 &&
        ol_yyjson_copy_text(handle, root, output, sizeof(output), &written) == 0 &&
        written == sizeof(input) - 1 && memcmp(input, output, sizeof(input) - 1) == 0;
    ol_yyjson_free(handle);
    if (!result) {
        fputs("installed yyjson changed the number lexeme\n", stderr);
        return 1;
    }
    puts("PASS installed yyjson C ABI");
    return 0;
}
