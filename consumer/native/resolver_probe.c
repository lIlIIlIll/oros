/*
 * Resolver lane probe: the public ol_resolver ABI against fixed inputs.
 *
 * Every lookup below is a literal name answered locally: `localhost` comes
 * from /etc/hosts, and `127.0.0.1`, `::1` and `localhost.` are numeric or
 * fully qualified. Nothing here reaches an external DNS server, and no check
 * depends on this machine's search domains.
 *
 * Rules this file keeps:
 *   - No sleep is used as a race oracle. Waits are bounded polls of the
 *     adopted completion channel plus a state that must become true.
 *   - A stop that wins before the claim must perform zero getaddrinfo calls;
 *     the instrumented archive counts them immediately before the call.
 *   - A stop that wins after the call must publish the stop class with count 0
 *     and discard the addresses it produced.
 *   - Records are identified by their own native pointer, never by arrival
 *     order.
 */
#define _GNU_SOURCE

#include "ol_resolver.h"

#include <errno.h>
#include <netdb.h>
#include <poll.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define PROBE_WAIT_MS 5000

static int checks;
static int failures;

static void retire(void *engine, const char *label);
static int wait_destroyable(void *engine);

static int snapshot_is(void *engine, uint64_t live, uint64_t queued, uint64_t running)
{
    const uint64_t snapshot = ol_resolver_work_snapshot(engine);

    if (snapshot == UINT64_MAX) {
        return 0;
    }
    return (snapshot & 0x1FFFFu) == live && ((snapshot >> 17) & 0x1FFFFu) == queued &&
        (snapshot >> 34) == running;
}

static void check(int ok, const char *fmt, ...)
{
    va_list ap;

    checks++;
    printf("%s ", ok ? "ok  " : "FAIL");
    va_start(ap, fmt);
    vprintf(fmt, ap);
    va_end(ap);
    printf("\n");
    if (!ok) {
        failures++;
    }
}

/*
 * Returns the next decided record, or NULL on timeout. The queue is the truth:
 * hints may merge or be consumed by an earlier round, so the queue is sampled
 * before blocking and again after every hint.
 */
static void *await_record(void *engine, int wake_fd)
{
    for (;;) {
        void *record = ol_resolver_take(engine);

        if (record != NULL) {
            return record;
        }
        struct pollfd p = {.fd = wake_fd, .events = POLLIN};
        int rc = poll(&p, 1, PROBE_WAIT_MS);

        if (rc <= 0) {
            return ol_resolver_take(engine);
        }
        if (p.revents & POLLIN) {
            char byte;

            (void)read(wake_fd, &byte, 1);
        }
    }
}

/* Waits for the terminal stage the reaper publishes after the exit ack. */
static int wait_destroyable(void *engine)
{
    for (int i = 0; i < PROBE_WAIT_MS; i++) {
        if (ol_resolver_destroyable(engine) == 1) {
            return 1;
        }
        usleep(1000);
    }
    return 0;
}

static void release(void *engine, void *record)
{
    check(ol_resolver_ack(engine, record) == 0, "record acknowledged");
    check(ol_resolver_free(record) == 0, "record freed");
}

/* Stages and submits one lookup; returns the pointer or NULL. */
static void *submit_host(void *engine, int64_t key, const char *host, int port, int max_addresses)
{
    int32_t error = 0;
    void *request = ol_resolver_prepare_query(engine, key, max_addresses, OL_RESOLVER_FAMILY_ANY, &error);

    if (request == NULL) {
        check(0, "prepare %s refused: %d", host, error);
        return NULL;
    }
    check(ol_resolver_request_host(request, (const uint8_t *)host, (int32_t)strlen(host)) == 0,
          "host %s copied", host);
    check(ol_resolver_request_port(request, port) == 0, "port %d copied", port);
    check(ol_resolver_submit(engine, request) == 0, "request %s submitted", host);
    return request;
}

