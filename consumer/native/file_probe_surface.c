/*
 * Scoped check for the file lane's test-only native entry points.
 *
 * Built only against the instrumented archive (OL_TEST_PROBES). Each case
 * exercises one entry point through its real engine/request/file state, so a
 * gated-but-broken definition cannot pass by being merely present in the
 * archive.
 */
#define _GNU_SOURCE

#include "../../linux/native/ol_native.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

static int failures;
static int checks;

static void check(int ok, const char *what)
{
    checks++;
    if (!ok) {
        printf("FAIL %s\n", what);
        failures++;
    } else {
        printf("ok   %s\n", what);
    }
}

/* Reads the token from a bound listener and authenticates the wake channel. */
static void *engine_wake(void *engine)
{
    int port = ol_engine_port(engine);
    struct sockaddr_in addr;
    uint8_t token[OL_TOKEN_BYTES];
    uint8_t ack = 0;
    int fd;
    int i;

    if (port < 0) {
        return NULL;
    }
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        return NULL;
    }
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return NULL;
    }
    for (i = 0; i < OL_TOKEN_BYTES; i++) {
        token[i] = (uint8_t)ol_engine_token(engine, i);
    }
    if (write(fd, token, sizeof(token)) != (ssize_t)sizeof(token) || read(fd, &ack, 1) != 1 ||
        ack != 'A') {
        close(fd);
        return NULL;
    }
    for (i = 0; i < 500; i++) {
        if (ol_engine_ready(engine) == 1) {
            return (void *)(intptr_t)(fd + 1);
        }
        usleep(1000);
    }
    close(fd);
    return NULL;
}

static int engine_await(void *engine, int metric, int64_t want)
{
    int i;

    for (i = 0; i < 500; i++) {
        if (ol_engine_metric(engine, metric) >= want) {
            return 1;
        }
        usleep(1000);
    }
    return 0;
}

static void *take_record(void *engine)
{
    void *record;
    int i;

    for (i = 0; i < 500; i++) {
        record = ol_engine_take(engine);
        if (record != NULL) {
            return record;
        }
        usleep(1000);
    }
    return NULL;
}

/* --- 1. request gates park the worker and release it ---------------------- */

static void *gated_submit(void *arg)
{
    void *const *parts = arg;

    return (void *)(intptr_t)ol_request_submit(parts[0], parts[1]);
}

static void case_request_gate(void *engine, const char *path)
{
    void *file = ol_file_open_status(path, 0, NULL);
    void *request = NULL;
    pthread_t thread;
    void *parts[2];
    void *status = NULL;
    void *record;

    check(file != NULL, "request gate: file opens");
    if (file == NULL) {
        return;
    }
    request = ol_request_new(file, OL_OP_READ_AT, 0, 2, 1);
    check(request != NULL, "request gate: request allocates");
    if (request == NULL) {
        ol_file_dispose(file);
        return;
    }
    check(ol_request_gate_arm(request, OL_GATE_AFTER_IO) == 0, "request gate: arm succeeds");
    check(ol_request_gate_arm(request, 0x40) == -EINVAL, "request gate: unknown point refused");
    check(ol_request_gate_wait(request, 0x40, 0) == -EINVAL, "request gate wait: unknown point refused");

    parts[0] = engine;
    parts[1] = request;
    if (pthread_create(&thread, NULL, gated_submit, parts) != 0) {
        check(0, "request gate: worker thread starts");
        ol_request_free(request);
        ol_file_dispose(file);
        return;
    }
    check(ol_request_gate_wait(request, OL_GATE_AFTER_IO, 5000) == 1,
          "request gate: worker parked after the system call");
    ol_request_gate_release(request);
    pthread_join(thread, &status);
    check((intptr_t)status == 0, "request gate: submit succeeded once released");

    record = take_record(engine);
    check(record == request, "request gate: the gated record is the one taken");
    if (record != NULL) {
        check(ol_request_count(record) == 2, "request gate: real bytes were read");
        ol_request_ack(engine, record);
    }
    ol_request_free(request);
    ol_file_dispose(file);
}

/* --- 2. injected failure keeps the real transferred count ----------------- */

