/*
 * Regression tests for the h2c connection layer.
 *
 * Every fixture is a real public capability: a `DirectPipeReader`/`DirectWriter`
 * pair stands in for the transport directions, `DirectResource` for the
 * terminal, and `spawnScoped` supplies the managed tasks the connection runs
 * its reader and writer in. No socket, resolver or TLS provider participates.
 *
 * Cases cover what a consumer can observe: the client preface and initial
 * SETTINGS bytes, a two-stream exchange over one connection with independent
 * reset, a local/peer reset race across many streams on one shared writer, the
 * two-level send window (a shrunken peer window pauses rather than overruns),
 * GRACEFUL GOAWAY, and the requirement that a connection terminates its
 * terminal once.
 */
package oros.http

@When[test]
import std.collection.ArrayList
@When[test]
import std.sync.{AtomicBool, AtomicInt64, Monitor}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*
@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.{CancellationSource, ScopeTask, spawnScoped}
@When[test]
import oros.http.h2.{
    HpackEncoder,
    HpackDecoder,
    HpackException,
    HpackFieldEncoding,
    HpackHeaderField,
    Http2Limits,
    Http2ConnectionPhase,
    Http2ErrorCode,
    Http2Flags,
    Http2Frame,
    Http2FrameHeader,
    Http2FrameParser,
    Http2FrameType,
    Http2Setting,
    Http2SettingId,
    Http2StreamLimitException,
    Http2StreamId,
    decodeHttp2Ping,
    decodeHttp2Settings,
    decodeHttp2RstStream,
    decodeHttp2GoAway,
    Http2GoAway,
    encodeHttp2GoAway,
    decodeHttp2WindowUpdate,
    encodeHttp2Settings,
    encodeHttp2Ping,
    encodeHttp2RstStream,
    encodeHttp2WindowUpdate,
    http2ClientPreface,
    http2ErrorCodeToWire,
    http2FrameTypeCode,
    http2SettingsAck,
    serializeHttp2Frame
}
@When[test]
import oros.io.{DirectPipeReader, DirectPipeWriter, DirectResource, DirectReader, DirectWriter, IOFailureReason,
    IOErrorKind, IOException, IOOptions, pipeDirectOnClock, readExactDirect}
@When[test]
import oros.testing.ManualClock
@When[test]
import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}

@When[test]
@Test
class Http2ConnectionTest {
    @TestCase
    func headerClockReentryCanCloseASiblingWithoutConsumingEitherNewSlot(): Unit {
        let clock = HeaderPreparationClock()
        let fixture = ConnectionFixture(true, limits: Http2Limits(maxConcurrentStreams: 2u32), clock: clock)
        let connection = fixture.connection
        try {
            fixture.start()
            fixture.handshake()
            let first = fixture.inScope({ => connection.openRequest("GET", "http", "example.test", "/sibling") })
            let warm = fixture.inScope({ => fixture.transport.requireFrame(1u8) })
            let request = Http2OutgoingRequest("GET", encodeHttp2RequestFields("GET", "http", "example.test",
                "/expired", []), true, writeTimeout: Some(Duration.second))
            let failure = fixture.inScope({ =>
                clock.observe(connection, { =>
                    first.close()
                    clock.manual.advance(Duration.second)
                })
                @AssertThrows[IOException](connection.tryOpenPooledRequest(request, IOOptions()))
            })
            @Expect(failure.kind == IOErrorKind.TimedOut && failure.transferred == 0)
            let reset = fixture.inScope({ => fixture.transport.requireFrame(3u8) })
            @Expect(reset.header.streamId.value, first.id.value)
            let left = fixture.inScope({ => connection.openRequest("GET", "http", "example.test", "/successor-a") })
            let right = fixture.inScope({ => connection.openRequest("GET", "http", "example.test", "/successor-b") })
            let heads = fixture.inScope({ => [fixture.transport.requireFrame(1u8), fixture.transport.requireFrame(1u8)] })
            @Expect(heads[0].header.streamId.value, left.id.value)
            @Expect(heads[1].header.streamId.value, right.id.value)
            let decoder = HpackDecoder()
            @Expect(decoder.decode(warm.payload)[3].value, "/sibling")
            @Expect(decoder.decode(heads[0].payload)[3].value, "/successor-a")
            @Expect(decoder.decode(heads[1].payload)[3].value, "/successor-b")
        } finally { fixture.close() }
    }

    @TestCase
    func settingsReceivedDuringHeaderSamplingRestageTheTrainingTable(): Unit {
        let clock = HeaderPreparationClock()
        let fixture = ConnectionFixture(true, clock: clock, connectionLimits: Http2ConnectionLimits(maxPendingWrites: 1u32))
        let connection = fixture.connection
        try {
            fixture.start()
            fixture.handshake()
            let fields = [("x-owned", "first value")]
            let warm = fixture.inScope({ => connection.openRequest("GET", "http", "example.test", "/warm",
                regular: fields, endStreamOnHeaders: true) })
            let original = fixture.inScope({ => fixture.transport.requireFrame(1u8) })
            let decoder = HpackDecoder()
            @Expect(decoder.decode(original.payload)[4].value, "first value")
            let request = Http2OutgoingRequest("GET", encodeHttp2RequestFields("GET", "http", "example.test", "/next",
                fields), true, writeTimeout: Some(Duration.second))
            let arrived = fixture.inScope({ =>
                clock.observe(connection, { =>
                    fixture.push(serializeHttp2Frame(encodeHttp2Settings([
                        Http2Setting(Http2SettingId.HeaderTableSize, 0u32)])))
                    fixture.waitForPeerSettings()
                })
                connection.tryOpenPooledRequest(request, IOOptions()).getOrThrow()
            })
            let fresh = fixture.inScope({ => fixture.transport.requireFrame(1u8) })
            @Expect(fresh.payload[0], 0x20u8)
            decoder.updateAllowedTableCapacity(0u64)
            @Expect(fresh.header.streamId.value, arrived.id.value)
            @Expect(decoder.decode(fresh.payload)[4].value, "first value")
            fixture.respondScoped(warm.id, 204, [])
            fixture.respondScoped(arrived.id, 204, [])
            @Expect(warm.awaitResponse().status, 204)
            @Expect(arrived.awaitResponse().status, 204)
            warm.close()
            arrived.close()
        } finally { fixture.close() }
    }

    @TestCase
    func goAwayReceivedDuringHeaderSamplingPreventsAnyNewHead(): Unit {
        let clock = HeaderPreparationClock()
        let fixture = ConnectionFixture(true, clock: clock)
        let connection = fixture.connection
        try {
            fixture.start()
            fixture.handshake()
            let warm = fixture.inScope({ => connection.openRequest("GET", "http", "example.test", "/warm") })
            fixture.inScope({ => fixture.transport.requireFrame(1u8) })
            let stamp = Array<Byte>(8, repeat: b'f')
            let request = Http2OutgoingRequest("GET", encodeHttp2RequestFields("GET", "http", "example.test",
                "/excluded", []), true, writeTimeout: Some(Duration.second))
            let rejected = fixture.inScope({ =>
                clock.observe(connection, { =>
                    fixture.push(serializeHttp2Frame(encodeHttp2GoAway(Http2GoAway(warm.id, Http2ErrorCode.NoError, []))))
                    fixture.push(serializeHttp2Frame(encodeHttp2Ping(stamp)))
                    let ack = fixture.transport.requireFrame(6u8)
                    @Expect(ack.header.flags.isAck())
                })
                connection.tryOpenPooledRequest(request, IOOptions())
            })
            @Expect(rejected.isNone())
            fixture.respondScoped(warm.id, 204, [])
            @Expect(warm.awaitResponse().status, 204)
            warm.close()
        } finally { fixture.close() }
    }

    @TestCase
    func clientStartWritesPrefaceAndInitialSettingsBeforeAnyFrame(): Unit {
        let fixture = ConnectionFixture(true)
        try {
            fixture.start()
            let magic = http2ClientPreface()
            let wire = fixture.initial
            @Expect(isPreface(fixture.connection.phase))
            fixture.handshake()
            @Expect(wire.size > magic.size)
            for (index in 0..magic.size) { @Expect(wire[index], magic[index]) }
            let frames = Http2FrameParser().feed(wire[magic.size..wire.size])
            @Expect(frames.size, 1)
            @Expect(http2FrameTypeCode(frames[0].header.frameType), 4u8)
            @Expect(!frames[0].header.flags.isAck())
            @Expect(isOpenPhase(fixture.connection.phase))
        } finally {
            fixture.close()
        }
    }

    @TestCase
    func unpublishedHeadReleasesTheOnlyAdmissionWithoutResettingAnIdleWireId(): Unit {
        let fixture = ConnectionFixture(true, limits: Http2Limits(maxConcurrentStreams: 1u32, maxHeaderFields: 4u32))
        try {
            fixture.start()
            fixture.handshake()
            let stop = CancellationSource()
            stop.cancel()
            let stopped = @AssertThrows[IOException](fixture.connection.openRequest("GET", "http", "example.test", "/",
                options: IOOptions(token: stop.token)))
            @Expect(stopped.kind, IOErrorKind.Cancelled)
            let _ = @AssertThrows[HpackException](fixture.connection.openRequest("GET", "http", "example.test", "/rejected",
                regular: [("x-extra", "exceeds-count")]))
            @Expect(fixture.connection.acceptedStreams().isEmpty())
            let admitted = fixture.connection.openRequest("GET", "http", "example.test", "/accepted", endStreamOnHeaders: true)
            @Expect(admitted.id.value, 3u32)
            let next = fixture.inScope({ => fixture.transport.nextFrame() })
            @Expect(http2FrameTypeCode(next.header.frameType), 1u8)
            @Expect(next.header.streamId.value, 3u32)
            @Expect(validateHttp2RequestHead(HpackDecoder().decode(next.payload), next.header.streamId).path, "/accepted")
        } finally { fixture.close() }
    }

    /* D-026: the sampled instant may not be the committing one. The original
     * caller publishes its cancellation while the effective token's
     * notification is still held, after the private draft and batch exist and
     * before the writer commits. The sample consults only the effective
     * token, so the head survives to the commit, where the published caller
     * stop must reject it. Nothing of the rejected draft may reach the wire,
     * advance HPACK, or keep admission. */
    @TestCase
    func originalCallerPublicationAfterHeaderSamplingStillRejectsThePrivateBatch(): Unit {
        for (trained in [false, true]) { verifyCallerPublicationRejectsPreparedHead(trained) }
    }

    private func verifyCallerPublicationRejectsPreparedHead(trained: Bool): Unit {
        let clock = HeaderPreparationClock()
        let fixture = ConnectionFixture(true, limits: Http2Limits(maxConcurrentStreams: 2u32), clock: clock)
        let connection = fixture.connection
        let combined = CancellationSource()
        let original = CancellationSource()
        let notified = AtomicInt64(0)
        let observer = original.token.subscribe({ => let _ = notified.fetchAdd(1) })
        let ticket = original.preparePublication()
        try {
            fixture.start()
            fixture.handshake()
            // One decoder tracks the peer's real dynamic table across the warm
            // head, the rejected draft and the recovery head. Any leaked commit
            // of the rejected draft would desynchronize this stream of blocks.
            let decoder = HpackDecoder()
            let sibling = if (trained) {
                let warm = fixture.inScope({ => connection.openRequest("GET", "http", "example.test", "/warm") })
                let warmHead = fixture.inScope({ => fixture.transport.requireFrame(1u8) })
                @Expect(validateHttp2RequestHead(decoder.decode(warmHead.payload), warmHead.header.streamId).path,
                    "/warm")
                Some(warm)
            } else { None<Http2Stream> }
            let side = [("x-rejected", "must-not-appear")]
            let request = Http2OutgoingRequest("GET", encodeHttp2RequestFields("GET", "http", "example.test",
                "/rejected", side), true, writeTimeout: Some(Duration.second))
            let failure = fixture.inScope({ =>
                // The clock hook runs inside the unlock-free sample, after the
                // HPACK draft and the serialized batch exist. Publishing here
                // requests the original caller without delivering anything.
                clock.observe(connection, { => @Expect(ticket.publish()) })
                @AssertThrows[IOException](connection.tryOpenPooledRequest(request,
                    IOOptions(token: combined.token), caller: original.token))
            })
            @Expect(failure.kind == IOErrorKind.Cancelled && failure.transferred == 0)
            // The effective token never became requested, and no observer ran:
            // the rejection came from the commit-time published-stop read.
            @Expect(!combined.token.isCancellationRequested)
            @Expect(notified.load(), 0)
            @Expect(connection.streamRegistryCountForTest(), if (trained) { 1 } else { 0 })
            @Expect(connection.preparedHeaderSlotsForTest(), 0)

            // The rejected draft consumed no wire output: the next frame on the
            // connection is the next valid head, not a reset or window update.
            let expectedId = if (trained) { 5u32 } else { 3u32 }
            let next = fixture.inScope({ => connection.openRequest("GET", "http", "example.test", "/after",
                endStreamOnHeaders: true) })
            @Expect(next.id.value, expectedId)
            let head = fixture.inScope({ => fixture.transport.nextFrame() })
            @Expect(http2FrameTypeCode(head.header.frameType), 1u8)
            @Expect(head.header.streamId.value, expectedId)
            let decoded = decoder.decode(head.payload)
            @Expect(validateHttp2RequestHead(decoded, head.header.streamId).path, "/after")
            for (field in decoded) { @Expect(field.name != "x-rejected") }

            // The connection is still healthy for both the prior sibling and
            // the recovered head.
            if (let Some(warm) <- sibling) {
                fixture.respondScoped(warm.id, 204, [])
                @Expect(warm.awaitResponse().status, 204)
                warm.close()
            }
            fixture.respondScoped(next.id, 204, [])
            @Expect(next.awaitResponse().status, 204)
            next.close()
        } finally {
            observer.unsubscribe()
            // Releasing the held notifications is the test's own cleanup; it
            // must not be needed for the rejection above.
            try { ticket.deliver() } catch (_: Exception) {} catch (_: Error) {}
            fixture.close()
        }
    }

    @TestCase
    func serverRejectsAFrameThatIsNotAnInitialSettings(): Unit {
        let fixture = ConnectionFixture(false)
        try {
            fixture.start()
            // A server rejects a PING that arrives before the mandatory
            // SETTINGS; the preface and the bad frame share one write.
            let preface = http2ClientPreface()
            let ping = serializeHttp2Frame(Http2Frame(
                Http2FrameHeader(8u32, Http2FrameType.Ping, Http2Flags(), Http2StreamId(0u32)),
                Array<Byte>(8, repeat: 1u8)
            ))
            let combined = ArrayList<Byte>()
            for (byte in preface) { combined.add(byte) }
            for (byte in ping) { combined.add(byte) }
            fixture.push(combined.toArray())
            fixture.waitForTermination()
            @Expect(isClosedPhase(fixture.connection.phase))
        } finally {
            fixture.close()
        }
    }

    @TestCase
    func serverRejectsInvalidClientMagicBeforeOpeningAnyStream(): Unit {
        let fixture = ConnectionFixture(false)
        try {
            fixture.start()
            fixture.push(serializeHttp2Frame(Http2Frame(
                Http2FrameHeader(8u32, Http2FrameType.Ping, Http2Flags(), Http2StreamId(0u32)),
                Array<Byte>(8, repeat: 1u8)
            )))
            fixture.waitForTermination()
            @Expect(isClosedPhase(fixture.connection.phase))
            @Expect(fixture.connection.acceptedStreams().isEmpty())
        } finally {
            fixture.close()
        }
    }

    @TestCase
    func cancelledServerWaitCannotStealAReadyRequestOrPublishASecondResponse(): Unit {
        let fixture = ConnectionFixture(false)
        let client = ConnectionFixture(true)
        try {
            fixture.start()
            fixture.handshake()
            client.start()
            client.handshake()
            let notOwned = client.connection.openRequest("GET", "http", "example.test", "/other")
            let _ = @AssertThrows[IllegalStateException](client.connection.acceptRequest())
            let _ = @AssertThrows[IllegalArgumentException](fixture.connection.sendResponseHead(notOwned, 200))
            let _ = @AssertThrows[IllegalArgumentException](fixture.connection.resetStream(notOwned))
            let fields = HpackEncoder().encode(encodeHttp2RequestFields("GET", "http", "example.test", "/one", []))
            fixture.push(serializeHttp2Frame(Http2Frame(Http2FrameHeader(UInt32(fields.size), Http2FrameType.Headers,
                Http2Flags(raw: 5u8), Http2StreamId(1u32)), fields)))
            let cancelled = CancellationSource()
            cancelled.cancel()
            let stopped = @AssertThrows[IOException](fixture.connection.acceptRequest(options: IOOptions(token: cancelled.token)))
            @Expect(stopped.kind, IOErrorKind.Cancelled)
            let stream = fixture.connection.acceptRequest()
            @Expect(stream.awaitRequest().path, "/one")
            let _ = @AssertThrows[IllegalArgumentException](fixture.connection.sendInformational(stream, 101))
            let _ = @AssertThrows[IllegalArgumentException](fixture.connection.sendResponseHead(stream, 103, endStreamOnHeaders: true))
            fixture.connection.sendResponseHead(stream, 204, endStreamOnHeaders: true)
            let duplicate = @AssertThrows[IOException](fixture.connection.sendResponseHead(stream, 200))
            @Expect(duplicate.kind, IOErrorKind.Closed)
            let wait = spawnScoped { @AssertThrows[IOException](fixture.connection.acceptRequest()) }
            fixture.connection.shutdown()
            @Expect(wait.await().kind, IOErrorKind.Closed)
        } finally { fixture.close(); client.close() }
    }

    @TestCase
    func serverResetBeforeResponseRefusesHeadersAndReturnsUnclaimedAdmission(): Unit {
        let fixture = ConnectionFixture(false)
        try {
            fixture.start()
            fixture.handshake()
            let fields = HpackEncoder().encode(encodeHttp2RequestFields("GET", "http", "example.test", "/reset", []))
            for (id in [1u32, 3u32]) {
                fixture.push(serializeHttp2Frame(Http2Frame(Http2FrameHeader(UInt32(fields.size), Http2FrameType.Headers,
                    Http2Flags(raw: 5u8), Http2StreamId(id)), fields)))
            }
            // The PING ACK fences both admissions; no polling or timing guess.
            fixture.push(serializeHttp2Frame(Http2Frame(Http2FrameHeader(8u32, Http2FrameType.Ping, Http2Flags(),
                Http2StreamId(0u32)), Array<Byte>(8, repeat: 7u8))))
            fixture.inScope({ => let _ = fixture.transport.requireFrame(6u8) })
            let views = fixture.connection.acceptedStreams()
            @Assert(views.size == 2)
            let _ = @AssertThrows[IllegalStateException](fixture.connection.sendResponseHead(views[0], 200))
            fixture.connection.resetStream(views[0])
            let late = @AssertThrows[IOException](fixture.connection.sendResponseHead(views[0], 200))
            @Expect(late.kind, IOErrorKind.Closed)
            let next = fixture.connection.acceptRequest()
            @Expect(refEq(next, views[1]))
            next.writer.close() // RST cannot be submitted on a closed control lane.
            let _ = @AssertThrows[IllegalStateException](fixture.connection.resetStream(next))
            @Expect(next.endpoint.isSome() && fixture.connection.acceptedStreams().isEmpty())
            let stopped = @AssertThrows[IOException](fixture.connection.acceptRequest())
            @Expect(stopped.kind, IOErrorKind.Closed)
        } finally { fixture.close() }
    }

    @TestCase
    func lateHeadersKeepTheDynamicIndexButIdleDataTerminatesTheConnection(): Unit {
        let f = ConnectionFixture(true)
        try {
            f.start(); f.handshake()
            let ended = f.connection.openRequest("GET", "http", "example.test", "/abandon", endStreamOnHeaders: true)
            ended.close()
            let next = f.connection.openRequest("GET", "http", "example.test", "/live", endStreamOnHeaders: true)
            // Incrementally index x: y on the already reset stream; the live
            // response references dynamic index 62 rather than restating it.
            let late: Array<Byte> = [0x40, 1, 0x78, 1, 0x79]
            f.push(serializeHttp2Frame(Http2Frame(Http2FrameHeader(5u32, Http2FrameType.Headers,
                Http2Flags(raw: 5u8), ended.id), late)))
            f.push(serializeHttp2Frame(Http2Frame(Http2FrameHeader(2u32, Http2FrameType.Headers,
                Http2Flags(raw: 4u8), next.id), [0x88, 0xbe])))
            @Expect(next.awaitResponse().fields.first("x"), Some("y"))
            f.push(serializeHttp2Frame(Http2Frame(Http2FrameHeader(1u32, Http2FrameType.Data,
                Http2Flags(), Http2StreamId(5u32)), [0xaau8])))
            let failed = @AssertThrows[IOException](next.reader().read(Array<Byte>(1, repeat: 0u8), options: IOOptions()))
            @Expect(failed.kind, IOErrorKind.Closed)
            @Expect(match (next.endpoint) {
                case Some(Http2StreamEnding.ConnectionClosed(Http2ErrorCode.ProtocolError)) => true
                case _ => false
            })
        } finally { f.close() }
    }

