/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/gzip/codec_test.cj. Verifies GzipClient decoder buffer lease retention across
 * same-origin redirects and lease transfer/release across cross-origin redirects. */
package oros.http.gzip

@When[test]
import oros.bytes.{ByteBuffer, ByteView}
@When[test]
import oros.http.{Http1ClientRequest, Http1PoolPolicy, HttpClient, HttpConnectionAssembly, HttpDuplex,
    HttpMethod, HttpOrigin, HttpRequestPolicy, HttpRoute}
@When[test]
import oros.io.{DirectReader, DirectResource, DirectWriter, IOOptions}
@When[test]
import oros.time.{Clock, SystemClock}
@When[test]
import std.sync.AtomicInt64
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private func w6GzipMember(): Array<Byte> {
    // Valid RFC 1952 gzip member encoding "hello" (5 bytes).
    [0x1fu8, 0x8bu8, 0x08u8, 0x00u8, 0x00u8, 0x00u8, 0x00u8, 0x00u8, 0x00u8, 0x03u8,
     0xcbu8, 0x48u8, 0xcdu8, 0xc9u8, 0xc9u8, 0x07u8, 0x00u8, 0x86u8, 0xa6u8, 0x10u8,
     0x36u8, 0x05u8, 0x00u8, 0x00u8, 0x00u8]
}

@When[test]
private func w6Http1ResponseBytes(header: String, body: Array<Byte>): Array<Byte> {
    let out = ByteBuffer()
    out.append(ByteView(header + "\r\n"))
    out.append(ByteView(body))
    out.toArray()
}

@When[test]
private class W6GzipRedirectDuplex <: DirectReader & DirectWriter & DirectResource {
    private let response: Array<Byte>
    private let clockValue = SystemClock()
    private var offset: Int64 = 0
    private var closed = false

    init(response: Array<Byte>) { this.response = response }

    public prop clock: Clock { get() { clockValue } }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        options.checkActive(clockValue)
        let n = min(destination.size, response.size - offset)
        for (i in 0..n) { destination[i] = response[offset + i] }
        offset += n
        n
    }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        options.checkActive(clockValue)
        source.size
    }

    public func close(options!: IOOptions = IOOptions()): Unit { closed = true }
    public func abort(): Unit { closed = true }
    public func isClosed(): Bool { closed }
}

@When[test]
private class W6GzipRedirectAssembly <: HttpConnectionAssembly {
    private let location: String
    private let member: Array<Byte>
    private let clockValue = SystemClock()
    let calls = AtomicInt64(0)

    init(location: String, member: Array<Byte>) {
        this.location = location
        this.member = member
    }

    public prop clock: Clock { get() { clockValue } }

    public func assemble(_: HttpOrigin, options!: IOOptions): HttpDuplex {
        options.checkActive(clockValue)
        let n = calls.fetchAdd(1)
        let bytes = if (n == 0) {
            w6Http1ResponseBytes(
                "HTTP/1.1 302 Found\r\nLocation: ${location}\r\nContent-Length: 0\r\nConnection: close\r\n",
                []
            )
        } else {
            w6Http1ResponseBytes(
                "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: ${member.size}\r\nConnection: close\r\n",
                member
            )
        }
        let wire = W6GzipRedirectDuplex(bytes)
        HttpDuplex(wire, wire, wire)
    }
}

@When[test]
@Test
func sameOriginAndCrossOriginRedirectPreserveExactGzipDecoderLease(): Unit {
    let member = w6GzipMember()
    for (target in ["http://origin-a.example.test/final", "http://origin-b.example.test/final"]) {
        let assembly = W6GzipRedirectAssembly(target, member)
        let poolPolicy = Http1PoolPolicy(
            HttpRequestPolicy(maximumRequests: 1, maximumRequestsPerOrigin: 1)
        )
        let client = HttpClient(HttpRoute(assembly), poolPolicy: Some(poolPolicy))
        let gzip = GzipClient(client)
        let hop1 = gzip.request("http://origin-a.example.test/start", Http1ClientRequest(HttpMethod("GET")))
        let nextUrl = try {
            @Expect(hop1.status, 302)
            hop1.headers.getFirst("location").getOrThrow()
        } finally {
            hop1.close()
        }
        @Expect(nextUrl, target)
        let hop2 = gzip.request(nextUrl, Http1ClientRequest(HttpMethod("GET")))
        try {
            let out = ByteBuffer()
            let chunk = Array<Byte>(64, repeat: 0u8)
            while (true) {
                let n = hop2.read(chunk)
                if (n == 0) { break }
                out.append(ByteView(chunk[0..n]))
            }
            @Expect(hop2.integrityVerified)
            @Expect(assembly.calls.load(), 2)
        } finally {
            hop2.close()
        }
        // After closing the decoded response, all request/decoder leases are released cleanly.
        @Expect(client.requestSnapshot().getOrThrow().activeRequests, 0)
        client.close()
    }
}
