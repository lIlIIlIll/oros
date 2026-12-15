package oros.http.gzip

@When[test]
import oros.bytes.{ByteBuffer, ByteView}
@When[test]
import oros.http.{Http1ClientRequest, HttpClient, HttpConnectionAssembly, HttpDuplex, HttpHeaders,
    HttpLimits, HttpMethod, HttpOrigin, HttpRoute}
@When[test]
import oros.concurrent.CancellationSource
@When[test]
import oros.io.{DirectReader, DirectResource, DirectWriter, IOErrorKind, IOException, IOOptions}
@When[test]
import oros.time.{Clock, SystemClock}
@When[test]
import std.collection.ArrayList
@When[test]
import std.unittest.testmacro.*
@When[test]
private class GzipHttp1Wire <: DirectReader & DirectWriter & DirectResource & HttpConnectionAssembly {
    private let responseBytes: Array<Byte>
    private let clockValue = SystemClock()
    private let requestBytes = ByteBuffer()
    private var offset: Int64 = 0
    private var closed = false
    var reads: Int64 = 0
    var closes: Int64 = 0
    var aborts: Int64 = 0

    init(statusLine: String, fields: Array<(String, String)>, body: Array<Byte>) {
        var header = statusLine + "\r\n"
        for (field in fields) { header = header + field[0] + ": " + field[1] + "\r\n" }
        responseBytes = gzipHttp1ResponseBytes(header, body)
    }

    public prop clock: Clock { get() { clockValue } }

    public func assemble(_: HttpOrigin, options!: IOOptions): HttpDuplex {
        HttpDuplex(this, this, this)
    }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        options.checkActive(clockValue)
        reads++
        let count = min(destination.size, responseBytes.size - offset)
        for (index in 0..count) { destination[index] = responseBytes[offset + index] }
        offset += count
        count
    }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        requestBytes.append(source)
        source.size
    }

    public func close(options!: IOOptions = IOOptions()): Unit {
        closes++
        closed = true
    }

    public func abort(): Unit {
        aborts++
        closed = true
    }

    public func isClosed(): Bool { closed }
    func requestText(): String { String.fromUtf8(requestBytes.toArray()) }
}

@When[test]
private func gzipHttp1ResponseBytes(header: String, body: Array<Byte>): Array<Byte> {
    let prefix = (header + "Connection: close\r\n\r\n").toArray()
    let response = Array<Byte>(prefix.size + body.size, repeat: 0u8)
    for (index in 0..prefix.size) { response[index] = prefix[index] }
    for (index in 0..body.size) { response[prefix.size + index] = body[index] }
    response
}

@When[test]
private func gzipHttp1Drain(response: GzipResponse, width!: Int64 = 8): Array<Byte> {
    let result = ArrayList<Byte>()
    let buffer = Array<Byte>(width, repeat: 0u8)
    for (_ in 0..4096) {
        let count = response.read(buffer)
        if (count == 0) { return result.toArray() }
        for (index in 0..count) { result.add(buffer[index]) }
    }
    throw IllegalStateException("gzip HTTP/1 fixture body did not terminate")
}

@When[test]
private func gzipClientFixedMember(): Array<Byte> {
    [
        0x1fu8, 0x8bu8, 0x08u8, 0x00u8, 0x00u8, 0x00u8, 0x00u8, 0x00u8, 0x00u8, 0xffu8,
        0xcbu8, 0x48u8, 0xcdu8, 0xc9u8, 0xc9u8, 0x57u8, 0x48u8, 0xafu8, 0xcau8, 0x2cu8,
        0x00u8, 0x00u8, 0x19u8, 0x6au8, 0xd2u8, 0xdfu8, 0x0au8, 0x00u8, 0x00u8, 0x00u8
    ]
}

@When[test]
@Test
class GzipHttp1ClientTest {
    private let url = "http://example.test/resource"