static void case_inject_failure(void *engine, const char *path)
{
    void *file = ol_file_open_status(path, 0, NULL);
    void *request;
    void *parts[2];
    pthread_t thread;
    void *status = NULL;
    void *record;

    check(file != NULL, "inject: file opens");
    if (file == NULL) {
        return;
    }
    request = ol_request_new(file, OL_OP_READ_AT, 0, 2, 2);
    if (request == NULL) {
        check(0, "inject: request allocates");
        ol_file_dispose(file);
        return;
    }
    check(ol_request_inject_failure(request, EIO) == 0,
          "inject: refused before the commit point");
    check(ol_request_gate_arm(request, OL_GATE_AFTER_IO) == 0, "inject: gate arms");
    parts[0] = engine;
    parts[1] = request;
    if (pthread_create(&thread, NULL, gated_submit, parts) != 0) {
        check(0, "inject: worker thread starts");
        ol_request_free(request);
        ol_file_dispose(file);
        return;
    }
    check(ol_request_gate_wait(request, OL_GATE_AFTER_IO, 5000) == 1,
          "inject: worker parked after the system call");
    check(ol_request_inject_failure(request, EIO) == 1,
          "inject: first cause wins after the commit point");
    check(ol_request_inject_failure(request, EIO) == 0, "inject: the latch is single-shot");
    ol_request_gate_release(request);
    pthread_join(thread, &status);
    record = take_record(engine);
    check(record == request, "inject: the injected record is taken");
    if (record != NULL) {
        check(ol_request_status(record) == EIO, "inject: failure is the settled status");
        check(ol_request_count(record) == 2, "inject: the real transferred count is preserved");
        ol_request_ack(engine, record);
    }
    ol_request_free(request);
    ol_file_dispose(file);
}

/* --- 3. synthesised stale record is rejected, a real one is not ----------- */

static void case_synthesise(void *engine, const char *path)
{
    void *file = ol_file_open_status(path, 0, NULL);
    void *phantom;
    void *record;

    check(file != NULL, "synthesise: file opens");
    if (file == NULL) {
        return;
    }
    phantom = ol_request_new(file, OL_OP_READ_AT, 0, 1, 900);
    if (phantom == NULL) {
        check(0, "synthesise: record allocates");
        ol_file_dispose(file);
        return;
    }
    check(ol_request_synthesise(engine, phantom, 0, 1) == 0,
          "synthesise: an untouched request is accepted");
    check(ol_request_synthesise(engine, phantom, 0, 1) == EBUSY,
          "synthesise: an already settled record is refused");
    record = take_record(engine);
    check(record == phantom, "synthesise: the phantom record reaches the dispatcher");
    if (record != NULL) {
        /*
         * A synthesised record hands its lifetime to the completion path, so
         * the ack destroys it. Freeing it here as well would be a second owner.
         */
        ol_request_ack(engine, record);
    }
    ol_file_dispose(file);
}

/* --- 4. allocation failure is refused before any request state ----------- */

static void case_alloc_failure(const char *path)
{
    void *file = ol_file_open_status(path, 0, NULL);
    void *request = NULL;

    check(file != NULL, "alloc: file opens");
    if (file == NULL) {
        return;
    }
    check(ol_file_fail_next_request(file, 1) == 0, "alloc: failure arms");
    errno = 0;
    request = ol_request_new(file, OL_OP_READ_AT, 0, 1, 5);
    check(request == NULL && errno == ENOMEM, "alloc: the next request fails with ENOMEM");
    request = ol_request_new(file, OL_OP_READ_AT, 0, 1, 6);
    check(request != NULL, "alloc: the following request allocates normally");
    if (request != NULL) {
        ol_request_free(request);
    }
    ol_file_dispose(file);
}

/* --- 5. wake deferral and hard break are visible through the engine ------ */

/*
 * The banked command-wake failure belongs to the data lane: the control lane
 * signals its worker directly and never consults it. A data read therefore
 * carries the injected error, and the record is still delivered.
 */
static void case_command_wake(void *engine, const char *path)
{
    void *file = ol_file_open_status(path, 0, NULL);
    void *request;
    void *record;

    check(file != NULL, "command wake: file opens");
    if (file == NULL) {
        return;
    }
    request = ol_request_new(file, OL_OP_READ_AT, 0, 1, 77);
    if (request == NULL) {
        check(0, "command wake: request allocates");
        ol_file_dispose(file);
        return;
    }
    ol_engine_fail_command_wake(engine);
    check(ol_request_submit(engine, request) == 0, "command wake: submission still succeeds");
    record = take_record(engine);
    check(record == request, "command wake: the record is still delivered");
    if (record != NULL) {
        check(ol_request_wake_error(record) == EIO,
              "command wake: the injected wake error is kept on the request");
        ol_request_ack(engine, record);
    }
    ol_request_free(request);
    ol_file_dispose(file);
}

