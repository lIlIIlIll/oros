#define _GNU_SOURCE
#include "slot.h"
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

static void require(int okay, const char *stage) {
    if (!okay) {
        fprintf(stderr, "primer: %s failed (%d)\n", stage, errno);
        exit(120);
    }
}

static int descriptor(const char *text) {
    char *end;
    const long n = strtol(text, &end, 10);
    require(n >= 3 && n <= INT_MAX && end != text && !*end, "descriptor");
    return (int)n;
}

static uint64_t stamp(clockid_t id) {
    struct timespec ts;
    require(clock_gettime(id, &ts) == 0, "clock");
    return ns(ts);
}

int main(int argc, char **argv) {
    require(argc == 8, "arguments");
    const int original = descriptor(argv[1]);
    const int handoff = descriptor(argv[2]);
    const int instrumented = strcmp(argv[3], "-") != 0;
    require(original != handoff && handoff != WINDOW_FD, "descriptor collision");
    if (original != WINDOW_FD) {
        require(dup2(original, WINDOW_FD) == WINDOW_FD, "slot inheritance");
        require(close(original) == 0, "close original");
    }
    require(fcntl(WINDOW_FD, F_SETFD, instrumented ? 0 : FD_CLOEXEC) == 0, "slot flags");
    require(fcntl(handoff, F_SETFD, FD_CLOEXEC) == 0, "handoff flags");
    struct slot *s = mmap(NULL, sizeof(*s), PROT_READ | PROT_WRITE, MAP_SHARED, WINDOW_FD, 0);
    require(s != MAP_FAILED, "slot mapping");
    require(!getenv("LD_PRELOAD") && (!instrumented || setenv("LD_PRELOAD", argv[3], 1) == 0), "preload");
    cpu_set_t mask;
    CPU_ZERO(&mask);
    CPU_SET(PRIME_CPU, &mask);
    require(sched_setaffinity(0, sizeof(mask), &mask) == 0 && exact_cpu(PRIME_CPU), "CPU binding");
    unsigned long node = 1UL << MEMORY_NODE;
    require(syscall(SYS_set_mempolicy, MPOL_BIND, &node, sizeof(node) * 8) == 0 && memory_bound(), "NUMA binding");
    s->primer_bound = 1;
    s->idle_start = stamp(CLOCK_MONOTONIC);
    const uint64_t wake = s->idle_start + 40 * NS_PER_MS;
    const struct timespec target = {.tv_sec = wake / 1000000000, .tv_nsec = wake % 1000000000};
    int rc;
    do {
        rc = clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &target, NULL);
    } while (rc == EINTR);
    require(rc == 0, "idle sleep");
    s->idle_end = stamp(CLOCK_MONOTONIC);
    require(s->idle_end >= wake && s->idle_end - s->idle_start <= 45 * NS_PER_MS, "idle bounds");
    uint64_t state = 1;
    s->spin_start = stamp(CLOCK_MONOTONIC);
    s->cpu_start = stamp(CLOCK_THREAD_CPUTIME_ID);
    do {
        for (unsigned i = 0; i < 64; ++i) {
            state = state * UINT64_C(6364136223846793005) + 1;
            __asm__ __volatile__("" : "+r"(state));
        }
        s->cpu_end = stamp(CLOCK_THREAD_CPUTIME_ID);
    } while (s->cpu_end - s->cpu_start < 40 * NS_PER_MS);
    s->spin_end = stamp(CLOCK_MONOTONIC);
    require(s->cpu_end - s->cpu_start <= 41 * NS_PER_MS && s->spin_end - s->spin_start <= 60 * NS_PER_MS,
            "spin bounds");
    s->exec_mark = stamp(CLOCK_MONOTONIC);
    require(s->exec_mark - s->spin_end <= 2 * NS_PER_MS, "pre-exec bounds");
#ifdef Y08_SYNTHETIC_DELAY
    const struct timespec injected = {.tv_nsec = 15 * NS_PER_MS};
    require(nanosleep(&injected, NULL) == 0, "synthetic exec delay");
#endif
    execv(argv[4], argv + 4);
    require(0, "exec");
    return 120;
}
