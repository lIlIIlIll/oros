#define _GNU_SOURCE
#include "ol_stream.h"

#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

int ol_test_tcp_connect(int port)
{
    struct sockaddr_in address;
    int fd;

    fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        return -1;
    }
    memset(&address, 0, sizeof(address));
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    address.sin_port = htons((uint16_t)port);
    if (connect(fd, (struct sockaddr *)&address, sizeof(address)) != 0) {
        close(fd);
        return -1;
    }
    (void)fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK);
    return fd;
}
int ol_test_tcp_pair(int fds[2], int send_buffer)
{
    int listener = -1;
    int client = -1;
    int peer = -1;
    int port;
    int flags;
    int rc = -EIO;

    if (fds == NULL || send_buffer <= 0) {
        return -EINVAL;
    }
    listener = ol_test_tcp_listen(&port);
    if (listener < 0) {
        rc = errno == 0 ? -EIO : -errno;
        goto fail;
    }
    client = ol_test_tcp_connect(port);
    if (client < 0) {
        rc = errno == 0 ? -EIO : -errno;
        goto fail;
    }
    peer = ol_test_tcp_accept(listener);
    if (peer < 0) {
        rc = errno == 0 ? -EIO : -errno;
        goto fail;
    }
    if (setsockopt(client, SOL_SOCKET, SO_SNDBUF, &send_buffer, sizeof(send_buffer)) != 0) {
        rc = -errno;
        goto fail;
    }
    flags = fcntl(peer, F_GETFL, 0);
    if (flags < 0 || fcntl(peer, F_SETFL, flags & ~O_NONBLOCK) != 0) {
        rc = -errno;
        goto fail;
    }
    close(listener);
    fds[0] = client;
    fds[1] = peer;
    return 0;

fail:
    if (listener >= 0) {
        close(listener);
    }
    if (client >= 0) {
        close(client);
    }
    if (peer >= 0) {
        close(peer);
    }
    return rc;
}

int64_t ol_test_tcp_fill_send_buffer(int fd)
{
    uint8_t bytes[16384];
    int64_t total = 0;
    const int64_t limit = INT64_C(64) * 1024 * 1024;

    if (fd < 0) {
        return -EINVAL;
    }
    memset(bytes, 0x61, sizeof(bytes));
    while (total < limit) {
        ssize_t n = send(fd, bytes, sizeof(bytes), MSG_NOSIGNAL);
        if (n > 0) {
            total += (int64_t)n;
        } else if (n == 0) {
            return -EIO;
        } else if (errno == EINTR) {
            continue;
        } else if (errno == EAGAIN || errno == EWOULDBLOCK) {
            return total;
        } else {
            return -errno;
        }
    }
    return -ENOBUFS;
}

int ol_test_tcp_wait_reset(int fd, int timeout_ms)
{
    /* POLLERR observes the reset without clearing SO_ERROR before send. */
    struct pollfd descriptor = {.fd = fd, .events = 0};
    const int ready = poll(&descriptor, 1, timeout_ms);
    return ready < 0 ? -errno : (ready == 1 && (descriptor.revents & POLLERR) != 0);
}

int ol_test_tcp_abort_peer(int fd)
{
    struct linger reset = {1, 0};

    if (fd < 0) {
        return -EINVAL;
    }
    if (setsockopt(fd, SOL_SOCKET, SO_LINGER, &reset, sizeof(reset)) != 0) {
        return -errno;
    }
    return close(fd) == 0 ? 0 : -errno;
}

int ol_test_tcp_read_exact(int fd, unsigned char *buffer, int64_t count)
{
    int64_t offset = 0;

    if (fd < 0 || count < 0 || (count > 0 && buffer == NULL)) {
        return -EINVAL;
    }
    if ((uint64_t)count > (uint64_t)SIZE_MAX) {
        return -EOVERFLOW;
    }
    while (offset < count) {
        ssize_t n = read(fd, buffer + (size_t)offset, (size_t)(count - offset));
        if (n > 0) {
            offset += (int64_t)n;
        } else if (n == 0) {
            return -EPIPE;
        } else if (errno != EINTR) {
            return -errno;
        }
    }
    return 0;
}

int ol_test_tcp_expect_eof(int fd)
{
    unsigned char byte;
    ssize_t n;

    if (fd < 0) {
        return -EINVAL;
    }
    do {
        n = read(fd, &byte, sizeof(byte));
    } while (n < 0 && errno == EINTR);
    if (n == 0) {
        return 1;
    }
    if (n > 0) {
        return 0;
    }
    return -errno;
}
