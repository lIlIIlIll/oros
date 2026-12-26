/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/internal/http_resource_observation_test.cj. Exercise real client admission,
 * not externally incremented rejection counters. */
package oros.http

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.{IOErrorKind, IOException, IOOptions, readExactDirect, writeAllDirect}
import oros.testing.MemoryDuplex
import oros.time.{Clock, SystemClock}
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

private class OwnerObservationRoute <: HttpConnectionAssembly {
    let peers = ArrayList<MemoryDuplex>()
    public prop clock: Clock { get() { SystemClock() } }
    public func assemble(_: HttpOrigin, options!: IOOptions): HttpDuplex {
        options.checkActive(clock)
        let (wire, peer) = MemoryDuplex.pair(capacity: 1024)
        peers.add(peer)
        writeAllDirect(peer, ByteView("HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 1\r\n\r\nx"))
        HttpDuplex(wire, wire, wire)
    }

    func expectRequest(index: Int64, host: String): Unit {
        let expected = "GET / HTTP/1.1\r\nHost: ${host}\r\n\r\n"
        let observed = Array<Byte>(expected.size, repeat: 0)
        readExactDirect(peers[index], observed)
        @Expect(observed, expected.toArray())
    }
}

private func finishOwnerResponse(response: Http1Response): Unit {
    let byte = [0u8]
    @Expect(response.read(byte), 1)
    @Expect(byte[0], b'x')
    @Expect(response.read(byte), 0)
    @Expect(response.release() == Http1Release.Discarded)
    response.close()
}

@Test
func lastOwnerReleaseAdmitsTheRefusedOriginWithoutErasingItsCount(): Unit {
    spawnScoped {
        let route = OwnerObservationRoute()
        let policy = HttpRequestPolicy(maximumRequests: 2, maximumRequestsPerOrigin: 1,
            maximumOwners: 1, maximumWaiters: 0)
        let client = HttpClient(HttpRoute(route), poolPolicy: Some(Http1PoolPolicy(policy)))
        let request = Http1ClientRequest(HttpMethod("GET"))
        let beta = "http://beta.test/"
        try {
            let held = client.request("http://alpha.test/", request)
            route.expectRequest(0, "alpha.test")
            let stopped = CancellationSource()
            stopped.cancel()
            let cancel = @AssertThrows[IOException](client.request(beta, request, options: IOOptions(token: stopped.token)))
            @Expect(cancel.kind == IOErrorKind.Cancelled && cancel.transferred == 0)
            @Expect(client.requestSnapshot().getOrThrow().rejectedRequests, 0)
            let refused = @AssertThrows[IOException](client.request(beta, request))
            @Expect(refused.kind == IOErrorKind.Busy && refused.transferred == 0)
            @Expect(route.peers.size, 1)
            let full = client.requestSnapshot().getOrThrow()
            @Expect(full.rejectedRequests == 1 && full.owners == 1 && full.activeRequests == 1)
            finishOwnerResponse(held)
            @Expect(client.requestSnapshot().getOrThrow().owners, 0)
            let next = client.request(beta, request)
            route.expectRequest(1, "beta.test")
            finishOwnerResponse(next)
            let end = client.requestSnapshot().getOrThrow()
            @Expect(end.rejectedRequests == 1 && end.activeRequests == 0 && end.owners == 0 && end.queuedRequests == 0)
        } finally {
            try { client.close() } finally { for (peer in route.peers) { peer.abort() } }
        }
    }.await()
}
