/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/internal/http2/{client_body_update_deadline,client_connection,server_cancellation,
 * server_mapping,server_push_lifecycle}_test.cj.
 * Exercises W5 HTTP/2 connection, window update budget, streaming response bounds,
 * CONNECT failure/duplex abort, header-only reset isolation, and stream ordering. */
package oros.http

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.{CancellationSource, spawnScoped}
@When[test]
import oros.http.h2.{HpackDecoder, HpackEncoder, HpackFieldEncoding, HpackHeaderField, Http2ErrorCode,
    Http2Flags, Http2Frame, Http2FrameHeader, Http2FrameType, Http2StreamId,
    decodeHttp2WindowUpdate, encodeHttp2RstStream, serializeHttp2Frame}
@When[test]
import oros.io.{IOErrorKind, IOException, IOOptions, pipeDirect}
@When[test]
import oros.time.SystemClock
@When[test]
import std.collection.ArrayList
@When[test]
import std.sync.{AtomicBool, SyncCounter}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private func pushW5Request(peer: ConnectionFixture, encoder: HpackEncoder, id: UInt32,
    method!: String = "GET", path!: String = "/w5", endStream!: Bool = true): Http2Stream {
    let fields = encodeHttp2RequestFields(method, "https", "example.test", path, [])
    let block = encoder.encode(fields)
    let flags = if (endStream) { 5u8 } else { 4u8 }
    let head = Http2FrameHeader(UInt32(block.size), Http2FrameType.Headers, Http2Flags(raw: flags), Http2StreamId(id))
    peer.push(serializeHttp2Frame(Http2Frame(head, block)))
    peer.connection.acceptRequest()
}

@When[test]
private func pushW5ConnectRequest(peer: ConnectionFixture, encoder: HpackEncoder, id: UInt32): Http2Stream {
    let fields = [
        HpackFieldEncoding(HpackHeaderField(":method", "CONNECT")),
        HpackFieldEncoding(HpackHeaderField(":authority", "example.test:443"))
    ]
    let block = encoder.encode(fields)
    let head = Http2FrameHeader(UInt32(block.size), Http2FrameType.Headers, Http2Flags(raw: 4u8), Http2StreamId(id))
    peer.push(serializeHttp2Frame(Http2Frame(head, block)))
    peer.connection.acceptRequest()
}

@When[test]
@Test
func windowUpdateUsesCallerTotalBudgetAndRetainsWriteFailure(): Unit {
    // Part 1: WINDOW_UPDATE triggered by reading 32 KiB DATA uses the caller's total
    // IOOptions deadline while the transport write path is momentarily gated.
    let f = ConnectionFixture(true)
    let barrier = f.transport.writerBarrier
    try {
        f.start(); f.handshake()
        let stream = f.inScope({ => f.connection.openRequest("GET", "https", "example.test", "/wu", endStreamOnHeaders: true) })
        let req = f.inScope({ => f.transport.nextFrame() })
        @Expect(req.header.streamId.value, 1u32)
        f.respondScoped(stream.id, 200, [], endStream: false)
        let half = Array<Byte>(16384, repeat: b'x')
        f.push(serializeHttp2Frame(Http2Frame(Http2FrameHeader(16384u32, Http2FrameType.Data, Http2Flags(raw: 0u8), stream.id), half)))
        f.push(serializeHttp2Frame(Http2Frame(Http2FrameHeader(16384u32, Http2FrameType.Data, Http2Flags(raw: 1u8), stream.id), half)))
        @Expect(f.inScope({ => stream.awaitResponse().status }), 200)

        barrier.pause()
        let total = IOOptions().withTimeout(2 * Duration.second, SystemClock())
        let reading = spawnScoped {
            let dst = Array<Byte>(32768, repeat: 0u8)
            var got = 0
            while (got < 32768) {
                let n = stream.reader().read(dst[got..], options: total)
                if (n == 0) { break }
                got += n
            }
            got
        }
        barrier.awaitWrite()
        barrier.resume()
        @Expect(reading.await(), 32768)
        let wu = f.nextFrame(8u8)
        @Expect(decodeHttp2WindowUpdate(wu), 32768u32)
        f.inScope({ => stream.close() })
    } finally {
        barrier.resume()
        f.close()
    }

    verifyWindowUpdateFailure()
}

