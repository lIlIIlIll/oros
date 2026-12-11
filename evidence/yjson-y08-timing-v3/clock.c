#define _GNU_SOURCE
#include "slot.h"
#include <dlfcn.h>
#include <link.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <sys/stat.h>

static struct slot *window;
static uint64_t base;
static int (*original)(clockid_t, struct timespec *);

static int executable(struct dl_phdr_info *image, size_t size, void *data) {
    (void)size;
    (void)data;
    if (image->dlpi_name[0]) return 0;
    base = image->dlpi_addr;
    unsigned matches = 0;
    for (unsigned i = 0; i < image->dlpi_phnum; ++i) {
        const ElfW(Phdr) *p = &image->dlpi_phdr[i];
        if (p->p_type != PT_LOAD || !(p->p_flags & PF_X)) continue;
        if (window->first_pc >= p->p_vaddr && window->first_pc - p->p_vaddr < p->p_memsz) matches |= 1;
        if (window->second_pc >= p->p_vaddr && window->second_pc - p->p_vaddr < p->p_memsz) matches |= 2;
    }
    return matches == 3;
}

__attribute__((constructor)) static void setup(void) {
    struct stat st;
    if (fstat(WINDOW_FD, &st) || st.st_size != sizeof(*window)) _Exit(121);
    window = mmap(NULL, sizeof(*window), PROT_READ | PROT_WRITE, MAP_SHARED, WINDOW_FD, 0);
    if (window == MAP_FAILED || !window->primer_bound || !exact_cpu(PRIME_CPU) || !memory_bound() ||
        dl_iterate_phdr(executable, NULL) != 1 || close(WINDOW_FD)) _Exit(122);
    original = dlsym(RTLD_NEXT, "clock_gettime");
    if (!original) _Exit(123);
    window->child_bound = 1;
}

int clock_gettime(clockid_t id, struct timespec *value) {
    if (!original) return (int)syscall(SYS_clock_gettime, id, value);
    int rc = original(id, value);
    if (rc == 0 && id == CLOCK_MONOTONIC) {
        uint64_t pc = (uintptr_t)__builtin_return_address(0) - base;
        if (pc == window->first_pc || pc == window->second_pc) {
            uint64_t hit = atomic_fetch_add_explicit(&window->hits, 1, memory_order_relaxed);
            if (hit == 0) {
                window->begin_pc = pc;
                atomic_store_explicit(&window->begin, ns(*value), memory_order_release);
            } else if (hit == 1) {
                window->end_pc = pc;
                atomic_store_explicit(&window->end, ns(*value), memory_order_release);
            }
        }
    }
    return rc;
}