/* Copies one retained address as text and reports its exact port. */
static int address_text(void *record, int index, char *out, size_t out_size, int *got_port)
{
    uint8_t octets[16];
    int32_t family = 0;
    int32_t port = -1;
    int32_t scope = -1;
    int size = ol_resolver_result_address(record, index, octets, (int32_t)sizeof(octets), &family,
                                          &port, &scope);

    if (size < 0) {
        return 0;
    }
    *got_port = port;
    if (size == 4) {
        snprintf(out, out_size, "%u.%u.%u.%u", octets[0], octets[1], octets[2], octets[3]);
        return 1;
    }
    if (size != 16) {
        return 0;
    }
    snprintf(out, out_size,
             "[%02x%02x:%02x%02x:%02x%02x:%02x%02x:%02x%02x:%02x%02x:%02x%02x:%02x%02x]", octets[0],
             octets[1], octets[2], octets[3], octets[4], octets[5], octets[6], octets[7], octets[8],
             octets[9], octets[10], octets[11], octets[12], octets[13], octets[14], octets[15]);
    return 1;
}

/* Reports whether one address equals a literal host with an exact port. */
static int address_is(void *record, int index, const char *host, int port, char *out, size_t out_size)
{
    int got_port = -1;

    if (!address_text(record, index, out, out_size, &got_port)) {
        return 0;
    }
    return host != NULL && strcmp(out, host) == 0 && got_port == port;
}

/* True when the request carries 127.0.0.1 and/or ::1 and nothing else. */
static int addresses_are_local(void *record, int port)
{
    int64_t count = ol_resolver_result_count(record);
    char text[128];

    if (count < 1) {
        return 0;
    }
    for (int64_t i = 0; i < count; i++) {
        if (!address_is(record, (int)i, "127.0.0.1", port, text, sizeof(text)) &&
            !address_is(record, (int)i, "[0000:0000:0000:0000:0000:0000:0000:0001]", port, text,
                        sizeof(text))) {
            check(0, "unexpected address %s port? for index %lld", text, (long long)i);
            return 0;
        }
    }
    return 1;
}

/* One engine per group keeps each gate and its counters independent. */
static void configuration(void)
{
    int32_t error = 0;

    check(ol_resolver_new(0, 1, 8, &error) == NULL && error == -EINVAL,
          "zero request capacity is refused");
    check(ol_resolver_new(4, 0, 8, &error) == NULL && error == -EINVAL, "zero workers is refused");
    check(ol_resolver_new(4, 33, 8, &error) == NULL && error == -EINVAL, "33 workers is refused");
    check(ol_resolver_new(4, 1, 0, &error) == NULL && error == -EINVAL, "zero addresses is refused");
    check(ol_resolver_new(4, 1, 33, &error) == NULL && error == -EINVAL, "33 addresses is refused");
    check(ol_resolver_take_wake_fd(NULL) == -EBADF, "NULL engine has no wake descriptor");
    check(ol_resolver_work_snapshot(NULL) == UINT64_MAX, "NULL engine has no work snapshot");
    check(ol_resolver_request_overhead() > 0, "request overhead is positive");
}

