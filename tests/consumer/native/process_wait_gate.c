#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <sys/types.h>
#include <sys/prctl.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

/* Private to the qualification process. Only ol_process.c redirects waitpid
 * here; with no selected PID the ordinary call (including other test linker
 * interposition) runs unchanged. No watchdog may count as a gate release.
 *
 * One *generation* is selectable at a time. Arming after the previous
 * generation was released starts a fresh one and clears its counters, so an
 * assertion can never read a parked state or a reap count left over from an
 * earlier round. `selected == -1` means "the next waitpid", which needs no
 * PID knowledge when the engine owns the only child. */
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t cv = PTHREAD_COND_INITIALIZER;
static pid_t selected; /* 0 idle, -1 the next waitpid, >0 exactly that PID */
static int held, released, reaps;
/* One-shot: this generation's real waitpid consumes the PID and then reports
 * ECHILD, exactly as a host that had reaped it would. The PID is genuinely
 * gone from the engine's perspective; nothing is faked about the reap. */
static int lie_echild;
/* One-shot: this generation's owner reaps the PID before the engine's own
 * waitid runs, so waitid sees ECHILD with no exit ever sealed. That is exactly
 * a host that had already reaped it: the PID is really gone and only the
 * ownership failure is reported. */
static int steal_before;
static int stolen, retries;
/* A healthy PID is already parked. Select the next different PID and let a
 * competing owner consume it before the engine's own waitid. */
static int steal_other, other_reaps;

/* Only the explicitly armed run contributes to the ordered control trace. */
static int tool_events[6];
static int tool_recording;
static int tool_park, tool_entered;

void ol_test_tool_park(void) {
    pthread_mutex_lock(&mu);
    tool_entered = 0;
    tool_park = 1;
    pthread_mutex_unlock(&mu);
}

void ol_test_tool_entered(void) {
    pthread_mutex_lock(&mu);
    while (!tool_entered) pthread_cond_wait(&cv, &mu);
    pthread_mutex_unlock(&mu);
}

void ol_test_tool_event(int event) {
    pthread_mutex_lock(&mu);
    if (event == 6 && tool_park) {
        tool_entered = 1;
        pthread_cond_broadcast(&cv);
        while (tool_park) pthread_cond_wait(&cv, &mu);
    } else if (event == 7) {
        tool_park = 0;
        pthread_cond_broadcast(&cv);
    } else if (tool_recording && event >= 1 && event <= 4) {
        if (event <= 2 && tool_events[3]) tool_events[5]++;
        tool_events[event]++;
        fprintf(stderr, "[tool-control] event=%d count=%d\n", event, tool_events[event]);
    }
    pthread_mutex_unlock(&mu);
}

int32_t ol_test_tool_counter(int32_t event) {
    pthread_mutex_lock(&mu);
    if (!event) tool_recording = 1;
    if (event == 5) tool_recording = 0;
    int count = tool_events[event];
    pthread_mutex_unlock(&mu);
    return count;
}

int32_t ol_test_tool_subreaper(void) {
    return prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0);
}

/* Reap only the fixture's own adopted child. The escaped session is never
 * targeted by production supervision. */
int32_t ol_test_tool_collect(const char *path, int32_t escaped) {
    pid_t pid;
    int status;
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return -1;
    ssize_t n = read(fd, &pid, sizeof(pid));
    close(fd);
    if (n != sizeof(pid) || pid <= 1) return -2;
    pid_t result = waitpid(pid, &status, WNOHANG);
    if (result < 0) return -3;
    if (result == 0) {
        if (escaped && kill(pid, SIGKILL) != 0) return -4;
        do { result = waitpid(pid, &status, 0); } while (result < 0 && errno == EINTR);
    }
    return result == pid && WIFSIGNALED(status) ? WTERMSIG(status) : -5;
}

static int arm_generation(pid_t pid) {
    pthread_mutex_lock(&mu);
    int status = (selected != 0 && !released) ? -EBUSY : 0;
    if (status == 0) {
        selected = pid;
        held = 0;
        released = 0;
        reaps = 0;
        lie_echild = 0;
        steal_before = 0;
        stolen = retries = 0;
        steal_other = other_reaps = 0;
    }
    pthread_mutex_unlock(&mu);
    return status;
}

int ol_test_wait_gate_arm(int pid) {
    return pid <= 0 ? -EINVAL : arm_generation(pid);
}

/* The engine owns every child of its own private driver, so "the next real
 * waitpid" is this scenario's original PID without reading any fixture file. */
int ol_test_wait_gate_arm_any(void) {
    return arm_generation(-1);
}

/* Arms the selected generation to lose the PID after really consuming it. */
int ol_test_wait_gate_lie_echild(void) {
    pthread_mutex_lock(&mu);
    int status = selected == 0 ? -EINVAL : 0;
    if (status == 0) lie_echild = 1;
    pthread_mutex_unlock(&mu);
    return status;
}

/*
 * Arms the selected generation to lose the PID *before* the engine's waitid:
 * the gate reaps it for real and then reports ECHILD, so no exit is ever
 * sealed and the public observation can only be the ownership failure.
 */
int ol_test_wait_gate_steal_before(void) {
    pthread_mutex_lock(&mu);
    int status = selected == 0 ? -EINVAL : 0;
    if (status == 0) steal_before = 1;
    pthread_mutex_unlock(&mu);
    return status;
}

int ol_test_wait_steal_sibling(void) {
    pthread_mutex_lock(&mu);
    int ok = selected > 0 && held && !released && !steal_other && !other_reaps;
    if (ok) steal_other = 1;
    pthread_mutex_unlock(&mu);
    return ok;
}