    @TestCase
    func paddedDataDeliversOnlyApplicationBytesAndPeerEndLeavesLocalWritesOpen(): Unit {
        let fixture = ConnectionFixture(true)
        try {
            fixture.start()
            fixture.handshake()
            let stream = fixture.inScope({ => fixture.connection.openRequest("POST", "http", "example.test", "/duplex") })
            let fields = HpackEncoder().encode(encodeHttp2ResponseFields(200, []))
            fixture.push(serializeHttp2Frame(Http2Frame(Http2FrameHeader(UInt32(fields.size), Http2FrameType.Headers,
                Http2Flags(raw: 4u8), stream.id), fields)))
            fixture.push(serializeHttp2Frame(Http2Frame(Http2FrameHeader(5u32, Http2FrameType.Data,
                Http2Flags(raw: 9u8), stream.id), [2u8, 0u8, 0xffu8, 0x77u8, 0x77u8])))
            let buf = Array<Byte>(4, repeat: 0xacu8)
            let count = stream.reader().read(buf, options: IOOptions())
            @Expect(count, 2)
            @Expect(buf, [0u8, 0xffu8, 0xacu8, 0xacu8])
            @Expect(stream.reader().read(buf, options: IOOptions()), 0)
            @Expect(fixture.write(stream, "still-open"), 10)
        } finally {
            fixture.close()
        }
    }

    private func expectStreamPrefix(stream: Http2Stream, expected: String): Unit {
        let data = Array<Byte>(expected.size, repeat: 0)
        spawnScoped { readExactDirect(stream.reader(), data) }.await()
        @Expect(String.fromUtf8(data), expected)
    }

    // Adapted from Wirestack src/internal/http2/client_connection_test.cj
    // (d496a242, Apache-2.0). The peer sees the stream IDs before replying.
    @TestCase
    func tenConcurrentRequestsShareOneConnectionAndMapOutOfOrderResponses(): Unit {
        let fixture = ConnectionFixture(true, limits: Http2Limits(maxConcurrentStreams: 10u32))
        try {
            fixture.start()
            fixture.handshake()
            fixture.push(serializeHttp2Frame(encodeHttp2Settings([
                Http2Setting(Http2SettingId.MaxConcurrentStreams, 10u32)])))
            fixture.waitForPeerSettings()
            let calls = Array<ScopeTask<Http2Stream>>(10, { index =>
                spawnScoped { fixture.connection.openRequest("GET", "https", "example.test", "/${index}",
                    endStreamOnHeaders: true) }
            })
            let decoder = HpackDecoder()
            let paths = Array<String>(10, { index =>
                let frame = fixture.inScope({ => fixture.transport.nextFrame() })
                @Assert(http2FrameTypeCode(frame.header.frameType), 1u8)
                @Assert(frame.header.streamId.value, UInt32(2 * index + 1))
                validateHttp2RequestHead(decoder.decode(frame.payload), frame.header.streamId).path
            })
            for (reverse in 0..10) {
                let index = 9 - reverse
                let id = Http2StreamId(UInt32(2 * index + 1))
                fixture.respondScoped(id, 200, [], endStream: false)
                pushH2Data(fixture, id, paths[index], end: true)
            }
            for (index in 0..10) {
                let stream = calls[index].await()
                @Assert(stream.awaitResponse().status, 200)
                expectStreamPrefix(stream, "/${index}")
                @Expect(stream.reader().read([0u8], options: IOOptions()), 0)
                stream.close()
            }
            @Expect(fixture.connection.acceptedStreams().isEmpty())
            @Expect(fixture.connection.poolStreamSlots(), Some(10))
        } finally { fixture.close() }
    }

    @TestCase
    func declaredLengthDoesNotReleaseStreamBeforeWireEndStream(): Unit {
        let fixture = ConnectionFixture(true)
        try {
            fixture.start()
            fixture.handshake()
            let stream = fixture.inScope({ => fixture.connection.openRequest("GET", "https", "example.test",
                "/delayed", endStreamOnHeaders: true) })
            fixture.respondScoped(stream.id, 200, [("content-length", "3")], endStream: false)
            pushH2Data(fixture, stream.id, "abc", end: false)
            expectStreamPrefix(stream, "abc")
            @Expect(!stream.isPeerEnded)
            @Expect(fixture.connection.acceptedStreams().size, 1)
            pushH2Data(fixture, stream.id, "", end: true)
            @Expect(stream.reader().read([0u8], options: IOOptions()), 0)
            @Expect(stream.isPeerEnded)
            stream.close()
            @Expect(fixture.connection.acceptedStreams().isEmpty())
        } finally { fixture.close() }
    }

    @TestCase
    func transportEofOnlyPreservesBodiesWithAnActualEndStream(): Unit {
        let fixture = ConnectionFixture(true)
        try {
            fixture.start()
            fixture.handshake()
            let streams = Array<Http2Stream>(2, { i => fixture.inScope({ =>
                fixture.connection.openRequest("GET", "http", "example.test", "/${i}", endStreamOnHeaders: true)
            }) })
            for (i in 0..2) {
                fixture.respondScoped(streams[i].id, 200, [("content-length", "3")], endStream: false)
                pushH2Data(fixture, streams[i].id, "abc", end: i == 0)
                @Expect(streams[i].awaitResponse().status, 200)
            }
            expectStreamPrefix(streams[1], "abc")
            fixture.inScope({ => fixture.transport.finishPeerInput() })
            // This read joins the reader's terminal notification, not just its phase transition.
            let truncated = @AssertThrows[IOException](streams[1].reader().read([0u8], options: IOOptions()))
            @Expect(truncated.transferred, 0)
            @Expect(match (streams[1].endpoint) {
                case Some(Http2StreamEnding.ConnectionClosed(_)) => true
                case _ => false
            })
            expectStreamPrefix(streams[0], "abc")
            @Expect(streams[0].reader().read([0u8], options: IOOptions()), 0)
            for (stream in streams) { stream.close() }
        } finally { fixture.close() }
    }

    @TestCase
    func malformedPriorityAndBadWindowUpdatesResetOnlyTheirStreams(): Unit {
        let fixture = ConnectionFixture(true)
        try {
            fixture.start()
            fixture.handshake()
            let connection = fixture.connection
            let sibling = connection.openRequest("GET", "http", "example.test", "/", endStreamOnHeaders: true)
            let _ = fixture.nextFrame(1u8)
            for ((kind, value, code) in [(2u8, 1u8, 6u32), (8u8, 0u8, 1u32), (8u8, 127u8, 3u32)]) {
                let bad = connection.openRequest("GET", "http", "example.test", "/bad", endStreamOnHeaders: true)
                let _ = fixture.nextFrame(1u8)
                // Split a four-byte payload across reads; the following frame must stay aligned.
                fixture.push([0u8, 0, 4, kind, 0, 0, 0, 0, UInt8(bad.id.value), value])
                let suffix = if (value == 127u8) { 255u8 } else { 0u8 }
                fixture.push([suffix, suffix, suffix])
                let reset = fixture.inScope({ => fixture.transport.nextFrame() })
                @Assert(reset.header.streamId.value, bad.id.value)
                @Expect(http2ErrorCodeToWire(decodeHttp2RstStream(reset)), code)
                let _ = @AssertThrows[IOException](bad.awaitResponse())
            }
            fixture.respondScoped(sibling.id, 204, [])
            @Expect(sibling.awaitResponse().status, 204)
            sibling.close()
            fixture.push(serializeHttp2Frame(encodeHttp2WindowUpdate(Http2StreamId(0u32), 0x7fffffffu32)))
            let terminal = decodeHttp2GoAway(fixture.inScope({ => fixture.transport.nextFrame() }))
            @Expect(http2ErrorCodeToWire(terminal.errorCode), 3u32)
        } finally { fixture.close() }
    }

    @TestCase
    func priorityLengthOnIdleStreamDoesNotAdvancePeerBoundaryButStreamZeroIsFatal(): Unit {
        let fixture = ConnectionFixture(false)
        try {
            fixture.start()
            fixture.handshake()
            fixture.push([0u8, 0, 0, 2, 0, 0, 0, 0, 9])
            let reset = fixture.inScope({ => fixture.transport.nextFrame() })
            @Assert(reset.header.streamId.value, 9u32)
            @Expect(http2ErrorCodeToWire(decodeHttp2RstStream(reset)), 6u32)
            let fields = encodeHttp2RequestFields("GET", "http", "example.test", "/", [])
            fixture.push(testH2Frame(Http2FrameType.Headers, Http2StreamId(1u32), 5u8, HpackEncoder().encode(fields)))
            @Expect(fixture.connection.acceptRequest().id.value, 1u32)
            fixture.push([0u8, 0, 0, 2, 0, 0, 0, 0, 0])
            let terminal = decodeHttp2GoAway(fixture.inScope({ => fixture.transport.nextFrame() }))
            @Expect(http2ErrorCodeToWire(terminal.errorCode), 1u32)
        } finally { fixture.close() }
    }

    @TestCase
    func drainingWriterStillAnswersPeerPingAndSettings(): Unit {
        let fixture = ConnectionFixture(true, connectionLimits: Http2ConnectionLimits(maxPendingWrites: 1u32))
        try {
            fixture.start()
            fixture.handshake()
            fixture.pauseWriter()
            let stream = fixture.connection.openRequest("POST", "http", "example.test", "/")
            fixture.awaitWriter()
            // The active write has left the queue; fill its only ordinary slot.
            let _ = fixture.connection.openRequest("GET", "http", "example.test", "/queued")
            let expired = IOOptions(deadline: Some(fixture.connection.clock.now()))
            let stopped = @AssertThrows[IOException](fixture.inScope({ => fixture.connection.finish(options: expired) }))
            @Expect(stopped.kind.statusCode, IOErrorKind.TimedOut.statusCode)
            let token = Array<Byte>(8, repeat: 42u8)
            fixture.push(serializeHttp2Frame(encodeHttp2Ping(token)))
            fixture.push(serializeHttp2Frame(encodeHttp2Settings([])))
            stream.writer.awaitQueuedForTest(minimum: 3)
            fixture.resumeWriter()
            let ack = decodeHttp2Ping(fixture.nextFrame(6u8))
            @Expect(ack.ack && ack.opaqueData == token)
            fixture.waitForPeerSettings()
            fixture.inScope({ => fixture.connection.finish() })
            @Expect(fixture.transport.terminal.closeCalls, 1)
            @Expect(fixture.transport.terminal.abortCalls.load(), 0)
        } finally { fixture.resumeWriter(); fixture.close() }
    }

    @TestCase
    func twoStreamsShareOneConnectionAndOneResetDoesNotDisturbItsSibling(): Unit {
        let fixture = ConnectionFixture(true)
        try {
            fixture.start()
            fixture.handshake()
            let first = fixture.inScope({ =>
                fixture.connection.openRequest("GET", "http", "example.test", "/one")
            })
            let second = fixture.inScope({ =>
                fixture.connection.openRequest("GET", "http", "example.test", "/two")
            })
            @Expect(first.id.value, 1u32)
            @Expect(second.id.value, 3u32)

            // The peer answers both streams on one connection, in reverse order.
            fixture.respondScoped(second.id, 200, [("x-order", "second")])
            fixture.respondScoped(first.id, 200, [("x-order", "first")])
            @Expect(first.awaitResponse().status, 200)
            @Expect(second.awaitResponse().status, 200)

            // Reset one stream: the sibling keeps its retained head and ends
            // normally, and the connection stays open.
            fixture.connection.resetStream(first, code: Http2ErrorCode.Cancel)
            @Expect(second.awaitResponse().status, 200)
            @Expect(!isClosedPhase(fixture.connection.phase))
        } finally {
            fixture.close()
        }
    }

    @TestCase
    func dataFramesCarryPayloadAndConsumeTheStreamWindow(): Unit {
        let fixture = ConnectionFixture(true)
        try {
            fixture.start()
            fixture.handshake()
            let stream = fixture.inScope({ =>
                fixture.connection.openRequest("POST", "http", "example.test", "/upload")
            })
            let written = fixture.write(stream, "hello")
            @Expect(written, 5)
            // A second write is bounded by the remaining credit, never by a
            // TCP-level quota.
            @Expect(fixture.write(stream, "again"), 5)
            let data = fixture.inScope({ => fixture.transport.dataFramesFor(stream.id, 2) })
            @Expect(data.size, 2)
            @Expect(data[0], "hello")
            @Expect(data[1], "again")
        } finally {
            fixture.close()
        }
    }

    @TestCase
    func shrunkenPeerWindowPausesWritesInsteadOfOverrunning(): Unit {
        let fixture = ConnectionFixture(true)
        try {
            fixture.start()
            fixture.handshake()
            let stream = fixture.inScope({ =>
                fixture.connection.openRequest("POST", "http", "example.test", "/paced")
            })
            // Announce a 2-byte initial stream window.
            fixture.push(serializeHttp2Frame(encodeHttp2Settings([
                Http2Setting(Http2SettingId.InitialWindowSize, 2u32)
            ])))
            fixture.waitForPeerSettings()
            // Only two bytes fit; the writer must not emit more than that.
            let written = fixture.write(stream, "abcd")
            @Expect(written, 2)
            let frames = fixture.inScope({ => fixture.transport.dataFramesFor(stream.id, 1) })
            @Expect(frames.size, 1)
            @Expect(frames[0], "ab")
        } finally {
            fixture.close()
        }
    }

    @TestCase
    func completeRejectedUploadKeepsItsBodyWhenPeerStopsOnlyTheWriteDirection(): Unit {
        let waiting = H2PublicationGate()
        let clock = H2PublicationClock({ => () }, onSchedule: waiting.enter)
        let fixture = ConnectionFixture(true, clock: clock)
        try {
            fixture.start(); fixture.handshake()
            fixture.push(serializeHttp2Frame(encodeHttp2Settings([
                Http2Setting(Http2SettingId.InitialWindowSize, 0u32)
            ])))
            fixture.waitForPeerSettings()
            let upload = fixture.connection.openRequest("POST", "http", "example.test", "/upload")
            let sibling = fixture.connection.openRequest("GET", "http", "example.test", "/sibling", endStreamOnHeaders: true)
            let writing = spawnScoped { =>
                upload.output().write(ByteView("not sent"), options: IOOptions(deadline: Some(clock.now() + 8 * Duration.second)))
            }
            waiting.awaitEntry()
            waiting.release()
            fixture.respondScoped(upload.id, 413, [("content-length", "3")], endStream: false)
            fixture.push(testH2Frame(Http2FrameType.Data, upload.id, 0u8, [97u8, 98u8, 99u8]))
            fixture.push(testH2Frame(Http2FrameType.Headers, upload.id, 5u8,
                HpackEncoder().encode([HpackFieldEncoding(HpackHeaderField("x-result", "complete"))])))
            fixture.push(serializeHttp2Frame(encodeHttp2RstStream(upload.id, Http2ErrorCode.NoError)))
            let stopped = @AssertThrows[IOException](writing.await())
            @Expect(stopped.kind == IOErrorKind.Closed)
            @Expect(stopped.transferred, 0)
            @Expect(upload.awaitResponse().status, 413)
            @Expect(upload.trailers.getOrThrow().first("x-result"), Some("complete"))
            let body = Array<Byte>(4, repeat: 0xffu8)
            @Expect(fixture.inScope({ => upload.reader().read(body, options: IOOptions()) }), 3)
            @Expect(body, [97u8, 98u8, 99u8, 0xffu8])
            @Expect(fixture.inScope({ => upload.reader().read(body, options: IOOptions()) }), 0)
            upload.close()
            fixture.respondScoped(sibling.id, 204, [])
            @Expect(sibling.awaitResponse().status, 204)
            sibling.close()
        } finally { waiting.release(); fixture.close() }
    }

    @TestCase
    func peerEndRetiresQueuedUploadAsClosedNotCallerCancellation(): Unit {
        let fixture = ConnectionFixture(true)
        try {
            fixture.start(); fixture.handshake()
            let upload = fixture.connection.openRequest("POST", "http", "example.test", "/upload")
            @Expect(fixture.inScope({ => fixture.transport.requireFrame(1u8) }).header.streamId.value, upload.id.value)
            fixture.transport.writerBarrier.pause()
            let sibling = fixture.connection.openRequest("GET", "http", "example.test", "/sibling", endStreamOnHeaders: true)
            fixture.transport.writerBarrier.awaitWrite()
            let queued = spawnScoped { => upload.output().write(ByteView("never on wire"), options: IOOptions()) }
            upload.writer.awaitQueuedForTest()
            fixture.respondScoped(upload.id, 413, [], endStream: true)
            fixture.push(serializeHttp2Frame(encodeHttp2RstStream(upload.id, Http2ErrorCode.NoError)))
            let failure = @AssertThrows[IOException](queued.await())
            @Expect(failure.kind == IOErrorKind.Closed)
            @Expect(failure.transferred, 0)
            @Expect(upload.awaitResponse().status, 413)
            fixture.transport.writerBarrier.resume()
            @Expect(fixture.inScope({ => fixture.transport.requireFrame(1u8) }).header.streamId.value, sibling.id.value)
            fixture.respondScoped(sibling.id, 204, [])
            @Expect(sibling.awaitResponse().status, 204)
            upload.close()
            sibling.close()
        } finally { fixture.transport.writerBarrier.resume(); fixture.close() }
    }

    @TestCase
    func peerEndBeforeDequeuedDataBeginsKeepsItsResponseAndDoesNotSendTheData(): Unit {
        let fixture = ConnectionFixture(true)
        let permit = H2PublicationGate()
        try {
            fixture.start(); fixture.handshake()
            let upload = fixture.connection.openRequest("POST", "http", "example.test", "/upload")
            let sibling = fixture.connection.openRequest("GET", "http", "example.test", "/neighbor", endStreamOnHeaders: true)
            let _ = fixture.inScope({ => fixture.transport.requireFrame(1u8) })
            let _ = fixture.inScope({ => fixture.transport.requireFrame(1u8) })
            upload.writer.beforeDataPermitForTest = Some(permit.enter)
            let writing = spawnScoped { => upload.output().write(ByteView("must be unsent"), options: IOOptions()) }
            permit.awaitEntry()
            fixture.respondScoped(upload.id, 413, [], endStream: true)
            fixture.push(serializeHttp2Frame(encodeHttp2RstStream(upload.id, Http2ErrorCode.NoError)))
            fixture.respondScoped(sibling.id, 204, [])
            @Expect(sibling.awaitResponse().status, 204)
            @Expect(upload.isLocallyEnded)
            permit.release()
            let stopped = @AssertThrows[IOException](writing.await())
            @Expect(stopped.kind == IOErrorKind.Closed && stopped.transferred == 0)
            @Expect(upload.awaitResponse().status, 413)
            fixture.connection.shutdown()
            let frame = fixture.inScope({ => fixture.transport.nextFrame() })
            @Expect(frame.header.streamId.isConnection())
            @Expect(http2FrameTypeCode(frame.header.frameType), 7u8)
            upload.close()
            sibling.close()
        } finally { permit.release(); fixture.close() }
    }

    @TestCase
    func adaptiveEarlyResponseStopsTheBorrowedProducerAndRetainsTrailersAndSibling(): Unit {
        let fixture = ConnectionFixture(true)
        try {
            fixture.start(); fixture.handshake()
            let source = ThrowingHttp2Body(fixture.connection.clock)
            let descriptor = Http1MessageBody(Some(20), { => source })
            let request = Http1ClientRequest(HttpMethod("POST"), body: Some(descriptor))
            let outgoing = adaptiveH2Request(HttpOrigin.parse("https://example.test/upload"), request)
            let upload = fixture.connection.tryOpenPooledRequest(outgoing, IOOptions()).getOrThrow()
            let ready = spawnScoped { => finishAdaptiveH2Exchange(upload, Some(descriptor), IOOptions(), { => () }) }
            @Expect(fixture.inScope({ => fixture.transport.dataFramesFor(upload.id, 1) }), ["abc"])
            source.awaitRead()
            let sibling = fixture.connection.openRequest("GET", "https", "example.test", "/ok", endStreamOnHeaders: true)
            fixture.respondScoped(upload.id, 413, [("content-length", "3")], endStream: false)
            fixture.push(testH2Frame(Http2FrameType.Data, upload.id, 0u8, [110u8, 111u8, 33u8]))
            fixture.push(testH2Frame(Http2FrameType.Headers, upload.id, 5u8,
                HpackEncoder().encode([HpackFieldEncoding(HpackHeaderField("x-outcome", "intact"))])))
            fixture.push(serializeHttp2Frame(encodeHttp2RstStream(upload.id, Http2ErrorCode.NoError)))
            fixture.respondScoped(sibling.id, 204, [])
            let result = match (ready.await()) {
                case HttpAdaptiveResponse.Http2(view) => view
                case _ => throw IllegalStateException("unexpected adaptive response protocol")
            }
            @Expect(source.stopped())
            @Expect(result.awaitResponse().status, 413)
            let target = Array<Byte>(4, repeat: 0xffu8)
            @Expect(fixture.inScope({ => result.reader().read(target, options: IOOptions()) }), 3)
            @Expect(target, [110u8, 111u8, 33u8, 0xffu8])
            @Expect(result.trailers.getOrThrow().first("x-outcome"), Some("intact"))
            @Expect(sibling.awaitResponse().status, 204)
            result.close()
            sibling.close()
        } finally { fixture.close() }
    }

