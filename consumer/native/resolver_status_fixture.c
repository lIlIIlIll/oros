#define _GNU_SOURCE

#include <dlfcn.h>
#include <arpa/inet.h>
#include <errno.h>
#include <netdb.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct fixture_case {
    const char *host;
    const char *case_name;
    int status;
    int system_errno;
};

static const struct fixture_case cases[] = {
    {"absent.oros-resolver.test", "name", EAI_NONAME, 0},
    {"empty.oros-resolver.test", "no-data", 0, 0},
    {"later.oros-resolver.test", "temporary", EAI_AGAIN, 0},
    {"family.oros-resolver.test", "family", EAI_FAMILY, 0},
    {"system.oros-resolver.test", "system", EAI_SYSTEM, EIO},
    {"other.oros-resolver.test", "unknown", -50000, 0},
};

static char fixture_list_tag;

struct fixture_addresses {
    struct addrinfo nodes[3];
    struct sockaddr_in6 ipv6[3];
    struct sockaddr_in ipv4;
};

static void fixture_ipv6(struct fixture_addresses *list, size_t index, uint16_t port, int scoped)
{
    struct sockaddr_in6 *address = &list->ipv6[index];
    address->sin6_family = AF_INET6;
    address->sin6_port = port;
    address->sin6_scope_id = scoped ? (index == 2 ? 9 : 7) : 0;
    if (inet_pton(AF_INET6, scoped ? "fe80::1" : "2001:db8::10", &address->sin6_addr) != 1) { abort(); }
    list->nodes[index].ai_family = AF_INET6;
    list->nodes[index].ai_addrlen = sizeof(*address);
    list->nodes[index].ai_addr = (struct sockaddr *)address;
}

static int fixture_candidates(const char *service, int family, int scoped, struct addrinfo **out)
{
    struct fixture_addresses *list = calloc(1, sizeof(*list));
    if (list == NULL) { return EAI_MEMORY; }
    uint16_t port = htons((uint16_t)strtoul(service, NULL, 10));
    fixture_ipv6(list, 0, port, scoped);
    fixture_ipv6(list, 1, port, scoped);
    if (scoped) {
        fixture_ipv6(list, 2, port, scoped);
    } else {
        list->ipv4.sin_family = AF_INET;
        list->ipv4.sin_port = port;
        if (inet_pton(AF_INET, "192.0.2.10", &list->ipv4.sin_addr) != 1) { abort(); }
        list->nodes[2].ai_family = AF_INET;
        list->nodes[2].ai_addrlen = sizeof(list->ipv4);
        list->nodes[2].ai_addr = (struct sockaddr *)&list->ipv4;
    }
    list->nodes[0].ai_next = &list->nodes[1];
    list->nodes[1].ai_next = &list->nodes[2];
    list->nodes[0].ai_canonname = &fixture_list_tag;
    *out = &list->nodes[0];
    const char *selector = family == AF_INET ? "ipv4" : family == AF_INET6 ? "ipv6" : family == AF_UNSPEC ? "any" : "unknown";
    fprintf(stderr, "[resolver-fixture] %s requested=%s candidates=3\n", scoped ? "scopes" : "ordered", selector);
    return 0;
}

static const struct fixture_case *find_case(const char *host)
{
    if (host == NULL) { return NULL; }
    for (size_t n = 0; n < sizeof(cases) / sizeof(cases[0]); ++n) {
        if (strcmp(host, cases[n].host) == 0) { return &cases[n]; }
    }
    return NULL;
}

int getaddrinfo(const char *node, const char *service, const struct addrinfo *hints, struct addrinfo **out)
{
    if (node != NULL && strcmp(node, "all.oros-resolver.test") == 0) {
        return fixture_candidates(service, hints->ai_family, 0, out);
    }
    if (node != NULL && strcmp(node, "scopes.oros-resolver.test") == 0) {
        return fixture_candidates(service, hints->ai_family, 1, out);
    }
    const struct fixture_case *fixture = find_case(node);
    if (fixture == NULL) {
        int (*original)(const char *, const char *, const struct addrinfo *, struct addrinfo **) =
            dlsym(RTLD_NEXT, "getaddrinfo");
        if (original == NULL) { abort(); }
        return original(node, service, hints, out);
    }
    *out = NULL;
    if (fixture->status == 0) {
        *out = calloc(1, sizeof(**out));
        if (*out == NULL) { return EAI_MEMORY; }
        (*out)->ai_family = AF_UNIX;
    }
    fprintf(stderr, "[resolver-fixture] %s native=%d system=%d\n",
        fixture->case_name, fixture->status, fixture->system_errno);
    errno = fixture->system_errno;
    return fixture->status;
}

void freeaddrinfo(struct addrinfo *record)
{
    if (record != NULL && record->ai_canonname == &fixture_list_tag) {
        free(record);
        fputs("[resolver-fixture] candidates list freed\n", stderr);
        return;
    }
    if (record != NULL && record->ai_family == AF_UNIX && record->ai_addr == NULL) {
        free(record);
        fputs("[resolver-fixture] no-data list freed\n", stderr);
        return;
    }
    void (*original)(struct addrinfo *) = dlsym(RTLD_NEXT, "freeaddrinfo");
    if (original == NULL) { abort(); }
    original(record);
}