/* Start on a fresh bridge so no prior record's hint can satisfy this poll. */
static void case_deferred_wake(void *engine, const char *path, int wake_fd)
{
    void *file = ol_file_open_status(path, 0, NULL);
    check(file != NULL, "deferred wake: file opens");
    if (file == NULL) { return; }
    void *request = ol_request_new(file, OL_OP_READ_AT, 0, 1, 91);
    check(request != NULL, "deferred wake: the original request allocates");
    if (request == NULL) { ol_file_dispose(file); return; }

    const int64_t before = ol_engine_counter(engine, OL_COUNTER_WAKE_DEFERRED);
    check(ol_engine_hold_wake(engine, 2) == 0, "wake: deferral arms");
    check(ol_engine_hold_wake(engine, -1) == -EINVAL, "wake: negative count refused");
    struct timespec begun = {0}, ended = {0};
    check(clock_gettime(CLOCK_MONOTONIC, &begun) == 0, "deferred wake: starting time is readable");
    if (ol_request_submit(engine, request) != 0) {
        check(0, "deferred wake: the original request submits");
        ol_request_free(request);
        ol_file_dispose(file);
        return;
    }
    struct pollfd interest = { .fd = wake_fd, .events = POLLIN };
    unsigned char hint = 0;
    const int delivered = poll(&interest, 1, 1000) == 1 && recv(wake_fd, &hint, 1, MSG_DONTWAIT) == 1 && hint == 1;
    check(clock_gettime(CLOCK_MONOTONIC, &ended) == 0, "deferred wake: delivery time is readable");
    const int64_t elapsed_ns = (int64_t)(ended.tv_sec - begun.tv_sec) * INT64_C(1000000000) +
        ended.tv_nsec - begun.tv_nsec;
    check(delivered && elapsed_ns >= INT64_C(40000000), "wake: the real hint waited for both retry windows");
    check(ol_engine_counter(engine, OL_COUNTER_WAKE_DEFERRED) == before + 2,
          "wake: exactly two deferrals preceded the real hint");
    void *record = take_record(engine);
    check(record == request && ol_request_status(record) == 0 && ol_request_count(record) == 1,
          "wake: a deferred wake still delivers its record");
    if (record != NULL) { ol_request_ack(engine, record); }
    ol_request_free(request);
    ol_file_dispose(file);
}

/*
 * A hard notification break only bites the next wake attempt, so a real data
 * completion must arm the channel first. The queued record survives; the
 * engine takes its documented fatal path.
 */
static void case_wake_controls(void *engine, const char *path)
{
    void *file = ol_file_open_status(path, 0, NULL);
    void *request;
    void *record;

    check(file != NULL, "wake: file opens");
    if (file == NULL) {
        return;
    }
    check(ol_engine_break_notify(engine) == 0, "wake: hard break arms");
    request = ol_request_new(file, OL_OP_READ_AT, 0, 1, 92);
    check(request != NULL, "wake: the original request allocates");
    if (request != NULL) {
        int submitted = ol_request_submit(engine, request);
        check(submitted == 0, "wake: the break does not corrupt the data lane");
        if (submitted == 0) {
            /* Taking the last record disarms the bridge. Keep it queued until
             * the notifier has attempted the actual broken write. */
            check(engine_await(engine, OL_METRIC_NOTIFY_ERRORS, 1), "wake: the break is counted");
            record = take_record(engine);
            check(record == request && ol_request_status(record) == 0 && ol_request_count(record) == 1,
                  "wake: the original read survives the hard break");
            if (record != NULL) {
                ol_request_ack(engine, record);
            }
        }
        ol_request_free(request);
    }
    check(ol_engine_metric(engine, OL_METRIC_FATAL) == 1, "wake: the break is fatal");
    ol_file_dispose(file);
}

/* --- 6. engine gates park the dispatcher window --------------------------- */

static void *gated_take(void *arg)
{
    return ol_engine_take(arg);
}

