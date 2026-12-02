#include <errno.h>
#include <stdatomic.h>
#include <sys/socket.h>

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
