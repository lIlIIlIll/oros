/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/gzip/{native,native_support}_test.cj. Observe the request, physical pool
 * and decoder reservations separately, with an independent peer on both routes. */
package oros_https_loopback_example

import oros.concurrent.spawnScoped
import oros.http.{Http1ClientRequest, Http1PoolPolicy, HttpBufferBudget, HttpCleartextAssembly, HttpClient,
    HttpHeaders, HttpMethod, HttpRequestPolicy, HttpRoute}
import oros.http.gzip.{GzipClient, GzipErrorCode, GzipException, GzipLimits, GzipResponse}
import oros.http.secure.HttpTlsRouteProfile
import oros.io.{IOOptions, readExactDirect}
import oros_awslc.openAwsLcProvider
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.env.getVariable
import std.unittest.*
import std.unittest.testmacro.*

private class GzipWire {
    let budget = HttpBufferBudget(GzipLimits().maximumRetainedBytes)
    let get = Http1ClientRequest(HttpMethod("GET"))
    let member = materialBytes(getVariable("OROS_TLS_TEST_MATERIAL").getOrThrow() + "/member.gz")
    let options: IOOptions
    let auto: GzipClient
    GzipWire(private let client: HttpClient, private let base: String) {
        options = IOOptions().withTimeout(25 * Duration.second, client.clock)
        auto = GzipClient(client, buffers: Some(budget))
    }

    func released(): Unit {
        let requests = client.requestSnapshot().getOrThrow()
        @Expect(requests.activeRequests == 0 && requests.queuedRequests == 0 && requests.highWaterRequests == 1)
        let pool = client.observationSnapshot()
        @Expect(pool.leasedConnections + pool.connectingConnections + pool.drainingConnections, 0)
        @Expect(pool.queuedRequests + pool.activeStreams + pool.reservedStreams, 0)
        @Expect(budget.snapshot().reservedBytes, 0u64)
    }

    func expectBody(response: GzipResponse, expected: Array<Byte>): Unit {
        let buffer = Array<Byte>(expected.size + 1, repeat: 0)
        var offset = 0
        while (offset < buffer.size) {
            let count = response.read(buffer[offset..])
            if (count == 0) { break }
            offset += count
        }
        @Assert(offset, expected.size)
        @Expect(buffer[..offset], expected)
    }

    func metadata(): Unit {
        let raw = client.request(base + "/raw", get, options: options)
        try {
            @Expect(raw.head.headers.getFirst("content-encoding"), Some("gzip"))
            let bytes = Array<Byte>(30, repeat: 0)
            readExactDirect(raw, bytes, options: options)
            @Expect(bytes, member)
            @Expect(raw.read([0u8], options: options), 0)
        } finally { raw.release(options: options) }
        let headers = HttpHeaders.builder().add("Accept-Encoding", "identity, gzip;q=0.5").build()
        for ((path, request) in [("/default", get), ("/caller", Http1ClientRequest(HttpMethod("GET"), headers: headers))]) {
            let decoded = auto.request(base + path, request, options: options)
            try {
                @Expect(decoded.isDecoded && !decoded.integrityVerified)
                @Expect(decoded.wireHeaders.getFirst("content-encoding"), Some("gzip"))
                @Expect(decoded.wireHeaders.getFirst("content-length"), Some("30"))
                @Expect(decoded.wireContentLength == Some(30) && decoded.contentLength.isNone())
                @Expect(!decoded.headers.contains("content-encoding") && !decoded.headers.contains("content-length"))
                expectBody(decoded, "hello gzip".toArray())
                @Expect(decoded.encodedBytesRead == 30 && decoded.decodedBytes == 10)
                @Expect(decoded.memberCount == 1 && decoded.integrityVerified)
            } finally { decoded.close(); decoded.close() }
            released()
        }
    }

    func codings(): Unit {
        let permissive = GzipClient(client, passThroughUnsupported: true, buffers: Some(budget))
        for ((path, values) in [("/unknown", ["br"]), ("/multi", ["gzip, identity"]), ("/repeated", ["gzip", "gzip"])]) {
            let error = @AssertThrows[GzipException](auto.request(base + path, get, options: options))
            @Expect(error.code, GzipErrorCode.UnsupportedCoding)
            released()
            let raw = permissive.request(base + path, get, options: options)
            try {
                @Expect(!raw.isDecoded && raw.wireContentLength == Some(30) && raw.contentLength == Some(30))
                @Expect(raw.headers.getAll("content-encoding"), values)
                @Expect(raw.wireHeaders.getAll("content-encoding"), values)
                @Expect(raw.headers.getFirst("content-length"), Some("30"))
                expectBody(raw, member)
                @Expect(!raw.integrityVerified)
            } finally { raw.close() }
            released()
        }
        for (path in ["/plain", "/identity"]) {
            let response = auto.request(base + path, get, options: options)
            try { @Expect(!response.isDecoded); expectBody(response, "ok".toArray()) } finally { response.close() }
            released()
        }
    }