static void normal_lookup(void)
{
    int32_t error = 0;
    void *engine = ol_resolver_new(4, 2, 8, &error);
    int wake_fd;
    void *record;
    void *request;

    check(engine != NULL && error == 0, "engine starts");
    if (engine == NULL) {
        return;
    }
    wake_fd = ol_resolver_take_wake_fd(engine);
    check(wake_fd >= 0, "wake descriptor transferred once");
    check(ol_resolver_take_wake_fd(engine) == -EBADF, "second transfer is refused");
    check(ol_resolver_take(engine) == NULL, "empty ready queue");
    check(ol_resolver_take_fault(engine) == 0, "no channel fault");

    /* localhost comes from /etc/hosts: both loopback families, exact port. */
    request = submit_host(engine, 1, "localhost", 8080, 8);
    if (request != NULL) {
        record = await_record(engine, wake_fd);
        check(record == request, "localhost completion belongs to its own request");
        if (record != NULL) {
            check(ol_resolver_result_status(record) == 0, "localhost resolved (status=0)");
            check(addresses_are_local(record, 8080), "localhost answer is exactly loopback:8080");
            check(ol_resolver_result_native(record) == 0, "successful lookup has no native error");
            release(engine, record);
        }
    }

    /* Numeric literals pass straight through the same path. */
    request = submit_host(engine, 2, "127.0.0.1", 0, 8);
    if (request != NULL) {
        record = await_record(engine, wake_fd);
        char text[128];

        check(record != NULL && ol_resolver_result_count(record) == 1 &&
                  address_is(record, 0, "127.0.0.1", 0, text, sizeof(text)),
              "127.0.0.1 resolves to exactly itself with port 0");
        if (record != NULL) {
            release(engine, record);
        }
    }
    request = submit_host(engine, 3, "::1", 443, 8);
    if (request != NULL) {
        record = await_record(engine, wake_fd);
        char text[128];

        check(record != NULL && ol_resolver_result_count(record) == 1 &&
                  address_is(record, 0, "[0000:0000:0000:0000:0000:0000:0000:0001]", 443, text,
                             sizeof(text)),
              "::1 resolves to exactly itself with port 443");
        if (record != NULL) {
            release(engine, record);
        }
    }
    request = submit_host(engine, 4, "localhost.", 9, 8);
    if (request != NULL) {
        record = await_record(engine, wake_fd);

        check(record != NULL && addresses_are_local(record, 9), "fully qualified localhost. resolves locally");
        if (record != NULL) {
            release(engine, record);
        }
    }

    /* Unresolvable literal names are local syntax failures, not DNS traffic. */
    request = submit_host(engine, 5, "a..b", 80, 8);
    if (request != NULL) {
        record = await_record(engine, wake_fd);

        check(record != NULL && ol_resolver_result_status(record) == OL_RESOLVER_UNRESOLVED &&
                  ol_resolver_result_count(record) == 0 && ol_resolver_result_native(record) != 0,
              "an unresolvable name reports UNRESOLVED with its raw EAI code");
        if (record != NULL) {
            release(engine, record);
        }
    }

    retire(engine, "normal");
    close(wake_fd);
}

