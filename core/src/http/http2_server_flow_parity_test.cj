/* Adapted from Wirestack d496a242, src/internal/http2/server_mapping_test.cj
 * (Apache-2.0). Verify the reset on a live connection, not a detached plan. */
package oros.http

@When[test]
import oros.bytes.{ByteBuffer, ByteView}
@When[test]
import oros.concurrent.spawnScoped
@When[test]
import oros.http.h2.{HpackEncoder, Http2ErrorCode, Http2Flags, Http2Frame, Http2FrameHeader, Http2FrameType,
    Http2Limits, Http2StreamId, decodeHttp2FrameHeader, decodeHttp2GoAway, decodeHttp2RstStream, decodeHttp2WindowUpdate,
    encodeHttp2Settings, http2ClientPreface, http2SettingsAck, serializeHttp2Frame}
@When[test]
import oros.io.{IOErrorKind, IOException, IOOptions, readExactDirect, writeAllDirect}
@When[test]
import oros.testing.MemoryDuplex
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private func sendServerFrame(peer: MemoryDuplex, id: UInt32, kind: Http2FrameType, flags: Byte,
    payload: Array<Byte>): Unit {
    let header = Http2FrameHeader(UInt32(payload.size), kind, Http2Flags(raw: flags), Http2StreamId(id))
    writeAllDirect(peer, ByteView(serializeHttp2Frame(Http2Frame(header, payload))))
}

@When[test]
private class ServerFlowPeer {
    let peer: MemoryDuplex
    let server: Http2Connection
    private let encoder = HpackEncoder()

    init(generation: HttpServerGeneration, window!: UInt32 = 65535u32) {
        let (wire, remote) = MemoryDuplex.pair()
        peer = remote
        server = Http2Connection.server(HttpDuplex(wire, wire, wire), limits: Http2Limits(initialWindowSize: window),
            generation: Some(generation))
    }

    func start(): Unit {
        server.start()
        writeAllDirect(peer, ByteView(http2ClientPreface()))
        writeAllDirect(peer, ByteView(serializeHttp2Frame(encodeHttp2Settings([]))))
        server.awaitReady()
    }

    func nextControl(): Http2Frame {
        while (true) {
            let bytes = Array<Byte>(9, repeat: 0)
            readExactDirect(peer, bytes)
            let head = decodeHttp2FrameHeader(bytes)
            let payload = Array<Byte>(Int64(head.length), repeat: 0)
            readExactDirect(peer, payload)
            if (let Http2FrameType.Settings <- head.frameType) { continue }
            return Http2Frame(head, payload)
        }
        throw IllegalStateException("Missing HTTP/2 control frame")
    }

    func open(id: UInt32): Http2Stream {
        let fields = encodeHttp2RequestFields("POST", "http", "example.test", "/", [])
        sendServerFrame(peer, id, Http2FrameType.Headers, 4u8, encoder.encode(fields))
        server.acceptRequest()
    }

    func close(): Unit {
        try { server.abort() } finally { peer.abort() }
    }
}

@When[test]
@Test
func localWindowShrinkKeepsPreAckDebtAndAllowsEmptyEnd(): Unit {
    spawnScoped {
        let fixture = ServerFlowPeer(HttpServerAdmission().current(), window: 3u32)
        try {
            fixture.start()
            let early = fixture.open(1u32)
            sendServerFrame(fixture.peer, 1u32, Http2FrameType.Data, 0u8, [1u8, 2u8, 3u8, 4u8, 5u8])
            let consumed = fixture.open(3u32)
            @Expect(early.flow.snapshot(early.id).receiveWindow, 65530)
            sendServerFrame(fixture.peer, 3u32, Http2FrameType.Data, 0u8, [6u8, 7u8, 8u8])
            let bytes = [0u8, 0u8, 0u8]
            readExactDirect(consumed.reader(), bytes)
            @Expect(bytes, [6u8, 7u8, 8u8])
            @Expect(consumed.flow.snapshot(consumed.id).receiveWindow, 65535)
            writeAllDirect(fixture.peer, ByteView(serializeHttp2Frame(http2SettingsAck())))
            sendServerFrame(fixture.peer, 1u32, Http2FrameType.Data, 1u8, [])
            let fresh = fixture.open(5u32)
            @Expect(early.flow.snapshot(early.id).receiveWindow, -2)
            @Expect(consumed.flow.snapshot(consumed.id).receiveWindow, 3)
            @Expect(fresh.flow.snapshot(fresh.id).receiveWindow, 3)
            @Expect(early.isPeerEnded && early.flow.receiveConnectionAvailable == 65527)
            let reader = early.reader()
            readExactDirect(reader, bytes.slice(0, 2))
            @Expect(early.flow.snapshot(early.id).receiveWindow, 0)
            readExactDirect(reader, bytes)
            @Expect(bytes == [3u8, 4u8, 5u8] && reader.read(bytes, options: IOOptions()) == 0)
            @Expect(early.flow.snapshot(early.id).receiveWindow, 3)
        } finally { fixture.close() }
    }.await()
}