    @TestCase
    func explicitGzipClientNegotiatesAndSeparatesDecodedFromWireMetadata(): Unit {
        let member = gzipClientFixedMember()
        let rawWire = GzipHttp1Wire("HTTP/1.1 200 OK",
            [("Content-Encoding", "gzip"), ("Content-Length", member.size.toString())], member)
        let raw = HttpClient(HttpRoute(rawWire)).request(url, Http1ClientRequest(HttpMethod("GET")))
        try {
            @Expect(raw.head.headers.getFirst("content-encoding"), Some("gzip"))
            @Expect(!rawWire.requestText().toAsciiLower().contains("accept-encoding: gzip"))
            let wireBytes = Array<Byte>(member.size, repeat: 0u8)
            @Expect(raw.read(wireBytes, options: IOOptions()), member.size)
            @Expect(wireBytes, member)
            @Expect(raw.read(wireBytes, options: IOOptions()), 0)
        } finally { raw.close(options: IOOptions()) }

        let decodedWire = GzipHttp1Wire("HTTP/1.1 200 OK",
            [("Content-Encoding", "gzip"), ("Content-Length", member.size.toString()),
                ("ETag", "\"encoded\"")], member)
        let decoded = GzipClient(HttpClient(HttpRoute(decodedWire))).request(url,
            Http1ClientRequest(HttpMethod("GET")))
        try {
            @Expect(decodedWire.requestText().toAsciiLower().contains("accept-encoding: gzip"))
            @Expect(decoded.isDecoded)
            @Expect(decoded.wireHeaders.getFirst("content-encoding"), Some("gzip"))
            @Expect(decoded.wireContentLength, Some(member.size))
            @Expect(decoded.headers.getFirst("content-encoding"), None<String>)
            @Expect(decoded.headers.getFirst("content-length"), None<String>)
            @Expect(decoded.headers.getFirst("etag"), None<String>)
            @Expect(decoded.encodedBytesRead, 0)
            let output = Array<Byte>(32, repeat: 0u8)
            @Expect(decoded.read(output), 10)
            @Expect(decoded.encodedBytesRead, member.size)
            @Expect(output.slice(0, 10), "hello gzip".toArray())
            @Expect(decoded.read(output), 0)
            @Expect(decoded.decodedBytes, 10)
            @Expect(decoded.integrityVerified)
            @Expect(decodedWire.closes, 1)
            @Expect(decodedWire.aborts, 0)
        } finally { decoded.close() }
    }

    @TestCase
    func concatenatedMembersRequireAnExplicitLimitAndVerifyTheHttpBodyEnd(): Unit {
        let member = gzipClientFixedMember()
        let joined = ArrayList<Byte>()
        for (byte in member) { joined.add(byte) }
        for (byte in member) { joined.add(byte) }
        let encoded = joined.toArray()

        let rejectedWire = GzipHttp1Wire("HTTP/1.1 200 OK",
            [("Content-Encoding", "gzip"), ("Content-Length", encoded.size.toString())], encoded)
        let rejected = GzipClient(HttpClient(HttpRoute(rejectedWire))).request(url,
            Http1ClientRequest(HttpMethod("GET")))
        let error = @AssertThrows[GzipException](gzipHttp1Drain(rejected))
        @Expect(error.code, GzipErrorCode.MemberLimit)
        @Expect(!rejected.integrityVerified)
        @Expect(rejectedWire.aborts, 1)

        let acceptedWire = GzipHttp1Wire("HTTP/1.1 200 OK",
            [("Content-Encoding", "gzip"), ("Content-Length", encoded.size.toString())], encoded)
        let accepted = GzipClient(HttpClient(HttpRoute(acceptedWire)),
            limits: GzipLimits(maximumMembers: 2, maximumEncodedBytes: 60, maximumDecodedBytes: 20,
                maximumReadBytes: 3)).request(url, Http1ClientRequest(HttpMethod("GET")))
        try {
            @Expect(String.fromUtf8(gzipHttp1Drain(accepted, width: 8)), "hello gziphello gzip")
            @Expect(accepted.memberCount, 2)
            @Expect(accepted.encodedBytesRead, 60)
            @Expect(accepted.decodedBytes, 20)
            @Expect(accepted.integrityVerified)
        } finally { accepted.close() }
    }