static void staging_boundaries(void)
{
    int32_t error = 0;
    void *engine = ol_resolver_new(2, 1, 4, &error);
    void *first;
    void *second;
    void *request;
    uint8_t host[300];
    int wake_fd;

    check(engine != NULL, "boundary engine starts");
    if (engine == NULL) {
        return;
    }
    wake_fd = ol_resolver_take_wake_fd(engine);
    check(ol_resolver_work_snapshot(engine) == 0, "boundary engine starts with an empty snapshot");
    memset(host, 'a', sizeof(host));

    check(ol_resolver_prepare_query(NULL, 1, 4, OL_RESOLVER_FAMILY_ANY, &error) == NULL && error == -EBADF,
          "NULL engine cannot stage");
    check(ol_resolver_prepare_query(engine, 1, 0, OL_RESOLVER_FAMILY_ANY, &error) == NULL && error == -EINVAL,
          "zero address allowance is refused");
    check(ol_resolver_prepare_query(engine, 1, 4, 7, &error) == NULL && error == -EINVAL,
          "unknown family selector cannot stage");
    check(ol_resolver_prepare_query(engine, 1, 5, OL_RESOLVER_FAMILY_ANY, &error) == NULL && error == -E2BIG,
          "address allowance above the engine limit is refused");
    check(ol_resolver_request_host(NULL, host, 4) == -EINVAL, "NULL request has no host");
    check(ol_resolver_request_port(NULL, 1) == -EINVAL, "NULL request has no port");

    first = ol_resolver_prepare_query(engine, 1, 4, OL_RESOLVER_FAMILY_ANY, &error);
    second = ol_resolver_prepare_query(engine, 2, 4, OL_RESOLVER_FAMILY_ANY, &error);
    check(first != NULL && second != NULL && error == 0, "two requests admitted");
    check(snapshot_is(engine, 2, 0, 0), "two staged requests count as live only");
    check(ol_resolver_prepare_query(engine, 3, 4, OL_RESOLVER_FAMILY_ANY, &error) == NULL && error == -EBUSY,
          "third request is refused as Busy while two are live");
    check(ol_resolver_request_host(first, host, 0) == -EINVAL, "zero-length host is refused");
    {
        uint8_t nul_host[4] = {'a', 0, 'b', 'c'};

        check(ol_resolver_request_host(first, nul_host, 4) == -EINVAL, "host with an embedded NUL is refused");
    }
    check(ol_resolver_request_host(first, host, 256) == -E2BIG, "host above the fixed bound is refused");
    check(ol_resolver_request_host(first, host, 255) == 0, "255-byte host is accepted");
    check(ol_resolver_request_port(first, 65536) == -EINVAL, "port above 65535 is refused");
    check(ol_resolver_request_port(first, -1) == -EINVAL, "negative port is refused");
    check(ol_resolver_submit(engine, first) == 0, "host with 255 bytes submitted");
    check(ol_resolver_submit(engine, first) == -EBUSY, "double submission is refused");
    {
        void *record = await_record(engine, wake_fd);

        check(record == first, "255-byte host answer belongs to its request");
        if (record != NULL) {
            check(ol_resolver_result_status(record) == OL_RESOLVER_UNRESOLVED,
                  "255-byte unresolved host reports UNRESOLVED");
            release(engine, record);
        }
    }
    check(snapshot_is(engine, 1, 0, 0), "after ack only the unsubmitted request remains live");
    /* second was never submitted: freeing it rolls its reservation back. */
    check(ol_resolver_free(second) == 0, "unsubmitted request freed");
    check(snapshot_is(engine, 0, 0, 0), "unsubmitted rollback clears the live count");
    request = ol_resolver_prepare_query(engine, 4, 4, OL_RESOLVER_FAMILY_ANY, &error);
    check(request != NULL, "freed reservation is reusable");
    check(snapshot_is(engine, 1, 0, 0), "reusable reservation is live again");
    if (request != NULL) {
        check(ol_resolver_free(request) == 0, "unsubmitted request freed again");
    }
    check(snapshot_is(engine, 0, 0, 0), "second rollback clears the live count");
    retire(engine, "case");
    close(wake_fd);
}

/* A stop latched before the worker's claim must perform no lookup at all. */

/* Two workers, two simultaneous lookups: records must map to their own request. */
static void concurrent_lookups(void)
{
    int32_t error = 0;
    void *engine = ol_resolver_new(4, 2, 8, &error);
    int wake_fd;
    void *first;
    void *second;
    void *a;
    void *b;
    int64_t before;

    check(engine != NULL, "two-worker engine starts");
    if (engine == NULL) {
        return;
    }
    wake_fd = ol_resolver_take_wake_fd(engine);
    before = ol_resolver_test_lookup_calls();
    first = submit_host(engine, 1, "localhost", 80, 8);
    second = submit_host(engine, 2, "127.0.0.1", 81, 8);
    a = await_record(engine, wake_fd);
    b = await_record(engine, wake_fd);
    check((a == first && b == second) || (a == second && b == first),
          "each concurrent record belongs to its own request");
    check(a != NULL && b != NULL && ol_resolver_result_status(a) == 0 &&
              ol_resolver_result_status(b) == 0,
          "both concurrent lookups succeeded");
    check(ol_resolver_test_lookup_calls() == before + 2, "exactly two lookups were made");
    if (a != NULL) {
        release(engine, a);
    }
    if (b != NULL) {
        release(engine, b);
    }
    retire(engine, "concurrent");
    close(wake_fd);
}


/*
 * A stopped, already-admitted request must return its slot and its worker:
 * the same engine then performs a real lookup with a fresh answer.
 */