@When[test]
@Test
func acknowledgedStreamOverflowResetsOnlyThatStreamAndReturnsFullCredit(): Unit {
    spawnScoped {
        for (capacity in [1u64, 8u64]) {
            let limits = Http2ManagedDataLimits(receiveBytes: capacity)
            let admission = HttpServerAdmission(outboundLimits: Http2OutboundLimits(managedData: Some(limits)))
            let fixture = ServerFlowPeer(admission.current(), window: 3u32)
            try {
                fixture.start()
                let first = fixture.open(1u32)
                let sibling = fixture.open(3u32)
                sendServerFrame(fixture.peer, 1u32, Http2FrameType.Data, 0u8, [9u8])
                // One data octet plus pad length and padding costs three, not one.
                let padded = Http2Frame(Http2FrameHeader(3u32, Http2FrameType.Data, Http2Flags(raw: 8u8),
                    first.id), [1u8, 8u8, 0u8])
                let batch = ByteBuffer()
                batch.append(ByteView(serializeHttp2Frame(http2SettingsAck())))
                batch.append(ByteView(serializeHttp2Frame(padded)))
                writeAllDirect(fixture.peer, ByteView(batch.toArray()))
                let next = fixture.open(5u32)
                let reset = fixture.nextControl()
                @Assert(reset.header.streamId.value, 1u32)
                @Expect(match (decodeHttp2RstStream(reset)) { case FlowControlError => true; case _ => false })
                let credit = fixture.nextControl()
                @Expect(credit.header.streamId.isConnection() && decodeHttp2WindowUpdate(credit) == 4u32)
                @Expect(first.bufferedBytes == 0 && first.flow.receiveConnectionAvailable == 65535)
                let owner = Http2OutboundOwner("other.test", 80, false)
                admission.outbound.tryReceive(owner, capacity).getOrThrow().release()
                sendServerFrame(fixture.peer, 3u32, Http2FrameType.Data, 1u8, [7u8])
                let byte = [0u8]
                readExactDirect(sibling.reader(), byte)
                @Expect(byte[0] == 7u8 && next.flow.snapshot(next.id).receiveWindow == 3)
            } finally { fixture.close() }
        }
    }.await()
}

@When[test]
@Test
func enlargedStreamWindowStillFailsAtTheConnectionLimit(): Unit {
    spawnScoped {
        let fixture = ServerFlowPeer(HttpServerAdmission().current(), window: 70000u32)
        try {
            fixture.start()
            let first = fixture.open(1u32)
            writeAllDirect(fixture.peer, ByteView(serializeHttp2Frame(http2SettingsAck())))
            let frame = Array<Byte>(16384, repeat: 42)
            for (_ in 0..3) { sendServerFrame(fixture.peer, 1u32, Http2FrameType.Data, 0u8, frame) }
            sendServerFrame(fixture.peer, 1u32, Http2FrameType.Data, 0u8, frame.slice(0, 16383))
            let sibling = fixture.open(3u32)
            @Expect(first.flow.receiveConnectionAvailable, 0)
            @Expect(first.flow.snapshot(first.id).receiveWindow, 4465)
            sendServerFrame(fixture.peer, 1u32, Http2FrameType.Data, 0u8, [1u8])
            let terminal = fixture.nextControl()
            @Expect(terminal.header.streamId.isConnection())
            @Expect(match (decodeHttp2GoAway(terminal).errorCode) { case FlowControlError => true; case _ => false })
            let byte = [77u8]
            let failed = @AssertThrows[IOException](sibling.reader().read(byte, options: IOOptions()))
            @Expect(failed.transferred == 0 && byte[0] == 77u8)
        } finally { fixture.close() }
    }.await()
}

