/* Qualification only: fail once after a successful bind with the same errno
 * as a real duplicate bind. No socket handle escapes either call. */
#include <errno.h>
#include <stdatomic.h>
#include <sys/socket.h>
#include <unistd.h>

static atomic_int fail_listen;
static atomic_int fail_option;
static atomic_int fail_query;
static atomic_int peer_site;

enum { PEER_CONNECT = 1, PEER_READ, LOCAL_READ };

void ol_arm_peer_failure(int site)
{
    peer_site = site;
}

static int fail_peer_site(int site)
{
    if (!atomic_compare_exchange_strong(&peer_site, &site, 0)) {
        return 0;
    }
    errno = EIO;
    return 1;
}

int ol_qualified_connect(int fd, const struct sockaddr *address, socklen_t length)
{
    return fail_peer_site(PEER_CONNECT) ? -1 : connect(fd, address, length);
}

int ol_qualified_getpeername(int fd, struct sockaddr *address, socklen_t *length)
{
    return fail_peer_site(PEER_READ) ? -1 : getpeername(fd, address, length);
}

int ol_qualified_getsockname(int fd, struct sockaddr *address, socklen_t *length)
{
    return fail_peer_site(LOCAL_READ) ? -1 : getsockname(fd, address, length);
}

static atomic_int watch_socket;
static atomic_int watched_fd = -1;
static atomic_int release_count;

void ol_arm_listener_query(int error)
{
    fail_query = error;
}

int ol_qualified_getsockopt(int fd, int level, int option, void *value, socklen_t *length)
{
    if (level == SOL_SOCKET && option == SO_REUSEADDR) {
        int error = atomic_exchange(&fail_query, 0);
        if (error != 0) {
            errno = error;
            return -1;
        }
    }
    return getsockopt(fd, level, option, value, length);
}

void ol_arm_active_option(void)
{
    atomic_store(&fail_option, 1);
}

int ol_qualified_setsockopt(int fd, int level, int option, const void *value, socklen_t length)
{
    if (level == SOL_SOCKET && option == SO_BROADCAST && atomic_exchange(&fail_option, 0)) {
        errno = EACCES;
        return -1;
    }
    return setsockopt(fd, level, option, value, length);
}

/* Observe one socket generation. Report a failure only after actually
 * releasing it; never use its descriptor number to perform another close. */
void ol_arm_endpoint_release(void)
{
    release_count = 0;
    watch_socket = 1;
}

int ol_qualified_socket(int family, int type, int protocol)
{
    int fd = socket(family, type, protocol);
    if (fd >= 0 && atomic_exchange(&watch_socket, 0)) {
        watched_fd = fd;
    }
    return fd;
}

int ol_qualified_close(int fd)
{
    // Count attempts, not just successful closes, until the test disarms
    // the generation before rebinding. Never retry a retired descriptor.
    const int selected = fd >= 0 && fd == watched_fd;
    if (selected && ++release_count > 1) {
        errno = EBADF;
        return -1;
    }
    int result = close(fd);
    if (selected && result == 0) {
        errno = EIO;
        return -1;
    }
    return result;
}

int ol_endpoint_release_count(void)
{
    watched_fd = -1;
    return release_count;
}

void ol_arm_listen_failure(void)
{
    atomic_store(&fail_listen, 1);
}

int ol_qualified_listen(int fd, int backlog)
{
    if (atomic_exchange(&fail_listen, 0)) {
        errno = EADDRINUSE;
        return -1;
    }
    return listen(fd, backlog);
}
