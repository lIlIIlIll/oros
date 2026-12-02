/* Qualification only. Pass through the original connect, and count attempts
 * to the two real listeners. In preflight, also watch off-route TCP attempts.
 * An exit gate keeps the app's fd table alive while the driver sees FIN. */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <dlfcn.h>
#include <errno.h>
#include <limits.h>
#include <netinet/in.h>
#include <stdlib.h>
#include <sys/socket.h>
#include <unistd.h>

static int (*real_connect)(int, const struct sockaddr *, socklen_t);
static int control;
static unsigned short port_a, port_b;
static int preflight;

static int setting(const char *name, int min, int max) {
    const char *value = getenv(name);
    char *end;
    if (value == NULL) _exit(125);
    long n = strtol(value, &end, 10);
    if (*end != '\0' || n < min || n > max) _exit(125);
    return (int)n;
}

static void event(char code) {
    int saved = errno;
    ssize_t n;
    do { n = send(control, &code, 1, MSG_NOSIGNAL); } while (n < 0 && errno == EINTR);
    if (n != 1) _exit(125);
    errno = saved;
}

__attribute__((constructor)) static void load(void) {
    control = setting("CONFIG_HTTP_WITNESS_FD", 3, INT_MAX);
    port_a = htons((unsigned short)setting("CONFIG_HTTP_PORT_A", 1, USHRT_MAX));
    port_b = htons((unsigned short)setting("CONFIG_HTTP_PORT_B", 1, USHRT_MAX));
    preflight = setting("CONFIG_HTTP_NO_ROUTE", 0, 1);
    real_connect = (int (*)(int, const struct sockaddr *, socklen_t))dlsym(RTLD_NEXT, "connect");
    if (real_connect == NULL || port_a == port_b) _exit(125);
    event('L');
}

int connect(int fd, const struct sockaddr *address, socklen_t size) {
    int saved = errno;
    if (address != NULL && size >= sizeof(address->sa_family)) {
        char code = '\0';
        if (address->sa_family == AF_INET && size >= sizeof(struct sockaddr_in)) {
            const struct sockaddr_in *endpoint = (const struct sockaddr_in *)address;
            if (endpoint->sin_addr.s_addr == htonl(INADDR_LOOPBACK)) {
                if (endpoint->sin_port == port_a) code = 'A';
                if (endpoint->sin_port == port_b) code = 'B';
            }
        }
        if (code != '\0' || (preflight && (address->sa_family == AF_INET || address->sa_family == AF_INET6))) {
            int type;
            socklen_t len = sizeof(type);
            if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &len) == 0 && type == SOCK_STREAM) {
                event(code != '\0' ? code : 'X');
            }
        }
    }
    errno = saved;
    return real_connect(fd, address, size);
}

__attribute__((destructor)) static void hold_exit(void) {
    event('Q');
    char permit;
    ssize_t n;
    do { n = recv(control, &permit, 1, 0); } while (n < 0 && errno == EINTR);
    if (n != 1 || permit != 'R') _exit(125);
}