    func bodyless(): Unit {
        for (status in [200u16, 204u16, 205u16, 304u16]) {
            let request = if (status == 200) { Http1ClientRequest(HttpMethod("HEAD")) } else { get }
            let response = auto.request(base + "/status-${status}", request, options: options)
            try {
                @Expect(response.status, status)
                @Expect(!response.isDecoded)
                @Expect(response.wireHeaders.getFirst("content-encoding"), Some("invalid, gzip"))
                @Expect(response.read([0u8]), 0)
            } finally { response.close() }
            released()
        }
    }

    private func recover(): Unit {
        let next = client.request(base + "/plain", get, options: options)
        try {
            let bytes = [0u8, 0u8]
            readExactDirect(next, bytes, options: options)
            @Expect(bytes, "ok".toArray())
            @Expect(next.read([0u8], options: options), 0)
        } finally { next.release(options: options) }
        released()
    }

    func abandon(): Unit {
        let response = auto.request(base + "/wide", get, options: options)
        try {
            let one = [0u8]
            @Assert(response.read(one), 1)
            @Expect(one[0], b'a')
            @Expect(response.encodedBytesRead < response.wireContentLength.getOrThrow())
            @Expect(client.requestSnapshot().getOrThrow().activeRequests, 1)
            response.close()
            response.close()
            released()
            @Expect(client.observationSnapshot().idleConnections, 0)
            recover()
        } finally { response.close() }
    }

    func damaged(): Unit {
        let limits = GzipLimits(maximumDecodedBytes: 128, maximumReadBytes: 4)
        let bounded = GzipClient(client, limits: limits, buffers: Some(budget))
        for ((path, code) in [("/crc", GzipErrorCode.ChecksumMismatch), ("/short", GzipErrorCode.UnexpectedEof),
            ("/ratio", GzipErrorCode.OutputLimit)]) {
            let response = bounded.request(base + path, get, options: options)
            try {
                @Assert(budget.snapshot().reservedBytes, limits.maximumRetainedBytes)
                @Assert(response.read([0u8]), 1)
                let block = Array<Byte>(17, repeat: 0)
                let error = @AssertThrows[GzipException](readUntilFailure(response, block))
                @Expect(error.code, code)
                @Expect(response.decodedBytes, if (path == "/ratio") { 128i64 } else { 10i64 })
                @Expect(!response.integrityVerified)
                let repeated = @AssertThrows[GzipException](response.read(block))
                @Expect(repeated.code == code && repeated.transferred == 0)
                released()
            } finally { response.close() }
            recover()
        }
    }

    private func readUntilFailure(response: GzipResponse, block: Array<Byte>): Unit {
        for (_ in 0..129) {
            let n = response.read(block)
            if (n < 1 || n > 4) { throw IllegalStateException("Unexpected gzip count") }
        }
        throw IllegalStateException("Decoder exceeded the output limit")
    }

    func incremental(): Unit {
        let limits = GzipLimits(maximumReadBytes: 1024)
        let bounded = GzipClient(client, limits: limits, buffers: Some(budget))
        let response = bounded.request(base + "/large", get, options: options)
        try {
            let reserved = budget.snapshot().reservedBytes
            @Assert(reserved, limits.maximumRetainedBytes)
            let buffer = Array<Byte>(8192, repeat: 0)
            let block = Array<Byte>(1024, repeat: b'a')
            for (_ in 0..1024) {
                @Assert(response.read(buffer), 1024)
                @Expect(buffer[..1024], block)
                @Expect(budget.snapshot().reservedBytes <= reserved)
            }
            @Expect(response.read(buffer), 0)
            @Expect(response.decodedBytes == 1048576 && response.integrityVerified)
            released()
        } finally { response.close() }
    }
}

private func exerciseGzipWire(network: LinuxNetworkEngine, secure: Bool): Unit {
    let route = HttpRoute(HttpCleartextAssembly(network))
    let policy = Http1PoolPolicy(HttpRequestPolicy(), base: Http1PoolPolicy(maximumConnections: 1,
        maximumConnectionsPerOrigin: 1, maximumIdleConnections: 1, maximumWaiters: 0))
    let provider = openAwsLcProvider()
    try {
        let client = if (secure) {
            let leaf = getVariable("OROS_TLS_TEST_MATERIAL").getOrThrow() + "/leaf.der"
            let profile = HttpTlsRouteProfile.prepareHttp11(provider, trustPolicy(leaf, "der", None))
            HttpClient(route, profile.prepareBinding(), poolPolicy: Some(policy))
        } else { HttpClient(route, poolPolicy: Some(policy)) }
        try {
            let key = if (secure) { "OROS_GZIP_HTTPS" } else { "OROS_GZIP_HTTP" }
            let wire = GzipWire(client, getVariable(key).getOrThrow())
            wire.metadata()
            wire.codings()
            wire.bodyless()
            wire.damaged()
            if (!secure) { wire.abandon() }
            wire.incremental()
        } finally { client.close() }
    } finally { provider.close() }
}

@Test
func gzipWireMetadataCodingAndIncrementalLimitsOnBothRoutes(): Unit {
    spawnScoped {
        let streams = LinuxStreamEngine()
        try {
            let network = LinuxNetworkEngine(streams: streams)
            try { for (secure in [false, true]) { exerciseGzipWire(network, secure) } }
            finally { network.shutdown() }
        } finally { streams.shutdown() }
    }.await()
}