    @TestCase
    func adaptiveHeaderFailureDoesNotSpendTheBodyOrReportFramingAsPayload(): Unit {
        let fixture = ConnectionFixture(true)
        let native = IOException(IOErrorKind.BrokenPipe, 3, nativeStatus: 32)
        let opened = AtomicInt64(0)
        fixture.transport.writerBarrier.intercept({ output, bytes, options =>
            if (bytes.size >= 9 && bytes[3] == 1u8) { throw native }
            output.write(bytes, options: options)
        })
        try {
            fixture.start(); fixture.handshake()
            let descriptor = Http1MessageBody(Some(3), { =>
                opened.fetchAdd(1)
                ThrowingHttp2Body(fixture.connection.clock)
            })
            let request = Http1ClientRequest(HttpMethod("POST"), body: Some(descriptor))
            let outgoing = adaptiveH2Request(HttpOrigin.parse("https://example.test/"), request)
            let upload = fixture.connection.tryOpenPooledRequest(outgoing, IOOptions()).getOrThrow()
            let failure = @AssertThrows[IOException](fixture.inScope({ =>
                finishAdaptiveH2Exchange(upload, Some(descriptor), IOOptions(), { => () })
            }))
            @Expect(failure.kind == IOErrorKind.BrokenPipe)
            @Expect(failure.transferred, 0)
            @Expect(failure.nativeStatus, 32)
            let wireFailure = (failure.causes[0] as IOException).getOrThrow()
            @Expect(wireFailure.transferred, 3)
            @Expect(refEq(wireFailure.causes[0], native))
            @Expect(opened.load(), 0)
        } finally { fixture.close() }
    }

    @TestCase
    func earlyResetWithoutACompleteResponseStillFailsTheBody(): Unit {
        for (complete in [false, true]) {
            let fixture = ConnectionFixture(true)
            try {
                fixture.start(); fixture.handshake()
                let upload = fixture.connection.openRequest("POST", "http", "example.test", "/upload")
                let sibling = fixture.connection.openRequest("GET", "http", "example.test", "/ok", endStreamOnHeaders: true)
                fixture.respondScoped(upload.id, 413, [], endStream: complete)
                let kind = if (complete) { Http2ErrorCode.Cancel } else { Http2ErrorCode.NoError }
                fixture.push(serializeHttp2Frame(encodeHttp2RstStream(upload.id, kind)))
                fixture.respondScoped(sibling.id, 204, [])
                @Expect(sibling.awaitResponse().status, 204)
                let failure = @AssertThrows[IOException](fixture.inScope({ =>
                    upload.reader().read(Array<Byte>(1, repeat: 0u8), options: IOOptions())
                }))
                @Expect(failure.kind == IOErrorKind.BrokenPipe)
                @Expect(failure.transferred, 0)
            } finally { fixture.close() }
        }
    }

    @TestCase
    func throwingBodyStopCallbackDoesNotMaskTheWireResetOrSkipItsRetirement(): Unit {
        let fixture = ConnectionFixture(false)
        try {
            fixture.start(); fixture.handshake()
            let body = ThrowingHttp2Body(fixture.connection.clock)
            let stream = makePushParent(fixture, HpackEncoder(), 1u32)
            let sending = spawnScoped { => sendHttp2StreamingResponse(fixture.connection, stream, 200, body) }
            @Expect(fixture.inScope({ => fixture.transport.dataFramesFor(stream.id, 1) }), ["abc"])
            body.awaitRead()
            fixture.push(serializeHttp2Frame(encodeHttp2RstStream(stream.id, Http2ErrorCode.Cancel)))
            let failure = @AssertThrows[IOException](sending.await())
            @Expect(body.stopped())
            @Expect(failure.kind == IOErrorKind.BrokenPipe)
            @Expect(failure.transferred, 3)
            @Expect(stream.isClosed())
        } finally { fixture.close() }
    }

    @TestCase
    func gracefulShutdownSendsGoAwayAndClosesTheTerminalOnce(): Unit {
        let fixture = ConnectionFixture(true)
        try {
            fixture.start()
            fixture.handshake()
            let stream = fixture.inScope({ =>
                fixture.connection.openRequest("GET", "http", "example.test", "/last")
            })
            fixture.respondScoped(stream.id, 204, [])
            @Expect(stream.awaitResponse().status, 204)
            fixture.inScope({ => fixture.connection.shutdown() })
            fixture.inScope({ => fixture.connection.finish() })
            let goAway = fixture.inScope({ => fixture.transport.requireFrame(7u8) })
            @Expect(goAway.header.streamId.isConnection())
            @Expect(fixture.transport.terminal.closeCalls, 1)
            @Expect(fixture.transport.terminal.abortCalls.load(), 0)
        } finally {
            fixture.close()
        }
    }

    @TestCase
    func awaitReadyPreservesReadFailureBeforePeerSettingsWithoutChangingEof(): Unit {
        let fault = IOException(IOErrorKind.Faulted, 0, nativeStatus: 104)
        for (original in [Some(fault), None<IOException>]) {
            let fixture = ConnectionFixture(true, eofFailure: original)
            try {
                fixture.start()
                fixture.inScope({ => fixture.transport.finishPeerInput() })
                let options = IOOptions().withTimeout(5 * Duration.second, fixture.connection.clock)
                let observed = @AssertThrows[IOException](fixture.connection.awaitReady(options: options))
                if (let Some(expected) <- original) { @Expect(refEq(expected, observed)) }
                else { @Expect(observed.kind == IOErrorKind.Closed && observed.transferred == 0) }

                let source = CancellationSource()
                source.cancel()
                let cancelled = @AssertThrows[IOException](fixture.connection.awaitReady(
                    options: IOOptions(token: source.token)))
                @Expect(cancelled.kind == IOErrorKind.Cancelled && cancelled.transferred == 0)
            } finally { fixture.close() }
        }
    }

    @TestCase
    func gracefulTransportReadHandoffUsesNoErrorButIoFaultStillTerminatesTheStream(): Unit {
        for ((readFailure, code) in [
            (IOException(IOErrorKind.Closed, 0, IOFailureReason.LocalReadRetired), Http2ErrorCode.NoError),
            (IOException(IOErrorKind.Closed, 0), Http2ErrorCode.InternalError),
            (IOException(IOErrorKind.Faulted, 0), Http2ErrorCode.InternalError)]) {
            let fixture = ConnectionFixture(true, eofFailure: Some(readFailure))
            try {
                fixture.start()
                fixture.handshake()
                let stream = fixture.inScope({ =>
                    fixture.connection.openRequest("GET", "http", "example.test", "/held")
                })
                fixture.inScope({ => fixture.connection.shutdown(); fixture.connection.finish() })
                match (stream.endpoint.getOrThrow()) {
                    case Http2StreamEnding.ConnectionClosed(actual) =>
                        @Expect(http2ErrorCodeToWire(actual), http2ErrorCodeToWire(code))
                    case _ => throw IllegalStateException("expected a connection terminal result")
                }
                @Expect(fixture.transport.terminal.closeCalls, 1)
                @Expect(fixture.transport.terminal.abortCalls.load(), 0)
            } finally { fixture.close() }
        }
    }


    @TestCase
    func localGoAwayPreservesTheQueuedServerStreamAndAccountsForExcludedPaddedData(): Unit {
        let fixture = ConnectionFixture(false)
        try {
            fixture.start()
            fixture.handshake()
            let encoder = HpackEncoder()
            let one = Http2StreamId(1u32)
            let three = Http2StreamId(3u32)
            let ignored = Http2StreamId(5u32)
            let zero = Http2StreamId(0u32)
            let activeHead = encoder.encode(encodeHttp2RequestFields("POST", "http", "example.test", "/active", []))
            fixture.push(serializeHttp2Frame(Http2Frame(Http2FrameHeader(UInt32(activeHead.size), Http2FrameType.Headers,
                Http2Flags(raw: 4u8), one), activeHead)))
            let queuedEnd = encoder.encode(encodeHttp2RequestFields("GET", "http", "example.test", "/already-ended", []))
            fixture.push(serializeHttp2Frame(Http2Frame(Http2FrameHeader(UInt32(queuedEnd.size), Http2FrameType.Headers,
                Http2Flags(raw: 5u8), three), queuedEnd)))
            // PING ACK is ordered after dispatch of the already queued request.
            let ping: Array<Byte> = [1, 2, 3, 4, 5, 6, 7, 8]
            fixture.push(serializeHttp2Frame(Http2Frame(Http2FrameHeader(8u32, Http2FrameType.Ping,
                Http2Flags(raw: 0u8), zero), ping)))
            let arrival = fixture.inScope({ => fixture.transport.requireFrame(6u8) })
            @Expect(arrival.payload, ping)
            @Expect(arrival.header.flags.isAck())
            fixture.connection.shutdown()
            fixture.connection.shutdown()
            let goAway = decodeHttp2GoAway(fixture.inScope({ => fixture.transport.nextFrame() }))
            @Expect(goAway.lastStreamId.value, 3u32)
            @Expect(http2ErrorCodeToWire(goAway.errorCode), 0u32)

            let ignoredHead = encoder.encode(encodeHttp2RequestFields("POST", "http", "example.test", "/excluded",
                [("x-drain-sync", "inserted-by-excluded-stream")]))
            fixture.push(serializeHttp2Frame(Http2Frame(Http2FrameHeader(UInt32(ignoredHead.size), Http2FrameType.Headers,
                Http2Flags(raw: 4u8), ignored), ignoredHead)))
            let padded = Array<Byte>(16384, repeat: 0u8)
            padded[0] = 2u8
            let ignoredData = serializeHttp2Frame(Http2Frame(Http2FrameHeader(UInt32(padded.size), Http2FrameType.Data,
                Http2Flags(raw: 8u8), ignored), padded))
            fixture.push(ignoredData)
            fixture.push(ignoredData)
            let credit = fixture.inScope({ => fixture.transport.nextFrame() })
            @Expect(credit.header.streamId.value, 0u32)
            @Expect(decodeHttp2WindowUpdate(credit), 32768u32)

            let stream = fixture.connection.acceptRequest()
            @Expect(stream.awaitRequest().path, "/active")
            let ended = fixture.connection.acceptRequest()
            @Expect(ended.awaitRequest().path, "/already-ended")
            @Expect(fixture.inScope({ => ended.reader().read(Array<Byte>(1, repeat: 0u8), options: IOOptions()) }), 0)
            fixture.connection.sendResponseHead(ended, 204, endStreamOnHeaders: true)
            let _ = @AssertThrows[IOException](fixture.connection.acceptRequest())
            let trailers = encoder.encode([HpackFieldEncoding(HpackHeaderField("x-drain-sync", "inserted-by-excluded-stream"))])
            fixture.push(serializeHttp2Frame(Http2Frame(Http2FrameHeader(UInt32(trailers.size), Http2FrameType.Headers,
                Http2Flags(raw: 5u8), one), trailers)))
            @Expect(fixture.inScope({ => stream.reader().read(Array<Byte>(1, repeat: 0u8), options: IOOptions()) }), 0)
            @Expect(stream.trailers.getOrThrow().first("x-drain-sync"), Some("inserted-by-excluded-stream"))
            fixture.connection.sendResponseHead(stream, 200)
            @Expect(fixture.write(stream, "still-live"), 10)
            fixture.inScope({ => stream.endLocalStream() })
            @Expect(fixture.inScope({ => fixture.transport.dataFramesFor(one, 1) }), ["still-live"])
            fixture.inScope({ => fixture.connection.finish() })
            @Expect(fixture.transport.terminal.closeCalls, 1)
            @Expect(fixture.transport.terminal.abortCalls.load(), 0)
        } finally { fixture.close() }
    }

    @TestCase
    func refusedGoAwaySealsAdmissionAndExplicitRetryPreservesHeadersOrder(): Unit {
        let fixture = ConnectionFixture(true, connectionLimits: Http2ConnectionLimits(maxPendingWrites: 1u32))
        try {
            fixture.start()
            fixture.handshake()
            fixture.transport.writerBarrier.pause()
            let first = fixture.connection.openRequest("GET", "http", "example.test", "/first", endStreamOnHeaders: true)
            fixture.transport.writerBarrier.awaitWrite()
            let second = fixture.connection.openRequest("GET", "http", "example.test", "/second", endStreamOnHeaders: true)
            let _ = @AssertThrows[Http2WriteQueueFullException](fixture.connection.shutdown())
            let _ = @AssertThrows[IllegalStateException](
                fixture.connection.openRequest("GET", "http", "example.test", "/excluded"))
            fixture.transport.writerBarrier.resume()
            for (id in [first.id.value, second.id.value]) {
                let head = fixture.inScope({ => fixture.transport.nextFrame() })
                @Expect(http2FrameTypeCode(head.header.frameType), 1u8)
                @Expect(head.header.streamId.value, id)
            }
            let ping: Array<Byte> = [8, 7, 6, 5, 4, 3, 2, 1]
            fixture.push(serializeHttp2Frame(encodeHttp2Ping(ping)))
            let ack = fixture.inScope({ => fixture.transport.nextFrame() })
            @Expect(http2FrameTypeCode(ack.header.frameType), 6u8)
            @Expect(ack.payload, ping)
            fixture.connection.shutdown()
            let sent = decodeHttp2GoAway(fixture.inScope({ => fixture.transport.nextFrame() }))
            @Expect(sent.lastStreamId.value, 0u32)
            fixture.connection.shutdown()
            fixture.respondScoped(first.id, 200, [])
            fixture.respondScoped(second.id, 201, [])
            @Expect(first.awaitResponse().status, 200)
            @Expect(second.awaitResponse().status, 201)
            fixture.push(serializeHttp2Frame(encodeHttp2Ping(ping)))
            @Expect(http2FrameTypeCode(fixture.inScope({ => fixture.transport.nextFrame() }).header.frameType), 6u8)
        } finally {
            fixture.transport.writerBarrier.resume()
            fixture.close()
        }
    }

    @TestCase
    func initialSettingsCannotReopenLocalAdmission(): Unit {
        let fixture = ConnectionFixture(true)
        try {
            fixture.start()
            fixture.connection.shutdown()
            @Expect(decodeHttp2GoAway(fixture.inScope({ => fixture.transport.nextFrame() })).lastStreamId.value, 0u32)
            fixture.handshake()
            let _ = @AssertThrows[IllegalStateException](
                fixture.connection.openRequest("GET", "http", "example.test", "/excluded"))
        } finally { fixture.close() }
    }

    @TestCase
    func fatalGoAwayDoesNotExpandDrainAndRejectsAnIdleLocalId(): Unit {
        for (client in [false, true]) {
            let fixture = ConnectionFixture(client)
            try {
                fixture.start()
                fixture.handshake()
                let encoder = HpackEncoder()
                let request = encoder.encode(encodeHttp2RequestFields("GET", "http", "example.test", "/active", []))
                let (boundary, idle) = if (!client) {
                    let one = Http2StreamId(1u32)
                    fixture.push(serializeHttp2Frame(Http2Frame(Http2FrameHeader(UInt32(request.size), Http2FrameType.Headers,
                        Http2Flags(raw: 5u8), one), request)))
                    @Expect(fixture.connection.acceptRequest().awaitRequest().path, "/active")
                    (one.value, Http2StreamId(2u32))
                } else {
                    let first = fixture.connection.openRequest("GET", "http", "example.test", "/old", endStreamOnHeaders: true)
                    let _ = fixture.inScope({ => fixture.transport.nextFrame() })
                    fixture.respondScoped(first.id, 200, [])
                    @Expect(first.awaitResponse().status, 200)
                    fixture.inScope({ => first.close() })
                    fixture.push(serializeHttp2Frame(encodeHttp2RstStream(first.id, Http2ErrorCode.Cancel)))
                    let ping: Array<Byte> = [1, 1, 2, 3, 5, 8, 13, 21]
                    fixture.push(serializeHttp2Frame(encodeHttp2Ping(ping)))
                    @Expect(fixture.inScope({ => fixture.transport.nextFrame() }).payload, ping)
                    (0u32, Http2StreamId(3u32))
                }
                fixture.connection.shutdown()
                let graceful = decodeHttp2GoAway(fixture.inScope({ => fixture.transport.nextFrame() }))
                @Expect(graceful.lastStreamId.value, boundary)
                @Expect(http2ErrorCodeToWire(graceful.errorCode), 0u32)
                fixture.push(serializeHttp2Frame(Http2Frame(Http2FrameHeader(UInt32(request.size), Http2FrameType.Headers,
                    Http2Flags(raw: 5u8), idle), request)))
                let fatal = decodeHttp2GoAway(fixture.inScope({ => fixture.transport.nextFrame() }))
                @Expect(fatal.lastStreamId.value, boundary)
                @Expect(http2ErrorCodeToWire(fatal.errorCode), 1u32)
                if (!client) { let _ = @AssertThrows[IOException](fixture.connection.acceptRequest()) }
            } finally { fixture.close() }
        }
    }

    @TestCase
    func remoteGoAwayKeepsPeerEvidenceSeparateFromRstAndDoesNotRewriteExcludedOwners(): Unit {
        let fixture = ConnectionFixture(true)
        try {
            fixture.start()
            fixture.handshake()
            let requests = Array<Http2Stream>(4, { _ =>
                fixture.connection.openRequest("GET", "http", "example.test", "/in-flight", endStreamOnHeaders: true)
            })
            for (request in requests) {
                let head = fixture.inScope({ => fixture.transport.nextFrame() })
                @Expect(head.header.streamId.value, request.id.value)
                @Expect(http2FrameTypeCode(head.header.frameType), 1u8)
            }
            fixture.push(serializeHttp2Frame(encodeHttp2RstStream(requests[3].id, Http2ErrorCode.RefusedStream)))
            let _ = @AssertThrows[IOException](requests[3].awaitResponse())
            @Expect(requests[3].goAwayEvidence.isNone())
            fixture.respondScoped(requests[1].id, 103, [], endStream: false)
            fixture.push(serializeHttp2Frame(encodeHttp2GoAway(Http2GoAway(requests[1].id, Http2ErrorCode.NoError, []))))
            let _ = @AssertThrows[IOException](requests[2].awaitResponse())
            @Expect(requests[2].goAwayEvidence.getOrThrow().definitelyNotProcessed)
            @Expect(requests[2].goAwayEvidence.getOrThrow().lastStreamId.value, 3u32)
            @Expect(!requests[0].goAwayEvidence.getOrThrow().definitelyNotProcessed)
            let _ = @AssertThrows[IllegalStateException](
                fixture.connection.openRequest("GET", "http", "example.test", "/must-not-replay"))
            fixture.push(serializeHttp2Frame(encodeHttp2GoAway(
                Http2GoAway(requests[0].id, Http2ErrorCode.EnhanceYourCalm, []))))
            let _ = @AssertThrows[IOException](requests[1].awaitResponse())
            let contradicted = requests[1].goAwayEvidence.getOrThrow()
            @Expect(contradicted.lastStreamId.value, 1u32)
            @Expect(http2ErrorCodeToWire(contradicted.errorCode), 11u32)
            @Expect(!contradicted.definitelyNotProcessed)
            @Expect(requests[2].goAwayEvidence.getOrThrow().lastStreamId.value, 3u32)
            @Expect(requests[3].goAwayEvidence.isNone())
            fixture.respondScoped(requests[0].id, 200, [], endStream: false)
            fixture.push(serializeHttp2Frame(Http2Frame(Http2FrameHeader(3u32, Http2FrameType.Data,
                Http2Flags(raw: 1u8), requests[0].id), [1u8, 2u8, 3u8])))
            @Expect(requests[0].awaitResponse().status, 200)
            let body = Array<Byte>(3, repeat: 0u8)
            @Expect(fixture.inScope({ => requests[0].reader().read(body, options: IOOptions()) }), 3)
            @Expect(body, [1u8, 2u8, 3u8])
        } finally { fixture.close() }
    }

    @TestCase
    func failedPrefaceKeepsCombinedWireProgressAndOriginalCause(): Unit {
        let fixture = ConnectionFixture(true)
        let writes = AtomicInt64(0)
        let original = IOException(IOErrorKind.BrokenPipe, 3, nativeStatus: 32)
        fixture.transport.writerBarrier.intercept({ target, bytes, options =>
            if (writes.fetchAdd(1) == 0) { return target.write(bytes.slice(0, 4), options: options) }
            let _ = target.write(bytes.slice(0, 3), options: options)
            throw original
        })
        try {
            let failure = @AssertThrows[IOException](fixture.inScope({ => fixture.connection.start() }))
            @Expect(failure.kind.statusCode, IOErrorKind.BrokenPipe.statusCode)
            @Expect(failure.nativeStatus, 32)
            @Expect(failure.transferred, 7)
            @Expect(refEq(failure.causes[0], original))
            @Expect(fixture.inScope({ => fixture.transport.readClientBytes() }), http2ClientPreface()[0..7])
            fixture.inScope({ => fixture.connection.finish() })
            @Expect(fixture.transport.terminal.abortCalls.load(), 1)
        } finally { fixture.close() }
    }