static void stopped_request_is_reusable(void)
{
    int32_t error = 0;
    void *engine = ol_resolver_new(1, 1, 8, &error);
    int wake_fd;
    void *stopped;
    void *reused;
    void *record;
    char text[128];
    int64_t before;

    check(engine != NULL, "reuse engine starts");
    if (engine == NULL) {
        return;
    }
    wake_fd = ol_resolver_take_wake_fd(engine);
    check(ol_resolver_test_arm_claim_gate(engine) == 0, "claim gate armed for the reuse case");
    before = ol_resolver_test_lookup_calls();
    stopped = submit_host(engine, 1, "localhost", 80, 8);
    for (int i = 0; i < PROBE_WAIT_MS && !ol_resolver_test_claim_reached(engine); i++) {
        usleep(1000);
    }
    check(ol_resolver_test_claim_reached(engine) == 1, "worker parked before its claim");
    check(snapshot_is(engine, 1, 0, 1), "dequeued unclaimed request counts as running");
    check(ol_resolver_request_stop(stopped, OL_RESOLVER_CLOSED) == 1, "admitted request stopped");
    check(snapshot_is(engine, 1, 0, 1), "stopping a request leaves it running until posted");
    check(ol_resolver_test_release_claim(engine) == 0, "claim gate released");
    record = await_record(engine, wake_fd);
    check(record == stopped && ol_resolver_result_status(record) == OL_RESOLVER_CLOSED,
          "already-admitted stop wins with its own class");
    check(ol_resolver_result_count(record) == 0, "stopped admitted request publishes no address");
    check(snapshot_is(engine, 1, 0, 0), "posted record is no longer running before ack");
    if (record != NULL) {
        release(engine, record);
    }
    check(snapshot_is(engine, 0, 0, 0), "ack clears the stopped request from the snapshot");

    /* The only slot is free again and the same worker resolves for real. */
    reused = submit_host(engine, 2, "127.0.0.1", 4444, 8);
    record = await_record(engine, wake_fd);
    check(record == reused, "reused request gets its own record");
    check(record != NULL && ol_resolver_result_status(record) == 0 &&
              ol_resolver_result_count(record) == 1 &&
              address_is(record, 0, "127.0.0.1", 4444, text, sizeof(text)),
          "the same engine and worker resolve after a stopped request");
    check(ol_resolver_test_lookup_calls() == before + 1, "only the reused lookup reached getaddrinfo");
    check(ol_resolver_result_address(record, 1, (uint8_t[16]){0}, 16, NULL, NULL, NULL) == -EINVAL,
          "an index past the count is refused");
    if (record != NULL) {
        release(engine, record);
    }
    retire(engine, "reuse");
    close(wake_fd);
}

static void stop_before_claim(void)
{
    int32_t error = 0;
    void *engine = ol_resolver_new(4, 1, 8, &error);
    int wake_fd;
    int64_t before;
    void *request;
    void *record;

    check(engine != NULL, "claim-gate engine starts");
    if (engine == NULL) {
        return;
    }
    wake_fd = ol_resolver_take_wake_fd(engine);
    check(ol_resolver_test_arm_claim_gate(engine) == 0, "claim gate armed");
    before = ol_resolver_test_lookup_calls();
    request = submit_host(engine, 1, "localhost", 80, 8);
    for (int i = 0; i < PROBE_WAIT_MS && !ol_resolver_test_claim_reached(engine); i++) {
        usleep(1000);
    }
    check(ol_resolver_test_claim_reached(engine) == 1, "worker reached the claim point");
    check(snapshot_is(engine, 1, 0, 1), "claim window keeps the request live and running");
    check(ol_resolver_request_stop(request, OL_RESOLVER_CANCELLED) == 1, "stop latched before the claim");
    check(snapshot_is(engine, 1, 0, 1), "cancelled-before-claim request remains running until post");
    check(ol_resolver_test_release_claim(engine) == 0, "claim gate released");
    record = await_record(engine, wake_fd);
    check(record == request, "claim-gate completion belongs to its request");
    check(ol_resolver_result_status(record) == OL_RESOLVER_CANCELLED, "stop class wins before the claim");
    check(ol_resolver_result_count(record) == 0, "a stopped lookup has no addresses");
    check(ol_resolver_test_lookup_calls() == before, "no getaddrinfo call was made for the stopped request");
    check(snapshot_is(engine, 1, 0, 0), "claim-gate completion stops running on post");
    if (record != NULL) {
        release(engine, record);
    }
    check(snapshot_is(engine, 0, 0, 0), "claim-gate ack clears the snapshot");
    retire(engine, "case");
    close(wake_fd);
}

