/* Qualification TU only. Forward real calls through the chosen position.
 * Each trial starts before socket/accept4 and ends after the managed failure.
 * The descriptor number is an observation, never used for another syscall. */
#define _GNU_SOURCE
#include "transport_option_window.c"
#include <stdatomic.h>
#include <unistd.h>

enum {
    STAGE_IDLE, STAGE_SET, STAGE_ACCEPT, STAGE_CONNECT, STAGE_BIND, STAGE_PAUSE_ACCEPT,
    STAGE_CREATE, STAGE_UNSUPPORTED, STAGE_CHILD, STAGE_TIMEOUT, STAGE_LOCAL, STAGE_SEND, STAGE_RECEIVE
};
static atomic_int operation, position, observed_fd, calls, closed, created, successes;

void ol_stage_arm(int32_t mode, int32_t index)
{
    observed_fd = -1;
    calls = 0;
    closed = 0;
    created = 0;
    successes = 0;
    position = index;
    operation = mode;
}

static void observe_created(int fd)
{
    if (fd >= 0 && operation != STAGE_IDLE) {
        observed_fd = fd;
        ++created;
    }
}

int ol_stage_socket(int family, int type, int protocol)
{
    if (operation == STAGE_CREATE) {
        ++calls;
        errno = EMFILE;
        return -1;
    }
    int fd = socket(family, type, protocol);
    observe_created(fd);
    return fd;
}

int ol_stage_accept(int listener, struct sockaddr *address, socklen_t *length, int flags)
{
    if (operation == STAGE_ACCEPT) {
        ++calls;
        errno = EIO;
        return -1;
    }
    int fd = accept4(listener, address, length, flags);
    observe_created(fd);
    return fd;
}

int ol_stage_connect(int fd, const struct sockaddr *address, socklen_t length)
{
    if ((operation == STAGE_CONNECT || operation == STAGE_TIMEOUT) && fd == observed_fd) {
        ++calls;
        errno = operation == STAGE_TIMEOUT ? ETIMEDOUT : EIO;
        return -1;
    }
    return connect(fd, address, length);
}

int ol_stage_bind(int fd, const struct sockaddr *address, socklen_t length)
{
    if (operation == STAGE_BIND && fd == observed_fd) {
        ++calls;
        errno = EIO;
        return -1;
    }
    return bind(fd, address, length);
}

int ol_stage_set(int fd, int level, int name, const void *value, socklen_t length)
{
    if ((operation == STAGE_UNSUPPORTED || operation == STAGE_CHILD) && fd == observed_fd) {
        ++calls;
        errno = operation == STAGE_CHILD ? EINVAL : EOPNOTSUPP;
        return -1;
    }
    if (operation == STAGE_PAUSE_ACCEPT && fd == observed_fd) {
        if (++calls == 1) { pause_control(); }
        int status = setsockopt(fd, level, name, value, length);
        if (!status) { ++successes; }
        return status;
    }
    if (operation != STAGE_SET || fd != observed_fd) {
        return setsockopt(fd, level, name, value, length);
    }
    if (++calls == position) {
        // Armed only for reactor-owned TCP sockets, never a synchronous bind.
        pause_control();
        errno = EIO;
        return -1;
    }
    int status = setsockopt(fd, level, name, value, length);
    if (!status) { ++successes; }
    return status;
}

int ol_stage_local(int fd, struct sockaddr *address, socklen_t *length)
{
    if (operation == STAGE_LOCAL && fd == observed_fd) {
        ++calls;
        errno = EIO;
        return -1;
    }
    return getsockname(fd, address, length);
}

ssize_t ol_stage_send(int fd, const void *data, size_t size, int flags, const struct sockaddr *addr, socklen_t len)
{
    if (operation == STAGE_SEND) {
        ++calls;
        errno = ECONNRESET;
        return -1;
    }
    return sendto(fd, data, size, flags, addr, len);
}

ssize_t ol_stage_receive(int fd, struct msghdr *msg, int flags)
{
    if (operation == STAGE_RECEIVE) {
        ++calls;
        errno = ECONNRESET;
        return -1;
    }
    return recvmsg(fd, msg, flags);
}

int ol_stage_close(int fd)
{
    int tracked = operation != STAGE_IDLE && fd == observed_fd;
    int status = close(fd);
    if (tracked) { closed += status == 0 ? 1 : 2; }
    return status;
}

int32_t ol_stage_finish(void)
{
    int mode = atomic_exchange(&operation, STAGE_IDLE);
    // The managed handoff may own the close after native success. In this
    // case the peer must independently observe EOF before the test passes.
    if (mode == STAGE_PAUSE_ACCEPT) {
        return created == 1 && calls == 7 && successes == 7;
    }
    int sockets = mode == STAGE_ACCEPT || mode == STAGE_CREATE || mode == STAGE_SEND || mode == STAGE_RECEIVE ? 0 : 1;
    int prefix = mode == STAGE_SET ? position - 1 : 0;
    return mode != STAGE_IDLE && calls == prefix + 1 && successes == prefix &&
        created == sockets && closed == sockets;
}