static void case_engine_gate(void *engine)
{
    pthread_t thread;
    void *taken = (void *)(intptr_t)-1;

    check(ol_engine_gate_arm(engine, OL_ENGINE_GATE_BEFORE_TAKE) == 0, "engine gate: arm succeeds");
    check(ol_engine_gate_arm(engine, OL_ENGINE_GATE_AFTER_TAKE) == -EBUSY,
          "engine gate: a second arm is refused");
    check(ol_engine_gate_arm(engine, 0x10) == -EINVAL, "engine gate: unknown point refused");
    check(ol_engine_gate_wait(engine) == 0, "engine gate: not hit before the dispatcher runs");
    if (pthread_create(&thread, NULL, gated_take, engine) != 0) {
        check(0, "engine gate: dispatcher thread starts");
        ol_engine_gate_release(engine);
        return;
    }
    usleep(50 * 1000);
    check(ol_engine_gate_wait(engine) == 1, "engine gate: the empty-check window was hit");
    ol_engine_gate_release(engine);
    pthread_join(thread, &taken);
    check(taken == NULL, "engine gate: released take observes the empty queue");
}

/* --- 7. failed command wake is reported on the request -------------------- */

static void case_open_status(const char *path)
{
    int32_t error = -1;
    void *file = ol_file_open_status(path, 0, &error);
    check(file != NULL && error == 0, "open status: success writes zero");
    ol_file_dispose(file);

    error = -1;
    errno = 0;
    file = ol_file_open_status("", 0, &error);
    check(file == NULL && error == ENOENT && errno == ENOENT, "open status: empty path preserves ENOENT");
    ol_file_dispose(file);

    error = -1;
    errno = 0;
    file = ol_file_open_status(path, -1, &error);
    check(file == NULL && error == EINVAL && errno == EINVAL, "open status: failed initial seek preserves EINVAL");
    ol_file_dispose(file);
}

static int wait_file_exit_stage(void *engine, int stage)
{
    for (int i = 0; i < 5000; i++) {
        if (ol_engine_exit_stage(engine) == stage) { return 1; }
        usleep(1000);
    }
    return 0;
}

static void finish_file_exit(void *engine, void *confirmation, int cause)
{
    check(wait_file_exit_stage(engine, OL_FILE_EXIT_JOINED), "file exit: native threads really joined");
    check(ol_file_exit_outcome(confirmation) == 1, "file exit: independent confirmation is successful");
    if (cause >= 0) {
        check(ol_file_exit_cause(confirmation) == cause, "file exit: confirmed native transport errno");
    }
    check(ol_engine_free(engine) == EBUSY, "file exit: join alone cannot free the engine");
    if (ol_engine_ack_exit(engine) != 0) {
        check(0, "file exit: consumer acknowledgement succeeds");
        return;
    }
    check(wait_file_exit_stage(engine, OL_FILE_EXIT_DESTROYABLE), "file exit: manager retires acknowledged confirmation");
    check(ol_engine_free(engine) == 0, "file exit: engine storage is released");
}

/* An authenticated peer receives either an actual wake byte or actual EOF. */
static ssize_t read_file_wake(int fd, uint8_t *byte)
{
    struct pollfd event = { .fd = fd, .events = POLLIN };
    return poll(&event, 1, 5000) == 1 ? recv(fd, byte, 1, MSG_DONTWAIT) : -1;
}