/* A stop latched after the real lookup overrides its result and drops it. */
static void stop_after_result(const char *host, int expected_native, int stop)
{
    int32_t error = 0;
    void *engine = ol_resolver_new(4, 1, 8, &error);
    int wake_fd;
    int64_t before;
    void *request;
    void *record;

    check(engine != NULL, "result-gate engine starts");
    if (engine == NULL) {
        return;
    }
    wake_fd = ol_resolver_take_wake_fd(engine);
    request = ol_resolver_prepare_query(engine, 1, 8, OL_RESOLVER_FAMILY_ANY, &error);
    check(request != NULL && ol_resolver_test_arm_result_gate(request) == 0, "result gate armed");
    before = ol_resolver_test_lookup_calls();
    check(ol_resolver_request_host(request, (const uint8_t *)host, (int32_t)strlen(host)) == 0, "host copied");
    check(ol_resolver_request_port(request, 8080) == 0, "port copied");
    check(ol_resolver_submit(engine, request) == 0, "request submitted");
    for (int i = 0; i < PROBE_WAIT_MS && !ol_resolver_test_result_reached(request); i++) {
        usleep(1000);
    }
    check(ol_resolver_test_result_reached(request) == 1, "worker returned from getaddrinfo");
    check(snapshot_is(engine, 1, 0, 1), "result window keeps the request live and running");
    check(ol_resolver_test_lookup_calls() == before + 1, "the real lookup was made exactly once");
    check(ol_resolver_request_stop(request, stop) == 1, "%s latched after the call",
          stop == OL_RESOLVER_TIMEOUT ? "timeout" : "cancellation");
    check(snapshot_is(engine, 1, 0, 1), "post-call stop leaves the request running until post");
    check(ol_resolver_test_release_result(request) == 0, "result gate released");
    record = await_record(engine, wake_fd);
    check(record == request, "result-gate completion belongs to its request");
    check(ol_resolver_result_status(record) == stop, "latched stop overrides the real result");
    check(ol_resolver_result_count(record) == 0, "overridden result publishes no address");
    check(ol_resolver_result_duplicates(record) == 0, "overridden result publishes no duplicates");
    check(ol_resolver_result_native(record) == expected_native &&
              ol_resolver_result_error_class(record) == OL_RESOLVER_ERROR_UNCLASSIFIED,
          "stopped lookup preserves raw status %d without publishing a lookup failure class", expected_native);
    check(snapshot_is(engine, 1, 0, 0), "result-gate completion stops running on post");
    if (record != NULL) {
        release(engine, record);
    }
    check(snapshot_is(engine, 0, 0, 0), "result-gate ack clears the snapshot");
    retire(engine, "case");
    close(wake_fd);
}

