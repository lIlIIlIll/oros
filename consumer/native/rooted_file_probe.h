#ifndef OROS_CONSUMER_ROOTED_FILE_PROBE_H
#define OROS_CONSUMER_ROOTED_FILE_PROBE_H

/* Part of file_probe_surface.c; each case runs through the original file
 * worker, authenticated wake channel and completion queue. */
static void require_rooted(int ok, const char *what)
{
    check(ok, what);
    if (!ok) { exit(1); }
}

static void *rooted_opening(void *file, void *root, int64_t maximum, int64_t key)
{
    static const char name[] = "content";
    void *record = ol_request_new(file, OL_OP_OPEN_BENEATH, maximum, sizeof(name), key);
    require_rooted(record != NULL, "rooted: prepare one name in the ordinary request");
    memcpy(ol_request_buffer(record), name, sizeof(name));
    require_rooted(ol_request_rooted_attach(record, root) == 0, "rooted: acquire one directory lease");
    return record;
}

static void return_rooted(void *engine, void *record, int status, int64_t bytes, int64_t value)
{
    require_rooted(take_record(engine) == record && ol_request_status(record) == status &&
                  ol_request_count(record) == bytes && ol_request_value(record) == value,
                  "rooted: exact authoritative status, progress and value");
    ol_request_ack(engine, record);
    ol_request_free(record);
}

static void rooted_close(void *engine, void *file, int64_t key)
{
    void *record = ol_request_new(file, OL_OP_CLOSE, 0, 0, 0);
    require_rooted(record != NULL && ol_request_close_key(record, key) == 0 &&
                  ol_request_submit(engine, record) == 0, "rooted: submit the preallocated terminal node");
    return_rooted(engine, record, 0, 0, 0);
    ol_file_dispose(file);
}

static void case_rooted_lengths(void *engine, const char *path)
{
    void *root = ol_directory_open_status(path, NULL);
    void *file = ol_file_prepare_rooted();
    require_rooted(root != NULL && file != NULL, "rooted: provision root and empty file slot");
    void *record = rooted_opening(file, root, 2, 310);
    require_rooted(ol_request_submit(engine, record) == 0, "rooted: length-bound open submitted");
    return_rooted(engine, record, OL_STATUS_ROOTED_LIMIT, 0, 0);
    record = ol_request_new(file, OL_OP_READ_SEQ, 0, 1, 324);
    require_rooted(record != NULL && ol_request_submit(engine, record) == 0, "rooted: probe unadopted slot");
    return_rooted(engine, record, EBADF, 0, 0);
    rooted_close(engine, file, 311);

    file = ol_file_prepare_rooted();
    record = rooted_opening(file, root, 3, 312);
    require_rooted(ol_request_submit(engine, record) == 0, "rooted: exact-bound open submitted");
    return_rooted(engine, record, 0, 0, 3);
    int directory = -1;
    require_rooted(ol_directory_lease(root, &directory) == 0, "rooted: fixture obtains the same root identity");
    int writer = openat(directory, "content", O_WRONLY | O_CLOEXEC);
    ol_directory_unlease(root);
    require_rooted(writer >= 0 && pwrite(writer, "YZ", 2, 3) == 2, "rooted: grow the actual opened file");
    record = ol_request_new(file, OL_OP_READ_SEQ, 0, 16, 313);
    require_rooted(record != NULL && ol_request_submit(engine, record) == 0 && take_record(engine) == record &&
                  ol_request_count(record) == 3 && memcmp(ol_request_buffer(record), "abc", 3) == 0,
                  "rooted: prefetched bytes cannot exceed the captured length after growth");
    ol_request_ack(engine, record);
    ol_request_free(record);
    record = ol_request_new(file, OL_OP_READ_SEQ, 0, 1, 314);
    require_rooted(record != NULL && ol_request_submit(engine, record) == 0, "rooted: read boundary queued");
    return_rooted(engine, record, 0, 0, 0);
    rooted_close(engine, file, 315);

    file = ol_file_prepare_rooted();
    record = rooted_opening(file, root, 5, 316);
    require_rooted(ol_request_submit(engine, record) == 0, "rooted: fresh open captures new length");
    return_rooted(engine, record, 0, 0, 5);
    require_rooted(ftruncate(writer, 0) == 0, "rooted: truncate the actual opened file");
    record = ol_request_new(file, OL_OP_READ_SEQ, 0, 9, 317);
    require_rooted(record != NULL && ol_request_submit(engine, record) == 0, "rooted: truncated read queued");
    return_rooted(engine, record, OL_STATUS_ROOTED_EOF, 0, 0);
    require_rooted(pwrite(writer, "abc", 3, 0) == 3 && close(writer) == 0, "rooted: restore fixture bytes");
    rooted_close(engine, file, 318);
    rooted_close(engine, root, 319);
}

