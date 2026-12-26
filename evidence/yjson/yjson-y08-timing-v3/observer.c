#define _GNU_SOURCE
#include "slot.h"
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <limits.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>

static volatile sig_atomic_t stopped;
static void finish(int signo) { (void)signo; stopped = 1; }
static uint64_t now(void) {
    struct timespec time;
    if (clock_gettime(CLOCK_MONOTONIC, &time)) exit(124);
    return ns(time);
}

int main(int argc, char **argv) {
    if (argc != 2) return 124;
    char *parameter_end;
    const long ready_fd = strtol(argv[1], &parameter_end, 10);
    if (ready_fd < 3 || ready_fd > INT_MAX || parameter_end == argv[1] || *parameter_end) return 124;
    int ready = (int)ready_fd;
    cpu_set_t cpus;
    CPU_ZERO(&cpus);
    CPU_SET(OBSERVER_CPU, &cpus);
    if (sched_setaffinity(0, sizeof(cpus), &cpus) || !exact_cpu(OBSERVER_CPU)) return 124;
    const int fd = open("/sys/devices/system/cpu/cpu36/cpufreq/scaling_cur_freq", O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 125;
    struct sigaction action = {.sa_handler = finish};
    if (sigemptyset(&action.sa_mask) || sigaction(SIGTERM, &action, NULL) || setvbuf(stdout, NULL, _IOLBF, 0)) return 126;
    if (puts("tick\tscheduled_ns\tread_begin_ns\tread_end_ns\tkhz") == EOF) return 126;
    const uint64_t origin = now();
    for (uint64_t tick = 0; !stopped; ++tick) {
        const uint64_t target = origin + tick * NS_PER_MS;
        struct timespec deadline = {.tv_sec = target / 1000000000, .tv_nsec = target % 1000000000};
        int rc = clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &deadline, NULL);
        if (stopped) break;
        if (rc) return 127;
        const uint64_t start = now();
        if (start - target >= NS_PER_MS) {
            if (printf("%" PRIu64 "\t%" PRIu64 "\t-\t-\tskip\n", tick, target) < 0) return 126;
            continue;
        }
        char raw[64];
        const ssize_t count = pread(fd, raw, sizeof(raw) - 1, 0);
        const uint64_t end = now();
        if (count > 0) raw[count] = '\0';
        char *tail = raw;
        const long khz = count > 0 ? strtol(raw, &tail, 10) : 0;
        if (khz > 0 && tail != raw && *tail == '\n' && tail[1] == 0) {
            if (printf("%" PRIu64 "\t%" PRIu64 "\t%" PRIu64 "\t%" PRIu64 "\t%ld\n", tick, target, start, end, khz) < 0) return 126;
            if (ready >= 0) {
                if (write(ready, "1", 1) != 1 || close(ready)) return 126;
                ready = -1;
            }
        } else if (printf("%" PRIu64 "\t%" PRIu64 "\t%" PRIu64 "\t%" PRIu64 "\terror\n", tick, target, start, end) < 0) return 126;
    }
    return close(fd) != 0;
}
