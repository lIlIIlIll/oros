/*
 * NE12: stop an engine while its notification handshake is still in progress.
 *
 * The managed constructor blocks until the acknowledgement arrives, so this
 * window cannot be reached from managed code without publishing a half-built
 * engine. It is therefore exercised here, against the same public native entry
 * points the provider uses, and never touches production code paths.
 *
 * Expected: the handshake aborts, the candidate connection is released, the
 * listener is closed, no usable engine is published, and retirement completes
 * in order (joined before free).
 */

#include "../../../src/platforms/linux/native/ol_native.h"

#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

static void ne12_note(const char *text)
{
    (void)fprintf(stderr, "[ne12] %s\n", text);
}

static int ne12_connect(int port)
{
    struct sockaddr_in addr;
    int fd = socket(AF_INET, SOCK_STREAM, 0);

    if (fd < 0) {
        return -1;
    }
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

/* Returns 0 when the whole NE12 sequence holds, -1 otherwise. */
int oros_ne12_init_stop(void)
{
    void *engine = ol_engine_new(1);
    int port;
    int fd;
    uint8_t partial[8];
    int i;
    int joined = 0;

    if (engine == NULL) {
        ne12_note("engine-start-failed");
        return -1;
    }
    port = ol_engine_port(engine);
    fd = ne12_connect(port);
    if (fd < 0) {
        ne12_note("candidate-connect-failed");
        (void)ol_engine_stop(engine);
        return -1;
    }

    /*
     * Half a token: the native side is now blocked inside its handshake read,
     * which is the state "initialization in progress" refers to.
     */
    for (i = 0; i < 8; i++) {
        partial[i] = (uint8_t)ol_engine_token(engine, i);
    }
    if (write(fd, partial, sizeof(partial)) != (ssize_t)sizeof(partial)) {
        ne12_note("partial-token-write-failed");
        close(fd);
        (void)ol_engine_stop(engine);
        return -1;
    }
    /*
     * Wait until the native side has really accepted this candidate and
     * consumed part of the token. Without this the stop could be observed by
     * the listener's own poll before any handshake work started, which is a
     * different (and much easier) window than "initialization in progress".
     */
    {
        int consumed = 0;

        for (i = 0; i < 5000; i++) {
            consumed = ol_engine_handshake_bytes(engine);
            if (consumed > 0) {
                break;
            }
            {
                struct timespec nap;

                nap.tv_sec = 0;
                nap.tv_nsec = 1000000L;
                (void)nanosleep(&nap, NULL);
            }
        }
        if (consumed <= 0) {
            ne12_note("handshake-never-start");
            close(fd);
            (void)ol_engine_stop(engine);
            return -1;
        }
        {
            char line[96];

            (void)snprintf(line, sizeof(line), "handshake-pending consumed=%d joined=0", consumed);
            ne12_note(line);
        }
    }
    if (ol_engine_exit_stage(engine) != OL_FILE_EXIT_RUNNING) {
        ne12_note("engine-reported-joined-before-stop");
        close(fd);
        (void)ol_engine_stop(engine);
        return -1;
    }

    /* Stop while the handshake is still waiting for the remaining bytes. */
    void *confirmation = ol_engine_stop(engine);
    {
        struct timespec started;
        struct timespec finished;
        long elapsed_ms;

        (void)clock_gettime(CLOCK_MONOTONIC, &started);
        for (i = 0; i < 5000; i++) {
            if (ol_file_exit_outcome(confirmation) == 1) {
                joined = 1;
                break;
            }
            {
                struct timespec nap;

                nap.tv_sec = 0;
                nap.tv_nsec = 1000000L;
                (void)nanosleep(&nap, NULL);
            }
        }
        (void)clock_gettime(CLOCK_MONOTONIC, &finished);
        elapsed_ms = (finished.tv_sec - started.tv_sec) * 1000L +
            (finished.tv_nsec - started.tv_nsec) / 1000000L;
        if (joined) {
            char line[96];

            (void)snprintf(line, sizeof(line), "retirement-ms=%ld", elapsed_ms);
            ne12_note(line);
        }
    }
    if (!joined) {
        ne12_note("retirement-did-not-complete");
        close(fd);
        return -1;
    }
    if (ol_file_exit_cause(confirmation) != 0) {
        ne12_note("planned-stop-has-fault-cause");
        close(fd);
        return -1;
    }
    ne12_note("stopped-mid-handshake joined=1");

    /*
     * The candidate connection must be gone. A peer read sees either a clean
     * EOF (0, the native side closed it) or a reset; anything else — a
     * successful byte, or a stray errno — means the socket is still live.
     */
    {
        uint8_t byte;
        ssize_t got = recv(fd, &byte, 1, 0);

        if (got > 0) {
            ne12_note("candidate-connection-still-open");
            close(fd);
            return -1;
        }
        if (got < 0 && errno != ECONNRESET && errno != EPIPE) {
            ne12_note("candidate-connection-not-reset");
            close(fd);
            return -1;
        }
        ne12_note(got == 0 ? "candidate-connection-eof" : "candidate-connection-reset");
    }
    close(fd);
    ne12_note("candidate-connection-retired");

    /* The listener must be closed: a fresh candidate cannot connect. */
    {
        int again = ne12_connect(port);

        if (again >= 0) {
            ne12_note("listener-still-accepting");
            close(again);
            return -1;
        }
    }
    ne12_note("listener-retired");

    /*
     * Only now may the native state be reclaimed, and only once. A non-zero
     * return would mean requests outlived retirement.
     */
    if (ol_engine_ack_exit(engine) != 0) {
        ne12_note("exit-confirmation-not-acknowledged");
        return -1;
    }
    for (i = 0; i < 5000 && ol_engine_exit_stage(engine) != OL_FILE_EXIT_DESTROYABLE; i++) {
        const struct timespec nap = { .tv_nsec = 1000000L };
        (void)nanosleep(&nap, NULL);
    }
    if (ol_engine_free(engine) != 0) {
        ne12_note("native-state-not-reclaimable");
        return -1;
    }
    ne12_note("native-state-reclaimed");
    return 0;
}
