package oros.http

import oros.concurrent.{CancellationSource, spawnScoped}
import oros.http.h2.{HpackEncoder, HpackFieldEncoding, HpackHeaderField,
    Http2ErrorCode, Http2Flags, Http2Frame, Http2FrameHeader, Http2FrameType, decodeHttp2RstStream,
    http2ErrorCodeToWire, serializeHttp2Frame}
import oros.io.{IOErrorKind, IOException, IOOptions}
import std.unittest.*
import std.unittest.testmacro.*

private func metadataRequest(peer: ConnectionFixture, method!: String = "GET"): Http2Stream {
    peer.connection.openRequest(method, "https", "example.test", "/", endStreamOnHeaders: true)
}

@Test
func declaredLimitRejectsOnlyTheOversizedStreamAndDoesNotCapUnknownLengths(): Unit {
    let _ = @AssertThrows[IllegalArgumentException](Http2ResponsePolicy(maxDeclaredResponseBytes: Some(-1)))
    let policy = Http2ResponsePolicy(maxDeclaredResponseBytes: Some(1))
    let peer = ConnectionFixture(true, connectionLimits: Http2ConnectionLimits(policy))
    try {
        peer.start()
        peer.handshake()
        let sibling = metadataRequest(peer)
        for ((length, code) in [("2", 8u32), ("2, 3", 1u32)]) {
            let rejected = metadataRequest(peer)
            peer.respondScoped(rejected.id, 200, [("content-length", length)], endStream: false)
            let failure = @AssertThrows[IOException](rejected.awaitResponse())
            @Expect(failure.kind == IOErrorKind.BrokenPipe && failure.transferred == 0)
            @Expect(HttpAdaptiveResponse.Http2(rejected).metadata().isNone())
            let reset = peer.nextFrame(3u8)
            @Expect(reset.header.streamId.value, rejected.id.value)
            @Expect(http2ErrorCodeToWire(decodeHttp2RstStream(reset)), code)
        }
        peer.respondScoped(sibling.id, 103, [], endStream: false)
        peer.respondScoped(sibling.id, 200, [], endStream: false)
        @Assert(sibling.awaitResponse().status, 200)
        let snapshot = HttpAdaptiveResponse.Http2(sibling).metadata().getOrThrow()
        @Expect(snapshot.head.declaredContentLength.isNone())
        @Expect(snapshot.informationalCount == 1 && snapshot.interim.isNone())
        for (flags in [0u8, 1u8]) {
            let frame = Http2FrameHeader(2u32, Http2FrameType.Data, Http2Flags(raw: flags), sibling.id)
            peer.push(serializeHttp2Frame(Http2Frame(frame, [41u8, 42u8])))
            let bytes = [0u8, 0u8]
            @Assert(sibling.reader().read(bytes, options: IOOptions()), 2)
            @Expect(bytes, [41u8, 42u8])
        }
        @Expect(sibling.reader().read([0u8], options: IOOptions()), 0)
        sibling.close()
    } finally { peer.close() }
}

@Test
func trailerPublicationDoesNotMutateEarlierHttp2Snapshots(): Unit {
    let peer = ConnectionFixture(true)
    try {
        peer.start()
        peer.handshake()
        let stream = metadataRequest(peer)
        peer.respondScoped(stream.id, 200, [("x-final", "ok")], endStream: false)
        @Assert(stream.awaitResponse().status, 200)
        let response = HttpAdaptiveResponse.Http2(stream)
        let before = response.metadata().getOrThrow()
        let block = HpackEncoder().encode([HpackFieldEncoding(HpackHeaderField("digest", "done"))])
        let header = Http2FrameHeader(UInt32(block.size), Http2FrameType.Headers, Http2Flags(raw: 5u8), stream.id)
        peer.push(serializeHttp2Frame(Http2Frame(header, block)))
        @Expect(stream.reader().read([0u8], options: IOOptions()), 0)
        let after = response.metadata().getOrThrow()
        @Expect(before.trailer.isNone() && !after.head.headers.contains("digest"))
        @Expect(after.trailer.getOrThrow().headers.getFirst("digest"), Some("done"))
        stream.close()
    } finally { peer.close() }
}

