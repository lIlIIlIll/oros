/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/internal/http2/client_mapping_test.cj. D-052 ignores received tunnel
 * lengths, but keeps representation lengths distinct from body framing. */
package oros.http

import oros.concurrent.spawnScoped
import oros.http.h2.{Http2ErrorCode, decodeHttp2RstStream, http2ErrorCodeToWire}
import oros.io.{IOErrorKind, IOException, IOOptions}
import std.unittest.*
import std.unittest.testmacro.*

private func rejectBodylessHead(peer: ConnectionFixture, status: Int64, fields: Array<(String, String)>,
    end: Bool): Unit {
    let stream = peer.connection.openRequest("GET", "https", "example.test", "/invalid", endStreamOnHeaders: true)
    peer.respondScoped(stream.id, status, fields, endStream: end)
    let error = @AssertThrows[IOException](stream.awaitResponse())
    @Expect(error.kind == IOErrorKind.BrokenPipe && error.transferred == 0)
    @Expect(HttpAdaptiveResponse.Http2(stream).metadata().isNone())
    let reset = peer.nextFrame(3u8)
    @Expect(reset.header.streamId.value, stream.id.value)
    @Expect(http2ErrorCodeToWire(decodeHttp2RstStream(reset)), http2ErrorCodeToWire(Http2ErrorCode.ProtocolError))
}

@Test
func bodylessErrorsStayLocalAndConnectIgnoresReceivedZeroLength(): Unit {
    let peer = ConnectionFixture(true)
    try {
        peer.start()
        peer.handshake()
        let head = peer.connection.openRequest("HEAD", "https", "example.test", "/head", endStreamOnHeaders: true)
        rejectBodylessHead(peer, 204, [], false)
        rejectBodylessHead(peer, 205, [("content-length", "1")], true)
        peer.respondScoped(head.id, 200, [("content-length", "9")])
        @Assert(head.awaitResponse().status, 200)
        @Expect(HttpAdaptiveResponse.Http2(head).metadata().getOrThrow().head.declaredContentLength, Some(9))
        @Expect(head.reader().read([0u8], options: IOOptions()), 0)
        head.close()
        let reset = peer.connection.openRequest("GET", "https", "example.test", "/reset", endStreamOnHeaders: true)
        peer.respondScoped(reset.id, 205, [("content-length", "0")])
        @Assert(reset.awaitResponse().status, 205)
        @Expect(reset.isPeerEnded && reset.reader().read([0u8], options: IOOptions()) == 0)
        reset.close()
        @Assert(peer.nextFrame(1u8).header.streamId.value, reset.id.value)
        let opening = spawnScoped { peer.connection.connect(Http2ConnectTarget.Authority("example.test:443")) }
        let id = peer.nextFrame(1u8).header.streamId
        peer.respondScoped(id, 200, [("content-length", "0")], endStream: false)
        let tunnel = match (opening.await()) {
            case Http2ConnectResult.Connected(stream) => stream
            case _ => throw IllegalStateException("Expected tunnel")
        }
        let snapshot = HttpAdaptiveResponse.Http2(tunnel).metadata().getOrThrow().head
        @Expect(snapshot.headers.getFirst("content-length") == Some("0") && snapshot.declaredContentLength.isNone())
        @Expect(!tunnel.isPeerEnded && peer.write(tunnel, "x") == 1)
        let data = peer.nextFrame(0u8)
        @Expect(data.header.streamId.value == id.value && data.payload == "x".toArray())
        tunnel.close()
    } finally { peer.close() }
}