    @TestCase
    func scopeStopAfterPrefaceBeforePublicationRetiresWithoutStartingLoops(): Unit {
        let fixture = ConnectionFixture(true)
        let gate = Monitor()
        let sent = AtomicBool(false)
        let resume = AtomicBool(false)
        fixture.transport.writerBarrier.intercept({ target, bytes, options =>
            let count = target.write(bytes, options: options)
            synchronized(gate) {
                sent.store(true)
                gate.notifyAll()
                while (!resume.load()) { gate.wait() }
            }
            count
        })
        let starting = spawnScoped { fixture.connection.start() }
        try {
            synchronized(gate) { while (!sent.load()) { gate.wait() } }
            starting.requestCancel()
            synchronized(gate) { resume.store(true); gate.notifyAll() }
            let failure = @AssertThrows[IOException](starting.await())
            let preface = fixture.inScope({ => fixture.transport.readClientBytes() })
            @Expect(preface[0..24], http2ClientPreface())
            @Expect(failure.kind.statusCode, IOErrorKind.Cancelled.statusCode)
            @Expect(failure.transferred, preface.size)
            @Expect(!fixture.connection.isRunning)
            fixture.inScope({ => fixture.connection.finish() })
            @Expect(fixture.transport.terminal.abortCalls.load(), 1)
        } finally {
            synchronized(gate) { resume.store(true); gate.notifyAll() }
            fixture.close()
        }
    }

    @TestCase
    func expiredStartupBudgetDoesNotWritePrefaceOrLaunchLoops(): Unit {
        let fixture = ConnectionFixture(true)
        fixture.transport.writerBarrier.intercept({ _, _, _ => throw IllegalStateException("unexpected preface write") })
        try {
            let failure = @AssertThrows[IOException](fixture.inScope({ =>
                fixture.connection.start(options: IOOptions(deadline: Some(fixture.connection.clock.now())))
            }))
            @Expect(failure.kind.statusCode, IOErrorKind.TimedOut.statusCode)
            @Expect(failure.transferred, 0)
            @Expect(!fixture.connection.isRunning)
            fixture.inScope({ => fixture.connection.finish() })
            @Expect(fixture.transport.terminal.abortCalls.load(), 1)
        } finally { fixture.close() }
    }

    @TestCase
    func concurrentFinishRetiresTheTerminalAndJoinsUnpublishedStartup(): Unit {
        let fixture = ConnectionFixture(true)
        let gate = Monitor()
        let sent = AtomicBool(false)
        let resume = AtomicBool(false)
        let callReturned = AtomicBool(false)
        fixture.transport.writerBarrier.intercept({ target, bytes, options =>
            let count = target.write(bytes, options: options)
            synchronized(gate) {
                sent.store(true)
                gate.notifyAll()
                while (!resume.load()) { gate.wait() }
            }
            callReturned.store(true)
            count
        })
        let starting = spawnScoped { fixture.connection.start() }
        try {
            synchronized(gate) { while (!sent.load()) { gate.wait() } }
            let finishing = spawnScoped {
                fixture.connection.finish()
                callReturned.load()
            }
            fixture.transport.terminal.awaitPhysicalAbort()
            synchronized(gate) { resume.store(true); gate.notifyAll() }
            @Expect(finishing.await())
            let failure = @AssertThrows[IOException](starting.await())
            @Expect(failure.kind.statusCode, IOErrorKind.Closed.statusCode)
            @Expect(failure.transferred, fixture.inScope({ => fixture.transport.readClientBytes() }).size)
            @Expect(!fixture.connection.isRunning)
            @Expect(fixture.transport.terminal.abortCalls.load(), 1)
        } finally {
            synchronized(gate) { resume.store(true); gate.notifyAll() }
            fixture.close()
        }
    }

    @TestCase
    func stoppedDrainDoesNotJoinUntilARefusedPhysicalAbortIsRetried(): Unit {
        let fixture = ConnectionFixture(true)
        try {
            fixture.start()
            fixture.handshake()
            fixture.transport.writerBarrier.pause()
            let _ = fixture.connection.openRequest("POST", "http", "example.test", "/blocked")
            fixture.transport.writerBarrier.awaitWrite()
            let expired = IOOptions(deadline: Some(fixture.connection.clock.now()))
            let stopped = @AssertThrows[IOException](fixture.inScope({ => fixture.connection.finish(options: expired) }))
            @Expect(stopped.kind.statusCode, IOErrorKind.TimedOut.statusCode)
            @Expect(fixture.transport.terminal.abortCalls.load(), 0)
            let refusal = IOException(IOErrorKind.Busy, 0)
            fixture.transport.terminal.refuseNextAbort(refusal)
            let failed = @AssertThrows[IOException](fixture.inScope({ => fixture.connection.abort() }))
            @Expect(refEq(failed, refusal))
            @Expect(!fixture.transport.terminal.isClosed())
            fixture.inScope({ => fixture.connection.finish() })
            @Expect(fixture.transport.terminal.isClosed())
            @Expect(fixture.transport.terminal.abortCalls.load(), 2)
            @Expect(fixture.transport.terminal.closeCalls, 0)
        } finally {
            fixture.transport.writerBarrier.resume()
            fixture.close()
        }
    }
    @TestCase
    func abortTerminatesEveryStreamAndAbortsTheTerminalOnce(): Unit {
        let fixture = ConnectionFixture(true)
        try {
            fixture.start()
            fixture.handshake()
            let stream = fixture.inScope({ =>
                fixture.connection.openRequest("GET", "http", "example.test", "/aborted")
            })
            fixture.inScope({ => fixture.connection.abort() })
            fixture.waitForTermination()
            @Expect(fixture.transport.terminal.abortCalls.load(), 1)
            let failed = try { let _ = stream.reader().read(Array<Byte>(4, repeat: 0u8), options: IOOptions()); false }
                catch (_: IOException) { true }
            @Expect(failed)
        } finally {
            fixture.close()
        }
    }

    /* The real connection path, not the standalone manager: local RST_STREAM
     * submission and peer RST_STREAM dispatch meet on the same connection and
     * stream gates. Exactly one side wins each logical stream, the wire shows
     * precisely the local winners, the loser leaves no stream or flow debit,
     * and the one shared writer stays open for the next exchange. */
    @TestCase
    func racingLocalAndPeerResetOverOneConnectionCompletesEveryStreamExactlyOnce(): Unit {
        let fixture = ConnectionFixture(true, limits: Http2Limits(maxConcurrentStreams: 64u32))
        let streams = ArrayList<Http2Stream>()
        try {
            fixture.start()
            fixture.handshake()
            for (_ in 0..64) {
                streams.add(fixture.inScope({ =>
                    fixture.connection.openRequest("POST", "http", "example.test", "/race")
                }))
            }
            seedResetRace(fixture, streams)

            runResetRace(fixture, streams)
            let wireResets = observeResetRace(fixture)
            for (stream in streams) {
                match (stream.endpoint.getOrThrow()) {
                    case Http2StreamEnding.Reset(code) =>
                        let local = http2ErrorCodeToWire(code) == http2ErrorCodeToWire(Http2ErrorCode.Cancel)
                        if (!local) {
                            @Expect(http2ErrorCodeToWire(code), http2ErrorCodeToWire(Http2ErrorCode.RefusedStream))
                        }
                        @Expect(wireResets.contains(stream.id.value), local)
                    case _ => throw IllegalStateException("racing reset ended a stream some other way")
                }
            }
            let first = streams[0]
            @Expect(first.streamRegistryCountForTest(), 0)
            @Expect(fixture.connection.acceptedStreams().isEmpty())
            @Expect(first.flow.activeStreamCount, 0)
            @Expect(first.flow.bufferedReceiveBytes, 0)
            @Expect(isResetRaceWriterOpen(first.writer.state))
            @Expect(isOpenPhase(fixture.connection.phase))
            @Expect(fixture.transport.terminal.closeCalls + fixture.transport.terminal.abortCalls.load(), 0)
            let recovery = fixture.inScope({ => fixture.connection.openRequest("GET", "http", "example.test",
                "/after-race", endStreamOnHeaders: true) })
            let head = fixture.inScope({ => fixture.transport.requireFrame(1u8) })
            @Expect(head.header.streamId.value, recovery.id.value)
            fixture.respondScoped(recovery.id, 204, [])
            @Expect(recovery.awaitResponse().status, 204)
            @Expect(fixture.connection.retirementConfirmed(), false)
            recovery.close()
        } finally {
            fixture.close()
        }
    }

    private func seedResetRace(fixture: ConnectionFixture, streams: ArrayList<Http2Stream>): Unit {
        // All opens are on the same wire, then DATA must be charged before either reset.
        for (stream in streams) {
            let head = fixture.inScope({ => fixture.transport.nextFrame() })
            @Expect(http2FrameTypeCode(head.header.frameType), 1u8)
            @Expect(head.header.streamId.value, stream.id.value)
        }
        let first = streams[0]
        fixture.respondScoped(first.id, 200, [], endStream: false)
        fixture.push(testH2Frame(Http2FrameType.Data, first.id, 0u8, [4u8, 3u8, 2u8, 1u8]))
        fixture.push(serializeHttp2Frame(encodeHttp2Ping(Array<Byte>(8, repeat: 0x5au8))))
        let _ = fixture.inScope({ => fixture.transport.requireFrame(6u8) })
        @Expect(first.flow.bufferedReceiveBytes, 4)
    }

    private func runResetRace(fixture: ConnectionFixture, streams: ArrayList<Http2Stream>): Unit {
        let contenders = ArrayList<ScopeTask<Unit>>()
        for (stream in streams) {
            let target = stream
            contenders.add(spawnScoped { fixture.connection.resetStream(target, code: Http2ErrorCode.Cancel) })
        }
        for (stream in streams) {
            fixture.push(serializeHttp2Frame(encodeHttp2RstStream(stream.id, Http2ErrorCode.RefusedStream)))
        }
        for (task in contenders) { task.await() }
    }

    private func observeResetRace(fixture: ConnectionFixture): ArrayList<UInt32> {
        // The PING ACK follows every peer reset and the already queued local winners.
        let marker = Array<Byte>(8, repeat: 0x6bu8)
        fixture.push(serializeHttp2Frame(encodeHttp2Ping(marker)))
        let resets = ArrayList<UInt32>()
        var foundWindow = false
        while (true) {
            let frame = fixture.inScope({ => fixture.transport.nextFrame() })
            match (http2FrameTypeCode(frame.header.frameType)) {
                case 3u8 =>
                    @Expect(http2ErrorCodeToWire(decodeHttp2RstStream(frame)),
                        http2ErrorCodeToWire(Http2ErrorCode.Cancel))
                    let id = frame.header.streamId.value
                    @Expect(!resets.contains(id) && id >= 1u32 && id <= 127u32 && id % 2u32 == 1u32)
                    resets.add(id)
                case 8u8 =>
                    @Expect(!foundWindow && frame.header.streamId.isConnection())
                    @Expect(decodeHttp2WindowUpdate(frame), 4u32)
                    foundWindow = true
                case 6u8 =>
                    let ping = decodeHttp2Ping(frame)
                    @Expect(ping.ack && ping.opaqueData == marker && foundWindow)
                    return resets
                case _ => throw IllegalStateException("unexpected frame after the reset race")
            }
        }
        throw IllegalStateException("unreachable reset-race frame scan")
    }
}

@When[test]
@Test
class Http2ClientPoolTest {
    @TestCase
    func firstUseStaysUnpublishedAtZeroPeerCapacityAndConcurrentOriginKeepsOneDial(): Unit {
        let assembly = ScriptedH2Assembly()
        let client = assembly.pool(waiters: 31)
        try {
            let first = spawnScoped {
                client.openRequest("http://example.test/one", "GET", endStreamOnHeaders: true)
            }
            let peer = assembly.awaitWire()
            assembly.handshake(peer, 0u32)
            let contenders = Array<ScopeTask<Http2Stream>>(31, { index =>
                spawnScoped {
                    client.openRequest("http://example.test/parallel/${index}", "GET", endStreamOnHeaders: true)
                }
            })
            client.awaitWaitersForTest(31)
            let pending = client.observationSnapshot()
            @Expect(pending.connecting, 1)
            @Expect(pending.reusable, 0)
            @Expect(pending.waiting, 31)
            @Expect(assembly.dialCount(), 1)
            assembly.sendSettings(peer, 32u32)
            let firstOwner = first.await()
            @Expect(firstOwner.id.value, 1u32)
            let owners = Array<Http2Stream>(31, { index => contenders[index].await() })
            let observed = Array<Bool>(32, repeat: false)
            observed[0] = true
            for (owner in owners) {
                let id = owner.id.value
                @Expect(id % 2u32, 1u32)
                let slot = Int64(id / 2u32)
                @Expect(!observed[slot])
                observed[slot] = true
            }
            @Expect(client.observationSnapshot().streamLeases, 32)
            @Expect(assembly.dialCount(), 1)
            spawnScoped {
                firstOwner.close()
                for (owner in owners) { owner.close() }
            }.await()
        } finally { assembly.cleanup(client) }
    }

    @TestCase
    func cancelledWaiterDoesNotConsumeAStreamOrSealAUsableConnection(): Unit {
        let assembly = ScriptedH2Assembly()
        let client = assembly.pool()
        try {
            let first = spawnScoped { client.openRequest("http://example.test/one", "GET") }
            let peer = assembly.awaitWire()
            assembly.handshake(peer, 1u32)
            let held = first.await()
            let stop = CancellationSource()
            let waiting = spawnScoped {
                client.openRequest("http://example.test/must-not-open", "GET", options: IOOptions(token: stop.token))
            }
            client.awaitWaitersForTest(1)
            stop.cancel()
            let failure = @AssertThrows[IOException](waiting.await())
            @Expect(failure.kind.statusCode, IOErrorKind.Cancelled.statusCode)
            @Expect(client.observationSnapshot().waiting, 0)
            @Expect(client.observationSnapshot().streamLeases, 1)
            spawnScoped { held.close() }.await()
            let next = spawnScoped { client.openRequest("http://example.test/next", "GET") }.await()
            @Expect(next.id.value, 3u32)
            @Expect(assembly.dialCount(), 1)
            spawnScoped { next.close() }.await()
        } finally { assembly.cleanup(client) }
    }

    @TestCase
    func failedIdleReplacementRetainsThePhysicalChargeUntilAnExplicitRetry(): Unit {
        let assembly = ScriptedH2Assembly()
        let client = assembly.pool()
        try {
            let first = spawnScoped { client.openRequest("http://example.test/start", "GET") }
            let peer = assembly.awaitWire()
            assembly.handshake(peer, 1u32)
            let held = first.await()
            spawnScoped { held.close() }.await()
            let refusal = IOException(IOErrorKind.Busy, 0, nativeStatus: 16)
            peer.terminal.refuseNextClose(refusal)
            peer.terminal.refuseNextAbort(refusal)
            let denied = @AssertThrows[IOException](spawnScoped {
                client.openRequest("http://other.example.test/no-dial", "GET")
            }.await())
            @Expect(refEq(refusal, denied))
            @Expect(client.observationSnapshot().quarantined, 1)
            @Expect(!peer.terminal.isClosed())
            @Expect(assembly.dialCount(), 1)
            @Expect(peer.terminal.closeCalls, 1)
            spawnScoped { client.close() }.await()
            @Expect(peer.terminal.abortCalls.load(), 2)
            @Expect(client.observationSnapshot().quarantined, 0)
            @Expect(client.isClosed())
        } finally { assembly.cleanup(client) }
    }

    @TestCase
    func writerAndPhysicalAbortCallbacksCannotJoinTheirOwnPoolConnection(): Unit {
        let assembly = ScriptedH2Assembly()
        let client = assembly.pool()
        let rejected = AtomicInt64(0)
        let aborting = H2PublicationGate()
        let reenter = { =>
            let _ = @AssertThrows[IllegalStateException](client.close())
            let _ = rejected.fetchAdd(1)
        }
        try {
            let opening = spawnScoped { client.openRequest("http://example.test/active", "POST") }
            let peer = assembly.awaitWire()
            assembly.handshake(peer, 2u32)
            let stream = opening.await()
            let neighbor = spawnScoped { client.openRequest("http://example.test/neighbor", "GET") }.await()
            peer.terminal.beforeAbort({ => aborting.enter(); reenter() })
            let failure = IOException(IOErrorKind.BrokenPipe, 0, nativeStatus: 32)
            peer.writerBarrier.intercept({ output, source, options =>
                if (source.size >= 9 && source[3] == 0u8) { reenter(); throw failure }
                output.write(source, options: options)
            })
            let written = @AssertThrows[IOException](spawnScoped {
                stream.output().write(ByteView("x"), options: IOOptions())
            }.await())
            @Expect(written.kind == IOErrorKind.BrokenPipe && written.transferred == 0)
            aborting.awaitEntry()
            let closing = spawnScoped { => neighbor.close() }
            let reset = @AssertThrows[IOException](neighbor.awaitResponse())
            @Expect(reset.kind == IOErrorKind.BrokenPipe)
            aborting.release()
            let _ = @AssertThrows[IllegalStateException](closing.await())
            peer.terminal.awaitPhysicalAbort()
            @Expect(rejected.load(), 2)
            @Expect(peer.terminal.abortCalls.load(), 1)
            @Expect(!client.isClosed())
            client.close()
            @Expect(client.isClosed())
        } finally { aborting.release(); assembly.cleanup(client) }
    }

    @TestCase
    func retiringDoesNotCloseAnAdmittedOwnerButLastLeaseRunsGracefulFinish(): Unit {
        let assembly = ScriptedH2Assembly()
        let client = assembly.pool()
        try {
            let first = spawnScoped { client.openRequest("http://example.test/held", "GET") }
            let peer = assembly.awaitWire()
            assembly.handshake(peer, 1u32)
            let held = first.await()
            client.retire()
            @Expect(client.observationSnapshot().draining, 1)
            let denied = @AssertThrows[IOException](client.openRequest("http://example.test/new", "GET"))
            @Expect(denied.kind.statusCode, IOErrorKind.Closed.statusCode)
            @Expect(!peer.terminal.isClosed())
            spawnScoped { held.close() }.await()
            let goAway = spawnScoped { decodeHttp2GoAway(peer.requireFrame(7u8)) }.await()
            @Expect(goAway.lastStreamId.value, 0u32)
            @Expect(peer.terminal.closeCalls, 1)
            @Expect(peer.terminal.abortCalls.load(), 0)
            @Expect(client.observationSnapshot().draining, 0)
        } finally { assembly.cleanup(client) }
    }

    @TestCase
    func aFullPoolPassesTheReclaimedPhysicalSlotToTheWaitingOriginBeforeRefill(): Unit {
        let assembly = ScriptedH2Assembly()
        let client = assembly.pool(waiters: 2)
        try {
            let opening = spawnScoped { client.openRequest("http://example.test/first", "GET") }
            let first = assembly.awaitWire()
            assembly.handshake(first, 2u32)
            let held = opening.await()
            let waitingOther = spawnScoped { client.openRequest("http://other.example.test/second", "GET") }
            client.awaitWaitersForTest(1)
            let refill = spawnScoped { client.openRequest("http://example.test/third", "GET") }
            client.awaitWaitersForTest(2)
            spawnScoped { held.close() }.await()
            let second = assembly.awaitWire(index: 1)
            @Expect(first.terminal.isClosed())
            @Expect(assembly.assembledOrigin(index: 1).host, "other.example.test")
            @Expect(assembly.dialCount(), 2)
            assembly.handshake(second, 1u32)
            let arrived = waitingOther.await()
            @Expect(arrived.id.value, 1u32)
            spawnScoped { arrived.close() }.await()
            let third = assembly.awaitWire(index: 2)
            @Expect(second.terminal.isClosed())
            @Expect(assembly.assembledOrigin(index: 2).host, "example.test")
            assembly.handshake(third, 1u32)
            let remaining = refill.await()
            @Expect(remaining.id.value, 1u32)
            spawnScoped { remaining.close() }.await()
        } finally { assembly.cleanup(client) }
    }

    @TestCase
    func closeAfterCommittedFirstHeadersPreventsPublicationAndRetainsTheOwnerUntilCleanup(): Unit {
        let pause = H2PublicationGate()
        let assembly = ScriptedH2Assembly(source: H2PublicationClock(pause.enter))
        let client = assembly.pool()
        let deadline = IOOptions(deadline: Some(client.clock.now() + 8 * Duration.second))
        try {
            let pending = spawnScoped { client.openRequest("http://example.test/late", "GET", options: deadline) }
            let peer = assembly.awaitWire()
            assembly.handshake(peer, 1u32)
            let headers = spawnScoped { peer.requireFrame(1u8) }.await()
            @Expect(headers.header.streamId.value, 1u32)
            pause.awaitEntry()
            @Expect(client.observationSnapshot().connecting, 1)
            @Expect(client.observationSnapshot().reusable, 0)
            let shutdown = spawnScoped { client.close() }
            client.awaitCloseClaimForTest()
            @Expect(!client.isClosed())
            @Expect(!peer.terminal.isClosed())
            pause.release()
            let denied = @AssertThrows[IOException](pending.await())
            @Expect(denied.kind.statusCode, IOErrorKind.Closed.statusCode)
            shutdown.await()
            @Expect(client.isClosed())
            @Expect(peer.terminal.abortCalls.load(), 1)
            @Expect(client.observationSnapshot().connecting, 0)
        } finally {
            pause.release()
            assembly.cleanup(client)
        }
    }

