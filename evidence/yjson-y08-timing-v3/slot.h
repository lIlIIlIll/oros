#ifndef OROS_Y08_V3_SLOT_H
#define OROS_Y08_V3_SLOT_H

#include <linux/mempolicy.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdint.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

#define WINDOW_FD 198
#define NS_PER_MS UINT64_C(1000000)
#define PRIME_CPU 36
#define OBSERVER_CPU 37
#define MEMORY_NODE 1

struct slot {
    uint64_t first_pc, second_pc;
    uint64_t idle_start, idle_end, spin_start, spin_end;
    uint64_t cpu_start, cpu_end, exec_mark, primer_bound, child_bound;
    _Atomic uint64_t hits;
    _Atomic uint64_t begin, end;
    uint64_t begin_pc, end_pc;
};

_Static_assert(sizeof(struct slot) == 16 * sizeof(uint64_t), "slot wire layout");
_Static_assert(ATOMIC_LONG_LOCK_FREE == 2, "timer slots must be lock-free");

static inline uint64_t ns(struct timespec t) {
    return (uint64_t)t.tv_sec * UINT64_C(1000000000) + (uint64_t)t.tv_nsec;
}

static inline int exact_cpu(int cpu) {
    cpu_set_t mask;
    return sched_getaffinity(0, sizeof(mask), &mask) == 0 && CPU_COUNT(&mask) == 1 && CPU_ISSET(cpu, &mask);
}

static inline int memory_bound(void) {
    int mode = -1;
    unsigned long mask = 0;
    return syscall(SYS_get_mempolicy, &mode, &mask, sizeof(mask) * 8, NULL, 0UL) == 0 &&
        mode == MPOL_BIND && mask == (1UL << MEMORY_NODE);
}

#endif
