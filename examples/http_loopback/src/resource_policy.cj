package oros_http_loopback_example

import oros.http.{Http1ClientRequest, Http1PoolPolicy, HttpAdmissionGroup, HttpCleartextAssembly, HttpClient,
    HttpMethod, HttpRequestPolicy, HttpResourceCaps, HttpResourcePolicy, HttpRoute}
import oros.io.{IOException, IOErrorKind, IOOptions}
import oros_linux.net.LinuxNetworkEngine

// A second pool sharing the group must not evict the first pool's idle TCP connection.
func qualifySharedOwners(net: LinuxNetworkEngine, first: String, second: String): Unit {
    let caps = HttpResourceCaps(3, 2, 1)
    let group = HttpAdmissionGroup(HttpResourcePolicy(caps, caps, caps, 1), 0)
    let policy = Http1PoolPolicy(group, base: Http1PoolPolicy(HttpRequestPolicy()))
    let route = HttpRoute(HttpCleartextAssembly(net))
    let client = HttpClient(route, poolPolicy: Some(policy))
    let other = HttpClient(route, poolPolicy: Some(policy))
    let options = boundedOptions(net.clock, budget: 8 * Duration.second)
    let get = Http1ClientRequest(HttpMethod("GET"))
    try {
        let held = client.request(first + "/owner-a", get, options: options)
        try {
            checkResourceOwner(group, first, 1)
            requireOwnerBusy(client, second, options)
        } finally { let _ = held.release(options: options) }
        checkResourceOwner(group, first, 0)
        requireOwnerBusy(other, second, options)
        let reused = client.request(first + "/owner-reuse", get, options: options)
        requireFixture("metered connection was not reusable", isReusableRelease(reused.release(options: options)))
        let replacement = client.request(second + "/owner-b", get, options: options)
        try {
            requireFixture("replacement response missing", replacement.head.status == 204)
            checkResourceOwner(group, second, 1)
        } finally { let _ = replacement.release(options: options) }
    } finally {
        try { other.close(options: options) } finally { client.close(options: options) }
    }
    let end = group.resourceSnapshot().getOrThrow()
    requireFixture("metered pool leaked rows", end.origins.isEmpty() && end.routes.isEmpty() &&
        end.total.activeConnections == 0 && end.total.reservedConnections == 0 && end.total.activeRequests == 0 &&
        end.total.highWaterConnections == 1 && end.waiting == 0)
    println("PASS http1-shared-owners")
}

private func checkResourceOwner(group: HttpAdmissionGroup, origin: String, requests: Int64): Unit {
    let snapshot = group.resourceSnapshot().getOrThrow()
    requireFixture("wrong HTTP owner", snapshot.origins.size == 1 && snapshot.origins[0].origin == origin &&
        snapshot.routes.size == 1 && snapshot.routes[0].proxy.isNone() && snapshot.routes[0].origin == origin &&
        snapshot.routes[0].counts.activeConnections == 1 && snapshot.total.activeRequests == requests &&
        snapshot.origins[0].counts.activeRequests == requests && !snapshot.isSealed)
}

private func requireOwnerBusy(client: HttpClient, origin: String, options: IOOptions): Unit {
    let refused = try {
        let reply = client.request(origin + "/not-admitted", Http1ClientRequest(HttpMethod("GET")), options: options)
        reply.abort()
        false
    } catch (error: IOException) { error.kind == IOErrorKind.Busy && error.transferred == 0 }
    requireFixture("an occupied owner was displaced", refused)
}