    @TestCase
    func freshAuthenticatedWaiterCannotBeBypassedByAnAnonymousRequestToTheSameOrigin(): Unit {
        let assembly = ScriptedH2Assembly()
        let proxy = HttpProxyConfig(HttpProxyEndpoint.hostname("proxy.example.test", 3128u16),
            authorizationProvider: Some(H2ConditionalProxyAuth()))
        let client = Http2Client(HttpRoute(assembly, proxy: Some(proxy)),
            policy: Http2PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1, maximumWaiters: 1))
        try {
            let first = spawnScoped { client.openRequest("http://example.test/first", "GET") }
            let anonymous = assembly.awaitWire()
            @Expect(!acceptH2ProxyTunnel(anonymous).contains("Basic fixture"))
            assembly.handshake(anonymous, 2u32)
            let held = first.await()
            let pending = spawnScoped { client.openRequest("http://example.test/auth", "GET") }
            client.awaitWaitersForTest(1)
            let rejected = @AssertThrows[IOException](client.openRequest("http://example.test/no-bypass", "GET"))
            @Expect(rejected.kind, IOErrorKind.Busy)
            @Expect(client.observationSnapshot().streamLeases, 1)
            spawnScoped { held.close() }.await()
            let authenticated = assembly.awaitWire(index: 1)
            @Expect(anonymous.terminal.closeCalls, 1)
            @Expect(acceptH2ProxyTunnel(authenticated).contains("Basic fixture"))
            assembly.handshake(authenticated, 2u32)
            let owned = pending.await()
            @Expect(owned.id.value, 1u32)
            spawnScoped { owned.close() }.await()
            @Expect(authenticated.terminal.closeCalls, 1)
        } finally { assembly.cleanup(client) }
    }

    @TestCase
    func replacementStoppedBeforeGoAwayRestoresTheHealthyConnection(): Unit {
        let stop = CancellationSource()
        let clock = H2PublicationClock({ => stop.cancel() })
        let assembly = ScriptedH2Assembly(source: clock)
        let client = assembly.pool()
        try {
            let first = spawnScoped { client.openRequest("http://example.test/held", "GET") }
            let peer = assembly.awaitWire()
            assembly.handshake(peer, 1u32)
            let held = first.await()
            let options = IOOptions(token: stop.token, deadline: Some(clock.now() + 8 * Duration.second))
            let pending = spawnScoped { client.openRequest("http://other.example.test/no-dial", "GET", options: options) }
            client.awaitWaitersForTest(1)
            spawnScoped { held.close() }.await()
            let failure = @AssertThrows[IOException](pending.await())
            @Expect(failure.kind, IOErrorKind.Cancelled)
            @Expect(client.observationSnapshot().quarantined, 0)
            @Expect(peer.terminal.closeCalls, 0)
            let next = spawnScoped { client.openRequest("http://example.test/reused", "GET") }.await()
            @Expect(next.id.value, 3u32)
            @Expect(assembly.dialCount(), 1)
            spawnScoped { next.close() }.await()
        } finally { assembly.cleanup(client) }
    }

    @TestCase
    func httpsH2RequiresItsExplicitProtocolBeforeResolvingOrDialing(): Unit {
        let assembly = ScriptedH2Assembly()
        let wrong = ScriptedH2Security("http/1.1")
        let _ = @AssertThrows[IllegalArgumentException](HttpRoute(assembly, secureHttp2: Some(wrong)))
        let client = assembly.pool()
        try {
            let rejected = @AssertThrows[HttpAssemblyException](
                client.openRequest("https://example.test/no-adapter", "GET"))
            @Expect(rejected.code == HttpAssemblyErrorCode.SecureRouteUnavailable)
            @Expect(assembly.dialCount(), 0)
        } finally { assembly.cleanup(client) }
    }

    @TestCase
    func failedSecureOpeningReturnsItsOriginalErrorButQuarantinesUnretiredNativeOwner(): Unit {
        let assembly = ScriptedH2Assembly()
        let security = ScriptedH2Security("h2")
        let client = Http2Client(HttpRoute(assembly, secureHttp2: Some(security)),
            policy: Http2PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1, maximumWaiters: 0))
        try {
            let failure = @AssertThrows[IOException](spawnScoped {
                client.openRequest("https://example.test:8443/must-not-write-preface", "GET")
            }.await())
            @Expect(refEq(failure, security.startFailure))
            @Expect(assembly.assembledOrigin(index: 0).port, 8443)
            @Expect(!assembly.assembledOrigin(index: 0).isSecure)
            @Expect(assembly.awaitWire().terminal.abortCalls.load(), 1)
            @Expect(client.observationSnapshot().quarantined, 1)
            let blocked = @AssertThrows[IOException](client.openRequest("https://other.example.test/no-dial", "GET"))
            @Expect(blocked.kind.statusCode, IOErrorKind.Busy.statusCode)
            @Expect(assembly.dialCount(), 1)
            let stale = @AssertThrows[IllegalStateException](spawnScoped { client.close() }.await())
            @Expect(refEq(stale, security.retirementFailure))
            @Expect(!client.isClosed())
            security.retired.store(true)
            spawnScoped { client.close() }.await()
            @Expect(client.isClosed())
            @Expect(assembly.awaitWire().terminal.abortCalls.load(), 1)
        } finally {
            security.retired.store(true)
            assembly.cleanup(client)
        }
    }

    @TestCase
    func sealedGroupInterruptsAdaptiveFirstSettingsWaitWithoutUsingWaiterCapacity(): Unit {
        let group = HttpAdmissionGroup(0)
        let assembly = ScriptedH2Assembly()
        let policy = Http2PoolPolicy(group, base: Http2PoolPolicy(maximumConnections: 1,
            maximumConnectionsPerOrigin: 1, maximumWaiters: 0))
        let client = HttpAdaptiveClient(HttpRoute(assembly, adaptive: Some(assembly)), policy: policy)
        let request = Http1ClientRequest(HttpMethod("GET"))
        let options = IOOptions().withTimeout(5 * Duration.second, client.clock)
        try {
            let opening = spawnScoped {
                client.request("https://example.test/wait-settings", request, options: options)
            }
            let peer = assembly.awaitWire()
            let startup = spawnScoped { peer.readClientBytes() }.await()
            @Expect(startup[0..24] == http2ClientPreface())
            @Expect(group.snapshot().waiting, 0)
            group.seal()
            let refused = @AssertThrows[IOException](opening.await())
            @Expect(refused.kind.statusCode, IOErrorKind.Closed.statusCode)
            @Expect(group.snapshot().isSealed)
            @Expect(group.snapshot().waiting, 0)
            @Expect(assembly.dialCount(), 1)
        } finally { assembly.cleanup(client) }
    }

    @TestCase
    func publishedCancellationBeatsGroupSealBeforeSettingsWithoutDelivery(): Unit {
        let group = HttpAdmissionGroup(0)
        let assembly = ScriptedH2Assembly()
        let client = Http2Client(HttpRoute(assembly), policy: Http2PoolPolicy(group))
        let stop = CancellationSource()
        let ticket = stop.preparePublication()
        try {
            let opening = spawnScoped {
                client.openRequest("http://example.test/no-settings", "GET", options: IOOptions(token: stop.token))
            }
            let peer = assembly.awaitWire()
            let startup = spawnScoped { peer.readClientBytes() }.await()
            @Expect(startup[0..24] == http2ClientPreface())
            @Expect(ticket.publish())
            group.seal()
            let refused = @AssertThrows[IOException](opening.await())
            @Expect(refused.kind == IOErrorKind.Cancelled && refused.transferred == 0)
            @Expect(client.observationSnapshot().connecting, 0)
        } finally { ticket.deliver(); assembly.cleanup(client) }
    }

    @TestCase
    func fullGroupStillAdmitsAnEligibleIndependentOrigin(): Unit {
        let group = HttpAdmissionGroup(1)
        let assembly = ScriptedH2Assembly()
        let policy = Http2PoolPolicy(group, base: Http2PoolPolicy(maximumConnections: 2,
            maximumConnectionsPerOrigin: 1, maximumWaiters: 1))
        let client = Http2Client(HttpRoute(assembly), policy: policy)
        try {
            let first = spawnScoped { client.openRequest("http://a.test/first", "GET") }
            assembly.handshake(assembly.awaitWire(), 1u32)
            let held = first.await()
            let pending = spawnScoped { client.openRequest("http://a.test/blocked", "GET") }
            client.awaitWaitersForTest(1)
            let other = spawnScoped { client.openRequest("http://b.test/other", "GET") }
            assembly.handshake(assembly.awaitWire(index: 1), 1u32)
            let independent = other.await()
            @Expect(group.snapshot().waiting, 1)
            group.seal()
            @Expect(@AssertThrows[IOException](pending.await()).kind, IOErrorKind.Closed)
            @Expect(client.observationSnapshot().streamLeases, 2)
            spawnScoped { held.close(); independent.close() }.await()
        } finally { group.seal(); assembly.cleanup(client) }
    }

    @TestCase
    func zeroPeerStreamSlotsRefuseFirstPooledStreamWhenTheGroupCannotWait(): Unit {
        let group = HttpAdmissionGroup(0)
        let assembly = ScriptedH2Assembly()
        let policy = Http2PoolPolicy(group, base: Http2PoolPolicy(maximumConnections: 1,
            maximumConnectionsPerOrigin: 1, maximumWaiters: 0))
        let client = Http2Client(HttpRoute(assembly), policy: policy)
        try {
            let opening = spawnScoped { client.openRequest("http://example.test/no-stream-slot", "GET") }
            let peer = assembly.awaitWire()
            let startup = spawnScoped { peer.readClientBytes() }.await()
            @Expect(startup[0..24] == http2ClientPreface())
            assembly.sendSettings(peer, 0u32)
            let refused = @AssertThrows[IOException](opening.await())
            @Expect(refused.kind.statusCode, IOErrorKind.Busy.statusCode)
            @Expect(refused.transferred, 0)
            @Expect(group.snapshot().waiting, 0)
            @Expect(client.observationSnapshot().streamLeases, 0)
            @Expect(assembly.dialCount(), 1)
        } finally { assembly.cleanup(client) }
    }

    @TestCase
    func sealingTheGroupRefusesNewStreamsButLeavesAnAdmittedStreamUsable(): Unit {
        let group = HttpAdmissionGroup(0)
        let assembly = ScriptedH2Assembly()
        let policy = Http2PoolPolicy(group, base: Http2PoolPolicy(maximumConnections: 1,
            maximumConnectionsPerOrigin: 1, maximumWaiters: 0))
        let client = Http2Client(HttpRoute(assembly), policy: policy)
        try {
            let opening = spawnScoped { client.openRequest("http://example.test/already-open", "GET") }
            let peer = assembly.awaitWire()
            assembly.handshake(peer, 2u32)
            let held = opening.await()
            let headers = spawnScoped { peer.requireFrame(1u8) }.await()
            @Expect(headers.header.streamId.value, held.id.value)

            client.beforeReusedHeadersForTest = { => group.seal() }
            let refused = @AssertThrows[IOException](
                client.openRequest("http://example.test/after-seal", "GET"))
            @Expect(refused.kind.statusCode, IOErrorKind.Closed.statusCode)
            @Expect(group.snapshot().isSealed)
            @Expect(group.snapshot().waiting, 0)
            @Expect(assembly.dialCount(), 1)
            @Expect(client.observationSnapshot().streamLeases, 1)
            @Expect(!peer.terminal.isClosed())

            let encoded = HpackEncoder().encode(encodeHttp2ResponseFields(204, []))
            let reply = serializeHttp2Frame(Http2Frame(Http2FrameHeader(UInt32(encoded.size),
                Http2FrameType.Headers, Http2Flags(raw: 5u8), held.id), encoded))
            spawnScoped { peer.pushServerBytes(reply) }.await()
            let response = spawnScoped { held.awaitResponse() }.await()
            @Expect(response.status, 204)
            spawnScoped { held.close() }.await()
        } finally {
            client.beforeReusedHeadersForTest = None
            assembly.cleanup(client)
        }
    }

    @TestCase
    func closeAdmissionWakesConnectionStreamAndBufferWaiters(): Unit {
        let group = HttpAdmissionGroup(4)
        let assembly = ScriptedH2Assembly()
        let policy = Http2PoolPolicy(group, base: Http2PoolPolicy(maximumConnections: 1,
            maximumConnectionsPerOrigin: 1, maximumWaiters: 1))
        let client = Http2Client(HttpRoute(assembly), policy: policy)
        try {
            let opening = spawnScoped { client.openRequest("http://example.test/held", "GET") }
            let peer = assembly.awaitWire()
            assembly.handshake(peer, 1u32)
            let held = opening.await()
            let waiting = spawnScoped { client.openRequest("http://example.test/waiting", "GET") }
            client.awaitWaitersForTest(1)
            @Expect(group.snapshot().waiting, 1)
            spawnScoped { sealWithConnectionRequestAndBufferWaiters(group) }.await()
            let refused = @AssertThrows[IOException](waiting.await())
            @Expect(refused.kind.statusCode, IOErrorKind.Closed.statusCode)
            @Expect(group.snapshot().waiting, 0)
            @Expect(client.observationSnapshot().streamLeases, 1)
            @Expect(assembly.dialCount(), 1)
            spawnScoped { held.close() }.await()
            @Expect(client.observationSnapshot().streamLeases, 0)
        } finally { assembly.cleanup(client) }
    }

    @TestCase
    func groupSealingAfterReplacementPlanningRetiresIncumbentWithoutPromotingReplacement(): Unit {
        let group = HttpAdmissionGroup(1)
        let assembly = ScriptedH2Assembly()
        let policy = Http2PoolPolicy(group, base: Http2PoolPolicy(maximumConnections: 1,
            maximumConnectionsPerOrigin: 1, maximumWaiters: 1))
        let client = Http2Client(HttpRoute(assembly), policy: policy)
        try {
            let opening = spawnScoped { client.openRequest("http://example.test/incumbent", "GET") }
            let peer = assembly.awaitWire()
            assembly.handshake(peer, 1u32)
            let held = opening.await()
            spawnScoped { held.close() }.await()

            client.beforeGrantedStartForTest = { => group.seal() }
            let refused = @AssertThrows[IOException](spawnScoped {
                client.openRequest("http://other.example.test/replacement", "GET")
            }.await())
            @Expect(refused.kind.statusCode, IOErrorKind.Closed.statusCode)
            @Expect(group.snapshot().isSealed)
            @Expect(group.snapshot().waiting, 0)
            @Expect(assembly.dialCount(), 1)
            @Expect(peer.terminal.isClosed())
        } finally {
            client.beforeGrantedStartForTest = None
            assembly.cleanup(client)
        }
    }
}

@When[test]
private class H2ConditionalProxyAuth <: HttpProxyAuthorizationProvider {
    public func authorization(_: HttpProxyEndpoint, origin: HttpOrigin): ?String {
        if (origin.requestTarget == "/auth") { Some("Basic fixture") } else { None<String> }
    }
}

@When[test]
private func acceptH2ProxyTunnel(peer: ScriptedTransport): String {
    spawnScoped {
        let request = String.fromUtf8(peer.readClientBytes())
        if (!request.startsWith("CONNECT example.test:80 HTTP/1.1\r\n")) {
            throw IllegalStateException("the proxy did not receive the original tunnel authority")
        }
        peer.pushServerBytes(ByteView("HTTP/1.1 200 Connection Established\r\n\r\n").toArray())
        request
    }.await()
}

@When[test]
private class ScriptedH2Assembly <: HttpConnectionAssembly & HttpAdaptiveSecuringAssembly {
    private let gate = Monitor()
    private let transports = ArrayList<ScriptedTransport>()
    private let origins = ArrayList<HttpOrigin>()
    private let source: Clock
    init(source!: Clock = SystemClock()) { this.source = source }
    public prop clock: Clock { get() { source } }
    public func assemble(origin: HttpOrigin, options!: IOOptions): HttpDuplex {
        options.checkActive(clock)
        let transport = ScriptedTransport()
        synchronized(gate) { transports.add(transport); origins.add(origin); gate.notifyAll() }
        HttpDuplex(transport.reader, transport.writer, transport.terminal)
    }
    public func authenticateAdaptive(_: HttpOrigin, wire: HttpDuplex,
        registerRetirementCheck: (() -> Unit) -> Unit, _: IOOptions): HttpAuthenticatedSelection {
        registerRetirementCheck({ => () })
        HttpAuthenticatedSelection.Http2(wire)
    }

    func pool(waiters!: Int64 = 1): Http2Client {
        Http2Client(HttpRoute(this), policy: Http2PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1,
            maximumWaiters: waiters))
    }
    func awaitWire(index!: Int64 = 0): ScriptedTransport {
        synchronized(gate) { while (transports.size <= index) { gate.wait() }; transports[index] }
    }
    func dialCount(): Int64 { synchronized(gate) { transports.size } }
    func assembledOrigin(index!: Int64): HttpOrigin { synchronized(gate) { origins[index] } }
    func handshake(peer: ScriptedTransport, maximum: UInt32): Unit {
        let startup = spawnScoped { peer.readClientBytes() }.await()
        if (startup[0..24] != http2ClientPreface()) { throw IllegalStateException("missing client preface") }
        sendSettings(peer, maximum)
        let ack = spawnScoped { peer.requireFrame(4u8) }.await()
        if (!ack.header.flags.isAck()) { throw IllegalStateException("missing SETTINGS ACK") }
    }
    func enableConnect(peer: ScriptedTransport): Unit {
        spawnScoped {
            peer.pushServerBytes(serializeHttp2Frame(encodeHttp2Settings(
                [Http2Setting(Http2SettingId.EnableConnectProtocol, 1u32)])))
            let ack = peer.requireFrame(4u8)
            if (!ack.header.flags.isAck()) { throw IllegalStateException("missing RFC8441 SETTINGS ACK") }
        }.await()
    }
    func sendSettings(peer: ScriptedTransport, maximum: UInt32): Unit {
        spawnScoped {
            peer.pushServerBytes(serializeHttp2Frame(encodeHttp2Settings(
                [Http2Setting(Http2SettingId.MaxConcurrentStreams, maximum)])))
        }.await()
    }
    func cleanup(client: Http2Client): Unit {
        spawnScoped {
            try { client.close() }
            finally { for (transport in transports) { transport.closePipes() } }
        }.await()
    }
    func cleanup(client: HttpAdaptiveClient): Unit {
        spawnScoped {
            try { client.close() }
            finally { for (transport in transports) { transport.closePipes() } }
        }.await()
    }

}

@When[test]
private class ScriptedH2Security <: HttpTunnelSecuringAssembly {
    let startFailure = IOException(IOErrorKind.InvalidData, 0, nativeStatus: 17)
    let retirementFailure = IllegalStateException("native protocol owner has not retired")
    let retired = AtomicBool(false)
    private let protocol: String
    init(protocol: String) { this.protocol = protocol }
    public prop negotiatedProtocol: String { get() { protocol } }
    public prop clock: Clock { get() { SystemClock() } }
    public func assemble(_: HttpOrigin, options!: IOOptions): HttpDuplex {
        throw IllegalStateException("H2 secure route bypassed the tracked raw owner")
    }
    public func authenticateTunnel(origin: HttpOrigin, wire: HttpDuplex,
        registerRetirementCheck: (() -> Unit) -> Unit, options: IOOptions): HttpDuplex {
        if (!origin.isSecure || origin.endpointHost != "example.test" || origin.port != 8443) {
            throw IllegalStateException("TLS reference identity is not the original HTTPS origin")
        }
        registerRetirementCheck({ => if (!retired.load()) { throw retirementFailure } })
        wire.resource.abort()
        throw startFailure
    }
}

@When[test]
private class H2PublicationGate {
    private let gate = Monitor()
    private var arrived = false
    private var released = false
    func enter(): Unit {
        synchronized(gate) {
            arrived = true
            gate.notifyAll()
            while (!released) { gate.wait() }
        }
    }
    func awaitEntry(): Unit { synchronized(gate) { while (!arrived) { gate.wait() } } }
    func release(): Unit { synchronized(gate) { released = true; gate.notifyAll() } }
}

@When[test]
private class H2PublicationClock <: Clock {
    private let system: Clock
    private let detach: () -> Unit
    private let onSchedule: () -> Unit
    init(detach: () -> Unit, onSchedule!: () -> Unit = { => () }, source!: Clock = SystemClock()) {
        system = source
        this.detach = detach
        this.onSchedule = onSchedule
    }
    public func now(): MonotonicInstant { system.now() }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        let wake = system.scheduleWake(at, onDue)
        onSchedule()
        H2PublicationWake(wake, detach)
    }
}

@When[test]
private class H2PublicationWake <: WakeToken {
    private let inner: WakeToken
    private let detach: () -> Unit
    init(inner: WakeToken, detach: () -> Unit) { this.inner = inner; this.detach = detach }
    public func cancelWake(): Unit { inner.cancelWake(); detach() }
}

/**
 * A scripted h2c peer over two pipes: the client writes into `clientOut` (read
 * back as the "peer" would), and the "peer" pushes bytes into `serverIn`.
 */
@When[test]
private class HeaderPreparationClock <: Clock {
    let manual = ManualClock()
    private let gate = Monitor()
    private var callback: ?(Int64, Http2Connection, () -> Unit) = None

    func observe(connection: Http2Connection, action: () -> Unit): Unit {
        synchronized(gate) { callback = Some((Thread.currentThread.id, connection, action)) }
    }

    public func now(): MonotonicInstant {
        let registered = synchronized(gate) { callback }
        if (let Some((owner, connection, action)) <- registered && owner == Thread.currentThread.id &&
            connection.preparedHeaderSlotsForTest() != 0) {
            synchronized(gate) { callback = None }
            action()
        }
        manual.now()
    }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        // Hold the callback past the sampled instant without using sleeps.
        manual.scheduleWake(at + Duration.second, onDue)
    }
}

