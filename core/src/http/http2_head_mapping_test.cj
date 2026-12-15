/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/client_mapping_test.cj, Apache-2.0. */
package oros.http

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.spawnScoped
@When[test]
import oros.http.h2.{HpackDecoder, HpackEncoder, HpackException, HpackFieldEncoding, HpackHeaderField,
    Http2ErrorCode, Http2ErrorScope, Http2Flags, Http2Frame, Http2FrameHeader, Http2FrameType,
    Http2Limits, Http2StreamId, encodeHttp2Settings, serializeHttp2Frame}
@When[test]
import oros.io.{DirectMemoryStream, DirectWriter, IOErrorKind, IOException, IOOptions, pipeDirect}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private func withMappingPeer(action: (Http2Connection, DirectWriter, HpackEncoder) -> Unit): Unit {
    spawnScoped {
        let (incoming, peer) = pipeDirect(8192)
        let connection = Http2Connection.client(HttpDuplex(incoming, DirectMemoryStream(), incoming))
        try {
            connection.start()
            let settings = serializeHttp2Frame(encodeHttp2Settings([]))
            @Assert(peer.write(ByteView(settings)), settings.size)
            connection.awaitReady()
            action(connection, peer, HpackEncoder())
        } finally {
            try { connection.abort() } finally { peer.abort() }
        }
    }.await()
}

@When[test]
private func sendMappingHead(peer: DirectWriter, encoder: HpackEncoder, stream: Http2Stream,
    fields: Array<HpackFieldEncoding>, end: Bool): Unit {
    let block = encoder.encode(fields)
    let flags = Http2Flags(raw: if (end) { 5u8 } else { 4u8 })
    let frame = Http2Frame(Http2FrameHeader(UInt32(block.size), Http2FrameType.Headers, flags, stream.id), block)
    let wire = serializeHttp2Frame(frame)
    @Assert(peer.write(ByteView(wire), options: IOOptions()), wire.size)
}

@When[test]
private func mappingField(name: String, value: String): HpackFieldEncoding {
    HpackFieldEncoding(HpackHeaderField(name, value))
}

@When[test]
private func mappingRequest(connection: Http2Connection): Http2Stream {
    connection.openRequest("GET", "http", "example.test", "/", endStreamOnHeaders: true)
}

@When[test]
private func requireHeadReset(stream: Http2Stream): Unit {
    let failure = @AssertThrows[IOException](stream.awaitResponse())
    @Assert(failure.kind == IOErrorKind.BrokenPipe && failure.transferred == 0)
    let reset = match (stream.endpoint) {
        case Some(Http2StreamEnding.Reset(Http2ErrorCode.ProtocolError)) => true
        case _ => false
    }
    @Assert(reset)
    @Assert(stream.response.isNone())
}

@When[test]
@Test
func responseRejectsPseudoOrderCaseAndConnectionFieldsAsStreamErrors(): Unit {
    withMappingPeer { connection, peer, encoder =>
        let good = mappingField(":status", "200")
        let sibling = mappingRequest(connection)
        for (fields in [[mappingField("x-first", "1"), good], [good, mappingField(":status", "204")],
            [good, mappingField("X-Bad", "1")], [good, mappingField("connection", "close")]]) {
            let rejected = mappingRequest(connection)
            sendMappingHead(peer, encoder, rejected, fields, true)
            requireHeadReset(rejected)
        }
        sendMappingHead(peer, encoder, sibling, [good], true)
        @Assert(sibling.awaitResponse().status, 200)
    }
}

@When[test]
@Test
func responseRejectsInvalidStatusAndTooManyInformationalHeads(): Unit {
    withMappingPeer { connection, peer, encoder =>
        let finalHead = [mappingField(":status", "200")]
        let informational = [mappingField(":status", "103")]
        for (status in ["99", "600", "2x0", "101"]) {
            let rejected = mappingRequest(connection)
            sendMappingHead(peer, encoder, rejected, [mappingField(":status", status)], false)
            requireHeadReset(rejected)
        }
        let bounded = mappingRequest(connection)
        let overflow = mappingRequest(connection)
        for (_ in 0..16) {
            sendMappingHead(peer, encoder, bounded, informational, false)
            sendMappingHead(peer, encoder, overflow, informational, false)
        }
        sendMappingHead(peer, encoder, overflow, informational, false)
        // The final head makes both bounded and uncapped behavior observable without a timing test.
        sendMappingHead(peer, encoder, overflow, finalHead, true)
        requireHeadReset(overflow)
        sendMappingHead(peer, encoder, bounded, finalHead, true)
        let accepted = bounded.awaitResponse()
        @Assert(accepted.status, 200)
        @Assert(accepted.informational, 16)
    }
}

