/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/internal/http2/{server_mapping,stream_reset}_test.cj. Drive live frame queues. */
package oros.http

import oros.concurrent.spawnScoped
import oros.http.h2.{HpackEncoder, HpackFieldEncoding, HpackHeaderField, Http2ErrorCode, Http2Flags,
    Http2Frame, Http2FrameHeader, Http2FrameType, Http2StreamId, decodeHttp2RstStream, decodeHttp2WindowUpdate,
    encodeHttp2Ping, encodeHttp2RstStream, http2ErrorCodeToWire, serializeHttp2Frame}
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}
import std.sync.SyncCounter
import std.unittest.*
import std.unittest.testmacro.*

private func serverUpload(peer: ConnectionFixture, encoder: HpackEncoder, id: UInt32): Http2Stream {
    let fields = encodeHttp2RequestFields("POST", "https", "example.com", "/upload?q=1",
        [("content-length", "3, 3"), ("x-test", "yes")])
    let block = encoder.encode(fields)
    let head = Http2FrameHeader(UInt32(block.size), Http2FrameType.Headers, Http2Flags(raw: 4), Http2StreamId(id))
    peer.push(serializeHttp2Frame(Http2Frame(head, block)))
    peer.connection.acceptRequest()
}

@Test
func paddedUploadKeepsAuthorityAndReturnsExactlySixConnectionBytes(): Unit {
    let peer = ConnectionFixture(false)
    try {
        peer.start()
        peer.handshake()
        let encoder = HpackEncoder()
        let stream = serverUpload(peer, encoder, 1u32)
        let request = stream.awaitRequest()
        @Expect(request.method == "POST" && request.path == "/upload?q=1")
        @Expect(request.scheme == "https" && request.authority == "example.com")
        @Expect(request.fields.first("host").isNone())
        @Expect(request.fields.first("x-test"), Some("yes"))
        @Expect(http2ContentLength(request.fields, stream.id), Some(3))
        let head = Http2FrameHeader(6u32, Http2FrameType.Data, Http2Flags(raw: 8), stream.id)
        peer.push(serializeHttp2Frame(Http2Frame(head, [2u8, b'a', b'b', b'c', 0, 0])))
        let bytes = [0u8, 0u8]
        let reader = stream.reader()
        @Expect(peer.inScope({ => reader.read(bytes, options: IOOptions()) }), 2)
        @Expect(bytes, "ab".toArray())
        @Expect(peer.inScope({ => reader.read(bytes, options: IOOptions()) }), 1)
        @Expect(bytes[0], b'c')
        @Expect(stream.trailers.isNone())
        let tail = encoder.encode([HpackFieldEncoding(HpackHeaderField("digest", "done"))])
        let last = Http2FrameHeader(UInt32(tail.size), Http2FrameType.Headers, Http2Flags(raw: 5), stream.id)
        peer.push(serializeHttp2Frame(Http2Frame(last, tail)))
        @Expect(peer.inScope({ => reader.read(bytes, options: IOOptions()) }), 0)
        @Expect(stream.trailers.getOrThrow().first("digest"), Some("done"))
        @Expect(stream.flow.receiveConnectionAvailable, 65529)
        @Expect(peer.connection.streamRegistryCountForTest(), 1)
        peer.inScope({ => peer.connection.sendResponseHead(stream, 204, endStreamOnHeaders: true) })
        peer.inScope({ => stream.close() })
        let update = peer.nextFrame(8u8)
        @Expect(update.header.streamId.isConnection() && decodeHttp2WindowUpdate(update) == 6u32)
        @Expect(stream.flow.activeStreamCount == 0 && peer.connection.streamRegistryCountForTest() == 0)
    } finally { peer.close() }
}

@Test
func fullRequestSegmentQueueResetsAndReturnsTheRejectedDebitToo(): Unit {
    let peer = ConnectionFixture(false)
    try {
        peer.start()
        peer.handshake()
        let encoder = HpackEncoder()
        let block = encoder.encode(encodeHttp2RequestFields("POST", "https", "example.com", "/", []))
        let id = Http2StreamId(1u32)
        let head = Http2FrameHeader(UInt32(block.size), Http2FrameType.Headers, Http2Flags(raw: 4), id)
        peer.push(serializeHttp2Frame(Http2Frame(head, block)))
        let stream = peer.connection.acceptRequest()
        let byte = serializeHttp2Frame(Http2Frame(Http2FrameHeader(1u32, Http2FrameType.Data, Http2Flags(), id), [b'a']))
        peer.inScope({ =>
            for (_ in 0..256) { peer.transport.pushServerBytes(byte) }
        })
        let sibling = serverUpload(peer, encoder, 3u32)
        @Expect(stream.bufferedBytes, 256)
        @Expect(stream.flow.snapshot(id).bufferedReceiveBytes, 256)
        peer.push(byte)
        let reset = peer.nextFrame(3u8)
        @Expect(reset.header.streamId.value == 1u32 && http2ErrorCodeToWire(decodeHttp2RstStream(reset)) == 8u32)
        let update = peer.inScope({ => peer.transport.nextFrame() })
        @Expect(update.header.streamId.isConnection() && decodeHttp2WindowUpdate(update) == 257u32)
        @Expect(stream.bufferedBytes == 0 && stream.flow.bufferedReceiveBytes == 0)
        @Expect(stream.flow.receiveConnectionAvailable == 65535 && stream.flow.activeStreamCount == 1)
        peer.connection.resetStream(sibling)
        @Expect(peer.nextFrame(3u8).header.streamId.value, 3u32)
    } finally { peer.close() }
}

