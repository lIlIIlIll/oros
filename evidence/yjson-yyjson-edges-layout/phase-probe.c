#define _POSIX_C_SOURCE 200809L
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include "ol_json_yyjson.h"
extern int32_t __real_ol_yyjson_parse(const uint8_t *, int64_t, uint32_t, int64_t, uint32_t, uint64_t *, uint32_t *, int64_t *);
extern void __real_ol_yyjson_free(uint64_t);
static uint64_t parse_end, parse_ns, walk_ns, free_ns, count;
static inline uint64_t ns(void) {
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC, &t) != 0) abort();
    return (uint64_t)t.tv_sec * UINT64_C(1000000000) + (uint64_t)t.tv_nsec;
}
int32_t __wrap_ol_yyjson_parse(const uint8_t *p, int64_t n, uint32_t flags, int64_t depth, uint32_t mode, uint64_t *doc, uint32_t *err, int64_t *offset) {
    uint64_t start = ns();
    int32_t status = __real_ol_yyjson_parse(p,n,flags,depth,mode,doc,err,offset);
    uint64_t end = ns();
    if (++count > 9) parse_ns += end - start;
    parse_end = end;
    return status;
}
void __wrap_ol_yyjson_free(uint64_t doc) {
    uint64_t start=ns();
    __real_ol_yyjson_free(doc);
    uint64_t end=ns();
    if (count > 9) { walk_ns += start - parse_end; free_ns += end - start; }
}
__attribute__((destructor)) static void report(void) {
    printf("phase\t%" PRIu64 "\t%" PRIu64 "\t%" PRIu64 "\t%" PRIu64 "\n", count-9,parse_ns,walk_ns,free_ns);
}
