#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

/*
 * Original-exit / lane-EOF fixture for P204-REV2.
 *
 * argv[1] is the mode, argv[2] the control file the harness pre-created. The
 * child publishes its own PID into bytes 0..9 of that file before it can exit,
 * so a test-only wait interposition can be armed for exactly this PID first.
 * Fixed marker bytes follow, each one an independent fact:
 *   10 'L'  own lane copies closed (or descendant installed), child alive
 *   11 'E'  the descendant released the held lane, child still alive
 *   12 'M'  post-stop marker, child still alive
 *
 * Lane ownership is real, never simulated: a forked descendant keeps one
 * inherited stdio write end open while the direct child closes its own copy.
 * That lane's EOF is therefore reversible independently of the other lane and
 * independently of the direct child's exit. Nothing is ordered by a timer; the
 * only cross-process release is a real flock on a file the harness holds.
 */

static int control_fd = -1;

static ssize_t read_some(int fd, void *bytes, size_t n) {
    ssize_t count;
    do { count = read(fd, bytes, n); } while (count < 0 && errno == EINTR);
    return count;
}

static int write_all(int fd, const char *bytes, size_t n) {
    while (n != 0) {
        ssize_t count = write(fd, bytes, n);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) return -1;
        bytes += count;
        n -= (size_t)count;
    }
    return 0;
}

static int pwrite_all(const char *bytes, size_t n, off_t offset) {
    while (n != 0) {
        ssize_t count = pwrite(control_fd, bytes, n, offset);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) return -1;
        bytes += count;
        offset += count;
        n -= (size_t)count;
    }
    return 0;
}

static int report_pid(void) {
    char digits[10];
    long value = (long)getpid();
    for (int i = 9; i >= 0; --i) {
        digits[i] = (char)('0' + (int)(value % 10));
        value /= 10;
    }
    return pwrite_all(digits, sizeof(digits), 0);
}

/* Slot 0 'L', 1 'E', 2 'M'. */
static int report_stage(int slot, const char *mark) {
    return pwrite_all(mark, 1, (off_t)(10 + slot));
}

static int await_release(const char *path) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return -1;
    int result;
    do { result = flock(fd, LOCK_EX); } while (result < 0 && errno == EINTR);
    close(fd);
    return result;
}

/* Lanes are named exactly, so a typo can never silently hold the other stream. */
static int lane_fd(const char *lane, int *target, int *other) {
    if (strcmp(lane, "stdout") == 0) {
        *target = STDOUT_FILENO;
        *other = STDERR_FILENO;
        return 0;
    }
    if (strcmp(lane, "stderr") == 0) {
        *target = STDERR_FILENO;
        *other = STDOUT_FILENO;
        return 0;
    }
    return -1;
}

/*
 * The direct child exits with its own status while a descendant keeps one lane
 * open. Exit is therefore observable while that lane is still undecided and
 * the direct child's PID has not been reaped.
 */
static int mode_exit_held(const char *lane, const char *gate) {
    int target, other;
    if (lane_fd(lane, &target, &other) != 0) return 130;
    if (report_pid() != 0) return 131;
    if (write_all(target, "H", 1) != 0) return 132;
    pid_t holder = fork();
    if (holder < 0) return 133;
    if (holder == 0) {
        close(control_fd);
        close(STDIN_FILENO);
        close(other);
        if (await_release(gate) != 0) _exit(134);
        close(target);
        _exit(0);
    }
    char byte;
    if (read_some(STDIN_FILENO, &byte, 1) != 1 || byte != 'G') return 135;
    return 5;
}

/*
 * One lane held by a descendant, both of the direct child's own copies closed.
 * The other lane reaches real EOF while this PID provably lives; after stdin
 * 'R' the descendant drops the held lane and the child records 'E' while still
 * alive; stdin 'Q' then ends it.
 */