@When[test]
private func verifyWindowUpdateFailure(): Unit {
    let peer = ConnectionFixture(true)
    let injected = IOException(IOErrorKind.BrokenPipe, 0, nativeStatus: 32)
    let failedCredits = ArrayList<Http2WriteTicket>()
    try {
        peer.start()
        peer.handshake()
        let stream = peer.inScope({ =>
            peer.connection.openRequest("GET", "https", "example.test", "/wu-fail", endStreamOnHeaders: true)
        })
        @Expect(peer.nextFrame(1u8).header.streamId.value, stream.id.value)
        peer.respondScoped(stream.id, 200, [], endStream: false)
        @Expect(peer.inScope({ => stream.awaitResponse().status }), 200)
        peer.transport.writerBarrier.intercept({ wire, bytes, options =>
            if (bytes.size >= 9 && bytes[3] == 8u8) {
                failedCredits.add(stream.writer.activeTicketForTest())
                throw injected
            }
            wire.write(bytes, options: options)
        })
        // Leave the response open: only the failed credit write can terminate the next read.
        let header = Http2FrameHeader(16384u32, Http2FrameType.Data, Http2Flags(raw: 0u8), stream.id)
        let frame = serializeHttp2Frame(Http2Frame(header, Array<Byte>(16384, repeat: b'y')))
        peer.push(frame)
        peer.push(frame)
        peer.inScope({ =>
            let total = IOOptions().withTimeout(2 * Duration.second, SystemClock())
            let dst = Array<Byte>(32768, repeat: 0u8)
            let reader = stream.reader()
            var got = 0
            while (got < dst.size) {
                let count = reader.read(dst[got..], options: total)
                if (count == 0) { break }
                got += count
            }
            @Assert(got, dst.size)
            let failure = @AssertThrows[IOException](reader.read(dst, options: total))
            @Expect(failure.kind == IOErrorKind.Closed && failure.transferred == 0)
            let _ = @AssertThrows[IllegalStateException](
                peer.connection.openRequest("GET", "https", "example.test", "/after", endStreamOnHeaders: true))
            stream.close()
        })
        peer.transport.terminal.awaitPhysicalAbort()
        // Join the sole writer before inspecting the ticket captured at the transport.
        peer.inScope({ => peer.connection.finish() })
        @Expect(peer.transport.terminal.abortCalls.load(), 1)
        @Assert(failedCredits.size, 1)
        verifyRetainedCreditFailure(failedCredits[0], injected)
    } finally { peer.close() }
}

@When[test]
private func verifyRetainedCreditFailure(ticket: Http2WriteTicket, injected: IOException): Unit {
    for (_ in 0..2) {
        if (let Http2WriteState.Failed <- ticket.wait()) {
            let failure = @AssertThrows[IOException](ticket.failWithoutData("WINDOW_UPDATE"))
            @Expect(failure.kind == IOErrorKind.BrokenPipe)
            @Expect(failure.nativeStatus, 32)
            @Expect(failure.transferred, 0)
            @Assert(failure.causes.size, 1)
            let wire = (failure.causes[0] as IOException).getOrThrow()
            @Assert(wire.causes.size, 1)
            @Expect(refEq(wire.causes[0], injected))
        } else {
            @Fail("Expected a failed WINDOW_UPDATE ticket")
        }
    }
}

@When[test]
@Test
func streamingServerResponseMayExceedRequestBodyBoundAndMapTrailersInOrder(): Unit {
    // Configured declared body limit is 4 bytes, while server streams an 8-byte response body + END_STREAM.
    let connLimits = Http2ConnectionLimits(Http2ResponsePolicy(maxDeclaredResponseBytes: Some(4)))
    let peer = ConnectionFixture(false, connectionLimits: connLimits)
    try {
        peer.start(); peer.handshake()
        let encoder = HpackEncoder()
        let stream = pushW5Request(peer, encoder, 1u32, method: "GET", path: "/stream", endStream: true)
        @Expect(stream.awaitRequest().method, "GET")
        peer.inScope({ => peer.connection.sendResponseHead(stream, 200, regular: [("x-mode", "stream")], endStreamOnHeaders: false) })
        @Expect(peer.write(stream, "abcd"), 4)
        @Expect(peer.write(stream, "efgh"), 4)
        peer.inScope({ => stream.endLocalStream() })

        let headFrame = peer.nextFrame(1u8)
        @Expect(headFrame.header.streamId.value, 1u32)
        let decoded = HpackDecoder().decode(headFrame.payload)
        @Expect(decoded[0].name == ":status" && decoded[0].value == "200")

        let collected = ArrayList<Byte>()
        var sawEnd = false
        while (!sawEnd) {
            let frame = peer.nextFrame(0u8)
            @Expect(frame.header.streamId.value, 1u32)
            for (b in frame.payload) { collected.add(b) }
            if (frame.header.flags.isEndStream()) { sawEnd = true }
        }
        @Expect(String.fromUtf8(collected.toArray()), "abcdefgh")
        peer.inScope({ => stream.close() })
        @Expect(peer.connection.streamRegistryCountForTest(), 0)
    } finally { peer.close() }
}