@Test
func metadataKeepsRepresentationLengthAndRespectsConfigurationRevocation(): Unit {
    let policy = Http2ResponsePolicy(retainInformational: true, maxDeclaredResponseBytes: Some(0))
    let peer = ConnectionFixture(true, connectionLimits: Http2ConnectionLimits(policy))
    try {
        peer.start()
        peer.handshake()
        for ((method, status, length) in [("HEAD", 200, 9), ("GET", 304, 7), ("GET", 200, 0)]) {
            let stream = metadataRequest(peer, method: method)
            let stop = CancellationSource()
            stream.installConfigurationFence(HttpConfigurationFence(None, Some(stop.token)))
            let response = HttpAdaptiveResponse.Http2(stream)
            @Expect(response.metadata().isNone())
            peer.respondScoped(stream.id, status, [("content-length", length.toString())])
            @Assert(stream.awaitResponse().status, status)
            let snapshot = response.metadata().getOrThrow()
            @Expect(snapshot.head.declaredContentLength, Some(length))
            @Expect(snapshot.interim.getOrThrow().isEmpty())
            stop.cancel()
            @Expect(response.metadata().isNone())
            @Expect(snapshot.head.status, UInt16(status))
            stream.close()
        }
    } finally { peer.close() }
}

@Test
func declaredLimitSkipsSuccessfulTunnelsButNotConnectRefusals(): Unit {
    let limits = Http2ConnectionLimits(Http2ResponsePolicy(maxDeclaredResponseBytes: Some(0)))
    let peer = ConnectionFixture(true, connectionLimits: limits)
    try {
        peer.start()
        peer.handshake()
        let target = Http2ConnectTarget.Authority("example.test:443")
        let opening = spawnScoped { peer.connection.connect(target) }
        let id = peer.inScope({ => peer.transport.nextFrame() }).header.streamId
        peer.respondScoped(id, 200, [("content-length", "ignored")], endStream: false)
        let stream = match (opening.await()) {
            case Http2ConnectResult.Connected(value) => value
            case _ => throw IllegalStateException("Tunnel refused")
        }
        let head = HttpAdaptiveResponse.Http2(stream).metadata().getOrThrow().head
        @Expect(head.declaredContentLength.isNone() && head.headers.getFirst("content-length") == Some("ignored"))
        let refusal = spawnScoped { peer.connection.connect(target) }
        let next = peer.inScope({ => peer.transport.nextFrame() }).header.streamId
        peer.respondScoped(next, 407, [("content-length", "1")], endStream: false)
        let _ = @AssertThrows[IOException](refusal.await())
        let reset = peer.nextFrame(3u8)
        @Expect(reset.header.streamId.value, next.value)
        @Expect(http2ErrorCodeToWire(decodeHttp2RstStream(reset)), 8u32)
        stream.close()
    } finally { peer.close() }
}

@Test
func retainedInterimHeadsStayBoundedAndUseHttp2FieldLimits(): Unit {
    let policy = Http2ResponsePolicy(retainInformational: true)
    let peer = ConnectionFixture(true, connectionLimits: Http2ConnectionLimits(policy))
    try {
        peer.start()
        peer.handshake()
        let overflow = metadataRequest(peer)
        let accepted = metadataRequest(peer)
        for (index in 0..16) {
            for (stream in [overflow, accepted]) {
                peer.respondScoped(stream.id, 103, [("x-step", index.toString())], endStream: false)
            }
        }
        peer.respondScoped(overflow.id, 103, [], endStream: false)
        let _ = @AssertThrows[IOException](overflow.awaitResponse())
        @Expect(match (overflow.endpoint) {
            case Some(Http2StreamEnding.Reset(Http2ErrorCode.ProtocolError)) => true
            case _ => false
        })
        let fields = Array<(String, String)>(101, { i => ("x-row", i.toString()) })
        peer.respondScoped(accepted.id, 200, fields)
        @Assert(accepted.awaitResponse().status, 200)
        let snapshot = HttpAdaptiveResponse.Http2(accepted).metadata().getOrThrow()
        @Expect(snapshot.head.headers.size, 101)
        @Expect(snapshot.head.headers.getAll("x-row")[100], "100")
        let prior = snapshot.interim.getOrThrow()
        @Assert(prior.size, 16)
        for (index in 0..16) { @Expect(prior[index].headers.getFirst("x-step"), Some(index.toString())) }
        accepted.close()
    } finally { peer.close() }
}