    @TestCase
    func earlyCloseAbortsAnUnverifiedHttp1BodyWithoutAnotherRead(): Unit {
        let member = gzipClientFixedMember()
        let wire = GzipHttp1Wire("HTTP/1.1 200 OK",
            [("Content-Encoding", "gzip"), ("Content-Length", member.size.toString())], member)
        let response = GzipClient(HttpClient(HttpRoute(wire))).request(url,
            Http1ClientRequest(HttpMethod("GET")))
        @Expect(response.read(Array<Byte>(1, repeat: 0u8)), 1)
        @Expect(!response.integrityVerified)
        let reads = wire.reads
        response.close()
        response.close()
        @Expect(wire.reads, reads)
        @Expect(wire.aborts, 1)
        @Expect(wire.closes, 0)
    }

    @TestCase
    func callerCancellationRemainsLinkedAfterCompressedReadAhead(): Unit {
        let member = gzipClientFixedMember()
        let wire = GzipHttp1Wire("HTTP/1.1 200 OK",
            [("Content-Encoding", "gzip"), ("Content-Length", member.size.toString())], member)
        let source = CancellationSource()
        let response = GzipClient(HttpClient(HttpRoute(wire))).request(url,
            Http1ClientRequest(HttpMethod("GET")), options: IOOptions(token: source.token))
        let output = Array<Byte>(1, repeat: 0u8)
        try {
            @Expect(response.read(output), 1)
            @Expect(response.encodedBytesRead, member.size)
            @Expect(!response.integrityVerified)
            source.cancel()
            let error = @AssertThrows[IOException](response.read(output))
            @Expect(error.kind, IOErrorKind.Cancelled)
            @Expect(error.transferred, 0)
            @Expect(!response.integrityVerified)
            @Expect(wire.aborts, 1)
        } finally { response.close() }
    }

    @TestCase
    func configuredClientHeaderBudgetReachesTheOfferAndDecodedView(): Unit {
        let limits = HttpLimits(maxHeaderCount: 128)
        let requestHeaders = HttpHeaders.builder(limits: limits)
        let responseFields = ArrayList<(String, String)>()
        for (index in 0..120) {
            let name = "x-gzip-${index}"
            requestHeaders.add(name, "request")
            responseFields.add((name, "response"))
        }
        let member = gzipClientFixedMember()
        responseFields.add(("Content-Encoding", "gzip"))
        responseFields.add(("Content-Length", member.size.toString()))
        responseFields.add(("ETag", "\"encoded\""))
        let wire = GzipHttp1Wire("HTTP/1.1 200 OK", responseFields.toArray(), member)
        let client = HttpClient(HttpRoute(wire), limits: limits)
        let request = Http1ClientRequest(HttpMethod("GET"), headers: requestHeaders.build())
        let response = GzipClient(client).request(url, request)
        try {
            @Expect(wire.requestText().toAsciiLower().contains("x-gzip-119: request\r\n"))
            @Expect(wire.requestText().toAsciiLower().contains("accept-encoding: gzip\r\n"))
            @Expect(response.headers.getFirst("x-gzip-0"), Some("response"))
            @Expect(response.headers.getFirst("x-gzip-119"), Some("response"))
            @Expect(response.wireHeaders.getFirst("etag"), Some("\"encoded\""))
            @Expect(!response.headers.contains("etag"))
            let output = Array<Byte>(16, repeat: 0u8)
            @Expect(response.read(output), 10)
            @Expect(output.slice(0, 10), "hello gzip".toArray())
            @Expect(response.read(output), 0)
        } finally { response.close() }
    }