static int rooted_descriptor_count(void)
{
    DIR *entries = opendir("/proc/self/fd");
    require_rooted(entries != NULL, "rooted: independent descriptor witness available");
    int count = 0;
    while (readdir(entries) != NULL) { count++; }
    require_rooted(closedir(entries) == 0, "rooted: descriptor witness retires");
    return count;
}

static void case_rooted_stop(void *engine, const char *path, int point, int stop)
{
    void *root = ol_directory_open_status(path, NULL);
    void *file = ol_file_prepare_rooted();
    require_rooted(root != NULL && file != NULL, "rooted: provision stop fixture");
    int directory = -1;
    require_rooted(ol_directory_lease(root, &directory) == 0, "rooted: record physical directory release witness");
    ol_directory_unlease(root);
    int descriptors = rooted_descriptor_count();
    ol_engine_stats before;
    require_rooted(ol_engine_snapshot(engine, &before) == 0, "rooted: count real file syscalls");
    void *record = rooted_opening(file, root, 3, 321);
    void *closing = ol_request_new(root, OL_OP_CLOSE, 0, 0, 0);
    require_rooted(closing != NULL && ol_request_close_key(closing, 322) == 0 &&
                  ol_request_gate_arm(record, point) == 0 && ol_request_submit(engine, record) == 0 &&
                  ol_request_gate_wait(record, point, 5000) == 1, "rooted: deterministic worker stop window entered");
    int late = point == OL_GATE_AFTER_IO;
    require_rooted(rooted_descriptor_count() == descriptors + late, "rooted: only the late window owns a candidate fd");
    require_rooted(ol_request_gate_arm(closing, OL_GATE_BEFORE_CLAIM) == 0,
                  "rooted: keep root fd independently alive until the stopped acquisition is observed");
    ol_engine_stats stats;
    int spare = -1;
    require_rooted(ol_request_submit(engine, closing) == 0 && ol_engine_snapshot(engine, &stats) == 0 &&
                  stats.pending_control == late && stats.outstanding_control == 1 &&
                  ol_directory_lease(root, &spare) == OL_STOP_CLOSED && fcntl(directory, F_GETFD) >= 0,
                  late ? "rooted: root lease ended before candidate adoption"
                       : "rooted: closing seals new leases, charges control and stays off the runnable queue");
    require_rooted(ol_request_stop(record, stop) != 0, "rooted: stop wins before descriptor adoption");
    ol_request_gate_release(record);
    require_rooted(take_record(engine) == record && ol_request_status(record) == stop &&
                  ol_request_count(record) == 0 && ol_request_value(record) == 0 &&
                  ol_request_submit(engine, record) == EBUSY, "rooted: stopped record remains worker-owned before ack");
    require_rooted(rooted_descriptor_count() == descriptors,
                  "rooted: losing candidate is already gone when stopped acquisition first returns");
    ol_request_gate_release(closing);
    require_rooted(take_record(engine) == closing && ol_request_key(closing) == 322 &&
                  ol_request_status(closing) == 0 && fcntl(directory, F_GETFD) == -1 && errno == EBADF &&
                  rooted_descriptor_count() == descriptors - 1,
                  "rooted: root and losing candidate physically close before opening ack");
    require_rooted(ol_engine_snapshot(engine, &stats) == 0 && stats.syscalls == before.syscalls + (late ? 2u : 0u),
                  "rooted: queued stop runs zero VFS calls; late stop ran only lookup and fstat");
    ol_request_ack(engine, record);
    ol_request_free(record);
    ol_request_ack(engine, closing);
    ol_request_free(closing);
    ol_file_dispose(root);
    rooted_close(engine, file, 323);
}

