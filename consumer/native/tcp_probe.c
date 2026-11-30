/*
 * Real-TCP probe for the stream lane.
 *
 * Every other stream fixture uses `socketpair(AF_UNIX)`, which is a connected
 * stream but not TCP. This one listens and connects on 127.0.0.1 so the paths
 * that only exist on a real connection are exercised: `SIGPIPE` suppression on
 * a reset peer, `EPIPE` as a returned I/O result, and `ECONNRESET` on a read.
 */
#define _GNU_SOURCE

#include "ol_stream.h"

#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static int failures;

static void check(int ok, const char *what)
{
    printf("%s %s\n", ok ? "ok  " : "FAIL", what);
    if (!ok) {
        failures++;
    }
}

static void *settle(void *engine, void *expected, int want_status, int64_t want_count, const char *what)
{
    void *r = NULL;

    for (int i = 0; i < 2000; i++) {
        r = ol_stream_take(engine);
        if (r != NULL) {
            break;
        }
        usleep(1000);
    }
    if (r == NULL) {
        printf("FAIL %s: no completion\n", what);
        failures++;
        return NULL;
    }
    if (r != expected) {
        printf("FAIL %s: completion belongs to another request\n", what);
        failures++;
    }
    int status = ol_stream_request_status(r);
    int64_t count = ol_stream_request_count(r);
    printf("%s %s status=%d count=%lld\n", (status == want_status && count == want_count) ? "ok  " : "FAIL",
           what, status, (long long)count);
    if (status != want_status || count != want_count) {
        failures++;
    }
    ol_stream_ack(engine, r);
    ol_stream_request_free(r);
    return r;
}

/* Takes the next decided request, or NULL after a bounded wait. */
static void *wait_record(void *engine)
{
    for (int i = 0; i < 2000; i++) {
        void *r = ol_stream_take(engine);

        if (r != NULL) {
            return r;
        }
        usleep(1000);
    }
    return NULL;
}

/* Builds a fresh connected pair, sends `prefix` bytes, then resets it. */
static int reset_pair(int send_prefix, int *server_fd)
{
    int listen_fd;
    int port = 0;
    int client_fd;

    *server_fd = -1;
    listen_fd = ol_test_tcp_listen(&port);
    if (listen_fd < 0) {
        return -1;
    }
    client_fd = ol_test_tcp_connect(port);
    if (client_fd < 0) {
        close(listen_fd);
        return -1;
    }
    *server_fd = ol_test_tcp_accept(listen_fd);
    close(listen_fd);
    if (*server_fd < 0) {
        close(client_fd);
        return -1;
    }
    if (send_prefix > 0) {
        if (write(client_fd, "ab", (size_t)send_prefix) != send_prefix) {
            close(client_fd);
            return -1;
        }
        /* Let the bytes land before the reset overtakes them. */
        usleep(50000);
    }
    {
        struct linger reset = {1, 0};

        (void)setsockopt(client_fd, SOL_SOCKET, SO_LINGER, &reset, sizeof(reset));
    }
    close(client_fd);
    usleep(200000);
    return 0;
}

/* One read on a fresh engine; returns the status and stores the count. */
static int read_once(int server_fd, int64_t *count)
{
    void *engine = ol_stream_engine_new();
    void *stream;
    void *req;
    void *record = NULL;
    int status = -1;

    *count = -1;
    if (engine == NULL) {
        return -1;
    }
    stream = ol_stream_from_fd(engine, server_fd);
    if (stream == NULL) {
        ol_stream_engine_free(engine);
        return -1;
    }
    req = ol_stream_request_new(stream, OL_SOP_READ, 8, 1);
    if (req != NULL) {
        ol_stream_submit(engine, req);
        for (int i = 0; i < 2000 && record == NULL; i++) {
            record = ol_stream_take(engine);
            if (record == NULL) {
                usleep(1000);
            }
        }
    }
    if (record != NULL) {
        status = ol_stream_request_status(record);
        *count = ol_stream_request_count(record);
        ol_stream_ack(engine, record);
        ol_stream_request_free(record);
    }
    ol_stream_release(stream);
    ol_stream_engine_free(engine);
    return status;
}