static void case_file_exit_pending(const char *path, int notify_error)
{
    void *engine = ol_engine_new(1);
    check(engine != NULL, "file exit: normal engine starts");
    if (engine == NULL) { return; }
    void *wake = engine_wake(engine);
    void *file = ol_file_open_status(path, 0, NULL);
    void *request = ol_request_new(file, OL_OP_READ_AT, 0, 1, 101);
    int submitted = wake != NULL && request != NULL && ol_request_gate_arm(request, OL_GATE_AFTER_IO) == 0 &&
                    ol_request_submit(engine, request) == 0;
    check(submitted, "file exit: real pread submitted on an authenticated engine");
    if (!submitted) {
        ol_request_free(request);
        ol_file_dispose(file);
        if (wake != NULL) { close((int)(intptr_t)wake - 1); }
        finish_file_exit(engine, ol_engine_stop(engine), -1);
        return;
    }
    int wake_fd = (int)(intptr_t)wake - 1;
    uint8_t byte = 0;
    check(ol_request_gate_wait(request, OL_GATE_AFTER_IO, 5000) == 1 &&
          ol_engine_metric(engine, OL_METRIC_PENDING_DONE) == 0,
          "file exit: real pread ran but could not publish before stop");
    ol_test_file_hold_exit(engine, 1);
    void *confirmation = ol_engine_stop(engine);
    check(confirmation != NULL && ol_file_exit_outcome(confirmation) == 0 &&
          ol_engine_exit_stage(engine) == OL_FILE_EXIT_RUNNING, "file exit: running read precedes quiescence");
    if (notify_error) {
        check(ol_engine_break_notify(engine) == 0, "file exit: hard wake error armed after stop");
    }
    ol_request_gate_release(request);
    if (notify_error) {
        check(read_file_wake(wake_fd, &byte) == 0, "file exit: hard wake error closes peer before quiescence");
    } else {
        check(read_file_wake(wake_fd, &byte) == 1 && byte == 1,
              "file exit: real final wake reaches peer after stop and before acknowledgement");
    }
    check(engine_await(engine, OL_METRIC_PENDING_DONE, 1) && ol_engine_exit_stage(engine) == OL_FILE_EXIT_RUNNING,
          "file exit: queued result precedes quiescence");
    void *late = ol_request_new(file, OL_OP_CLOSE, 0, 0, 102);
    check(late != NULL && ol_request_submit(engine, late) == OL_STOP_CLOSED,
          "file exit: stop also fences new control commands");
    ol_request_free(late);
    late = ol_request_new(file, OL_OP_READ_AT, 0, 1, 103);
    check(late != NULL && ol_request_synthesise(engine, late, 0, 0) == OL_STOP_CLOSED,
          "file exit: no synthetic record can publish behind the final fence");
    ol_request_free(late);
    void *record = take_record(engine);
    check(record == request && ol_request_count(record) == 1 && ol_request_status(record) == 0,
          "file exit: final completion preserved its exact pread result");
    check(ol_engine_exit_stage(engine) == OL_FILE_EXIT_RUNNING, "file exit: a taken but unacked record prevents quiescence");
    if (!notify_error) {
        check(recv(wake_fd, &byte, 1, MSG_DONTWAIT) == -1 && (errno == EAGAIN || errno == EWOULDBLOCK),
              "file exit: authenticated peer has no planned EOF while real pread is unacked");
    }
    ol_request_ack(engine, record);
    check(ol_engine_exit_stage(engine) == OL_FILE_EXIT_RUNNING, "file exit: ack does not yet retire request authority");
    ol_request_free(request);
    ol_file_dispose(file);
    check(wait_file_exit_stage(engine, OL_FILE_EXIT_QUIESCENT), "file exit: native quiescence observed independently");
    if (!notify_error) {
        check(read_file_wake(wake_fd, &byte) == 0, "file exit: planned EOF follows native quiescence");
    }
    check(ol_file_exit_outcome(confirmation) == 0 && ol_file_exit_cause(confirmation) == -EBUSY &&
          ol_engine_ack_exit(engine) == EBUSY && ol_engine_free(engine) == EBUSY,
          "file exit: quiescence is neither join, acknowledgement nor free");
    ol_test_file_hold_exit(engine, 0);
    finish_file_exit(engine, confirmation, notify_error);
    close(wake_fd);
}

int main(int argc, char **argv)
{
    const char *path;
    void *engine;
    void *wake;

    if (argc != 2) {
        fprintf(stderr, "usage: %s <existing-file>\n", argv[0]);
        return 2;
    }
    path = argv[1];
    case_open_status(path);

    /* Command-wake and gate cases need an engine that is not stopped yet. */
    engine = ol_engine_new(1);
    check(engine != NULL, "engine starts");
    if (engine == NULL) {
        return 1;
    }
    wake = engine_wake(engine);
    check(wake != NULL, "wake channel authenticates");
    if (wake == NULL) {
        finish_file_exit(engine, ol_engine_stop(engine), -1);
        return 1;
    }
    case_deferred_wake(engine, path, (int)(intptr_t)wake - 1);
    case_request_gate(engine, path);
    case_inject_failure(engine, path);
    case_synthesise(engine, path);
    case_alloc_failure(path);
    case_command_wake(engine, path);
    case_engine_gate(engine);
    case_wake_controls(engine, path);

    finish_file_exit(engine, ol_engine_stop(engine), EPIPE);
    close((int)(intptr_t)wake - 1);
    case_file_exit_pending(path, 0);
    case_file_exit_pending(path, EPIPE);

    printf("PROBE PASS checks=%d failures=%d\n", checks, failures);
    return failures == 0 ? 0 : 1;
}