@When[test]
class ConnectionFixture {
    let connection: Http2Connection
    let transport: ScriptedTransport
    private var scopeTask: ?ScopeTask<Unit> = None<ScopeTask<Unit>>
    private let isClient: Bool
    private let doneGate = Monitor()
    private var reachable = false
    private let peerEncoder = HpackEncoder()
    var initial = Array<Byte>()
    private var ready = false

    init(client: Bool, limits!: Http2Limits = Http2Limits(), connectionLimits!: Http2ConnectionLimits = Http2ConnectionLimits(),
        eofFailure!: ?IOException = None, clock!: Clock = SystemClock(), enablePush!: Bool = false,
        receivePush!: ?Http2PushReception = None) {
        isClient = client
        transport = ScriptedTransport(eofFailure: eofFailure, clock: clock)
        let duplex = HttpDuplex(transport.reader, transport.writer, transport.terminal)
        connection = if (client) {
            Http2Connection.client(duplex, limits: limits, connectionLimits: connectionLimits, pushReception: receivePush)
        }
            else { Http2Connection.server(duplex, limits: limits,
                configuration: Http2ServerConfiguration(connectionLimits: connectionLimits, allowPush: enablePush)) }
    }

    /** Answers one stream from the scripted peer with a HEADERS block. */
    func respond(streamId: Http2StreamId, status: Int64, fields: Array<(String, String)>, endStream!: Bool = true): Unit {
        let encoded = peerEncoder.encode(encodeHttp2ResponseFields(status, fields))
        transport.pushServerBytes(serializeHttp2Frame(Http2Frame(
            Http2FrameHeader(UInt32(encoded.size), Http2FrameType.Headers,
                Http2Flags(raw: if (endStream) { 5u8 } else { 4u8 }), streamId),
            encoded
        )))
    }

    /** Runs one operation on a managed task; pipe I/O needs an active scope. */
    func inScope<T>(body: () -> T): T { spawnScoped(body).await() }

    func start(): Unit {
        // One long-lived scope owns the connection: its reader and writer must
        // outlive the call that started them, so the scope body parks on a
        // latch and is released by `close`.
        let gate = doneGate
        scopeTask = Some(spawnScoped({ =>
            connection.start()
            synchronized(gate) { ready = true; gate.notifyAll() }
            synchronized(gate) {
                while (!reachable) { gate.wait() }
            }
        }))
        synchronized(gate) { while (!ready) { gate.wait() } }
        initial = inScope({ => transport.readClientBytes() })
    }

    func write(stream: Http2Stream, text: String): Int64 {
        inScope({ => stream.output().write(ByteView(text), options: IOOptions()) })
    }

    func push(bytes: Array<Byte>): Unit { inScope({ => transport.pushServerBytes(bytes) }) }


    func respondScoped(streamId: Http2StreamId, status: Int64, fields: Array<(String, String)>, endStream!: Bool = true): Unit {
        inScope({ => respond(streamId, status, fields, endStream: endStream) })
    }

    func nextFrame(kind: Byte): Http2Frame { inScope({ => transport.requireFrame(kind) }) }
    func pauseWriter(): Unit { transport.writerBarrier.pause() }
    func awaitWriter(): Unit { transport.writerBarrier.awaitWrite() }
    func resumeWriter(): Unit { transport.writerBarrier.resume() }

    func waitForTermination(): Unit {
        let deadline = SystemClock().now() + Duration.second * 5
        while (!isClosedPhase(connection.phase)) {
            if (deadline - SystemClock().now() <= Duration.Zero) {
                throw IllegalStateException("HTTP/2 connection did not terminate")
            }
            sleep(Duration.millisecond)
        }
    }

    func waitForPeerSettings(): Unit {
        let ack = inScope({ => transport.requireFrame(4u8) })
        if (!ack.header.flags.isAck()) { throw IllegalStateException("non-ACK peer settings reply") }
    }

    /** Becomes the scripted peer for the first exchange. */
    func handshake(): Unit {
        if (isClient) {
            push(serializeHttp2Frame(encodeHttp2Settings([])))
        } else {
            let preface = http2ClientPreface()
            let settings = serializeHttp2Frame(encodeHttp2Settings([]))
            let combined = ArrayList<Byte>()
            for (byte in preface) { combined.add(byte) }
            for (byte in settings) { combined.add(byte) }
            push(combined.toArray())
        }
        waitForPeerSettings()
    }


    func close(): Unit {
        try {
            inScope({ => connection.abort() })
        } finally {
            synchronized(doneGate) { reachable = true; doneGate.notifyAll() }
            inScope({ => transport.closePipes() })
            if (let Some(task) <- scopeTask) { task.await() }
        }
    }
}

/** A writable/readable pair standing in for the transport directions. */
@When[test]
private func isPreface(value: Http2ConnectionPhase): Bool {
    match (value) { case Http2ConnectionPhase.Preface => true; case _ => false }
}

@When[test]
private func isOpenPhase(value: Http2ConnectionPhase): Bool {
    match (value) { case Http2ConnectionPhase.Open => true; case _ => false }
}

@When[test]
private func isClosedPhase(value: Http2ConnectionPhase): Bool {
    match (value) { case Http2ConnectionPhase.Closed => true; case _ => false }
}

@When[test]
private func isResetRaceWriterOpen(value: Http2WriteSchedulerState): Bool {
    match (value) { case Http2WriteSchedulerState.Open => true; case _ => false }
}

@When[test]
class ScriptedTransport {
    let reader: DirectReader
    private let inboundWriter: DirectPipeWriter
    private let outboundReader: DirectPipeReader
    private let outboundWriter: DirectPipeWriter
    let terminal: ScriptedTerminal
    let writerBarrier: ScriptedWriteBarrier
    private let parser = Http2FrameParser()
    private let readyFrames = ArrayList<Http2Frame>()

    init(eofFailure!: ?IOException = None, clock!: Clock = SystemClock()) {
        let (clientSideReader, clientSideWriter) = pipeDirectOnClock(65536, clock)
        outboundReader = clientSideReader
        outboundWriter = clientSideWriter
        let (peerSideReader, peerSideWriter) = pipeDirectOnClock(65536, clock)
        reader = if (let Some(failure) <- eofFailure) { H2EofFailureReader(peerSideReader, failure) }
            else { peerSideReader }
        inboundWriter = peerSideWriter
        let barrier = ScriptedWriteBarrier(clientSideWriter)
        writerBarrier = barrier
        terminal = ScriptedTerminal({ => barrier.resume(); peerSideWriter.close() },
            { => barrier.resume(); peerSideWriter.abort() })
    }

    prop writer: DirectWriter { get() { writerBarrier } }

    func finishPeerInput(): Unit { inboundWriter.close() }

    func pushServerBytes(bytes: Array<Byte>) {
        var offset: Int64 = 0
        while (offset < bytes.size) {
            let count = inboundWriter.write(ByteView(bytes.slice(offset, bytes.size - offset)), options: IOOptions())
            if (count <= 0) { break }
            offset += count
        }
    }

    /**
     * Reads whatever the client has written so far. The pipe read blocks until
     * at least one byte arrives, so a caller must only ask after a write.
     */
    func readClientBytes(): Array<Byte> {
        let buffer = Array<Byte>(65536, repeat: 0u8)
        let count = outboundReader.read(buffer, options: IOOptions())
        if (count <= 0) { return Array<Byte>() }
        buffer[0..count]
    }

    /** Read and retain complete frames even when a read crosses a frame boundary. */
    func nextFrame(): Http2Frame {
        while (readyFrames.isEmpty()) {
            let bytes = readClientBytes()
            if (bytes.isEmpty()) { throw IllegalStateException("peer ended before expected HTTP/2 frame") }
            for (frame in parser.feed(bytes)) { readyFrames.add(frame) }
        }
        readyFrames.remove(at: 0)
    }

    func requireFrame(kind: Byte): Http2Frame {
        let next = nextFrame()
        if (http2FrameTypeCode(next.header.frameType) == kind) { return next }
        // A stream HEADERS or earlier control frame may precede the requested reply.
        requireFrame(kind)
    }

    func dataFramesFor(streamId: Http2StreamId, count: Int64): Array<String> {
        Array<String>(count, { _ =>
            let frame = requireFrame(0u8)
            if (frame.header.streamId.value != streamId.value) { throw IllegalStateException("wrong DATA stream") }
            String.fromUtf8(frame.payload)
        })
    }

    func closePipes(): Unit {
        try { inboundWriter.abort() } catch (_: Exception) {}
        try { outboundWriter.abort() } catch (_: Exception) {}
    }
}

@When[test]
private class H2EofFailureReader <: DirectReader {
    private let input: DirectReader
    private let failure: IOException
    init(input: DirectReader, failure: IOException) { this.input = input; this.failure = failure }
    public prop clock: Clock { get() { input.clock } }
    public func read(destination: Array<Byte>, options!: IOOptions): Int64 {
        let count = input.read(destination, options: options)
        if (count == 0) { throw failure }
        count
    }
}

@When[test]
class ScriptedWriteBarrier <: DirectWriter {
    private let target: DirectWriter
    private let gate = Monitor()
    private var paused = false
    private var arrived = false
    private var transform: ?(DirectWriter, ByteView, IOOptions) -> Int64 = None

    init(target: DirectWriter) { this.target = target }
    public prop clock: Clock { get() { target.clock } }

    func pause(): Unit { synchronized(gate) { paused = true; arrived = false } }
    func resume(): Unit { synchronized(gate) { paused = false; gate.notifyAll() } }
    func awaitWrite(): Unit { synchronized(gate) { while (!arrived) { gate.wait() } } }
    func intercept(body: (DirectWriter, ByteView, IOOptions) -> Int64): Unit {
        synchronized(gate) { transform = Some(body) }
    }

    public func write(bytes: ByteView, options!: IOOptions): Int64 {
        let selected = synchronized(gate) {
            arrived = true
            gate.notifyAll()
            while (paused) { gate.wait() }
            transform
        }
        if (let Some(attempt) <- selected) { return attempt(target, bytes, options) }
        target.write(bytes, options: options)
    }
}

@When[test]
class ScriptedTerminal <: DirectResource {
    private let gate = Monitor()
    private var closeCount: Int64 = 0
    private var closeRetired = false
    private var refuseClose: ?IOException = None
    private var abortRetired = false
    private var refuseAbort: ?IOException = None
    private var abortObserver: ?() -> Unit = None
    public let abortCalls = AtomicInt64(0)
    public let clockValue: Clock = SystemClock()
    private let stop: () -> Unit
    private let discard: () -> Unit
    init(stop: () -> Unit, discard: () -> Unit) {
        this.stop = stop
        this.discard = discard
    }

    public prop clock: Clock { get() { clockValue } }
    prop closeCalls: Int64 { get() { synchronized(gate) { closeCount } } }

    public func close(options!: IOOptions): Unit {
        let refusal = synchronized(gate) {
            closeCount++
            let pending = refuseClose
            refuseClose = None
            pending
        }
        if (let Some(error) <- refusal) { throw error }
        stop()
        synchronized(gate) { closeRetired = true }
    }

    func refuseNextClose(error: IOException): Unit { synchronized(gate) { refuseClose = Some(error) } }
    func refuseNextAbort(error: IOException): Unit { synchronized(gate) { refuseAbort = Some(error) } }
    func awaitPhysicalAbort(): Unit { synchronized(gate) { while (!abortRetired) { gate.wait() } } }
    func beforeAbort(callback: () -> Unit): Unit { synchronized(gate) { abortObserver = Some(callback) } }

    public func abort(): Unit {
        let _ = abortCalls.fetchAdd(1)
        let (refusal, observer) = synchronized(gate) {
            let pending = refuseAbort
            let callback = abortObserver
            refuseAbort = None
            abortObserver = None
            (pending, callback)
        }
        if (let Some(error) <- refusal) { throw error }
        if (let Some(notify) <- observer) { notify() }
        discard()
        synchronized(gate) { abortRetired = true; gate.notifyAll() }
    }

    public func isClosed(): Bool { synchronized(gate) { closeRetired || abortRetired } }
}

@When[test]
@Test
class Http2ConnectTest {
    @TestCase
    func extendedRequiresTheServerSettingAndHandsOffTheOriginalLogicalStream(): Unit {
        let f = ConnectionFixture(true)
        try {
            f.start(); f.handshake()
            let target = Http2ConnectTarget.Extended("http://example.test/duplex", "example-protocol")
            let _ = @AssertThrows[IllegalStateException](f.connection.connect(target))
            f.push(serializeHttp2Frame(encodeHttp2Settings([Http2Setting(Http2SettingId.EnableConnectProtocol, 1u32)])))
            let ack = f.inScope({ => f.transport.nextFrame() })
            @Expect(decodeHttp2Settings(ack).acknowledgement)
            let stop = CancellationSource()
            let pending = spawnScoped { f.connection.connect(target, options: IOOptions(token: stop.token)) }
            let request = f.inScope({ => f.transport.nextFrame() })
            @Expect(request.header.streamId.value, 1u32)
            @Expect(!request.header.flags.isEndStream())
            @Expect(f.connection.acceptedStreams().isEmpty())
            let fields = HpackDecoder().decode(request.payload)
            @Expect(fields.size, 5)
            let head = validateHttp2RequestHead(fields, request.header.streamId, extendedConnectEnabled: true)
            @Expect(head.protocol, Some("example-protocol"))
            @Expect(head.path, "/duplex")
            f.respondScoped(request.header.streamId, 103, [], endStream: false)
            @Expect(f.connection.acceptedStreams().isEmpty())
            f.respondScoped(request.header.streamId, 204, [("content-length", "ignored-for-tunnel")], endStream: false)
            let stream = match (pending.await()) {
                case Http2ConnectResult.Connected(stream) => stream
                case _ => throw IllegalStateException("extended CONNECT was rejected")
            }
            let owners = f.connection.acceptedStreams()
            @Expect(owners.size, 1)
            @Expect(refEq(owners[0], stream))
            stop.cancel()
            @Expect(stream.awaitResponse().informational, 1)
            @Expect(f.write(stream, "send"), 4)
            @Expect(f.inScope({ => f.transport.dataFramesFor(stream.id, 1) }), ["send"])
            pushH2Data(f, stream.id, "reply", end: true)
            let out = Array<Byte>(5, repeat: 0)
            @Expect(stream.reader().read(out, options: IOOptions()), 5)
            @Expect(String.fromUtf8(out), "reply")
            @Expect(stream.reader().read(out, options: IOOptions()), 0)
            @Expect(f.write(stream, "again"), 5)
            f.inScope({ => stream.endLocalStream(); stream.close() })
        } finally { f.close() }
    }

    @TestCase
    func rejectedOrdinaryConnectClosesOnlyTheRequestAndRetainsBodyAndTrailers(): Unit {
        let f = ConnectionFixture(true)
        try {
            f.start(); f.handshake()
            let pending = spawnScoped { f.connection.connect(Http2ConnectTarget.Authority("[::1]:8443")) }
            let request = f.inScope({ => f.transport.nextFrame() })
            let fields = HpackDecoder().decode(request.payload)
            @Expect(fields.size, 2)
            @Expect(fields[0].name == ":method" && fields[0].value == "CONNECT")
            @Expect(fields[1].name == ":authority" && fields[1].value == "[::1]:8443")
            f.respondScoped(request.header.streamId, 407, [("content-length", "3")], endStream: false)
            let fin = f.inScope({ => f.transport.nextFrame() })
            @Expect(fin.header.streamId.value, request.header.streamId.value)
            @Expect(http2FrameTypeCode(fin.header.frameType), 0u8)
            @Expect(fin.header.flags.isEndStream() && fin.payload.isEmpty())
            let rejected = match (pending.await()) {
                case Http2ConnectResult.Rejected(stream) => stream
                case _ => throw IllegalStateException("407 unexpectedly transferred a tunnel")
            }
            pushH2Data(f, rejected.id, "why")
            let block = HpackEncoder().encode([HpackFieldEncoding(HpackHeaderField("x-final", "done"))])
            f.push(serializeHttp2Frame(Http2Frame(Http2FrameHeader(UInt32(block.size), Http2FrameType.Headers,
                Http2Flags(raw: 5u8), rejected.id), block)))
            f.push(serializeHttp2Frame(encodeHttp2RstStream(rejected.id, Http2ErrorCode.NoError)))
            let body = Array<Byte>(3, repeat: 0)
            @Expect(rejected.reader().read(body, options: IOOptions()), 3)
            @Expect(String.fromUtf8(body), "why")
            @Expect(rejected.reader().read(body, options: IOOptions()), 0)
            @Expect(rejected.trailers.getOrThrow().first("x-final"), Some("done"))
            f.inScope({ => rejected.close() })
        } finally { f.close() }
    }

    @TestCase
    func resetAfterCompleteRejectionDoesNotWaitForARequestEndBehindTheWriter(): Unit {
        let f = ConnectionFixture(true)
        let barrier = f.transport.writerBarrier
        try {
            f.start(); f.handshake()
            let pending = spawnScoped { f.connection.connect(Http2ConnectTarget.Authority("example.test:443")) }
            let id = f.inScope({ => f.transport.nextFrame() }).header.streamId
            barrier.pause()
            f.push(serializeHttp2Frame(encodeHttp2Ping(Array<Byte>(8, repeat: 7u8))))
            barrier.awaitWrite()
            f.respondScoped(id, 407, [("content-length", "3")], endStream: false)
            pushH2Data(f, id, "why", end: true)
            f.push(serializeHttp2Frame(encodeHttp2RstStream(id, Http2ErrorCode.NoError)))
            let rejected = match (pending.await()) {
                case Http2ConnectResult.Rejected(stream) => stream
                case _ => throw IllegalStateException("complete 407 did not survive NO_ERROR")
            }
            barrier.resume()
            let ack = f.inScope({ => f.transport.nextFrame() })
            @Expect(decodeHttp2Ping(ack).ack)
            let sibling = f.inScope({ =>
                f.connection.openRequest("GET", "http", "example.test", "/sibling", endStreamOnHeaders: true)
            })
            let headers = f.inScope({ => f.transport.nextFrame() })
            @Expect(http2FrameTypeCode(headers.header.frameType), 1u8)
            @Expect(headers.header.streamId.value, sibling.id.value)
            @Expect(sibling.id.value, 3u32)
            f.respondScoped(sibling.id, 204, [], endStream: true)
            @Expect(sibling.awaitResponse().status, 204)
            let body = Array<Byte>(3, repeat: 0)
            @Expect(rejected.reader().read(body, options: IOOptions()), 3)
            @Expect(String.fromUtf8(body), "why")
            @Expect(rejected.reader().read(body, options: IOOptions()), 0)
            f.inScope({ => rejected.close(); sibling.close() })
        } finally {
            barrier.resume()
            f.close()
        }
    }

    @TestCase
    func malformedConnectConsumesOnlyItsStreamAndSharedHeaderCompressionStillWorks(): Unit {
        let f = ConnectionFixture(false)
        try {
            f.start(); f.handshake()
            let encoder = HpackEncoder()
            let common = HpackFieldEncoding(HpackHeaderField("x-share", "shared"))
            let malformed = encoder.encode([HpackFieldEncoding(HpackHeaderField(":method", "CONNECT")),
                HpackFieldEncoding(HpackHeaderField(":authority", "example.test")), common])
            f.push(serializeHttp2Frame(Http2Frame(Http2FrameHeader(UInt32(malformed.size), Http2FrameType.Headers,
                Http2Flags(raw: 4u8), Http2StreamId(1u32)), malformed)))
            let reset = f.inScope({ => f.transport.nextFrame() })
            @Expect(reset.header.streamId.value, 1u32)
            @Expect(http2ErrorCodeToWire(decodeHttp2RstStream(reset)), 1u32)
            pushH2Data(f, Http2StreamId(1u32), "late", end: true)
            let precise = encoder.encode(encodeHttp2RequestFields("GET", "http", "example.test", "/", [("x-share", "shared")]))
            f.push(serializeHttp2Frame(Http2Frame(Http2FrameHeader(UInt32(precise.size), Http2FrameType.Headers,
                Http2Flags(raw: 5u8), Http2StreamId(3u32)), precise)))
            let stream = f.connection.acceptRequest()
            @Expect(stream.id.value, 3u32)
            @Expect(stream.awaitRequest().fields.first("x-share"), Some("shared"))
            f.inScope({ => f.connection.sendResponseHead(stream, 200, endStreamOnHeaders: true); stream.close() })
        } finally { f.close() }
    }