    @TestCase
    func unsupportedCodingPassThroughAndBodylessResponsesStayRaw(): Unit {
        let request = Http1ClientRequest(HttpMethod("GET"))
        let rejectedWire = GzipHttp1Wire("HTTP/1.1 200 OK",
            [("Content-Encoding", "br"), ("Content-Length", "6")], "opaque".toArray())
        let error = @AssertThrows[GzipException](GzipClient(HttpClient(HttpRoute(rejectedWire)))
            .request(url, request))
        @Expect(error.code, GzipErrorCode.UnsupportedCoding)
        @Expect(rejectedWire.aborts, 1)

        let passedWire = GzipHttp1Wire("HTTP/1.1 200 OK",
            [("Content-Encoding", "br"), ("Content-Length", "6")], "opaque".toArray())
        let passed = GzipClient(HttpClient(HttpRoute(passedWire)), passThroughUnsupported: true)
            .request(url, request)
        try {
            @Expect(!passed.isDecoded)
            @Expect(passed.wireHeaders.getFirst("content-encoding"), Some("br"))
            @Expect(passed.headers.getFirst("content-length"), Some("6"))
            let body = Array<Byte>(8, repeat: 0u8)
            @Expect(passed.read(body), 6)
            @Expect(body.slice(0, 6), "opaque".toArray())
        } finally { passed.close() }

        for ((method, status) in [("HEAD", "HTTP/1.1 200 OK"), ("GET", "HTTP/1.1 204 No Content"),
            ("GET", "HTTP/1.1 205 Reset Content"), ("GET", "HTTP/1.1 304 Not Modified")]) {
            let fields = if (method == "HEAD") {
                [("Content-Encoding", "invalid, gzip"), ("Content-Length", "30")]
            } else {
                [("Content-Encoding", "invalid, gzip")]
            }
            let wire = GzipHttp1Wire(status, fields, [])
            let response = GzipClient(HttpClient(HttpRoute(wire))).request(url,
                Http1ClientRequest(HttpMethod(method)))
            try {
                @Expect(!response.isDecoded)
                @Expect(response.wireHeaders.getFirst("content-encoding"), Some("invalid, gzip"))
                @Expect(response.read(Array<Byte>(1, repeat: 0u8)), 0)
            } finally { response.close() }
        }
    }
}

@When[test]
@Test
func gzipOfferAndDecodedViewRespectTheWrappedHeaderBudget(): Unit {
    let two = HttpLimits(maxHeaderCount: 2)
    let first = HttpHeaders.builder().add("x-kept", "1").build()
    let get = Http1ClientRequest(HttpMethod("GET"), headers: first)
    let accepted = gzipOffer(get, two)
    @Expect(accepted.headers.getAll("accept-encoding"), ["gzip"])
    @Expect(accepted.headers.getFirst("x-kept"), Some("1"))
    @Expect(!get.headers.contains("accept-encoding"))
    let _ = @AssertThrows[IllegalArgumentException](gzipOffer(get, HttpLimits(maxHeaderCount: 1)))
    let supplied = HttpHeaders.builder().add("AcCePt-EnCoDiNg", "identity").add("Accept-Encoding", "br").build()
    let custom = Http1ClientRequest(HttpMethod("GET"), headers: supplied)
    @Expect(gzipOffer(custom, two).headers.getAll("accept-encoding"), ["identity", "br"])
    let builder = HttpHeaders.builder(limits: HttpLimits(maxHeaderCount: 102))
    for (i in 0..101) { builder.add("x-repeat", i.toString()) }
    let wire = builder.add("etag", "validator").build()
    let decoded = gzipDecodedHeaders(wire, HttpLimits(maxHeaderCount: 101))
    @Expect(decoded.getAll("x-repeat").size, 101)
    @Expect(decoded.getAll("x-repeat")[100], "100")
    let _ = @AssertThrows[IllegalArgumentException](gzipDecodedHeaders(wire, HttpLimits(maxHeaderCount: 100)))
    @Expect(!decoded.contains("etag") && wire.contains("etag"))
}

@When[test]
@Test
func gzipAddsAnOfferWithoutReapplyingTheDefaultCountLimit(): Unit {
    let limits = HttpLimits(maxHeaderCount: 102)
    let fields = HttpHeaders.builder(limits: limits)
    for (index in 0..101) { fields.add("x-${index}", index.toString()) }
    let request = Http1ClientRequest(HttpMethod("GET"), headers: fields.build())
    let sent = gzipOffer(request, limits)
    @Expect(sent.headers.getAll("accept-encoding"), ["gzip"])
    @Expect(sent.headers.getFirst("x-0"), Some("0"))
    @Expect(sent.headers.getFirst("x-100"), Some("100"))
    @Expect(!request.headers.contains("accept-encoding"))
}
