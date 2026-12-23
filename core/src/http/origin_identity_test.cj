/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/http/package_test.cj and src/internal/http1/pool_key_test.cj. Oros retains
 * the written authority and decides reuse inside a route, not by a public key. */
package oros.http

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.io.{IOOptions, readExactDirect, writeAllDirect}
import oros.testing.MemoryDuplex
import oros.time.Clock
import std.unittest.*
import std.unittest.testmacro.*

@Test
func secureOriginDefaultsWithoutRewritingTheAuthority(): Unit {
    let origin = HttpOrigin.parse("HTTPS://Example.COM")
    @Expect(origin.isSecure)
    @Expect(origin.port, 443)
    @Expect(!origin.explicitPort)
    @Expect(origin.host, "Example.COM")
    @Expect(origin.authority, "Example.COM")
    @Expect(origin.requestTarget, "/")
    @Expect(origin.sameOrigin(HttpOrigin.parse("https://example.com:443/path")))
    @Expect(!origin.sameOrigin(HttpOrigin.parse("http://example.com:443/")))
    @Expect(!origin.sameOrigin(HttpOrigin.parse("https://example.com:8443/")))
    @Expect(!origin.sameOrigin(HttpOrigin.parse("https://other.test/")))
}

@Test
func ambiguousHttpUrlsFailAtOriginAdmission(): Unit {
    for (text in ["ftp://example.com/", "https://user@example.com/", "https://2001:db8::1/",
        "https://[1::2::3]/", "https://[1:2:3]/", "https://999.1.1.1/", "https://01.2.3.4/",
        "https://example.com:0/", "https://example.com:65536/", "https://example.com/bad path",
        "https://example.com/%zz", "https://example.com/#fragment", "https://例子.test/"]) {
        let failure = @AssertThrows[HttpAssemblyException](HttpOrigin.parse(text))
        @Expect(failure.code == HttpAssemblyErrorCode.InvalidOrigin)
    }
}

private class SingleOriginWire <: HttpConnectionAssembly {
    private let wire: MemoryDuplex
    private var acquired = false
    init(wire: MemoryDuplex) { this.wire = wire }
    public prop clock: Clock { get() { wire.clock } }

    public func assemble(_: HttpOrigin, options!: IOOptions): HttpDuplex {
        options.checkActive(clock)
        if (acquired) { throw IllegalStateException("Equivalent origin dialed twice") }
        acquired = true
        HttpDuplex(wire, wire, wire)
    }
}

@Test
func pooledRequestsShareTheOriginButKeepTheirOwnWireSpelling(): Unit {
    spawnScoped {
        let (wire, peer) = MemoryDuplex.pair(capacity: 1024, maxChunk: 3)
        let policy = Http1PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1,
            maximumIdleConnections: 1, maximumWaiters: 1)
        let client = HttpClient(HttpRoute(SingleOriginWire(wire)), poolPolicy: Some(policy))
        try {
            for (url in ["HTTP://Example.COM", "http://example.com:80/next?q=1"]) {
                writeAllDirect(peer, ByteView("HTTP/1.1 204 No Content\r\n\r\n"))
                let response = client.request(url, Http1ClientRequest(HttpMethod("GET")))
                @Expect(response.head.status, 204)
                @Expect(response.release() == Http1Release.Reusable)
            }
            client.close()
            let expected = "GET / HTTP/1.1\r\nHost: Example.COM\r\n\r\n" +
                "GET /next?q=1 HTTP/1.1\r\nHost: example.com\r\n\r\n"
            let actual = Array<Byte>(expected.size, repeat: 0)
            readExactDirect(peer, actual)
            @Expect(actual, expected.toArray())
            @Expect(peer.read([0u8]), 0)
        } finally {
            try { client.close() } finally { try { wire.abort() } finally { peer.abort() } }
        }
    }.await()
}