    @TestCase
    func connectServerRejectsEarlyDataAndInvalidFramingWithoutCommittingAHead(): Unit {
        let f = ConnectionFixture(false)
        try {
            f.start(); f.handshake()
            let id = Http2StreamId(1u32)
            let block = HpackEncoder().encode(encodeHttp2RequestFields("CONNECT", "", "example.test:443", "", []))
            f.push(serializeHttp2Frame(Http2Frame(Http2FrameHeader(UInt32(block.size), Http2FrameType.Headers,
                Http2Flags(raw: 4u8), id), block)))
            let stream = f.connection.acceptRequest()
            let _ = @AssertThrows[IllegalStateException](f.write(stream, "early"))
            let _ = @AssertThrows[IllegalStateException](stream.endLocalStream())
            let _ = @AssertThrows[IllegalArgumentException](
                f.connection.sendInformational(stream, 103, regular: [("Content-Length", "0")]))
            let _ = @AssertThrows[IllegalArgumentException](
                f.connection.sendResponseHead(stream, 407, regular: [("Content-Length", "1, 2")]))
            let _ = @AssertThrows[IllegalArgumentException](
                f.connection.sendResponseHead(stream, 407, regular: [("Content-Length", "3")], endStreamOnHeaders: true))
            f.inScope({ => f.connection.sendResponseHead(stream, 407, regular: [("content-length", "3")]) })
            let _ = @AssertThrows[IllegalArgumentException](f.write(stream, "over"))
            @Expect(f.write(stream, "wh"), 2)
            let _ = @AssertThrows[IllegalStateException](stream.endLocalStream())
            @Expect(f.write(stream, "y"), 1)
            let _ = @AssertThrows[IllegalArgumentException](f.write(stream, "!"))
            let head = f.inScope({ => f.transport.nextFrame() })
            @Expect(http2FrameTypeCode(head.header.frameType), 1u8)
            @Expect(validateHttp2ResponseHead(HpackDecoder().decode(head.payload), id).status, 407)
            @Expect(f.inScope({ => f.transport.dataFramesFor(id, 2) }), ["wh", "y"])
            f.inScope({ => stream.endLocalStream(); stream.close() })
            let fin = f.inScope({ => f.transport.nextFrame() })
            @Expect(fin.header.streamId.value, id.value)
            @Expect(fin.header.flags.isEndStream() && fin.payload.isEmpty())
        } finally { f.close() }
    }

    @TestCase
    func server205PublishesEmptyEndButNeverAcceptsResponseBodyBytes(): Unit {
        let f = ConnectionFixture(false)
        try {
            f.start(); f.handshake()
            let id = Http2StreamId(1u32)
            let block = HpackEncoder().encode(encodeHttp2RequestFields("GET", "http", "example.test", "/", []))
            f.push(serializeHttp2Frame(Http2Frame(Http2FrameHeader(UInt32(block.size), Http2FrameType.Headers,
                Http2Flags(raw: 5u8), id), block)))
            let stream = f.connection.acceptRequest()
            f.inScope({ => f.connection.sendResponseHead(stream, 205) })
            let _ = @AssertThrows[IllegalArgumentException](f.write(stream, "x"))
            f.inScope({ => stream.endLocalStream() })
            let head = f.inScope({ => f.transport.nextFrame() })
            @Expect(validateHttp2ResponseHead(HpackDecoder().decode(head.payload), id).status, 205)
            let end = f.inScope({ => f.transport.nextFrame() })
            @Expect(end.header.streamId.value, id.value)
            @Expect(end.header.flags.isEndStream() && end.payload.isEmpty())
            f.inScope({ => stream.close() })
        } finally { f.close() }
    }

    @TestCase
    func resetUnblocksServerDataAndFinWaitersBeforeTheSharedWriterResumes(): Unit {
        for (write in [false, true]) {
            let registration = H2PublicationGate()
            let clock = H2PublicationClock({ => () }, onSchedule: { => registration.enter() })
            let f = ConnectionFixture(false, clock: clock)
            let barrier = f.transport.writerBarrier
            try {
                f.start(); f.handshake()
                let peer = HpackEncoder()
                let first = pushServerGet(f, peer, 1u32)
                barrier.pause()
                f.push(serializeHttp2Frame(encodeHttp2Ping(Array<Byte>(8, repeat: 7u8))))
                barrier.awaitWrite()
                f.inScope({ => f.connection.sendResponseHead(first, 200) })
                let options = IOOptions(deadline: clock.now() + Duration.second * 10)
                let waiting = spawnScoped {
                    if (write) { let _ = first.output().write(ByteView("no-body"), options: options) }
                    else { first.endLocalStream(options: options) }
                }
                registration.awaitEntry()
                f.push(serializeHttp2Frame(encodeHttp2RstStream(first.id, Http2ErrorCode.Cancel)))
                let sibling = pushServerGet(f, peer, 3u32)
                registration.release()
                let stopped = @AssertThrows[IOException](waiting.await())
                @Expect(stopped.kind == IOErrorKind.BrokenPipe && stopped.transferred == 0)
                f.inScope({ => first.close() })
                barrier.resume()
                @Expect(decodeHttp2Ping(f.inScope({ => f.transport.nextFrame() })).ack)
                @Expect(f.inScope({ => f.transport.nextFrame() }).header.streamId.value, first.id.value)
                f.inScope({ => f.connection.sendResponseHead(sibling, 204, endStreamOnHeaders: true) })
                let head = f.inScope({ => f.transport.nextFrame() })
                @Expect(head.header.streamId.value, sibling.id.value)
                @Expect(head.header.flags.isEndStream())
                f.inScope({ => sibling.close() })
            } finally {
                registration.release()
                barrier.resume()
                f.close()
            }
        }
    }

    private func pushServerGet(f: ConnectionFixture, peer: HpackEncoder, value: UInt32): Http2Stream {
        let id = Http2StreamId(value)
        let block = peer.encode(encodeHttp2RequestFields("GET", "http", "example.test", "/", []))
        f.push(serializeHttp2Frame(Http2Frame(Http2FrameHeader(UInt32(block.size), Http2FrameType.Headers,
            Http2Flags(raw: 5u8), id), block)))
        f.connection.acceptRequest()
    }

    @TestCase
    func interimLengthIsStreamLocalAnd205CanEndWithEmptyData(): Unit {
        let f = ConnectionFixture(true)
        try {
            f.start(); f.handshake()
            let malformed = f.connection.openRequest("GET", "http", "example.test", "/malformed", endStreamOnHeaders: true)
            let sibling = f.connection.openRequest("GET", "http", "example.test", "/205", endStreamOnHeaders: true)
            f.respondScoped(malformed.id, 103, [("content-length", "0")], endStream: false)
            let _ = @AssertThrows[IOException](malformed.awaitResponse())
            let reset = f.inScope({ => f.transport.requireFrame(3u8) })
            @Expect(reset.header.streamId.value, malformed.id.value)
            @Expect(http2ErrorCodeToWire(decodeHttp2RstStream(reset)), 1u32)
            f.respondScoped(sibling.id, 205, [("content-length", "0")], endStream: false)
            @Expect(sibling.awaitResponse().status, 205)
            pushH2Data(f, sibling.id, "", end: true)
            @Expect(sibling.reader().read(Array<Byte>(1, repeat: 0), options: IOOptions()), 0)
            f.inScope({ => sibling.close() })
        } finally { f.close() }
    }
}

@When[test]
private func pushH2Data(f: ConnectionFixture, id: Http2StreamId, text: String, end!: Bool = false): Unit {
    let payload = ByteView(text).toArray()
    f.push(serializeHttp2Frame(Http2Frame(Http2FrameHeader(UInt32(payload.size), Http2FrameType.Data,
        Http2Flags(raw: if (end) { 1u8 } else { 0u8 }), id), payload)))
}

@When[test]
@Test
class Http2DisabledPushTest {
    @TestCase
    func refusingAnInFlightPromiseAfterParentResetKeepsSharedHpackAndSiblingProgress(): Unit {
        let f = ConnectionFixture(true)
        try {
            f.start(); f.handshake()
            let parent = f.connection.openRequest("GET", "http", "example.test", "/parent", endStreamOnHeaders: true)
            let sibling = f.connection.openRequest("GET", "http", "example.test", "/sibling", endStreamOnHeaders: true)
            for (id in [parent.id.value, sibling.id.value]) {
                @Expect(f.inScope({ => f.transport.nextFrame() }).header.streamId.value, id)
            }
            let encoder = HpackEncoder()
            let promised = encoder.encode(encodeHttp2RequestFields("GET", "http", "example.test", "/early",
                [("x-shared", "from-promise")]))
            let prefix: Array<Byte> = [0u8, 0u8, 0u8, 2u8, promised[0]]
            f.push(testH2Frame(Http2FrameType.PushPromise, parent.id, 0u8, prefix))
            f.connection.resetStream(parent)
            let parentReset = f.inScope({ => f.transport.nextFrame() })
            @Expect(parentReset.header.streamId.value, parent.id.value)
            @Expect(http2ErrorCodeToWire(decodeHttp2RstStream(parentReset)), 8u32)
            f.push(testH2Frame(Http2FrameType.Continuation, parent.id, 4u8, promised[1..promised.size]))
            let refused = f.inScope({ => f.transport.nextFrame() })
            @Expect(refused.header.streamId.value, 2u32)
            @Expect(http2ErrorCodeToWire(decodeHttp2RstStream(refused)), 7u32)
            f.push(serializeHttp2Frame(http2SettingsAck()))
            let response = encoder.encode(encodeHttp2ResponseFields(204, [("x-shared", "from-promise")]))
            f.push(testH2Frame(Http2FrameType.Headers, sibling.id, 5u8, response))
            @Expect(sibling.awaitResponse().fields.first("x-shared"), Some("from-promise"))
            sibling.close()
            parent.close()
        } finally { f.close() }
    }

    @TestCase
    func unsafePreAckPromiseFailsOnlyThePromisedStream(): Unit {
        let f = ConnectionFixture(true)
        try {
            f.start(); f.handshake()
            let parent = f.connection.openRequest("GET", "http", "example.test", "/parent", endStreamOnHeaders: true)
            let _ = f.inScope({ => f.transport.nextFrame() })
            let enc = HpackEncoder()
            let block = enc.encode(encodeHttp2RequestFields("POST", "http", "example.test", "/unsafe", []))
            let payload = Array<Byte>(4 + block.size, { i =>
                if (i < 3) { 0u8 } else if (i == 3) { 2u8 } else { block[i - 4] }
            })
            f.push(testH2Frame(Http2FrameType.PushPromise, parent.id, 4u8, payload))
            let refused = f.inScope({ => f.transport.nextFrame() })
            @Expect(refused.header.streamId.value, 2u32)
            @Expect(http2ErrorCodeToWire(decodeHttp2RstStream(refused)), 1u32)
            f.respondScoped(parent.id, 204, [])
            @Expect(parent.awaitResponse().status, 204)
            let sibling = f.connection.openRequest("GET", "http", "example.test", "/sibling", endStreamOnHeaders: true)
            f.respondScoped(sibling.id, 204, [])
            @Expect(sibling.awaitResponse().status, 204)
            parent.close()
            sibling.close()
        } finally { f.close() }
    }

    @TestCase
    func acknowledgedDisabledPushIsConnectionErrorAndBadHpackHasItsOwnCode(): Unit {
        for (promise in [true, false]) {
            let f = ConnectionFixture(true)
            try {
                f.start(); f.handshake()
                let stream = f.connection.openRequest("GET", "http", "example.test", "/parent", endStreamOnHeaders: true)
                let _ = f.inScope({ => f.transport.nextFrame() })
                f.push(serializeHttp2Frame(http2SettingsAck()))
                if (promise) {
                    f.push(testH2Frame(Http2FrameType.PushPromise, stream.id, 4u8, [0u8, 0u8, 0u8, 2u8]))
                } else {
                    f.push(testH2Frame(Http2FrameType.Headers, stream.id, 5u8, [0x80u8]))
                }
                let terminal = f.inScope({ => f.transport.requireFrame(7u8) })
                let code = if (promise) { 1u32 } else { 9u32 }
                @Expect(http2ErrorCodeToWire(decodeHttp2GoAway(terminal).errorCode), code)
                let _ = @AssertThrows[IOException](stream.awaitResponse())
                stream.close()
            } finally { f.close() }
        }
    }
}

@When[test]
private func testH2Frame(kind: Http2FrameType, id: Http2StreamId, flags: Byte, payload: Array<Byte>): Array<Byte> {
    serializeHttp2Frame(Http2Frame(Http2FrameHeader(UInt32(payload.size), kind, Http2Flags(raw: flags), id), payload))
}

@When[test]
@Test
func retiredPooledWebSocketDoesNotAbortAFullSharedWriterOrKeepItsLease(): Unit {
    let assembly = ScriptedH2Assembly()
    let pool = Http2Client(HttpRoute(assembly), policy: Http2PoolPolicy(maximumConnections: 1,
        maximumConnectionsPerOrigin: 1), connectionLimits: Http2ConnectionLimits(maxPendingWrites: 2u32))
    let url = "http://example.test"
    try {
        let first = spawnScoped { pool.openRequest("${url}/sibling", "GET", endStreamOnHeaders: true) }
        let peer = assembly.awaitWire()
        assembly.handshake(peer, 8u32)
        let sibling = first.await()
        assembly.enableConnect(peer)
        let pending = spawnScoped {
            connectWebSocket(pool, WebSocketHandshakeRequest(HttpOrigin.parse("${url}/ws")), WsH2Mask())
        }
        let connect = spawnScoped { peer.requireFrame(1u8) }.await()
        @Expect(connect.header.streamId.value, 3u32)
        let response = HpackEncoder().encode(encodeHttp2ResponseFields(200, []))
        spawnScoped { peer.pushServerBytes(testH2Frame(Http2FrameType.Headers, connect.header.streamId, 4u8, response)) }.await()
        let session = match (pending.await()) {
            case Http2WebSocketResult.Connected(value) => value
            case _ => throw IllegalStateException("accepted CONNECT was refused")
        }
        peer.writerBarrier.pause()
        try {
            let _ = spawnScoped { pool.openRequest("${url}/active", "GET") }.await()
            peer.writerBarrier.awaitWrite()
            let _ = spawnScoped { pool.openRequest("${url}/pending-1", "GET") }.await()
            let _ = spawnScoped { pool.openRequest("${url}/pending-2", "GET") }.await()
            let _ = @AssertThrows[Http2WriteQueueFullException](spawnScoped {
                pool.openRequest("${url}/over-limit", "GET")
            }.await())
            spawnScoped { session.abort() }.await()
            @Expect(pool.observationSnapshot().streamLeases, 4)
            @Expect(!peer.terminal.isClosed())
            spawnScoped {
                let inFlight = Array<Byte>(16384, repeat: 0xaa)
                for (_ in 0..2) {
                    peer.pushServerBytes(testH2Frame(Http2FrameType.Data, connect.header.streamId, 0u8, inFlight))
                }
                peer.pushServerBytes(testH2Frame(Http2FrameType.Headers, sibling.id, 4u8, response))
            }.await()
            // The sibling HEADERS is processed after the two debits while the
            // original transport write is still paused.
            @Expect(sibling.awaitResponse().status, 200)
        } finally { peer.writerBarrier.resume() }
        let reset = spawnScoped { peer.requireFrame(3u8) }.await()
        @Expect(reset.header.streamId.value, connect.header.streamId.value)
        @Expect(http2ErrorCodeToWire(decodeHttp2RstStream(reset)), 8u32)
        let returned = spawnScoped { peer.requireFrame(8u8) }.await()
        @Expect(returned.header.streamId.isConnection())
        @Expect(decodeHttp2WindowUpdate(returned), 32768u32)
        spawnScoped {
            peer.pushServerBytes(testH2Frame(Http2FrameType.Data, sibling.id, 1u8, "ok".toArray()))
            let bytes = Array<Byte>(2, repeat: 0)
            @Expect(sibling.reader().read(bytes, options: IOOptions()), 2)
            @Expect(bytes, "ok".toArray())
            sibling.close()
            let accepted = pool.openRequest("${url}/still-usable", "GET")
            accepted.close()
        }.await()
        @Expect(assembly.dialCount(), 1)
    } finally { assembly.cleanup(pool) }
}

@When[test]
@Test
class Http2ServerPushTest {
    @TestCase
    func promiseUsesItsParentOnWireAndAReleasedSlotDoesNotRefillTheParentBudget(): Unit {
        let fixture = ConnectionFixture(false, enablePush: true, connectionLimits:
            Http2ConnectionLimits(maxConcurrentPushes: 1u32, maxPushesPerRequest: 1u32))
        try {
            fixture.start(); fixture.handshake()
            let peerEncoder = HpackEncoder()
            let onWire = HpackDecoder()
            let parent = makePushParent(fixture, peerEncoder, 1u32)
            let _ = @AssertThrows[IllegalArgumentException](pushHttp2(fixture.connection, parent, "http://wrong.test/no"))
            let _ = @AssertThrows[IllegalArgumentException](pushHttp2(fixture.connection, parent, "http://example.test/no",
                fields: [("content-length", "2")]))
            let push = pushHttp2(fixture.connection, parent, "http://EXAMPLE.test:80/child")
            let promised = expectPushPromise(fixture, onWire, parent.id, "/child")
            @Expect(promised.value, 2u32)
            @Expect(push.id.value, promised.value)
            @Expect(fixture.connection.acceptedStreams().size, 1)
            let other = makePushParent(fixture, peerEncoder, 3u32)
            let _ = @AssertThrows[Http2StreamLimitException](pushHttp2(fixture.connection, other, "http://example.test/full"))
            fixture.connection.sendResponseHead(other, 204, endStreamOnHeaders: true)
            let siblingHead = fixture.inScope({ => fixture.transport.nextFrame() })
            @Expect(siblingHead.header.streamId.value, other.id.value)
            let _ = onWire.decode(siblingHead.payload)

            fixture.inScope({ => push.sendHead(200, fields: [("content-length", "3")]) })
            let childHead = fixture.inScope({ => fixture.transport.nextFrame() })
            @Expect(childHead.header.streamId.value, 2u32)
            @Expect(validateHttp2ResponseHead(onWire.decode(childHead.payload), push.id).status, 200)
            @Expect(fixture.inScope({ => push.output().write(ByteView("abc"), options: IOOptions()) }), 3)
            fixture.inScope({ => push.finish(); push.close() })
            @Expect(fixture.inScope({ => fixture.transport.dataFramesFor(push.id, 2) }), ["abc", ""])
            let _ = @AssertThrows[Http2StreamLimitException](pushHttp2(fixture.connection, parent, "http://example.test/again"))
            let successor = makePushParent(fixture, peerEncoder, 5u32)
            let next = pushHttp2(fixture.connection, successor, "http://example.test/next")
            @Expect(expectPushPromise(fixture, onWire, successor.id, "/next").value, next.id.value)
            fixture.inScope({ => next.sendHead(204, endStream: true); next.close() })
            let noBody = fixture.inScope({ => fixture.transport.nextFrame() })
            @Expect(noBody.header.streamId.value, next.id.value)
            @Expect(noBody.header.flags.isEndStream())
            @Expect(validateHttp2ResponseHead(onWire.decode(noBody.payload), next.id).status, 204)
        } finally { fixture.close() }
    }

    @TestCase
    func withdrawalBeforeTheFirstPromiseClaimFencesTheSharedWriter(): Unit {
        let fixture = ConnectionFixture(false, enablePush: true)
        let writes = AtomicInt64(0)
        try {
            fixture.start(); fixture.handshake()
            let parent = makePushParent(fixture, HpackEncoder(), 1u32)
            fixture.transport.writerBarrier.intercept({ wire, bytes, options =>
                if (bytes.size >= 9 && bytes[3] == 5u8) { let _ = writes.fetchAdd(1) }
                wire.write(bytes, options: options)
            })
            fixture.transport.writerBarrier.pause()
            fixture.connection.sendInformational(parent, 103)
            fixture.transport.writerBarrier.awaitWrite()
            let _ = pushHttp2(fixture.connection, parent, "http://example.test/never")
            fixture.push(serializeHttp2Frame(encodeHttp2Settings([Http2Setting(Http2SettingId.EnablePush, 0u32)])))
            fixture.waitForTermination()
            fixture.transport.writerBarrier.resume()
            fixture.transport.terminal.awaitPhysicalAbort()
            @Expect(writes.load(), 0)
        } finally { fixture.transport.writerBarrier.resume(); fixture.close() }
    }

    @TestCase
    func parentEndCannotOvertakePromiseWhenDataWouldNormallyWinTheBurst(): Unit {
        let fixture = ConnectionFixture(false, enablePush: true)
        let barrier = fixture.transport.writerBarrier
        try {
            fixture.start(); fixture.handshake()
            let encoder = HpackEncoder()
            let parent = makePushParent(fixture, encoder, 1u32)
            fixture.connection.sendResponseHead(parent, 200)
            let _ = fixture.inScope({ => fixture.transport.nextFrame() })
            barrier.pause()
            let sibling = makePushParent(fixture, encoder, 3u32)
            fixture.connection.sendInformational(sibling, 103)
            barrier.awaitWrite()
            for (_ in 0..10) { fixture.connection.sendInformational(sibling, 103) }
            let pushed = pushHttp2(fixture.connection, parent, "http://example.test/child")
            let ending = spawnScoped({ => parent.endLocalStream() })
            parent.writer.awaitQueuedForTest(minimum: 12)
            barrier.resume()
            for (_ in 0..11) {
                let informational = fixture.inScope({ => fixture.transport.nextFrame() })
                @Expect(informational.header.streamId.value, sibling.id.value)
            }
            let promise = fixture.inScope({ => fixture.transport.nextFrame() })
            let end = fixture.inScope({ => fixture.transport.nextFrame() })
            @Expect(http2FrameTypeCode(promise.header.frameType), 5u8)
            @Expect(promise.header.streamId.value, parent.id.value)
            @Expect(http2FrameTypeCode(end.header.frameType), 0u8)
            @Expect(end.header.streamId.value, parent.id.value)
            @Expect(end.header.flags.isEndStream())
            ending.await()
            pushed.close()
        } finally { barrier.resume(); fixture.close() }
    }

    @TestCase
    func responseHeadersOnReservedLocalPushFailAtConnectionScope(): Unit {
        checkReservedPushHeaders(1)
        checkReservedPushHeaders(129)
    }