@When[test]
@Test
func listenerSharesReceiveCapacityAndReturnsUnreadDataOnClose(): Unit {
    spawnScoped {
        let limits = Http2ManagedDataLimits(receiveBytes: 8u64, bytesPerRoute: 6u64, bytesPerOrigin: 6u64)
        let admission = HttpServerAdmission(outboundLimits: Http2OutboundLimits(managedData: Some(limits)))
        let first = ServerFlowPeer(admission.current())
        let second = ServerFlowPeer(admission.current())
        try {
            first.start()
            second.start()
            let held = first.open(1u32)
            sendServerFrame(first.peer, 1u32, Http2FrameType.Data, 0u8, [1u8, 2u8, 3u8, 4u8])
            let fence = first.open(3u32)
            @Expect(held.bufferedBytes, 4)
            let denied = second.open(1u32)
            sendServerFrame(second.peer, 1u32, Http2FrameType.Data, 0u8, [5u8, 6u8, 7u8])
            let failure = @AssertThrows[IOException](denied.reader().read([0u8], options: IOOptions()))
            @Expect(failure.transferred == 0 && denied.bufferedBytes == 0 && held.bufferedBytes == 4)
            @Expect(match (denied.endpoint) {
                case Some(Http2StreamEnding.Reset(Http2ErrorCode.RefusedStream)) => true
                case _ => false
            })
            held.close()
            let resumed = second.open(3u32)
            sendServerFrame(second.peer, 3u32, Http2FrameType.Data, 0u8, [5u8, 6u8, 7u8])
            let next = second.open(5u32)
            @Expect(resumed.bufferedBytes, 3)
            resumed.close()
            sendServerFrame(first.peer, 3u32, Http2FrameType.Data, 1u8, [0u8, 1u8, 2u8, 3u8, 4u8, 5u8])
            let data = Array<Byte>(6, repeat: 77u8)
            @Expect(fence.reader().read(data, options: IOOptions()), 6)
            @Expect(data, [0u8, 1u8, 2u8, 3u8, 4u8, 5u8])
            next.close()
        } finally {
            try { first.close() } finally { second.close() }
        }
    }.await()
}

@When[test]
@Test
func terminalLengthMismatchReturnsTheEntireConnectionWindow(): Unit {
    spawnScoped {
        let (wire, peer) = MemoryDuplex.pair(maxChunk: 3)
        let server = Http2Connection.server(HttpDuplex(wire, wire, wire))
        try {
            server.start()
            writeAllDirect(peer, ByteView(http2ClientPreface()))
            writeAllDirect(peer, ByteView(serializeHttp2Frame(encodeHttp2Settings([]))))
            server.awaitReady()
            let encoder = HpackEncoder()
            let fields = encodeHttp2RequestFields("POST", "http", "example.test", "/", [("content-length", "2")])
            sendServerFrame(peer, 1u32, Http2FrameType.Headers, 4u8, encoder.encode(fields))
            let stream = server.acceptRequest()
            let before = stream.flow.receiveConnectionAvailable
            sendServerFrame(peer, 1u32, Http2FrameType.Data, 1u8, [1u8])
            let byte = [77u8]
            let failure = @AssertThrows[IOException](stream.reader().read(byte, options: IOOptions()))
            @Expect(failure.kind == IOErrorKind.BrokenPipe && failure.transferred == 0 && byte[0] == 77u8)
            @Expect(match (stream.endpoint) {
                case Some(Http2StreamEnding.Reset(Http2ErrorCode.ProtocolError)) => true
                case _ => false
            })
            // The next accepted HEADERS is a reader fence after the reset.
            sendServerFrame(peer, 3u32, Http2FrameType.Headers, 4u8, encoder.encode(fields))
            let next = server.acceptRequest()
            @Expect(next.id.value == 3u32 && stream.flow.activeStreamCount == 1)
            @Expect(stream.flow.bufferedReceiveBytes == 0 && stream.flow.receiveConnectionAvailable == before)
            @Expect(next.flow.snapshot(next.id).receiveWindow, 65535)
            sendServerFrame(peer, 3u32, Http2FrameType.Data, 1u8, [2u8, 3u8])
            let data = [0u8, 0u8]
            @Expect(next.reader().read(data, options: IOOptions()) == 2 && data == [2u8, 3u8])
        } finally {
            try { server.abort() } finally { peer.abort() }
        }
    }.await()
}
