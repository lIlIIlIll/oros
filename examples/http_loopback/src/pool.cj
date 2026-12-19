package oros_http_loopback_example

import oros.http.{Http1ClientRequest, HttpAssemblyErrorCode, HttpAssemblyException, HttpCleartextAssembly,
    HttpClient, HttpMethod, HttpRoute, Http1PoolPolicy}
import oros.io.IOOptions
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine

func qualifyHttpPool(first: String, second: String, third: String): Int64 {
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            let policy = Http1PoolPolicy(maximumConnections: 2, maximumConnectionsPerOrigin: 1,
                maximumIdleConnections: 1, maximumWaiters: 0)
            let client = HttpClient(HttpRoute(HttpCleartextAssembly(net)), poolPolicy: Some(policy))
            let options = boundedOptions(net.clock, budget: 8 * Duration.second)
            let get = Http1ClientRequest(HttpMethod("GET"))
            try {
                let a = client.request(first + "/held-a", get, options: options)
                let b = client.request(second + "/held-b", get, options: options)
                requireFixture("missing independent TCP responses", a.head.status == 204 && b.head.status == 204)
                requireFixture("native leased count disagrees with actual responses", client.observationSnapshot().leasedConnections == 2)
                expectPoolRefusal(client, first + "/per-origin-must-not-send", get, options)
                expectPoolRefusal(client, third + "/total-must-not-dial", get, options)
                a.abort()
                let c = client.request(third + "/after-retirement", get, options: options)
                requireFixture("third connection did not use returned capacity", c.head.status == 204)
                requireFixture("first idle return was not reusable", isReusableRelease(b.release(options: options)))
                requireFixture("extra idle resource was retained", !isReusableRelease(c.release(options: options)))
                let again = client.request(second + "/same-connection", get, options: options)
                requireFixture("retained connection did not carry the following response", again.head.status == 204)
                client.retire(options: options)
                let draining = client.observationSnapshot()
                requireFixture("already-published response lost its retirement charge",
                    draining.leasedConnections == 1 && draining.drainingConnections == 1 && draining.idleConnections == 0)
                expectPoolRefusal(client, second + "/retiring-must-not-send", get, options)
                requireFixture("retiring client returned to its idle cache", !isReusableRelease(again.release(options: options)))
                requireFixture("native retirement did not clear the drain count", client.observationSnapshot().drainingConnections == 0)
            } finally { client.close(options: options) }
            qualifySharedOwners(net, first, second)
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
    println("PASS http1-configured-pool")
    0
}

private func expectPoolRefusal(client: HttpClient, url: String, request: Http1ClientRequest, options: IOOptions): Unit {
    let refused = try { client.request(url, request, options: options); false }
    catch (failure: HttpAssemblyException) { failure.code == HttpAssemblyErrorCode.MessageFailed }
    requireFixture("configured HTTP pool admitted a request above its limit", refused)
}