/* Engine stop decides queued, unclaimed work without any lookup. */
static void stop_drains_queue(void)
{
    int32_t error = 0;
    void *engine = ol_resolver_new(4, 1, 8, &error);
    int wake_fd;
    int64_t before;
    void *first;
    void *second;
    void *a;
    void *b;

    check(engine != NULL, "drain engine starts");
    if (engine == NULL) {
        return;
    }
    wake_fd = ol_resolver_take_wake_fd(engine);
    check(ol_resolver_test_arm_claim_gate(engine) == 0, "claim gate armed for the drain case");
    before = ol_resolver_test_lookup_calls();
    first = submit_host(engine, 1, "localhost", 80, 8);
    for (int i = 0; i < PROBE_WAIT_MS && !ol_resolver_test_claim_reached(engine); i++) {
        usleep(1000);
    }
    check(ol_resolver_test_claim_reached(engine) == 1, "worker parked at the claim point");
    check(snapshot_is(engine, 1, 0, 1), "drain claim window counts one running request");
    second = submit_host(engine, 2, "localhost", 81, 8);
    check(snapshot_is(engine, 2, 1, 1), "submit adds one queued request beside the running one");
    ol_resolver_stop(engine);
    check(snapshot_is(engine, 2, 1, 1), "engine stop does not end running or queued work");
    check(ol_resolver_submit(engine, second) == -EBUSY, "already submitted request is not re-accepted");
    check(ol_resolver_test_release_claim(engine) == 0, "claim gate released");
    a = await_record(engine, wake_fd);
    b = await_record(engine, wake_fd);
    check(a == first && b == second, "both drained records belong to their own requests");
    check(ol_resolver_result_status(a) == OL_RESOLVER_CLOSED &&
              ol_resolver_result_status(b) == OL_RESOLVER_CLOSED,
          "engine stop decides queued work as Closed");
    check(ol_resolver_test_lookup_calls() == before, "engine stop performed no lookup");
    if (a != NULL) {
        release(engine, a);
    }
    if (b != NULL) {
        release(engine, b);
    }
    check(snapshot_is(engine, 0, 0, 0), "drained and acked work clears the snapshot");
    retire(engine, "drain");
    close(wake_fd);
}

static void malformed_handles(void)
{
    int32_t error = 0;
    void *engine = ol_resolver_new(2, 1, 4, &error);
    uint8_t octets[16];
    void *request;

    check(engine != NULL, "malformed-handle engine starts");
    if (engine == NULL) {
        return;
    }
    check(ol_resolver_result_status(NULL) == OL_RESOLVER_NOT_DECIDED, "NULL record is not decided");
    check(ol_resolver_result_count(NULL) == 0, "NULL record has no count");
    check(ol_resolver_result_native(NULL) == 0, "NULL record has no native status");
    check(ol_resolver_request_stop(NULL, OL_RESOLVER_CANCELLED) == -EINVAL, "NULL stop is refused");
    check(ol_resolver_free(NULL) == -EINVAL, "NULL free is refused");
    check(ol_resolver_result_address(NULL, 0, octets, 16, NULL, NULL, NULL) == -EINVAL,
          "NULL record has no address");
    request = ol_resolver_prepare_query(engine, 1, 4, OL_RESOLVER_FAMILY_ANY, &error);
    check(request != NULL, "request staged for handle checks");
    if (request != NULL) {
        check(ol_resolver_result_address(request, 0, octets, 16, NULL, NULL, NULL) == -EINVAL,
              "undecided request has no address");
        check(ol_resolver_submit(engine, request) == -EINVAL, "submission without a host is refused");
        check(ol_resolver_free(request) == 0, "unsubmitted request freed");
    }
    retire(engine, "case");
}


/* Ordered retirement: stop, join, ack the exit, then destroy. */
static void retire(void *engine, const char *label)
{
    void *confirmation;
    int32_t outcome = 0;

    check(snapshot_is(engine, 0, 0, 0), "%s: snapshot is empty before retirement", label);
    ol_resolver_stop(engine);
    check(snapshot_is(engine, 0, 0, 0), "%s: stop leaves the empty snapshot intact", label);
    confirmation = ol_resolver_request_shutdown(engine);
    check(confirmation != NULL, "%s: exit confirmation exists", label);
    for (int i = 0; i < PROBE_WAIT_MS && (outcome = ol_resolver_exit_outcome(confirmation)) == 0; i++) {
        usleep(1000);
    }
    if (outcome != 1) {
        check(0, "%s: workers joined (outcome=%d)", label, outcome);
        return;
    }
    check(ol_resolver_exit_stage(engine) >= OL_RESOLVER_EXIT_JOINED, "%s: joined stage reached", label);
    check(snapshot_is(engine, 0, 0, 0), "%s: snapshot stays empty after workers joined", label);
    check(ol_resolver_ack_exit(engine) == 0, "%s: exit acknowledged after every record retired", label);
    if (!wait_destroyable(engine)) {
        check(0, "%s: engine never became destroyable", label);
        return;
    }
    check(snapshot_is(engine, 0, 0, 0), "%s: snapshot stays empty at destroyable stage", label);
    check(ol_resolver_destroy(engine) == 0, "%s: engine destroyed", label);
}

