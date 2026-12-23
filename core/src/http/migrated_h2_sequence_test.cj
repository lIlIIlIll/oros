/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/internal/http2/client_mapping_test.cj. Drive the connection's actual frame reader. */
package oros.http

import oros.http.h2.{HpackEncoder, HpackFieldEncoding, HpackHeaderField, Http2ErrorCode, Http2Flags,
    Http2Frame, Http2FrameHeader, Http2FrameType, decodeHttp2RstStream, http2ErrorCodeToWire, serializeHttp2Frame}
import oros.io.{IOException, IOOptions, readExactDirect}
import std.unittest.*
import std.unittest.testmacro.*

private func sequenceFrame(peer: ConnectionFixture, stream: Http2Stream, kind: Http2FrameType, flags: Byte,
    bytes: Array<Byte>): Unit {
    let header = Http2FrameHeader(UInt32(bytes.size), kind, Http2Flags(raw: flags), stream.id)
    peer.push(serializeHttp2Frame(Http2Frame(header, bytes)))
}

@Test
func interimFinalSplitDataAndTrailersHaveDistinctBoundaries(): Unit {
    let peer = ConnectionFixture(true)
    try {
        peer.start()
        peer.handshake()
        let stream = peer.connection.openRequest("GET", "https", "example.test", "/", endStreamOnHeaders: true)
        peer.respondScoped(stream.id, 103, [("link", "</style.css>")], endStream: false)
        peer.respondScoped(stream.id, 200, [("content-length", "3"), ("x-result", "ok")], endStream: false)
        let head = stream.awaitResponse()
        @Expect(head.informational, 1)
        @Expect(head.status, 200)
        @Expect(head.fields.first("x-result"), Some("ok"))
        @Expect(head.fields.first("content-length"), Some("3"))
        @Expect(head.fields.first("link").isNone())
        let reader = stream.reader()
        for (chunk in ["a", "bc"]) {
            sequenceFrame(peer, stream, Http2FrameType.Data, 0, chunk.toArray())
            let bytes = Array<Byte>(chunk.size, repeat: 0)
            peer.inScope({ => readExactDirect(reader, bytes) })
            @Expect(bytes, chunk.toArray())
            @Expect(!stream.isPeerEnded && stream.trailers.isNone())
        }
        let trailers = HpackEncoder().encode([HpackFieldEncoding(HpackHeaderField("digest", "done"))])
        sequenceFrame(peer, stream, Http2FrameType.Headers, 5, trailers)
        @Expect(reader.read([0u8], options: IOOptions()), 0)
        @Expect(stream.isPeerEnded)
        @Expect(stream.trailers.getOrThrow().first("digest"), Some("done"))
        stream.close()
    } finally { peer.close() }
}

@Test
func truncatedExcessAndMissingDataResetOnlyTheirOwnStream(): Unit {
    let peer = ConnectionFixture(true)
    try {
        peer.start()
        peer.handshake()
        let sibling = peer.connection.openRequest("GET", "https", "example.test", "/ok", endStreamOnHeaders: true)
        for ((length, data, end) in [("2, 2", "a", true), ("1", "ab", false), ("1", "", true)]) {
            let stream = peer.connection.openRequest("GET", "https", "example.test", "/bad", endStreamOnHeaders: true)
            peer.respondScoped(stream.id, 200, [("content-length", length)], endStream: data.isEmpty())
            if (data.isEmpty()) {
                let _ = @AssertThrows[IOException](stream.awaitResponse())
            } else {
                @Assert(stream.awaitResponse().status, 200)
                sequenceFrame(peer, stream, Http2FrameType.Data, 0, data.toArray())
                let reader = stream.reader()
                if (end) {
                    let byte = [0u8]
                    @Assert(reader.read(byte, options: IOOptions()), 1)
                    @Expect(byte[0], b'a')
                    sequenceFrame(peer, stream, Http2FrameType.Data, 1, [])
                }
                let failure = @AssertThrows[IOException](reader.read([0u8], options: IOOptions()))
                @Expect(failure.transferred, 0)
            }
            let reset = peer.nextFrame(3u8)
            @Expect(reset.header.streamId.value, stream.id.value)
            @Expect(http2ErrorCodeToWire(decodeHttp2RstStream(reset)), 1u32)
            @Expect(match (stream.endpoint) {
                case Some(Http2StreamEnding.Reset(Http2ErrorCode.ProtocolError)) => true
                case _ => false
            })
        }
        peer.respondScoped(sibling.id, 204, [])
        @Expect(sibling.awaitResponse().status, 204)
        sibling.close()
    } finally { peer.close() }
}