    private func checkReservedPushHeaders(fieldCount: Int64): Unit {
        let fixture = ConnectionFixture(false, enablePush: true)
        try {
            fixture.start(); fixture.handshake()
            let encoder = HpackEncoder()
            let parent = makePushParent(fixture, encoder, 1u32)
            let pushed = pushHttp2(fixture.connection, parent, "http://example.test/child")
            let _ = expectPushPromise(fixture, HpackDecoder(), parent.id, "/child")
            // Indexed :status 200 is valid HPACK even when the list is too long.
            let unexpected = Array<Byte>(fieldCount, repeat: 0x88u8)
            fixture.push(testH2Frame(Http2FrameType.Headers, pushed.id, 4u8, unexpected))
            assertPushConnectionError(fixture)
        } finally { fixture.close() }
    }
}

@When[test]
private func makePushParent(fixture: ConnectionFixture, encoder: HpackEncoder, value: UInt32): Http2Stream {
    let id = Http2StreamId(value)
    let block = encoder.encode(encodeHttp2RequestFields("GET", "http", "example.test", "/parent", []))
    fixture.push(testH2Frame(Http2FrameType.Headers, id, 5u8, block))
    let stream = fixture.connection.acceptRequest()
    if (stream.id.value != value) { throw IllegalStateException("wrong promised parent") }
    stream
}

@When[test]
private func expectPushPromise(fixture: ConnectionFixture, decoder: HpackDecoder, parent: Http2StreamId,
    path: String): Http2StreamId {
    let frame = fixture.inScope({ => fixture.transport.nextFrame() })
    if (http2FrameTypeCode(frame.header.frameType) != 5u8 || frame.header.streamId.value != parent.value ||
        !frame.header.flags.isEndHeaders()) { throw IllegalStateException("invalid wire PUSH_PROMISE") }
    let p = frame.payload
    let id = Http2StreamId((UInt32(p[0]) << 24) | (UInt32(p[1]) << 16) | (UInt32(p[2]) << 8) | UInt32(p[3]))
    let promised = validateHttp2RequestHead(decoder.decode(p[4..p.size]), id)
    @Expect(promised.method, "GET")
    @Expect(promised.authority.toAsciiLower(), "example.test")
    @Expect(promised.path, path)
    id
}

@When[test]
@Test
class Http2ClientPushTest {
    @TestCase
    func policySkipsOneOfferAndTransferredPushKeepsParentCancellation(): Unit {
        let observed = AtomicInt64(0)
        let reception = Http2PushReception({ head, _ =>
            let _ = observed.fetchAdd(1)
            head.path != "/reject"
        })
        let fixture = ConnectionFixture(true, receivePush: Some(reception))
        let parentStop = CancellationSource()
        try {
            fixture.start(); fixture.handshake()
            let parent = fixture.connection.openRequest("GET", "http", "example.test", "/", endStreamOnHeaders: true,
                options: IOOptions(token: parentStop.token))
            let sibling = fixture.connection.openRequest("GET", "http", "example.test", "/sibling", endStreamOnHeaders: true)
            let encoder = HpackEncoder()
            sendOffer(fixture, encoder, parent.id, 2u8, "/reject")
            sendOffer(fixture, encoder, parent.id, 4u8, "/owned")
            let head = encoder.encode(encodeHttp2ResponseFields(200, []))
            fixture.push(testH2Frame(Http2FrameType.Headers, Http2StreamId(4u32), 4u8, head))
            fixture.push(testH2Frame(Http2FrameType.Headers, parent.id, 5u8, head))
            @Expect(fixture.inScope({ => parent.awaitResponse().status }), 200)
            parent.close()
            let source = parent.pushes.getOrThrow()
            let child = fixture.inScope({ => source.receive().getOrThrow() })
            @Expect(observed.load(), 2)
            @Expect(child.request.path, "/owned")
            @Expect(child.response.status, 200)
            let rejected = fixture.inScope({ => fixture.transport.requireFrame(3u8) })
            @Expect(rejected.header.streamId.value, 2u32)
            @Expect(fixture.inScope({ => source.receive() }).isNone())
            source.close()
            parentStop.cancel()
            let cancelled = @AssertThrows[IOException](fixture.inScope({ =>
                child.read(Array<Byte>(1, repeat: 0u8), options: IOOptions())
            }))
            @Expect(cancelled.kind == IOErrorKind.Cancelled)
            child.close()
            let closed = fixture.inScope({ => fixture.transport.requireFrame(3u8) })
            @Expect(closed.header.streamId.value, 4u32)
            fixture.push(testH2Frame(Http2FrameType.Headers, sibling.id, 5u8,
                encoder.encode(encodeHttp2ResponseFields(204, []))))
            @Expect(fixture.inScope({ => sibling.awaitResponse().status }), 204)
        } finally { fixture.close() }
    }

    @TestCase
    func blockedTransferredBodyUsesTheOriginalParentStopAndLeavesSiblingsLive(): Unit {
        for (expires in [false, true]) { checkTransferredWait(expires) }
    }

    private func checkTransferredWait(expires: Bool): Unit {
        let parentStop = CancellationSource()
        let manual = ManualClock()
        let waiting = H2PublicationGate()
        let observe = AtomicBool(false)
        let clock = H2PublicationClock({ => () }, source: manual,
            onSchedule: { => if (observe.swap(false)) { waiting.enter() } })
        let due = manual.now() + Duration.second * 5
        let fixture = ConnectionFixture(true, clock: clock, receivePush: Some(Http2PushReception({ _, _ => true })))
        try {
            fixture.start(); fixture.handshake()
            let parent = fixture.connection.openRequest("GET", "http", "example.test", "/", endStreamOnHeaders: true,
                options: IOOptions(token: parentStop.token, deadline: Some(due)))
            let sibling = fixture.connection.openRequest("GET", "http", "example.test", "/sibling", endStreamOnHeaders: true)
            let hpack = HpackEncoder()
            let id = Http2StreamId(2u32)
            sendOffer(fixture, hpack, parent.id, 2u8, "/owned")
            manual.advance(2 * Duration.second)
            let head = hpack.encode(encodeHttp2ResponseFields(200, []))
            fixture.push(testH2Frame(Http2FrameType.Headers, id, 4u8, head))
            fixture.push(testH2Frame(Http2FrameType.Headers, parent.id, 5u8, head))
            let _ = fixture.inScope({ => parent.awaitResponse() })
            parent.close()
            let child = fixture.inScope({ => parent.pushes.getOrThrow().receive().getOrThrow() })
            observe.store(true)
            let reading = spawnScoped({ => child.read(Array<Byte>(1, repeat: 0u8), options: IOOptions()) })
            waiting.awaitEntry()
            try { if (expires) { manual.advance(3 * Duration.second) } else { parentStop.cancel() } }
            finally { waiting.release() }
            let failure = @AssertThrows[IOException](reading.await())
            @Expect(failure.kind == (if (expires) { IOErrorKind.TimedOut } else { IOErrorKind.Cancelled }))
            @Expect(failure.transferred, 0)
            child.close()
            @Expect(fixture.inScope({ => fixture.transport.requireFrame(3u8) }).header.streamId.value, id.value)
            fixture.push(testH2Frame(Http2FrameType.Headers, sibling.id, 5u8,
                hpack.encode(encodeHttp2ResponseFields(204, []))))
            @Expect(fixture.inScope({ => sibling.awaitResponse().status }), 204)
        } finally { waiting.release(); fixture.close() }
    }

    @TestCase
    func aSilentPromisedResponseCannotKeepAnUnclaimedChildAfterItsHeaderDeadline(): Unit {
        let manual = ManualClock()
        let waiting = H2PublicationGate()
        let clock = H2PublicationClock({ => () }, source: manual, onSchedule: waiting.enter)
        let reception = Http2PushReception({ _, _ => true }, responseHeadTimeout: 2 * Duration.second)
        let fixture = ConnectionFixture(true, receivePush: Some(reception), clock: clock)
        try {
            fixture.start(); fixture.handshake()
            let parent = fixture.connection.openRequest("GET", "http", "example.test", "/", endStreamOnHeaders: true)
            let encoder = HpackEncoder()
            sendOffer(fixture, encoder, parent.id, 2u8, "/silent")
            sendOffer(fixture, encoder, parent.id, 4u8, "/healthy")
            let head = encoder.encode(encodeHttp2ResponseFields(200, []))
            fixture.push(testH2Frame(Http2FrameType.Headers, Http2StreamId(4u32), 5u8, head))
            let source = parent.pushes.getOrThrow()
            let receive = spawnScoped({ => source.receive() })
            waiting.awaitEntry()
            try { manual.advance(2 * Duration.second) } finally { waiting.release() }
            let failure = @AssertThrows[IOException](receive.await())
            @Expect(failure.kind == IOErrorKind.TimedOut)
            @Expect(failure.transferred, 0)
            @Expect(fixture.inScope({ => fixture.transport.requireFrame(3u8) }).header.streamId.value, 2u32)
            let second = fixture.inScope({ => source.receive().getOrThrow() })
            @Expect(second.request.path, "/healthy")
            @Expect(second.response.status, 200)
            second.close()
            source.close()
            parent.close()
        } finally { waiting.release(); fixture.close() }
    }

    @TestCase
    func cancelledPushParentsRemainRecognizedUntilTheirPingsAreAcknowledged(): Unit {
        let fixture = ConnectionFixture(true, receivePush: Some(Http2PushReception({ _, _ => true })),
            connectionLimits: Http2ConnectionLimits(maxPendingWrites: 4u32))
        try {
            fixture.start(); fixture.handshake()
            for (index in 0..9) {
                let parent = fixture.connection.openRequest("GET", "http", "example.test", "/", endStreamOnHeaders: true)
                @Expect(fixture.inScope({ => fixture.transport.requireFrame(1u8) }).header.streamId.value, parent.id.value)
                parent.close()
                let reset = fixture.inScope({ => fixture.transport.nextFrame() })
                @Expect(reset.header.streamId.value, parent.id.value)
                @Expect(http2ErrorCodeToWire(decodeHttp2RstStream(reset)), 8u32)
                let fence = decodeHttp2Ping(fixture.inScope({ => fixture.transport.nextFrame() }))
                @Expect(!fence.ack)
                if (index == 0) {
                    fixture.push(serializeHttp2Frame(http2SettingsAck()))
                    sendOffer(fixture, HpackEncoder(), parent.id, 2u8, "/in-flight")
                    let refused = fixture.inScope({ => fixture.transport.nextFrame() })
                    @Expect(refused.header.streamId.value, 2u32)
                    @Expect(http2ErrorCodeToWire(decodeHttp2RstStream(refused)), 7u32)
                }
                fixture.push(serializeHttp2Frame(encodeHttp2Ping(fence.opaqueData, ack: true)))
                let marker = Array<Byte>(8, repeat: UInt8(index))
                fixture.push(serializeHttp2Frame(encodeHttp2Ping(marker)))
                let observed = decodeHttp2Ping(fixture.inScope({ => fixture.transport.nextFrame() }))
                @Expect(observed.ack)
                @Expect(observed.opaqueData, marker)
            }
        } finally { fixture.close() }
    }

    @TestCase
    func gracefulDrainSealsTheEmptyMailboxWithoutStoppingItsParent(): Unit {
        let fixture = ConnectionFixture(true, receivePush: Some(Http2PushReception({ _, _ => true })))
        try {
            fixture.start(); fixture.handshake()
            let parent = fixture.connection.openRequest("GET", "http", "example.test", "/", endStreamOnHeaders: true)
            fixture.connection.shutdown()
            let empty = fixture.inScope({ => parent.pushes.getOrThrow().receive() })
            @Expect(empty.isNone())
            fixture.respondScoped(parent.id, 204, [])
            @Expect(parent.awaitResponse().status, 204)
        } finally { fixture.close() }
    }

    @TestCase
    func windowUpdateOnReservedRemotePushFailsAtConnectionScope(): Unit {
        let fixture = ConnectionFixture(true, receivePush: Some(Http2PushReception({ _, _ => true })))
        try {
            fixture.start(); fixture.handshake()
            let parent = fixture.connection.openRequest("GET", "http", "example.test", "/", endStreamOnHeaders: true)
            let _ = fixture.inScope({ => fixture.transport.requireFrame(1u8) })
            sendOffer(fixture, HpackEncoder(), parent.id, 2u8, "/reserved")
            fixture.push(serializeHttp2Frame(encodeHttp2WindowUpdate(Http2StreamId(2u32), 1u32)))
            assertPushConnectionError(fixture)
        } finally { fixture.close() }
    }

    private func sendOffer(fixture: ConnectionFixture, encoder: HpackEncoder, parent: Http2StreamId,
        id: Byte, target: String): Unit {
        let fields = encodeHttp2RequestFields("GET", "http", "example.test", target, [])
        let block = encoder.encode(fields)
        let promise = Array<Byte>(4 + block.size, repeat: 0u8)
        promise[3] = id
        for (index in 0..block.size) { promise[index + 4] = block[index] }
        fixture.push(testH2Frame(Http2FrameType.PushPromise, parent, 4u8, promise))
    }
}

@When[test]
private func assertPushConnectionError(fixture: ConnectionFixture): Unit {
    let first = fixture.inScope({ => fixture.transport.nextFrame() })
    @Expect(http2FrameTypeCode(first.header.frameType), 7u8)
    @Expect(http2ErrorCodeToWire(decodeHttp2GoAway(first).errorCode), 1u32)
}

@When[test]
@Test
class Http2RetirementReserveTest {
    @TestCase
    func onePendingCreditRepresentsManyRetiredGenerationsWhileWriterIsPaused(): Unit {
        let fixture = ConnectionFixture(false, connectionLimits:
            Http2ConnectionLimits(maxPendingWrites: 2u32, maxConcurrentStreams: 2u32, maxConcurrentPushes: 0u32,
                maxPushesPerRequest: 0u32))
        let barrier = fixture.transport.writerBarrier
        try {
            fixture.start(); fixture.handshake()
            let encoder = HpackEncoder()
            let sibling = makePushParent(fixture, encoder, 1u32)
            barrier.pause()
            fixture.connection.sendInformational(sibling, 103)
            barrier.awaitWrite()
            for (_ in 0..2) { fixture.connection.sendInformational(sibling, 103) }
            for (index in 1..8) {
                let id = Http2StreamId(UInt32(index * 2 + 1))
                let block = encoder.encode(encodeHttp2RequestFields("POST", "http", "example.test", "/retire", []))
                fixture.push(testH2Frame(Http2FrameType.Headers, id, 4u8, block))
                let retiring = fixture.connection.acceptRequest()
                @Expect(retiring.id.value, id.value)
                fixture.push(testH2Frame(Http2FrameType.Data, id, 0u8, [0xa5u8]))
                fixture.push(serializeHttp2Frame(encodeHttp2RstStream(id, Http2ErrorCode.Cancel)))
            }
            let marker = makePushParent(fixture, encoder, 17u32)
            @Expect(marker.id.value, 17u32)
            barrier.resume()
            let credit = fixture.inScope({ => fixture.transport.requireFrame(8u8) })
            @Expect(credit.header.streamId.isConnection())
            @Expect(decodeHttp2WindowUpdate(credit), 7u32)
            fixture.connection.sendResponseHead(sibling, 204, endStreamOnHeaders: true)
            let healthy = fixture.inScope({ => fixture.transport.nextFrame() })
            @Expect(healthy.header.streamId.value, sibling.id.value)
            @Expect(healthy.header.flags.isEndStream())
        } finally { barrier.resume(); fixture.close() }
    }

    @TestCase
    func rejectedPeerHeadHasOneResetSlotEvenBelowTheOrdinaryResetSize(): Unit {
        let fixture = ConnectionFixture(false, connectionLimits: Http2ConnectionLimits(maxPendingWriteBytes: 12u64))
        try {
            fixture.start(); fixture.handshake()
            fixture.push(serializeHttp2Frame(encodeHttp2Settings([Http2Setting(Http2SettingId.HeaderTableSize, 0u32)])))
            fixture.waitForPeerSettings()
            let sibling = makePushParent(fixture, HpackEncoder(), 1u32)
            fixture.push(testH2Frame(Http2FrameType.Headers, Http2StreamId(3u32), 5u8, []))
            let refused = fixture.inScope({ => fixture.transport.nextFrame() })
            @Expect(refused.header.streamId.value, 3u32)
            @Expect(http2ErrorCodeToWire(decodeHttp2RstStream(refused)), 1u32)
            fixture.connection.sendResponseHead(sibling, 200, endStreamOnHeaders: true)
            let finished = fixture.inScope({ => fixture.transport.nextFrame() })
            @Expect(finished.header.streamId.value, sibling.id.value)
            @Expect(finished.header.flags.isEndStream())
        } finally { fixture.close() }
    }

    @TestCase
    func fencedParentAndUnrelatedQueuedResetHoldDistinctWireSlots(): Unit {
        let limits = Http2ConnectionLimits(maxConcurrentStreams: 1u32, maxConcurrentPushes: 1u32,
            maxPushesPerRequest: 1u32)
        let reception = Http2PushReception({ _, _ => true }, maxPendingPerRequest: 1u32)
        let fixture = ConnectionFixture(true, connectionLimits: limits, receivePush: Some(reception))
        let connection = fixture.connection
        try {
            fixture.start()
            fixture.handshake()
            let parent = connection.openRequest("GET", "http", "example.test", "/", endStreamOnHeaders: true)
            let _ = fixture.nextFrame(1u8)
            parent.close()
            let _ = fixture.nextFrame(3u8)
            let fence = decodeHttp2Ping(fixture.nextFrame(6u8))
            let other = connection.openRequest("POST", "http", "example.test", "/other")
            let _ = fixture.nextFrame(1u8)
            fixture.respondScoped(other.id, 204, [])
            @Assert(other.awaitResponse().status, 204)
            fixture.pauseWriter()
            fixture.push(serializeHttp2Frame(encodeHttp2Ping(Array<Byte>(8, repeat: 1u8))))
            fixture.awaitWriter()
            connection.resetStream(other)
            let _ = @AssertThrows[Http2StreamLimitException](
                connection.openRequest("GET", "http", "example.test", "/early"))
            fixture.resumeWriter()
            @Expect(fixture.nextFrame(3u8).header.streamId.value, other.id.value)
            fixture.push(serializeHttp2Frame(encodeHttp2Ping(fence.opaqueData, ack: true)))
            let next = connection.openRequest("GET", "http", "example.test", "/next")
            @Expect(next.id.value, 5u32)
        } finally { fixture.resumeWriter(); fixture.close() }
    }

    @TestCase
    func admittedResetPinsTheLastWireSlotUntilTheWriterClaimsIt(): Unit {
        let fixture = ConnectionFixture(true, connectionLimits: Http2ConnectionLimits(maxConcurrentStreams: 1u32))
        let barrier = fixture.transport.writerBarrier
        try {
            fixture.start(); fixture.handshake()
            fixture.push(serializeHttp2Frame(http2SettingsAck()))
            let first = fixture.connection.openRequest("GET", "http", "example.test", "/before", endStreamOnHeaders: true)
            let _ = fixture.inScope({ => fixture.transport.requireFrame(1u8) })
            barrier.pause()
            let ping = Array<Byte>(8, repeat: 0x2au8)
            fixture.push(serializeHttp2Frame(encodeHttp2Ping(ping)))
            barrier.awaitWrite()
            first.close()
            let _ = @AssertThrows[Http2StreamLimitException](
                fixture.connection.openRequest("GET", "http", "example.test", "/too-early", endStreamOnHeaders: true))
            barrier.resume()
            let ack = decodeHttp2Ping(fixture.inScope({ => fixture.transport.nextFrame() }))
            @Expect(ack.ack && ack.opaqueData == ping)
            let reset = fixture.inScope({ => fixture.transport.nextFrame() })
            @Expect(reset.header.streamId.value, first.id.value)
            @Expect(http2ErrorCodeToWire(decodeHttp2RstStream(reset)), 8u32)
            let after = fixture.connection.openRequest("GET", "http", "example.test", "/after", endStreamOnHeaders: true)
            @Expect(after.id.value, 3u32)
            fixture.respondScoped(after.id, 204, [])
            @Expect(after.awaitResponse().status, 204)
            after.close()
        } finally { barrier.resume(); fixture.close() }
    }
}

@When[test]
private class ThrowingHttp2Body <: DirectReader {
    private let source: Clock
    private let gate = Monitor()
    private var delivered = false
    private var waiting = false
    private var cancelled = false

    init(clock: Clock) { source = clock }
    public prop clock: Clock { get() { source } }

    public func read(target: Array<Byte>, options!: IOOptions): Int64 {
        if (!delivered) {
            delivered = true
            ByteView("abc").copyTo(target)
            return 3
        }
        let registered = options.token.subscribe({ =>
            synchronized(gate) { cancelled = true; gate.notifyAll() }
            throw IllegalStateException("borrowed source stop callback failed after signaling its waiter")
        })
        try {
            synchronized(gate) {
                waiting = true
                gate.notifyAll()
                while (!cancelled) { gate.wait() }
                options.checkActive(clock)
                throw IllegalStateException("the source was signaled without cancellation")
            }
        } finally { registered.unsubscribe() }
    }

    func awaitRead(): Unit { synchronized(gate) { while (!waiting) { gate.wait() } } }
    func stopped(): Bool { synchronized(gate) { cancelled } }
}