int ol_test_wait_sibling_reaps(void) {
    pthread_mutex_lock(&mu);
    int count = other_reaps;
    pthread_mutex_unlock(&mu);
    return count;
}

/* Only ol_process.c is compiled with -Dwaitid=ol_test_gate_waitid. */
int ol_test_gate_waitid(idtype_t type, id_t id, siginfo_t *info, int options) {
    int steal = 0;
    if (type == P_PID) {
        pthread_mutex_lock(&mu);
        if (stolen && (pid_t)id == selected) ++retries;
        if (selected != 0 && (selected < 0 || (pid_t)id == selected) && steal_before) {
            if (selected < 0) selected = (pid_t)id;
            steal_before = 0;
            stolen = 1;
            steal = 1;
        } else if (steal_other && (pid_t)id != selected) {
            steal_other = 0;
            steal = 2;
        }
        pthread_mutex_unlock(&mu);
    }
    if (steal) {
        int status = 0;
        pid_t consumed;
        do { consumed = waitpid((pid_t)id, &status, 0); } while (consumed < 0 && errno == EINTR);
        if (consumed == (pid_t)id) {
            pthread_mutex_lock(&mu);
            if (steal == 2) ++other_reaps; else ++reaps;
            pthread_mutex_unlock(&mu);
        }
        if (consumed < 0) return -1;
    }
    return waitid(type, id, info, options);
}

int ol_test_wait_gate_held(int ms) {
    if (ms < 0) return -EINVAL;
    struct timespec limit;
    if (clock_gettime(CLOCK_REALTIME, &limit) != 0) return -errno;
    limit.tv_nsec += (long)(ms % 1000) * 1000000L;
    limit.tv_sec += ms / 1000 + limit.tv_nsec / 1000000000L;
    limit.tv_nsec %= 1000000000L;
    pthread_mutex_lock(&mu);
    int err = 0;
    while (!held && !released && !err) err = pthread_cond_timedwait(&cv, &mu, &limit);
    int result = held ? 1 : err == ETIMEDOUT ? 0 : -err;
    pthread_mutex_unlock(&mu);
    return result;
}

int ol_test_wait_gate_retries(void) {
    pthread_mutex_lock(&mu);
    int count = retries;
    pthread_mutex_unlock(&mu);
    return count;
}

int ol_test_wait_gate_release(void) {
    pthread_mutex_lock(&mu);
    released = 1;
    pthread_cond_broadcast(&cv);
    pthread_mutex_unlock(&mu);
    return 0;
}

int ol_test_wait_gate_reaps(void) {
    pthread_mutex_lock(&mu);
    int count = reaps;
    pthread_mutex_unlock(&mu);
    return count;
}

pid_t ol_test_gate_waitpid(pid_t pid, int *status, int options) {
    pthread_mutex_lock(&mu);
    int target = selected != 0 && (selected < 0 || pid == selected);
    if (target && stolen) { ++retries; target = 0; }
    if (target) {
        /* "The next waitpid" is one-shot: after it matched, this generation
         * names exactly that PID, so other children never park. */
        if (selected < 0) selected = pid;
        held = 1;
        pthread_cond_broadcast(&cv);
        while (!released) pthread_cond_wait(&cv, &mu);
    }
    pthread_mutex_unlock(&mu);
    pid_t result = waitpid(pid, status, options);
    if (target && result == pid) {
        pthread_mutex_lock(&mu);
        reaps++;
        if (lie_echild) {
            lie_echild = 0;
            pthread_mutex_unlock(&mu);
            /* The competing owner consumed it above. Let the engine's own
             * wait observe the kernel's real ECHILD. */
            return waitpid(pid, status, options);
        }
        pthread_mutex_unlock(&mu);
    }
    return result;
}

/*
 * Distinct entry points for the observation scenario in
 * `consumer/src/process_observers.cj`. Cangjie's `foreign` blocks are
 * package-wide, so a second declaration of the shared names is an ambiguous
 * match; these forward to the one gate state instead of duplicating it.
 */
int32_t ol_test_observation_held(int ms) { return ol_test_wait_gate_held(ms); }
int32_t ol_test_observation_release(void) { return ol_test_wait_gate_release(); }
int32_t ol_test_observation_reaps(void) { return ol_test_wait_gate_reaps(); }
int32_t ol_test_observation_fd_open(int fd) { return fd >= 0 && fcntl(fd, F_GETFD) >= 0 ? 1 : 0; }

/*
 * Exit-window scenario (`process_exit_windows.cj`) owns these names so that it
 * does not depend on another scenario's `foreign` block staying put.
 */
int32_t ol_test_exit_window_arm_any(void) { return ol_test_wait_gate_arm_any(); }
int32_t ol_test_exit_window_held(int ms) { return ol_test_wait_gate_held(ms); }
int32_t ol_test_exit_window_release(void) { return ol_test_wait_gate_release(); }
int32_t ol_test_exit_window_reaps(void) { return ol_test_wait_gate_reaps(); }
int32_t ol_test_exit_window_fd_open(int fd) { return fd >= 0 && fcntl(fd, F_GETFD) >= 0 ? 1 : 0; }

/* Claim the unused number without overwriting another owner's descriptor. */
int ol_test_reuse_free_fd(int source, int number) {
    int fd = fcntl(source, F_DUPFD_CLOEXEC, number);
    if (fd == -1) return -errno;
    if (fd == number) return fd;
    close(fd);
    return -EBUSY;
}