// The final deadline check before gate.wait() runs with the read slot held.
// A reset cannot acquire the same gate until the reader actually parks.
private class ServerReadClock <: Clock {
    let system = SystemClock()
    let entered = SyncCounter(1)
    let watched = ThreadLocal<Http2Stream>()
    public func now(): MonotonicInstant {
        if (let Some(stream) <- watched.get() && stream.readActive) {
            watched.set(None<Http2Stream>)
            entered.dec()
        }
        system.now()
    }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        system.scheduleWake(at, onDue)
    }
}

@Test
func peerResetReleasesAParkedRequestReaderBeforeTheNextUpload(): Unit {
    let time = ServerReadClock()
    let peer = ConnectionFixture(false, clock: time)
    try {
        peer.start()
        peer.handshake()
        let encoder = HpackEncoder()
        let stream = serverUpload(peer, encoder, 1u32)
        let options = IOOptions(deadline: time.now() + 10 * Duration.second)
        let waiting = spawnScoped {
            time.watched.set(Some(stream))
            try {
                @AssertThrows[IOException](stream.reader().read([0u8], options: options))
            } finally { time.watched.set(None<Http2Stream>) }
        }
        time.entered.waitUntilZero(timeout: 5 * Duration.second)
        peer.push(serializeHttp2Frame(encodeHttp2RstStream(stream.id, Http2ErrorCode.Cancel)))
        let failure = waiting.await()
        @Expect(failure.kind == IOErrorKind.BrokenPipe && failure.transferred == 0)
        @Expect(match (stream.endpoint) {
            case Some(Http2StreamEnding.Reset(Http2ErrorCode.Cancel)) => true
            case _ => false
        })
        let next = serverUpload(peer, encoder, 3u32)
        @Expect(stream.flow.activeStreamCount == 1 && peer.connection.streamRegistryCountForTest() == 1)
        @Expect(next.awaitRequest().path, "/upload?q=1")
        peer.connection.resetStream(next)
        @Expect(peer.nextFrame(3u8).header.streamId.value, 3u32)
    } finally { peer.close() }
}

private func queuedByte(stream: Http2Stream, byte: Byte): Http2WriteTicket {
    let permit = stream.flow.tryReserveSend(stream.id, 1).getOrThrow()
    let head = Http2FrameHeader(1u32, Http2FrameType.Data, Http2Flags(), stream.id)
    stream.writer.enqueueReservedData(Http2Frame(head, [byte]), permit)
}

@Test
func localAndRemoteResetDropOnlyTheVictimsQueuedData(): Unit {
    for (local in [true, false]) {
        let peer = ConnectionFixture(true)
        try {
            peer.start()
            peer.handshake()
            let first = peer.connection.openRequest("POST", "https", "example.test", "/first")
            let other = peer.connection.openRequest("POST", "https", "example.test", "/other")
            @Expect(peer.nextFrame(1u8).header.streamId.value, first.id.value)
            @Expect(peer.nextFrame(1u8).header.streamId.value, other.id.value)
            peer.pauseWriter()
            peer.push(serializeHttp2Frame(encodeHttp2Ping(Array<Byte>(8, repeat: 7u8))))
            peer.awaitWriter()
            let lost = queuedByte(first, b'a')
            let kept = queuedByte(other, b'b')
            if (local) {
                peer.connection.resetStream(first)
                peer.connection.resetStream(first)
            } else {
                let reset = serializeHttp2Frame(encodeHttp2RstStream(first.id, Http2ErrorCode.RefusedStream))
                peer.push(reset)
                peer.push(reset)
            }
            peer.respondScoped(other.id, 200, [], endStream: false)
            @Expect(other.awaitResponse().status, 200)
            @Expect(match (lost.state) { case Http2WriteState.Cancelled => true; case _ => false })
            @Expect(match (kept.state) { case Http2WriteState.Queued => true; case _ => false })
            @Expect(first.flow.pendingPermitCount == 1 && first.flow.activeStreamCount == 1)
            @Expect(first.flow.snapshot(other.id).reservedSendBytes, 1)
            @Expect(peer.connection.streamRegistryCountForTest(), 1)
            peer.resumeWriter()
            let _ = peer.nextFrame(6u8)
            if (local) {
                let frame = peer.inScope({ => peer.transport.nextFrame() })
                @Expect(frame.header.streamId.value, first.id.value)
                @Expect(http2ErrorCodeToWire(decodeHttp2RstStream(frame)), 8u32)
            }
            let data = peer.inScope({ => peer.transport.nextFrame() })
            @Expect(data.header.streamId.value == other.id.value && data.payload == [b'b'])
            @Expect(match (kept.wait()) { case Http2WriteState.Written => true; case _ => false })
            @Expect(first.flow.pendingPermitCount, 0)
        } finally {
            peer.resumeWriter()
            peer.close()
        }
    }
}