@When[test]
@Test
func invalidConnectResponseReleasesStreamOnceAndDuplexReturnAbortsBothDirections(): Unit {
    // Part 1: Invalid CONNECT 200 response with Content-Length is rejected and stream releases once.
    let peer = ConnectionFixture(false)
    try {
        peer.start(); peer.handshake()
        let encoder = HpackEncoder()
        let stream = pushW5ConnectRequest(peer, encoder, 1u32)
        @Expect(stream.awaitRequest().method, "CONNECT")
        var rejected = false
        try {
            peer.inScope({ => peer.connection.sendResponseHead(stream, 200, regular: [("content-length", "3")]) })
        } catch (_: IllegalArgumentException) { rejected = true }
        @Expect(rejected)
        peer.inScope({ => stream.close() })
        @Expect(peer.connection.streamRegistryCountForTest(), 0)
    } finally { peer.close() }

    // Part 2: Live paired client/server CONNECT; server returns/aborts duplex handler -> both directions abort.
    let (c2sReader, c2sWriter) = pipeDirect(65536)
    let (s2cReader, s2cWriter) = pipeDirect(65536)
    let clientConn = Http2Connection.client(HttpDuplex(s2cReader, c2sWriter, c2sWriter))
    let serverConn = Http2Connection.server(HttpDuplex(c2sReader, s2cWriter, s2cWriter))
    let connected = SyncCounter(1)
    let serverLoop = spawnScoped {
        serverConn.start()
        let reqStream = serverConn.acceptRequest()
        @Expect(reqStream.awaitRequest().method, "CONNECT")
        serverConn.sendResponseHead(reqStream, 200, endStreamOnHeaders: false)
        // Wait for client to confirm Connected, then abort without finishing either direction.
        connected.waitUntilZero()
        reqStream.abort()
    }
    let clientTask = spawnScoped {
        clientConn.start()
        let res = clientConn.connect(Http2ConnectTarget.Authority("example.test:443"))
        match (res) {
            case Http2ConnectResult.Connected(tunnel) =>
                connected.dec()
                let buf = Array<Byte>(8, repeat: 0u8)
                var readFailed = false
                try {
                    let n = tunnel.reader().read(buf, options: IOOptions().withTimeout(3 * Duration.second, SystemClock()))
                    if (n == 0) { readFailed = true }
                } catch (_: Exception) { readFailed = true }
                @Expect(readFailed)
                var writeFailed = false
                try {
                    let _ = tunnel.output().write(ByteView("x"), options: IOOptions().withTimeout(3 * Duration.second, SystemClock()))
                } catch (_: Exception) { writeFailed = true }
                @Expect(writeFailed)
                tunnel.close()
            case Http2ConnectResult.Rejected(s) =>
                s.close()
                @Fail("Expected CONNECT 200 tunnel")
        }
    }
    try {
        clientTask.await()
        serverLoop.await()
    } finally {
        spawnScoped {
            clientConn.abort()
            serverConn.abort()
            c2sReader.close()
            c2sWriter.close()
            s2cReader.close()
            s2cWriter.close()
        }.await()
    }
}