@When[test]
@Test
func responseTrailersRequireFinalEndStreamAndRegularAllowedFields(): Unit {
    withMappingPeer { connection, peer, encoder =>
        let status = mappingField(":status", "200")
        for ((field, end) in [(mappingField("digest", "done"), false), (status, true),
            (mappingField("content-length", "0"), true)]) {
            let stream = mappingRequest(connection)
            sendMappingHead(peer, encoder, stream, [status], false)
            @Assert(stream.awaitResponse().status, 200)
            sendMappingHead(peer, encoder, stream, [field], end)
            let failure = @AssertThrows[IOException](stream.reader().read([0u8], options: IOOptions()))
            @Expect(failure.kind == IOErrorKind.BrokenPipe && failure.transferred == 0)
            @Expect(match (stream.endpoint) {
                case Some(Http2StreamEnding.Reset(Http2ErrorCode.ProtocolError)) => true
                case _ => false
            })
            @Expect(stream.trailers.isNone())
        }
        let forbidden = mappingRequest(connection)
        sendMappingHead(peer, encoder, forbidden, [status, mappingField("trailer", "content-length")], true)
        requireHeadReset(forbidden)
    }
}

@When[test]
@Test
func fieldCountOverflowKeepsTheLastDynamicIndexForTheSibling(): Unit {
    withMappingPeer { connection, peer, _ =>
        let encoder = HpackEncoder(limits: Http2Limits(maxHeaderFields: 129u32))
        let status = mappingField(":status", "200")
        let extra = mappingField("x-extra", "1")
        let fields = Array<HpackFieldEncoding>(128, repeat: mappingField("x-repeat", "ok"))
        fields[0] = status
        let exact = mappingRequest(connection)
        sendMappingHead(peer, encoder, exact, fields, true)
        @Assert(exact.awaitResponse().fields.size, 128)
        let rejected = mappingRequest(connection)
        let sibling = mappingRequest(connection)
        let overflow = Array<HpackFieldEncoding>(129, { index => if (index < 128) { fields[index] } else { extra } })
        sendMappingHead(peer, encoder, rejected, overflow, true)
        requireHeadReset(rejected)
        // x-extra was inserted beyond the retention bound, not in the accepted prefix.
        sendMappingHead(peer, encoder, sibling, [status, extra], true)
        @Assert(sibling.awaitResponse().fields.first("x-extra"), Some("1"))
    }
}

@When[test]
@Test
func connectStreamMappingKeepsBothDataDirectionsOpen(): Unit {
    let ordinary = http2ConnectRequest(Http2ConnectTarget.Authority("example.com:8443"), [])
    let extended = http2ConnectRequest(Http2ConnectTarget.Extended("https://example.com/chat", "websocket"), [])
    let encoder = HpackEncoder()
    let decoder = HpackDecoder()
    @Expect(!ordinary.ends && !extended.ends)
    let first = decoder.decode(encoder.encode(ordinary.fields))
    @Assert(first.size, 2)
    @Expect(first[0].name == ":method" && first[0].value == "CONNECT")
    @Expect(first[1].name == ":authority" && first[1].value == "example.com:8443")
    let next = decoder.decode(encoder.encode(extended.fields))
    @Assert(next.size, 5)
    @Expect(next[0].name == ":method" && next[0].value == "CONNECT")
    @Expect(next[1].name == ":protocol" && next[1].value == "websocket")
    @Expect(next[2].name == ":scheme" && next[2].value == "https")
    @Expect(next[3].name == ":authority" && next[3].value == "example.com")
    @Expect(next[4].name == ":path" && next[4].value == "/chat")
}