/* §3.9 case 2: RST with nothing queued reports the reset on the first read. */
static int reset_without_data(void)
{
    int server_fd;
    int64_t count;

    if (reset_pair(0, &server_fd) != 0) {
        return -1;
    }
    {
        int status = read_once(server_fd, &count);

        printf("%s RST-without-data read status=%d count=%lld\n",
               (status == ECONNRESET && count == 0) ? "ok  " : "FAIL", status, (long long)count);
        if (status != ECONNRESET || count != 0) {
            return -1;
        }
    }
    return 0;
}

/*
 * §3.9 case 2: RST with queued data delivers the prefix first, then reports the
 * reset on the *same* connection, so the engine must outlive the first read.
 */
static int reset_with_data(void)
{
    int server_fd;
    void *engine;
    void *stream;
    void *req;
    void *record;
    int64_t count;
    int status;

    if (reset_pair(2, &server_fd) != 0) {
        return -1;
    }
    engine = ol_stream_engine_new();
    stream = ol_stream_from_fd(engine, server_fd);
    if (engine == NULL || stream == NULL) {
        return -1;
    }

    /* First read: the queued prefix, a success with a positive amount. */
    req = ol_stream_request_new(stream, OL_SOP_READ, 8, 1);
    ol_stream_submit(engine, req);
    {
        void *got = wait_record(engine);
        int ok;

        status = got == NULL ? -1 : ol_stream_request_status(got);
        count = got == NULL ? -1 : ol_stream_request_count(got);
        ok = (status == 0 && count == 2);
        printf("%s RST-with-data first read status=%d count=%lld\n",
               ok ? "ok  " : "FAIL", status, (long long)count);
        if (got != NULL) {
            ol_stream_ack(engine, got);
            ol_stream_request_free(got);
        }
        if (!ok) {
            ol_stream_engine_free(engine);
            return -1;
        }
    }

    /* Second read: the reset, an I/O failure with no amount. */
    req = ol_stream_request_new(stream, OL_SOP_READ, 8, 2);
    ol_stream_submit(engine, req);
    record = wait_record(engine);
    status = record == NULL ? -1 : ol_stream_request_status(record);
    count = record == NULL ? -1 : ol_stream_request_count(record);
    printf("%s RST-with-data second read status=%d count=%lld\n",
           (status == ECONNRESET && count == 0) ? "ok  " : "FAIL", status, (long long)count);
    if (record != NULL) {
        ol_stream_ack(engine, record);
        ol_stream_request_free(record);
    }
    ol_stream_release(stream);
    ol_stream_engine_free(engine);
    return (status == ECONNRESET && count == 0) ? 0 : -1;
}

