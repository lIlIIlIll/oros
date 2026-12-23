/* D-058: admission and dispatch cannot share a failure sign on the v2 ABI. */
#include "ol_network.h"
#include <assert.h>
#include <errno.h>
#include <poll.h>
#include <stdio.h>
#include <unistd.h>

#ifdef NDEBUG
#error UDP control checks require assertions
#endif

int main(void)
{
    int32_t error = 0;
    void *engine = ol_net_new(4, 4096, &error);
    assert(engine != NULL && error == 0);
    int wake = ol_net_take_wake_fd(engine);
    assert(wake >= 0);
    const uint8_t loop[] = {127, 0, 0, 1};
    const int32_t address[] = {OL_NET_FAMILY_INET, 0, 0};
    const struct ol_net_udp_bind_config config = {.ipv6_only = -1};
    void *ep = ol_net_udp(engine, loop, address, &config, &error);
    assert(ep != NULL && error == 0);
    int32_t value = 42;
    assert(ol_net_udp_option_v2(ep, OL_NET_UDP_MULTICAST_INTERFACE, 0, &value) == EOPNOTSUPP);
    assert(ol_net_udp_option(ep, OL_NET_UDP_MULTICAST_INTERFACE, 0, &value) == -EOPNOTSUPP);
    assert(value == 42);
    assert(ol_net_udp_option_v2(ep, OL_NET_UDP_BROADCAST, 0, &value) == 0 && value == 0);
    const uint8_t group[] = {239, 255, 0, 17};
    int32_t status = ol_net_udp_membership_v2(ep, group, OL_NET_FAMILY_INET, INT32_MAX, 1);
    assert(status == ENODEV || status == EADDRNOTAVAIL);
    assert(ol_net_udp_membership(ep, group, OL_NET_FAMILY_INET, INT32_MAX, 1) == -status);
    assert(ol_net_endpoint_close(ep) == 0);
    assert(ol_net_udp_option_v2(ep, OL_NET_UDP_MULTICAST_INTERFACE, 0, &value) == -EBADF);
    assert(ol_net_udp_membership_v2(ep, group, OL_NET_FAMILY_INET, INT32_MAX, 1) == -EBADF);
    assert(ol_net_endpoint_free(ep) == 0);
    ol_net_stop(engine);
    void *control = ol_net_request_shutdown(engine);
    assert(control != NULL);
    // No requests were submitted. Only the join and post-ack state transitions
    // matter; a wake byte proves neither. The launcher bounds both waits.
    while (ol_net_exit_outcome(control) == 0) {
        (void)poll(NULL, 0, 1);
    }
    assert(ol_net_exit_outcome(control) == 1);
    assert(close(wake) == 0);
    assert(ol_net_ack_exit(engine) == 0);
    while (ol_net_destroyable(engine) == 0) {
        (void)poll(NULL, 0, 1);
    }
    assert(ol_net_destroyable(engine) == 1);
    assert(ol_net_destroy(engine) == 0);
    puts("PASS UDP ABI dispatch=positive admission=negative legacy=negative joined=1");
    return 0;
}