@When[test]
@Test
func requestHeaderListHonorsHttp2BoundsBeforeHpackMutation(): Unit {
    let limit = Http2Limits(maxHeaderFields: 4u32)
    let origin = HttpOrigin.parse("https://example.com/after")
    let method = HttpMethod("GET")
    let large = Http1ClientRequest(method, headers: HttpHeaders.builder().add("X-One", "1").build())
    let encoder = HpackEncoder(limits: limit)
    let _ = @AssertThrows[HpackException](encoder.encode(adaptiveH2Request(origin, large).fields))
    let correct = encoder.encode(adaptiveH2Request(origin, Http1ClientRequest(method)).fields)
    // Reusing the same authority and path detects a leaked incremental index.
    let head = validateHttp2RequestHead(HpackDecoder(limits: limit).decode(correct), Http2StreamId(1u32))
    @Assert(head.authority, "example.com")
    @Assert(head.path, "/after")
}

@When[test]
private func rejectServerMapping(fields: Array<HpackHeaderField>, code: Http2HeadErrorCode): Unit {
    let id = Http2StreamId(5u32)
    let error = @AssertThrows[Http2HeadException](validateHttp2RequestHead(fields, id))
    let sameCode = match ((error.code, code)) {
        case (Http2HeadErrorCode.InvalidValue, Http2HeadErrorCode.InvalidValue) => true
        case (Http2HeadErrorCode.UppercaseFieldName, Http2HeadErrorCode.UppercaseFieldName) => true
        case (Http2HeadErrorCode.PseudoFieldOrder, Http2HeadErrorCode.PseudoFieldOrder) => true
        case (Http2HeadErrorCode.ForbiddenConnectionField, Http2HeadErrorCode.ForbiddenConnectionField) => true
        case _ => false
    }
    @Assert(sameCode)
    match (error.scope) {
        case Http2ErrorScope.Stream(scoped) => @Assert(scoped.value, id.value)
        case Http2ErrorScope.Connection => throw IllegalStateException("bad request escaped stream scope")
    }
}

@When[test]
@Test
func connectAndOptionsTargetsAreMappedStrictly(): Unit {
    let method = HpackHeaderField(":method", "CONNECT")
    let connect = validateHttp2RequestHead([method, HpackHeaderField(":authority", "example.com:443")],
        Http2StreamId(1u32))
    @Assert(connect.method, "CONNECT")
    @Assert(connect.authority, "example.com:443")
    @Assert(connect.scheme, "")
    @Assert(connect.path, "")
    let options = validateHttp2RequestHead([HpackHeaderField(":method", "OPTIONS"),
        HpackHeaderField(":scheme", "https"), HpackHeaderField(":authority", "example.com"),
        HpackHeaderField(":path", "*")], Http2StreamId(3u32))
    @Assert(options.path, "*")
    rejectServerMapping([method, HpackHeaderField(":authority", "example.com")], Http2HeadErrorCode.InvalidValue)
}

@When[test]
@Test
func requestRejectsPseudoOrderCaseConnectionAndAuthorityAmbiguity(): Unit {
    let method = HpackHeaderField(":method", "GET")
    let scheme = HpackHeaderField(":scheme", "https")
    let authority = HpackHeaderField(":authority", "example.com")
    let path = HpackHeaderField(":path", "/")
    rejectServerMapping([HpackHeaderField("x", "1"), method, scheme, authority, path],
        Http2HeadErrorCode.PseudoFieldOrder)
    rejectServerMapping([method, scheme, authority, path, HpackHeaderField("X-Bad", "1")],
        Http2HeadErrorCode.UppercaseFieldName)
    rejectServerMapping([method, scheme, authority, path, HpackHeaderField("connection", "close")],
        Http2HeadErrorCode.ForbiddenConnectionField)
    rejectServerMapping([method, scheme, authority, path, HpackHeaderField("te", "gzip")],
        Http2HeadErrorCode.ForbiddenConnectionField)
    rejectServerMapping([method, scheme, authority, path, HpackHeaderField("host", "other.test")],
        Http2HeadErrorCode.InvalidValue)
}