static void sealed_result_on_disconnect(void)
{
    int32_t error = 0;
    void *engine = ol_resolver_new(2, 1, 1, &error);
    check(engine != NULL, "disconnect engine starts");
    if (engine == NULL) { return; }
    int fd = ol_resolver_take_wake_fd(engine);
    check(fd >= 0 && close(fd) == 0, "transferred notification peer closed");
    void *request = submit_host(engine, 1, "127.0.0.1", 754, 1);
    int32_t fault = 0;
    for (int i = 0; i < PROBE_WAIT_MS && (fault = ol_resolver_take_fault(engine)) == 0; ++i) {
        usleep(1000);
    }
    check(fault == -EPIPE && ol_resolver_take_fault(engine) == 0, "send reports EPIPE exactly once");
    check(!ol_resolver_prepare_query(engine, 2, 1, OL_RESOLVER_FAMILY_ANY, &error) && error == -ECANCELED,
          "hard notification failure fences admission");
    void *record = ol_resolver_take(engine);
    char addr[64];
    check(record == request && ol_resolver_result_status(record) == 0 &&
          ol_resolver_result_count(record) == 1 && address_is(record, 0, "127.0.0.1", 754, addr, sizeof(addr)),
          "disconnected notification preserves original 127.0.0.1:754");
    void *exit = ol_resolver_request_shutdown(engine);
    for (int i = 0; i < PROBE_WAIT_MS && !ol_resolver_test_manager_held(engine); ++i) { usleep(1000); }
    check(ol_resolver_test_manager_held(engine) && ol_resolver_exit_outcome(exit) == 0 &&
          ol_resolver_exit_stage(engine) == OL_RESOLVER_EXIT_RUNNING && ol_resolver_ack_exit(engine) == -EBUSY,
          "manager waits for the original acknowledgement before quiescence");
    if (record != NULL) { release(engine, record); }
    retire(engine, "disconnected");
}

int main(int argc, char **argv)
{
    setvbuf(stdout, NULL, _IOLBF, 0);
    if (argc == 2 && strcmp(argv[1], "late-temporary") == 0) {
        stop_after_result("later.oros-resolver.test", EAI_AGAIN, OL_RESOLVER_TIMEOUT);
        printf("RESOLVER LATE TEMPORARY %s\n", failures == 0 ? "PASS" : "FAIL");
        return failures == 0 ? 0 : 1;
    }
    if (argc == 2 && strcmp(argv[1], "late-candidates") == 0) {
        stop_after_result("all.oros-resolver.test", 0, OL_RESOLVER_CANCELLED);
        printf("RESOLVER LATE CANDIDATES %s\n", failures == 0 ? "PASS" : "FAIL");
        return failures == 0 ? 0 : 1;
    }
    if (argc != 1) { return 2; }

    configuration();
    normal_lookup();
    staging_boundaries();
    concurrent_lookups();
    stopped_request_is_reusable();
    stop_before_claim();
    stop_after_result("localhost", 0, OL_RESOLVER_TIMEOUT);
    stop_drains_queue();
    malformed_handles();
    sealed_result_on_disconnect();

    printf("RESOLVER PROBE %s checks=%d failures=%d\n", failures == 0 ? "PASS" : "FAIL", checks,
           failures);
    return failures == 0 ? 0 : 1;
}
