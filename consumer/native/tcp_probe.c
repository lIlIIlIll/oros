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
#include <fcntl.h>
#include <poll.h>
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
    const int reason = want_status == ECONNRESET ? OL_STREAM_REASON_SOCKET_RESET :
        want_status == EPIPE ? OL_STREAM_REASON_SOCKET_BROKEN_PIPE : OL_STREAM_REASON_NONE;
    check(ol_stream_request_failure_reason(r) == reason, "only the selected TCP data failure carries a reason");
    if (reason != OL_STREAM_REASON_NONE) {
        const int unchanged = ol_stream_request_stop(r, OL_SSTOP_CANCELLED) == 0 &&
            ol_stream_request_failure_reason(r) == reason &&
            ol_stream_request_first_native(r) == want_status && ol_stream_request_count(r) == want_count;
        printf("%s %s sealed against late stop reason=%d errno=%d count=%lld\n",
               unchanged ? "ok  " : "FAIL", what, reason, want_status, (long long)want_count);
        if (!unchanged) {
            failures++;
        }
    }
    ol_stream_ack(engine, r);
    ol_stream_request_free(r);
    return r;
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
        struct pollfd ready = {.fd = *server_fd, .events = POLLIN};
        if (write(client_fd, "ab", (size_t)send_prefix) != send_prefix ||
            poll(&ready, 1, 3000) != 1 || !(ready.revents & POLLIN)) {
            close(client_fd);
            close(*server_fd);
            return -1;
        }
    }
    if (ol_test_tcp_abort_peer(client_fd) == 0 && ol_test_tcp_wait_reset(*server_fd, 3000) == 1) {
        return 0;
    }
    close(*server_fd);
    return -1;
}

static void verify_reset(void *engine, int prefix, int by_write, int64_t key)
{
    int fd;
    if (reset_pair(prefix, &fd) != 0) {
        check(0, "created a reset connection");
        return;
    }
    void *stream = ol_stream_from_fd(engine, fd, NULL);
    if (stream == NULL) {
        check(0, "adopted the reset connection");
        close(fd);
        return;
    }
    void *r;
    if (by_write) {
        r = ol_stream_request_new(stream, OL_SOP_WRITE, 1, key++);
        ol_stream_request_buffer(r)[0] = 'c';
        ol_stream_submit(engine, r);
        settle(engine, r, ECONNRESET, 0, "RST first reported by write");
    }
    if (prefix != 0) {
        r = ol_stream_request_new(stream, OL_SOP_READ, 8, key++);
        ol_stream_submit(engine, r);
        settle(engine, r, 0, prefix, by_write ? "RST-after-write queued prefix" : "RST-with-data queued prefix");
    }
    const char *first = by_write ? "RST-after-write read" : prefix != 0 ? "RST-with-data read" : "RST-without-data read";
    const char *later = by_write ? "RST-after-write later read" :
        prefix != 0 ? "RST-with-data later read" : "RST-without-data later read";
    r = ol_stream_request_new(stream, OL_SOP_READ, 8, key++);
    ol_stream_submit(engine, r);
    settle(engine, r, ECONNRESET, 0, first);
    r = ol_stream_request_new(stream, OL_SOP_READ, 8, key++);
    ol_stream_submit(engine, r);
    settle(engine, r, ECONNRESET, 0, later);
    r = ol_stream_request_new(stream, OL_SOP_WRITE, 1, key++);
    ol_stream_request_buffer(r)[0] = 'c';
    ol_stream_submit(engine, r);
    const char *write = by_write ? "RST-after-write send" : prefix != 0 ? "RST-with-data send" : "RST-without-data send";
    settle(engine, r, EPIPE, 0, write);
    r = ol_stream_request_new(stream, OL_SOP_CLOSE, 0, key);
    ol_stream_submit(engine, r);
    settle(engine, r, 0, 0, "closed a reset connection");
    ol_stream_release(stream);
}

static void verify_linger(void *engine, int seconds)
{
    int fds[2];
    if (ol_test_tcp_pair(fds, 4096) != 0) {
        check(0, "created a linger TCP connection");
        return;
    }
    struct linger linger = {.l_onoff = 1, .l_linger = seconds};
    int flags = fcntl(fds[0], F_GETFL) & ~O_NONBLOCK;
    if (fcntl(fds[0], F_SETFL, flags) < 0 ||
        setsockopt(fds[0], SOL_SOCKET, SO_LINGER, &linger, sizeof(linger)) != 0) {
        check(0, "configured positive linger");
        close(fds[0]);
        close(fds[1]);
        return;
    }
    void *stream = ol_stream_from_fd(engine, fds[0], NULL);
    check(stream == NULL && errno == EINVAL && fcntl(fds[0], F_GETFL) == flags,
          seconds < 0 ? "negative-setting linger refused before fd ownership or flag mutation" :
                        "positive linger refused before fd ownership or flag mutation");
    if (stream != NULL) {
        ol_stream_release(stream);
    }
    char seen = 0;
    check(write(fds[1], "l", 1) == 1 && read(fds[0], &seen, 1) == 1 && seen == 'l',
          "caller retained a working TCP descriptor after linger refusal");
    linger.l_onoff = 0;
    check(setsockopt(fds[0], SOL_SOCKET, SO_LINGER, &linger, sizeof(linger)) == 0,
          "caller removed the wait-for-peer policy");
    stream = ol_stream_from_fd(engine, fds[0], NULL);
    if (stream == NULL) {
        check(0, "readopted the same fd with linger disabled");
        close(fds[0]);
        close(fds[1]);
        return;
    }
    check(ol_test_tcp_fill_send_buffer(fds[0]) > 0, "the readopted TCP send queue reached real backpressure");
    void *r = ol_stream_request_new(stream, OL_SOP_CLOSE, 0, 120);
    ol_stream_submit(engine, r);
    settle(engine, r, 0, 0, "closed backpressured TCP without reading from the peer");
    check(ol_test_fd_is_open(fds[0]) == 0 && ol_test_fd_is_open(fds[1]) == 1,
          "close released only the readopted TCP descriptor");
    ol_stream_release(stream);
    close(fds[1]);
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

    /* stdout and worker stderr share the Daily log; flush only full lines. */
    setvbuf(stdout, NULL, _IOLBF, 0);
    setvbuf(stderr, NULL, _IOLBF, 0);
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

    engine = ol_test_stream_engine_new(4);
    stream = ol_stream_from_fd(engine, client_fd, NULL);
    peer = ol_stream_from_fd(engine, peer_fd, NULL);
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
    verify_reset(engine, 0, 0, 80);
    verify_reset(engine, 2, 0, 90);
    verify_reset(engine, 2, 1, 100);
    verify_linger(engine, 1);
    verify_linger(engine, -1);

    req = ol_stream_request_new(stream, OL_SOP_CLOSE, 0, 9);
    ol_stream_submit(engine, req);
    settle(engine, req, 0, 0, "closing the adopted TCP endpoint succeeded");
    ol_stream_release(stream);

    check(ol_stream_engine_free(engine) == 0, "engine freed after the queue drained");
    printf("%s\n", failures == 0 ? "TCP PROBE PASS" : "TCP PROBE FAIL");
    return failures == 0 ? 0 : 1;
}