static void case_rooted_reserved_close_during_stop(const char *root_path, const char *file_path)
{
    void *engine = ol_engine_new_with_file_closes(2, 5);
    require_rooted(engine != NULL, "rooted: start a multi-worker engine with separate protected credit");
    void *wake = engine_wake(engine);
    require_rooted(wake != NULL, "rooted: authenticate the multi-worker engine");
    void *ordinary = ol_file_open_status(file_path, 0, NULL);
    void *root = ol_directory_open_status(root_path, NULL);
    require_rooted(ordinary != NULL && root != NULL, "rooted: ordinary file and real root both open");
    for (int64_t key = 330; key < 334; key++) {
        void *slot = ol_request_new(ordinary, OL_OP_POSITION, 0, 0, key);
        require_rooted(slot != NULL && ol_request_submit(engine, slot) == 0, "rooted: fill ordinary control credit");
    }
    void *overflow = ol_request_new(ordinary, OL_OP_POSITION, 0, 0, 334);
    require_rooted(overflow != NULL && ol_request_submit(engine, overflow) == EAGAIN,
                  "rooted: protected reservation does not expand ordinary control credit");
    ol_request_free(overflow);

    int fd = -1;
    require_rooted(ol_directory_lease(root, &fd) == 0, "rooted: stage owns a real root lease");
    void *closing = ol_request_new(root, OL_OP_CLOSE, 0, 0, 0);
    require_rooted(closing != NULL && ol_request_close_key(closing, 335) == 0 &&
                  ol_request_submit(engine, closing) == 0 && engine_await(engine, OL_METRIC_PENDING_DONE, 4),
                  "rooted: close is admitted behind a full ordinary queue but remains deferred");
    void *confirmation = ol_engine_stop(engine);
    require_rooted(confirmation != NULL && ol_file_exit_outcome(confirmation) == 0,
                  "rooted: native stop is requested while a protected terminal owns its credit");
    unsigned seen = 0;
    for (int index = 0; index < 4; index++) {
        void *slot = take_record(engine);
        require_rooted(slot != NULL, "rooted: ordinary control record returned without root dependency");
        int64_t key = ol_request_key(slot);
        require_rooted(key >= 330 && key <= 333 && ol_request_status(slot) == 0 && ol_request_value(slot) == 0,
                      "rooted: ordinary control completion preserves its identity and value");
        seen |= 1u << (unsigned)(key - 330);
        ol_request_ack(engine, slot);
        ol_request_free(slot);
    }
    require_rooted(seen == 15u && ol_engine_take(engine) == NULL && fcntl(fd, F_GETFD) >= 0 &&
                  ol_engine_exit_stage(engine) == OL_FILE_EXIT_RUNNING,
                  "rooted: no work remains except the leased root, which prevents worker quiescence");
    ol_directory_unlease(root);
    require_rooted(take_record(engine) == closing && ol_request_status(closing) == 0 &&
                  fcntl(fd, F_GETFD) == -1 && errno == EBADF && ol_engine_exit_stage(engine) == OL_FILE_EXIT_RUNNING,
                  "rooted: last lease requeues the same node under stop, closes fd before ack");
    ol_request_ack(engine, closing);
    ol_request_free(closing);
    ol_file_dispose(root);
    ol_file_dispose(ordinary);
    finish_file_exit(engine, confirmation, 0);
    close((int)(intptr_t)wake - 1);
}

#endif
