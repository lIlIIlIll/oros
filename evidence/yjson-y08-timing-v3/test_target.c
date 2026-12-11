#define _GNU_SOURCE
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

extern int first_clock(clockid_t, struct timespec *);
extern int second_clock(clockid_t, struct timespec *);

/* Fixed return addresses for the recorder's synthetic same/different-PC tests. */
__asm__(
    ".text\n.globl first_clock, first_return\n.type first_clock,@function\n"
    "first_clock:\nsubq $8,%rsp\ncall clock_gettime@PLT\n"
    "first_return:\naddq $8,%rsp\nret\n.size first_clock,.-first_clock\n"
    ".globl second_clock, second_return\n.type second_clock,@function\n"
    "second_clock:\nsubq $8,%rsp\ncall clock_gettime@PLT\n"
    "second_return:\naddq $8,%rsp\nret\n.size second_clock,.-second_clock\n");

static uint64_t ns(struct timespec t) {
    return (uint64_t)t.tv_sec * UINT64_C(1000000000) + (uint64_t)t.tv_nsec;
}

int main(int argc, char **argv) {
    if (argc != 4) return 1;
    struct timespec begin,end;
    if (first_clock(CLOCK_MONOTONIC, &begin)) return 2;
    if (!strcmp(argv[1], "hold")) {
        puts("start");
        fflush(stdout);
        for (;;) pause();
    }
    if (!strcmp(argv[1], "same")) {
        if (first_clock(CLOCK_MONOTONIC, &end)) return 3;
    } else if (second_clock(CLOCK_MONOTONIC, &end)) {
        return 3;
    }
    if (ns(end) <= ns(begin)) return 4;
    printf("%" PRIu64 "\n", ns(end)-ns(begin));
    return 0;
}