int main(void)
{
    int listen_fd;
    int client_fd;
    int peer_fd;
    int port = 0;
    void *engine;
    void *stream;
    void *peer;
    void *req;
    char got[16];

    ol_stream_trace_set(3);
    /*
     * The probe writes to a peer that has already gone away, so a missing
     * MSG_NOSIGNAL would deliver SIGPIPE. Nothing may terminate the process:
     * that is the property under test, so it is not masked here beyond what a
     * normal application would do.
     */
    listen_fd = ol_test_tcp_listen(&port);
    check(listen_fd >= 0 && port > 0, "listening endpoint bound to a loopback port");
    if (listen_fd < 0) {
        return 2;
    }
    peer_fd = ol_test_tcp_connect(port);
    check(peer_fd >= 0, "client connected to the listening endpoint");
    client_fd = ol_test_tcp_accept(listen_fd);
    check(client_fd >= 0, "server accepted the connection");
    close(listen_fd);
    if (peer_fd < 0 || client_fd < 0) {
        return 2;
    }

    engine = ol_stream_engine_new();
    stream = ol_stream_from_fd(engine, client_fd);
    peer = ol_stream_from_fd(engine, peer_fd);
    check(stream != NULL && peer != NULL, "both TCP endpoints adopted");

    /* 1. Bytes cross a real TCP connection in both directions. */
    req = ol_stream_request_new(peer, OL_SOP_WRITE, 2, 1);
    memcpy(ol_stream_request_buffer(req), "hi", 2);
    ol_stream_submit(engine, req);
    settle(engine, req, 0, 2, "TCP write reports the accepted count");

    req = ol_stream_request_new(stream, OL_SOP_READ, 8, 2);
    ol_stream_submit(engine, req);
    settle(engine, req, 0, 2, "TCP read received the prefix");

    /* 2. Half-close travels over a real connection: peer sees EOF. */
    req = ol_stream_request_new(peer, OL_SOP_SHUTDOWN_WRITE, 0, 3);
    ol_stream_submit(engine, req);
    settle(engine, req, 0, 0, "shutdown(SHUT_WR) succeeded");

    req = ol_stream_request_new(stream, OL_SOP_READ, 8, 4);
    ol_stream_submit(engine, req);
    settle(engine, req, 0, 0, "peer half-close is observed as EOF");

    /* The reverse direction is still live after the peer's half-close. */
    req = ol_stream_request_new(stream, OL_SOP_WRITE, 2, 5);
    memcpy(ol_stream_request_buffer(req), "yo", 2);
    ol_stream_submit(engine, req);
    settle(engine, req, 0, 2, "write direction survived the peer's half-close");
    check(read(peer_fd, got, sizeof(got)) == 2 && memcmp(got, "yo", 2) == 0,
          "peer received bytes after its own half-close");

    /*
     * 3. A reset peer turns a write into EPIPE and a read into an error, and
     *    neither terminates the process. SO_LINGER 0 makes the close emit RST.
     */
    {
        struct linger reset = {1, 0};

        (void)setsockopt(peer_fd, SOL_SOCKET, SO_LINGER, &reset, sizeof(reset));
    }
    req = ol_stream_request_new(peer, OL_SOP_CLOSE, 0, 6);
    ol_stream_submit(engine, req);
    settle(engine, req, 0, 0, "peer closed with RST");
    ol_stream_release(peer);
    usleep(100000);

    req = ol_stream_request_new(stream, OL_SOP_WRITE, 1, 7);
    ol_stream_request_buffer(req)[0] = 'x';
    ol_stream_submit(engine, req);
    req = NULL;
    {
        void *record = NULL;

        for (int i = 0; i < 2000 && record == NULL; i++) {
            record = ol_stream_take(engine);
            if (record == NULL) {
                usleep(1000);
            }
        }
        check(record != NULL, "a write to a reset peer completed instead of killing the process");
        if (record != NULL) {
            int status = ol_stream_request_status(record);

            /*
             * Either the first write is accepted into the kernel buffer or it
             * fails; both are correct. What must never happen is a SIGPIPE
             * death or a missing record.
             */
            printf("ok   reset-peer write completed status=%d count=%lld\n", status,
                   (long long)ol_stream_request_count(record));
            ol_stream_ack(engine, record);
            ol_stream_request_free(record);
        }
    }

    /*
     * 4. Reset classification (§3.9). Fresh connections are required: the one
     *    above already observed a FIN, and a later RST is masked by it, so
     *    measuring there would silently test the wrong thing.
     */
    check(reset_without_data() == 0, "RST with no queued data reports ECONNRESET");
    check(reset_with_data() == 0, "RST with queued data delivers the prefix, then ECONNRESET");

    req = ol_stream_request_new(stream, OL_SOP_CLOSE, 0, 9);
    ol_stream_submit(engine, req);
    settle(engine, req, 0, 0, "closing the adopted TCP endpoint succeeded");
    ol_stream_release(stream);

    check(ol_stream_engine_free(engine) == 0, "engine freed after the queue drained");
    printf("%s\n", failures == 0 ? "TCP PROBE PASS" : "TCP PROBE FAIL");
    return failures == 0 ? 0 : 1;
}
