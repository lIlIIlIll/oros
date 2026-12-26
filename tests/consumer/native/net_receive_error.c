#include <arpa/inet.h>
#include <errno.h>
#include <stdatomic.h>
#include <stdint.h>
#include <sys/socket.h>
#include "../../../src/platforms/linux/native/ol_network.h"

/* Only the qualification copy of ol_network.o redirects recvmsg here. */
static atomic_int fail_next;

void ol_test_net_receive_ecanceled(void)
{
    atomic_store(&fail_next, 1);
}

ssize_t ol_test_net_recvmsg(int fd, struct msghdr *message, int flags)
{
    if (atomic_exchange(&fail_next, 0)) {
        errno = ECANCELED;
        return -1;
    }
    return recvmsg(fd, message, flags);
}

/* Only the qualification archive renames the real submit entry point. */
static atomic_int stop_next_submission;
int32_t ol_net_submit_uninstrumented(void *engine, void *request);

void ol_test_net_stop_next_submission(int32_t code)
{
    atomic_store(&stop_next_submission, code);
}

int32_t ol_net_submit(void *engine, void *request)
{
    const int32_t stop = atomic_exchange(&stop_next_submission, 0);
    if (stop != 0 && ol_net_request_stop(request, stop) != 1) {
        return -EINVAL;
    }
    return ol_net_submit_uninstrumented(engine, request);
}

/* Never enable SO_REUSEADDR: this witness must fail to bind while the
 * provider still owns the original local unicast port. */
int32_t ol_test_net_udp_witness(void)
{
    int fd = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);
    return fd >= 0 ? fd : -errno;
}

int32_t ol_test_net_bind_loopback_udp(int32_t fd, int32_t port)
{
    struct sockaddr_in addr = {.sin_family = AF_INET, .sin_port = htons((uint16_t)port),
                               .sin_addr = {.s_addr = htonl(INADDR_LOOPBACK)}};
    return bind(fd, (const struct sockaddr *)&addr, sizeof(addr)) == 0 ? 0 : -errno;
}