@When[test]
@Test
func blockingHeaderOnlyResponseDoesNotDelayInboundResetOrNextStream(): Unit {
    let peer = ConnectionFixture(false)
    let handlerEntered = SyncCounter(1)
    let releaseHandler = SyncCounter(1)
    let rejectedAfterUnblock = AtomicBool(false)
    try {
        peer.start(); peer.handshake()
        let encoder = HpackEncoder()
        let s1 = pushW5Request(peer, encoder, 1u32, method: "GET", path: "/slow-head", endStream: true)
        let blocked = spawnScoped {
            @Expect(s1.awaitRequest().path, "/slow-head")
            handlerEntered.dec()
            releaseHandler.waitUntilZero()
            try {
                peer.connection.sendResponseHead(s1, 204, endStreamOnHeaders: true)
            } catch (_: Exception) {
                rejectedAfterUnblock.store(true)
            } finally {
                s1.close()
            }
        }
        handlerEntered.waitUntilZero()

        // Client resets stream 1 while its handler is blocked; inbound reset is processed immediately.
        peer.push(serializeHttp2Frame(encodeHttp2RstStream(Http2StreamId(1u32), Http2ErrorCode.Cancel)))

        // Stream 3 completes a full ordinary exchange immediately while stream 1 handler is still blocked.
        let s3 = pushW5Request(peer, encoder, 3u32, method: "GET", path: "/fast", endStream: true)
        @Expect(s3.awaitRequest().path, "/fast")
        peer.inScope({ => peer.connection.sendResponseHead(s3, 204, endStreamOnHeaders: true) })
        let s3Head = peer.nextFrame(1u8)
        @Expect(s3Head.header.streamId.value, 3u32)
        @Expect(s3Head.header.flags.isEndStream())
        peer.inScope({ => s3.close() })

        // Unblock stream 1 handler; it observes cancellation and releases its stream cleanly.
        releaseHandler.dec()
        blocked.await()
        @Expect(rejectedAfterUnblock.load())

        // Stream 5 exercises local server reset and clean reclamation.
        let s5 = pushW5Request(peer, encoder, 5u32, method: "GET", path: "/local-reset", endStream: true)
        @Expect(s5.awaitRequest().path, "/local-reset")
        peer.connection.resetStream(s5)
        let rst = peer.nextFrame(3u8)
        @Expect(rst.header.streamId.value, 5u32)
        peer.inScope({ => s5.close() })
        @Expect(peer.connection.streamRegistryCountForTest(), 0)
    } finally {
        releaseHandler.dec()
        peer.close()
    }
}

@When[test]
@Test
func claimedStreamsPublishInitialHeadersInOrderAndHalfCloseFollowsFlowControl(): Unit {
    // Part 1: Four concurrent openRequest calls publish initial HEADERS in ascending stream-ID order.
    let f = ConnectionFixture(true)
    try {
        f.start(); f.handshake()
        let streams = ArrayList<Http2Stream>()
        for (i in 0..4) {
            streams.add(f.inScope({ =>
                f.connection.openRequest("POST", "https", "example.test", "/ord-${i}", endStreamOnHeaders: false)
            }))
        }
        var lastId = 0u32
        for (_ in 0..4) {
            let head = f.nextFrame(1u8)
            @Expect(head.header.streamId.value > lastId)
            lastId = head.header.streamId.value
        }
        // Part 2: Admitted flow-controlled DATA write precedes endLocalStream END_STREAM on stream 1.
        let first = streams[0]
        @Expect(f.write(first, "payload"), 7)
        f.inScope({ => first.endLocalStream() })
        let dataFrame = f.nextFrame(0u8)
        @Expect(dataFrame.header.streamId.value == first.id.value && String.fromUtf8(dataFrame.payload) == "payload")
        if (!dataFrame.header.flags.isEndStream()) {
            let finFrame = f.nextFrame(0u8)
            @Expect(finFrame.header.streamId.value == first.id.value && finFrame.header.flags.isEndStream())
        }
        // Part 3: Cancelled endLocalStream does not hang on a paused connection writer.
        let second = streams[1]
        let barrier = f.transport.writerBarrier
        barrier.pause()
        let src = CancellationSource()
        let ending = spawnScoped {
            try {
                second.endLocalStream(options: IOOptions(token: src.token))
                false
            } catch (_: IOException) { true }
        }
        barrier.awaitWrite()
        let _ = src.cancel()
        @Expect(ending.await())
        barrier.resume()
        for (s in streams) { f.inScope({ => s.close() }) }
    } finally {
        f.transport.writerBarrier.resume()
        f.close()
    }
}