static int mode_hold(const char *lane, const char *gate) {
    int target, other;
    if (lane_fd(lane, &target, &other) != 0) return 140;
    if (report_pid() != 0) return 141;
    if (write_all(target, "H", 1) != 0) return 142;
    int signal_pipe[2];
    if (pipe2(signal_pipe, 0) != 0) return 143;
    pid_t holder = fork();
    if (holder < 0) return 144;
    if (holder == 0) {
        close(signal_pipe[1]);
        close(control_fd);
        close(STDIN_FILENO);
        close(other);
        char byte;
        (void)read_some(signal_pipe[0], &byte, 1);
        close(target);
        _exit(0);
    }
    close(signal_pipe[0]);
    close(target);
    close(other);
    if (report_stage(0, "L") != 0) return 145;
    if (await_release(gate) != 0) return 146;
    char byte;
    if (read_some(STDIN_FILENO, &byte, 1) != 1 || byte != 'R') return 147;
    if (write_all(signal_pipe[1], "g", 1) != 0) return 148;
    close(signal_pipe[1]);
    int status;
    pid_t reaped;
    do { reaped = waitpid(holder, &status, 0); } while (reaped < 0 && errno == EINTR);
    if (reaped != holder) return 149;
    if (report_stage(1, "E") != 0) return 150;
    if (read_some(STDIN_FILENO, &byte, 1) != 1 || byte != 'Q') return 151;
    return 7;
}

/*
 * No descendant: the direct child writes its marker and closes both of its own
 * lanes, so both lanes reach real EOF while the child is still alive and only
 * its own PID can end the process.
 */
static int mode_both_eof(const char *gate) {
    if (report_pid() != 0) return 160;
    if (write_all(STDOUT_FILENO, "H", 1) != 0) return 161;
    if (write_all(STDERR_FILENO, "H", 1) != 0) return 162;
    if (close(STDOUT_FILENO) != 0 || close(STDERR_FILENO) != 0) return 163;
    if (report_stage(0, "L") != 0) return 164;
    if (await_release(gate) != 0) return 165;
    char byte;
    if (read_some(STDIN_FILENO, &byte, 1) != 1 || byte != 'R') return 166;
    if (report_stage(1, "E") != 0) return 167;
    if (read_some(STDIN_FILENO, &byte, 1) != 1 || byte != 'Q') return 168;
    return 7;
}

/* Exits at stdin EOF with a real original status. */
static int mode_report_eof(void) {
    if (report_pid() != 0) return 170;
    char sink[64];
    for (;;) {
        const ssize_t count = read_some(STDIN_FILENO, sink, sizeof(sink));
        if (count < 0) return 171;
        if (count == 0) break;
    }
    return 23;
}

/* Stays alive behind a real flock gate, then exits with 23. */
static int mode_report_gate(const char *gate) {
    if (report_pid() != 0) return 172;
    if (await_release(gate) != 0) return 173;
    return 23;
}

/*
 * A stopped observer must neither close a stream nor signal the child: this
 * mode accepts bytes only after both stops retired and publishes 'M' first.
 */
static int mode_report_marker(void) {
    if (report_pid() != 0) return 174;
    char byte;
    if (read_some(STDIN_FILENO, &byte, 1) != 1 || byte != 'X') return 175;
    if (report_stage(2, "M") != 0) return 176;
    if (read_some(STDIN_FILENO, &byte, 1) != 1 || byte != 'Y') return 177;
    return 23;
}

int main(int argc, char **argv) {
    if (argc < 3) return 180;
    const char *mode = argv[1];
    control_fd = open(argv[2], O_WRONLY | O_CLOEXEC);
    if (control_fd < 0) return 181;
    if (strcmp(mode, "report-eof") == 0) {
        return argc == 3 ? mode_report_eof() : 182;
    }
    if (strcmp(mode, "report-gate") == 0) {
        return argc == 4 ? mode_report_gate(argv[3]) : 183;
    }
    if (strcmp(mode, "report-marker") == 0) {
        return argc == 3 ? mode_report_marker() : 184;
    }
    if (strcmp(mode, "exit-held") == 0) {
        return argc == 5 ? mode_exit_held(argv[3], argv[4]) : 185;
    }
    if (strcmp(mode, "hold") == 0) {
        return argc == 5 ? mode_hold(argv[3], argv[4]) : 186;
    }
    if (strcmp(mode, "both-eof") == 0) {
        return argc == 4 ? mode_both_eof(argv[3]) : 187;
    }
    return 188;
}
