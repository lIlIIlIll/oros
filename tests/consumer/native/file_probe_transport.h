#ifndef OROS_CONSUMER_FILE_PROBE_TRANSPORT_H
#define OROS_CONSUMER_FILE_PROBE_TRANSPORT_H

#include <arpa/inet.h>
#include <netinet/in.h>
#include <stdint.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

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

#endif
