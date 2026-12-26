/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/{client,server}_mapping_test.cj, Apache-2.0. */
package oros.http

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.spawnScoped
@When[test]
import oros.http.h2.{HpackDecoder, HpackEncoder, HpackHeaderField, Http2ErrorScope, Http2StreamId}
@When[test]
import oros.io.{DirectBytesReader, IOOptions}
@When[test]
import oros.net.{Resolver, TcpConnection, TcpDialer}
@When[test]
import oros.time.{Clock, SystemClock}
@When[test]
import std.net.IPSocketAddress
@When[test]
import std.sync.AtomicInt64
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private class HeaderValidationDialer <: TcpDialer & Resolver {
    var resolutionCalls = 0
    var dialCalls = 0
    public prop clock: Clock { get() { SystemClock() } }

    public func resolve(_: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        resolutionCalls++
        [IPSocketAddress("192.0.2.41", port)]
    }

    public func connect(_: IPSocketAddress, options!: IOOptions): TcpConnection {
        dialCalls++
        throw IllegalStateException("header validation must not start TCP")
    }
}

@When[test]
@Test
func requestRejectsAuthorityFramingAndConnectionAmbiguity(): Unit {
    spawnScoped { verifyCompleteH2Rejections() }.await()
}

@When[test]
private func verifyCompleteH2Rejections(): Unit {
    let dialer = HeaderValidationDialer()
    let client = Http2Client(HttpRoute(HttpCleartextAssembly(dialer, resolver: Some<Resolver>(dialer))))
    let opens = AtomicInt64(0)
    let body = Http1MessageBody(Some(3), { => opens.fetchAdd(1); DirectBytesReader(ByteView("abc")) })
    try {
        let origin = "http://example.com/"
        for ((name, value) in [("Host", "other.test"), ("Host", "example.com:8443"), ("Host", "user@example.com"),
            ("Connection", "close"), ("TE", "gzip"), ("Trailer", "Content-Length")]) {
            let fields = HttpHeaders.builder().add(name, value).build()
            let request = Http1ClientRequest(HttpMethod("POST"), headers: fields, body: Some(body))
            let _ = @AssertThrows[IllegalArgumentException](client.request(origin, request))
        }
        let duplicate = HttpHeaders.builder().add("Host", "EXAMPLE.com:80").add("host", "example.com").build()
        let repeated = Http1ClientRequest(HttpMethod("POST"), headers: duplicate, body: Some(body))
        let _ = @AssertThrows[IllegalArgumentException](client.request(origin, repeated))
        let framing = HttpHeaders.builder().add("Content-Length", "2").build()
        let request = Http1ClientRequest(HttpMethod("POST"), headers: framing, body: Some(body))
        let invalid = @AssertThrows[HttpAssemblyException](client.request(origin, request))
        let reserved = match (invalid.code) {
            case HttpAssemblyErrorCode.ReservedHeader => true
            case _ => false
        }
        @Assert(reserved)
        @Assert(dialer.resolutionCalls, 0)
        @Assert(dialer.dialCalls, 0)
        @Assert(opens.load(), 0)
    } finally { client.abort() }
}

@When[test]
@Test
func completeH2UsesValidatedExplicitHostSpellingForAuthority(): Unit {
    let origin = HttpOrigin.parse("https://example.com/upload?q=1")
    let fields = HttpHeaders.builder().add("Host", "EXAMPLE.com:443").add("X-Test", "yes")
        .add("Authorization", "secret").build()
    let request = Http1ClientRequest(HttpMethod("POST"), headers: fields,
        body: Some(Http1MessageBody.snapshot(ByteView("abc"))))
    let outgoing = adaptiveH2Request(origin, request)
    let expected = [(":method", "POST"), (":scheme", "https"), (":authority", "EXAMPLE.com:443"),
        (":path", "/upload?q=1"), ("x-test", "yes"), ("authorization", "secret"), ("content-length", "3")]
    let fieldsOnWire = HpackDecoder().decode(HpackEncoder().encode(outgoing.fields))
    @Assert(fieldsOnWire[2].value, "EXAMPLE.com:443")
    @Assert(fieldsOnWire.size, expected.size)
    for (i in 0..expected.size) {
        let (name, value) = expected[i]
        @Assert(fieldsOnWire[i].name, name)
        @Assert(fieldsOnWire[i].value, value)
    }
    @Assert(fieldsOnWire[5].sensitive)
    @Assert(!outgoing.ends)
}

@When[test]
@Test
func noHostAndLowLevelExplicitHostKeepTheirOwnProjections(): Unit {
    let origin = HttpOrigin.parse("https://example.com/")
    let plan = adaptiveH2Request(origin, Http1ClientRequest(HttpMethod("GET")))
    @Assert(plan.fields[2].field.value, "example.com")
    @Assert(plan.fields.size, 4)
    let low = encodeHttp2RequestFields("GET", "https", "example.com", "/", [("Host", "EXAMPLE.com:443")])
    @Assert(low[2].field.value, "example.com")
    @Assert(low[4].field.name, "host")
    @Assert(low[4].field.value, "EXAMPLE.com:443")
}

@When[test]
private func requireDeclarationFailureInStream(failure: Http2HeadException, id: Http2StreamId): Unit {
    let same = match ((failure.code, failure.scope)) {
        case (Http2HeadErrorCode.InvalidValue, Http2ErrorScope.Stream(scoped)) => scoped.value == id.value
        case _ => false
    }
    @Assert(same)
}

@When[test]
@Test
func h2TrailerDeclarationsRejectForbiddenAndEmptyNamesInBothDirections(): Unit {
    let id = Http2StreamId(3u32)
    let method = HpackHeaderField(":method", "GET")
    let scheme = HpackHeaderField(":scheme", "https")
    let authority = HpackHeaderField(":authority", "example.com")
    let path = HpackHeaderField(":path", "/")
    let status = HpackHeaderField(":status", "200")
    for (value in ["Content-Length", "Digest,\tHoSt", "TE", "Digest,", ",Digest", "Digest,,etag", "bad name", ""]) {
        let declaration = HpackHeaderField("trailer", value)
        let request = @AssertThrows[Http2HeadException](validateHttp2RequestHead(
            [method, scheme, authority, path, declaration], id))
        requireDeclarationFailureInStream(request, id)
        let response = @AssertThrows[Http2HeadException](validateHttp2ResponseHead([status, declaration], id))
        requireDeclarationFailureInStream(response, id)
    }
    let valid = "Digest \t,\tX-Checksum"
    let request = validateHttp2RequestHead([method, scheme, authority, path, HpackHeaderField("trailer", valid)], id)
    @Assert(request.fields.first("trailer"), Some(valid))
    let head = validateHttp2ResponseHead([status, HpackHeaderField("trailer", valid)], id)
    @Assert(head.fields.first("trailer"), Some(valid))
}
