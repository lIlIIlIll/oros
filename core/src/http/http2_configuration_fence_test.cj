/*
 * Combined configuration authority at the HTTP/2 commit points.
 *
 * Every case drives a real `Http2Connection` over the public `DirectPipe`
 * transport, or the real `Http2WriteScheduler`, so the assertions are about
 * bytes that did or did not reach the wire and about queue/HPACK/stream
 * accounting. The scripted authority is read before the first preface byte and
 * again at the final header commit; nothing here inspects internal state to
 * decide whether a stop was honoured.
 *
 * The stop is published on its source while its notification is still held,
 * so a check that relied on a wake subscription would pass spuriously.
 * Publication therefore precedes notification in every case.
 */
package oros.http

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.{CancellationPublication, CancellationSource, CancellationToken, ScopeTask, spawnScoped}
@When[test]
import oros.http.h2.{
    HpackDecoder,
    HpackEncoder,
    HpackFieldEncoding,
    HpackHeaderField,
    Http2ConnectionRole,
    Http2Flags,
    Http2FlowController,
    Http2Frame,
    Http2FrameHeader,
    Http2FrameParser,
    Http2FrameType,
    Http2StreamId,
    Http2StreamRegistry,
    encodeHttp2Settings,
    serializeHttp2Frame,
    http2FrameTypeCode
}
@When[test]
import oros.io.{
    DirectMemoryStream,
    DirectPipeReader,
    DirectPipeWriter,
    DirectReader,
    DirectResource,
    DirectWriter,
    IOErrorKind,
    IOException,
    IOOptions,
    pipeDirectOnClock
}
@When[test]
import oros.time.{Clock, SystemClock}
@When[test]
import std.collection.ArrayList
@When[test]
import std.sync.{AtomicBool, AtomicInt64, Monitor}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
@Test
class Http2ConfigurationFenceTest {
    /* A pooled preface is denied before its first byte, so the transport never
     * receives the magic and no protocol task is published. */
    @TestCase
    func revokedAuthorityDeniesThePooledPrefaceBeforeAnyByte(): Unit {
        let authority = FenceSwitch()
        let wire = FenceWire()
        let connection = Http2Connection.client(HttpDuplex(wire, wire, wire))
        authority.revoke()
        let (kind, transferred) = spawnScoped({ =>
            let failure = @AssertThrows[IOException](connection.startPooled(IOOptions(), authority.fence))
            finishQuietly(connection)
            (failure.kind, failure.transferred)
        }).await()
        @Expect(kind, IOErrorKind.Closed)
        @Expect(transferred, 0)
        @Expect(wire.writeCalls.load(), 0)
        @Expect(wire.bytesWritten.load(), 0)
        @Expect(!connection.isRunning)
    }

    /* A stop published after the accepted prefix keeps exactly that prefix:
     * the preface is on the wire, no reader/writer task exists, and the
     * refusal reports the progress it actually made. */
    @TestCase
    func authorityPublishedAfterThePrefixKeepsExactlyThatProgress(): Unit {
        let authority = FenceSwitch()
        let wire = FenceWire(afterFirstWrite: { => authority.revoke() })
        let connection = Http2Connection.client(HttpDuplex(wire, wire, wire))
        let (kind, transferred) = spawnScoped({ =>
            let failure = @AssertThrows[IOException](connection.startPooled(IOOptions(), authority.fence))
            finishQuietly(connection)
            (failure.kind, failure.transferred)
        }).await()
        @Expect(kind, IOErrorKind.Closed)
        // The refusal reports exactly the bytes the transport accepted, and the
        // preface is the only thing that ever reached it.
        @Expect(transferred, wire.bytesWritten.load())
        @Expect(transferred > 0)
        @Expect(wire.writeCalls.load(), 1)
        @Expect(!connection.isRunning)
    }

    @TestCase
    func originalStopAfterAShortPrefaceWriteKeepsOnlyItsAcceptedPrefix(): Unit {
        for (dns in [true, false]) {
            for (deliverWake in [false, true]) {
                let authority = FenceSwitch()
                let fence = if (dns) { authority.dnsOnlyFence } else { authority.tlsOnlyFence }
                let prefix = 11
                let wire = FenceWire(maximumWrite: prefix, afterFirstWrite: { =>
                    if (dns) {
                        @Assert(authority.publishDns())
                        if (deliverWake) { authority.deliverDns() }
                    } else {
                        @Assert(authority.publishTls())
                        if (deliverWake) { authority.deliverTls() }
                    }
                })
                let connection = Http2Connection.client(HttpDuplex(wire, wire, wire))
                let (failure, abortedByStart) = spawnScoped { =>
                    try {
                        let refused = fence.withWake(IOOptions(), { active =>
                            @AssertThrows[IOException](connection.startPooled(active, fence))
                        })
                        (refused, wire.isClosed())
                    } finally { finishQuietly(connection) }
                }.await()
                let expected = if (deliverWake) { IOErrorKind.Cancelled } else { IOErrorKind.Closed }
                @Expect(failure.kind, expected)
                @Expect(failure.transferred, prefix)
                @Expect(wire.writeCalls.load(), 1)
                @Expect(wire.bytesWritten.load(), prefix)
                @Expect(!connection.isRunning && abortedByStart)
            }
        }
    }

    /* The reused-header commit reads the original authority. A stop published
     * before the open leaves no HEADERS byte, no registered stream and no
     * staged header slot; the committed control still publishes one head. */
    @TestCase
    func unstagedFinalCommitReadsTheOriginalAuthority(): Unit {
        for (revoked in [false, true]) { verifyUnstagedCommit(revoked) }
    }

    private func verifyUnstagedCommit(revoked: Bool): Unit {
        // The connection starts scoped protocol tasks and its abort path needs
        // a scope, so the whole scenario runs on one managed task.
        spawnScoped({ => runUnstagedCommit(revoked) }).await()
    }

    private func runUnstagedCommit(revoked: Bool): Unit {
        let authority = FenceSwitch()
        let peer = FencePeer()
        let hold = FenceHold()
        let connection = Http2Connection.client(HttpDuplex(peer.reader, peer.writer, peer.terminal))
        var started: ?ScopeTask<Unit> = None
        try {
            peer.beginHandshake()
            started = Some(spawnScoped({ =>
                connection.start()
                connection.awaitReady()
                hold.await()
            }))
            peer.awaitHandshakeAck()
            let refusedPath = "/refused"
            let refused = Http2OutgoingRequest("GET", encodeHttp2RequestFields("GET", "http", "example.test",
                refusedPath, []), true)
            if (revoked) { authority.revoke() }
            if (revoked) {
                let failure = @AssertThrows[IOException](connection.tryOpenPooledRequest(refused, IOOptions(),
                    authority: Some(authority.fence)))
                @Expect(failure.kind, IOErrorKind.Closed)
                @Expect(failure.transferred, 0)
                @Expect(connection.streamRegistryCountForTest(), 0)
                @Expect(connection.preparedHeaderSlotsForTest(), 0)
                // No byte of the refused head may be published later either.
                // A fresh authority opens the next head; the refused attempt
                // left no frame, no HPACK advance and no registered stream.
                let open = FenceSwitch()
                let accepted = Http2OutgoingRequest("GET", encodeHttp2RequestFields("GET", "http", "example.test",
                    "/accepted", []), true)
                let stream = connection.tryOpenPooledRequest(accepted, IOOptions(),
                    authority: Some(open.fence)).getOrThrow()
                // Exact next frame: a refused head that leaked a RST_STREAM or
                // a window update would fail here rather than be skipped.
                let head = peer.nextHead()
                @Expect(head.header.streamId.value, stream.id.value)
                let decoded = HpackDecoder().decode(head.payload)
                var refusedField = false
                for (field in decoded) { if (field.value == refusedPath) { refusedField = true } }
                @Expect(!refusedField)
            } else {
                let stream = connection.tryOpenPooledRequest(refused, IOOptions(),
                    authority: Some(authority.fence)).getOrThrow()
                @Expect(connection.streamRegistryCountForTest(), 1)
                @Expect(peer.nextHead().header.streamId.value, stream.id.value)
            }
        } finally {
            hold.release()
            finishQuietly(connection)
            peer.close()
            if (let Some(task) <- started) { let _ = task.await() }
        }
    }

    /* Staged headers are prepared and sampled, then the original authority is
     * published before the queue commit. The staged batch must vanish without
     * a queue slot, a wire frame or an HPACK advance. */
    @TestCase
    func stagedFinalCommitReadsTheOriginalAuthority(): Unit {
        let clock = SystemClock()
        let wire = DirectMemoryStream()
        let writer = Http2WriteScheduler(wire, clock: clock)
        let encoder = HpackEncoder()
        let authority = FenceSwitch()
        let id = Http2StreamId(1u32)
        let fields = [HpackFieldEncoding(HpackHeaderField("x-fenced", "must-not-appear"))]
        let cutoff = Http2WriteCutoff(IOOptions().withTimeout(Duration.hour, clock), authority: Some(authority.fence))
        let failure = @AssertThrows[IOException](encoder.encodeAndPublish(fields, { block =>
            let batch = writer.prepareHeaderBatch(fenceHeaderBatch(id, block))
            try {
                cutoff.sample(clock)
                authority.revoke()
                writer.publishHeaderBatch(batch, cutoff: Some(cutoff))
            } finally { writer.discardHeaderBatch(batch) }
        }))
        @Expect(failure.kind, IOErrorKind.Closed)
        @Expect(failure.transferred, 0)
        @Expect(writer.pendingWrites, 0)
        // The encoder never committed the refused block: the next head is the
        // first block the peer actually sees.
        let _ = encoder.encodeAndPublish(fields, { block =>
            writer.enqueueTransactionalHeaderBatch(fenceHeaderBatch(id, block)) })
        writer.close()
        let _ = writer.run()
        let frames = Http2FrameParser().feed(wire.takeBytes())
        @Expect(frames.size, 2)
        let block = ArrayList<Byte>()
        for (frame in frames) {
            for (byte in frame.payload) { block.add(byte) }
        }
        let decoded = HpackDecoder().decode(block.toArray())
        @Expect(decoded.size, 1)
        @Expect(decoded[0].name, "x-fenced")
    }

    /* A view installed on an authorized connection still refuses a read after
     * the authority is revoked: the fence travels with the view, so a body
     * that outlives its wire entry cannot be consumed. */
    /* The staged carrier handles timed writes: the stream registry entry is
     * opened after the clock sample, so this is the path where an omitted
     * authority would leave a pending registration unfenced. */
    @TestCase
    func stagedTimedOpenStillInstallsTheAuthority(): Unit {
        spawnScoped({ =>
            let authority = FenceSwitch()
            let peer = FencePeer()
            let connection = Http2Connection.client(HttpDuplex(peer.reader, peer.writer, peer.terminal))
            let hold = FenceHold()
            var started: ?ScopeTask<Unit> = None
            try {
                peer.beginHandshake()
                started = Some(spawnScoped({ =>
                    connection.start()
                    connection.awaitReady()
                    hold.await()
                }))
                peer.awaitHandshakeAck()

                // Committed: the write timeout gives this attempt its own
                // cut-off, so the advisory batch really is staged.
                let timed = Http2OutgoingRequest("GET", encodeHttp2RequestFields("GET", "http", "example.test",
                    "/timed", []), true, writeTimeout: Some(Duration.second))
                let live = connection.tryOpenPooledRequest(timed, IOOptions(),
                    authority: Some(authority.fence)).getOrThrow()
                let head = peer.nextHead()
                @Expect(head.header.streamId.value, live.id.value)

                // Refused at the staged commit: nothing registered, and the
                // next committed head arrives as the exact next frame.
                let refused = Http2OutgoingRequest("GET", encodeHttp2RequestFields("GET", "http", "example.test",
                    "/timed-refused", []), true, writeTimeout: Some(Duration.second))
                let open = FenceSwitch()
                authority.revoke()
                let failure = @AssertThrows[IOException](connection.tryOpenPooledRequest(refused, IOOptions(),
                    authority: Some(authority.fence)))
                @Expect(failure.kind, IOErrorKind.Closed)
                @Expect(failure.transferred, 0)
                @Expect(connection.preparedHeaderSlotsForTest(), 0)
                let after = connection.tryOpenPooledRequest(timed, IOOptions(),
                    authority: Some(open.fence)).getOrThrow()
                @Expect(peer.nextHead().header.streamId.value, after.id.value)
            } finally {
                hold.release()
                finishQuietly(connection)
                peer.close()
                if (let Some(task) <- started) { let _ = task.await() }
            }
        }).await()
    }

    /* A retained response head is not delivery. After the original security
     * sources are published, the waiter must fail even though the HEADERS was
     * already stored and no reset ever arrived. */
    @TestCase
    func retainedHeadIsRefusedAfterSecurityPublication(): Unit {
        spawnScoped({ =>
            let authority = FenceSwitch()
            let peer = FencePeer()
            let connection = Http2Connection.client(HttpDuplex(peer.reader, peer.writer, peer.terminal))
            let hold = FenceHold()
            var started: ?ScopeTask<Unit> = None
            try {
                peer.beginHandshake()
                started = Some(spawnScoped({ =>
                    connection.start()
                    connection.awaitReady()
                    hold.await()
                }))
                peer.awaitHandshakeAck()
                let request = Http2OutgoingRequest("GET", encodeHttp2RequestFields("GET", "http", "example.test",
                    "/retained", []), true)
                let stream = connection.tryOpenPooledRequest(request, IOOptions(),
                    authority: Some(authority.fence)).getOrThrow()
                @Expect(peer.nextHead().header.streamId.value, stream.id.value)
                // The peer's response head is retained on the stream.
                let encoded = HpackEncoder().encode(encodeHttp2ResponseFields(200, []))
                peer.push(serializeHttp2Frame(Http2Frame(
                    Http2FrameHeader(UInt32(encoded.size), Http2FrameType.Headers, Http2Flags(raw: 5u8),
                        stream.id), encoded)))
                // END_STREAM on the response head proves the reader retained
                // it; the wait then fails on the fence, not on the wire.
                awaitPeerEnd(stream)
                @Expect(stream.isPeerEnded)
                // Security publication on the original DNS source, with its
                // notifications still undelivered.
                @Expect(authority.publishDns())
                @Expect(authority.dnsRequested())
                let failure = @AssertThrows[IOException](stream.awaitResponse())
                @Expect(failure.kind, IOErrorKind.Closed)
            } finally {
                hold.release()
                finishQuietly(connection)
                peer.close()
                if (let Some(task) <- started) { let _ = task.await() }
            }
        }).await()
    }

    /* Both single-source original tickets must refuse at the actual commit
     * points, with no notification delivered. Staged is exercised through a
     * genuine write-timeout attempt; unstaged through the plain path. */
    @TestCase
    func singleSourcePublicationRefusesBothCommitBranches(): Unit {
        for (kind in [0, 1]) { checkSingleSourceCommit(kind) }
    }

    private func checkSingleSourceCommit(kind: Int64): Unit {
        let staged = kind == 1
        spawnScoped({ =>
            let authority = FenceSwitch()
            let peer = FencePeer()
            let connection = Http2Connection.client(HttpDuplex(peer.reader, peer.writer, peer.terminal))
            let hold = FenceHold()
            var started: ?ScopeTask<Unit> = None
            try {
                peer.beginHandshake()
                started = Some(spawnScoped({ =>
                    connection.start()
                    connection.awaitReady()
                    hold.await()
                }))
                peer.awaitHandshakeAck()
                // One decoder tracks this peer's real dynamic table across the
                // whole block sequence: the live head, the refused attempt and
                // the recovery head. A committed-but-leaked block would make
                // the recovery decode fail here.
                let decoder = HpackDecoder()
                // Bring up one live view so the refusal is about the next head.
                let first = Http2OutgoingRequest("GET", encodeHttp2RequestFields("GET", "http", "example.test",
                    "/live", []), true)
                let live = connection.tryOpenPooledRequest(first, IOOptions(),
                    authority: Some(authority.fence)).getOrThrow()
                let liveHead = peer.nextHead()
                @Expect(liveHead.header.streamId.value, live.id.value)
                @Expect(recoveredPath(decoder, liveHead.payload), "/live")

                // Publish exactly one original source, delivering nothing.
                let dnsOnly = kind == 0
                if (dnsOnly) { @Expect(authority.publishDns()) } else { @Expect(authority.publishTls()) }
                // Exactly one original source is requested; the other is not.
                if (dnsOnly) {
                    @Expect(authority.dnsRequested())
                    @Expect(!authority.tlsRequested())
                } else {
                    @Expect(authority.tlsRequested())
                    @Expect(!authority.dnsRequested())
                }

                let fence = if (dnsOnly) { authority.dnsOnlyFence } else { authority.tlsOnlyFence }
                let refused = Http2OutgoingRequest("GET", encodeHttp2RequestFields("GET", "http", "example.test",
                    "/refused", []), true,
                    writeTimeout: if (staged) { Some(Duration.second) } else { None })
                let failure = @AssertThrows[IOException](connection.tryOpenPooledRequest(refused, IOOptions(),
                    authority: Some(fence)))
                @Expect(failure.kind, IOErrorKind.Closed)
                @Expect(failure.transferred, 0)
                @Expect(connection.preparedHeaderSlotsForTest(), 0)

                // Recovery proves the refusal left no queue, HPACK or registry
                // residue: the next head decodes cleanly in the same peer.
                let open = FenceSwitch()
                let recovered = Http2OutgoingRequest("GET", encodeHttp2RequestFields("GET", "http", "example.test",
                    "/recovered", []), true)
                let next = connection.tryOpenPooledRequest(recovered, IOOptions(),
                    authority: Some(open.fence)).getOrThrow()
                let head = peer.nextHead()
                @Expect(head.header.streamId.value, next.id.value)
                @Expect(recoveredPath(decoder, head.payload), "/recovered")
            } finally {
                hold.release()
                finishQuietly(connection)
                peer.close()
                if (let Some(task) <- started) { let _ = task.await() }
            }
        }).await()
    }

    /* The live view installed from a genuine staged open must refuse a read at
     * the exact Closed outcome, before any pool tracking could mask it. */
    @TestCase
    func installedStagedViewRefusesReadAfterPublication(): Unit {
        spawnScoped({ =>
            let authority = FenceSwitch()
            let peer = FencePeer()
            let connection = Http2Connection.client(HttpDuplex(peer.reader, peer.writer, peer.terminal))
            let hold = FenceHold()
            var started: ?ScopeTask<Unit> = None
            try {
                peer.beginHandshake()
                started = Some(spawnScoped({ =>
                    connection.start()
                    connection.awaitReady()
                    hold.await()
                }))
                peer.awaitHandshakeAck()
                let timed = Http2OutgoingRequest("GET", encodeHttp2RequestFields("GET", "http", "example.test",
                    "/timed-live", []), true, writeTimeout: Some(Duration.second))
                let stream = connection.tryOpenPooledRequest(timed, IOOptions(),
                    authority: Some(authority.fence)).getOrThrow()
                @Expect(peer.nextHead().header.streamId.value, stream.id.value)

                // A zero-length read is the shallowest observation: it fails on
                // the installed fence alone, before any body copy or pool step.
                @Expect(authority.publishDns())
                let failure = @AssertThrows[IOException](stream.reader().read(Array<Byte>(),
                    options: IOOptions()))
                @Expect(failure.kind, IOErrorKind.Closed)
            } finally {
                hold.release()
                finishQuietly(connection)
                peer.close()
                if (let Some(task) <- started) { let _ = task.await() }
            }
        }).await()
    }

    /* The retained-head snapshot is absent after original publication, while
     * the internal classifier still sees the head (no masking of intake). */
    @TestCase
    func retainedHeadSnapshotDisappearsAfterPublication(): Unit {
        spawnScoped({ =>
            let authority = FenceSwitch()
            let peer = FencePeer()
            let connection = Http2Connection.client(HttpDuplex(peer.reader, peer.writer, peer.terminal))
            let hold = FenceHold()
            var started: ?ScopeTask<Unit> = None
            try {
                peer.beginHandshake()
                started = Some(spawnScoped({ =>
                    connection.start()
                    connection.awaitReady()
                    hold.await()
                }))
                peer.awaitHandshakeAck()
                let request = Http2OutgoingRequest("GET", encodeHttp2RequestFields("GET", "http", "example.test",
                    "/snapshot", []), true)
                let stream = connection.tryOpenPooledRequest(request, IOOptions(),
                    authority: Some(authority.fence)).getOrThrow()
                @Expect(peer.nextHead().header.streamId.value, stream.id.value)
                let encoded = HpackEncoder().encode(encodeHttp2ResponseFields(200, []))
                peer.push(serializeHttp2Frame(Http2Frame(
                    Http2FrameHeader(UInt32(encoded.size), Http2FrameType.Headers, Http2Flags(raw: 5u8),
                        stream.id), encoded)))
                awaitPeerEnd(stream)
                @Expect(stream.isPeerEnded)

                // Both observers, before any cutover: the parsed head is
                // visible with no delivery step in between.
                @Expect(stream.response.getOrThrow().status, 200)
                @Expect(stream.awaitResponse().status, 200)

                // Publish the original DNS source without delivering any
                // notification, then close immediately. Nothing samples the
                // denial between publication and fence release, so only the
                // terminal latch can keep the head hidden afterwards.
                @Expect(authority.publishDns())
                @Expect(authority.dnsRequested())
                stream.close()

                // Both observers stay masked after the fence and lease are
                // dropped; the raw classifier state is deliberately still there.
                @Expect(stream.response.isNone())
                @Expect(@AssertThrows[IOException](stream.awaitResponse()).kind, IOErrorKind.Closed)
                @Expect(stream.retainedResponse().isSome())
                @Expect(stream.retainedResponse().getOrThrow().status, 200)
            } finally {
                hold.release()
                finishQuietly(connection)
                peer.close()
                if (let Some(task) <- started) { let _ = task.await() }
            }
        }).await()
    }

    @TestCase
    func installedViewAuthoritySurvivesTheWireEntry(): Unit {
        let authority = FenceSwitch()
        let registry = Http2StreamRegistry(Http2ConnectionRole.Client)
        let state = registry.openLocal()
        let flow = Http2FlowController()
        flow.openStream(state.id)
        let wire = DirectMemoryStream()
        let writer = Http2WriteScheduler(wire, clock: wire.clock)
        let stream = Http2Stream(state.id, flow, writer, state, Http2ConnectionLimits(), wire.clock)
        stream.installConfigurationFence(authority.fence)
        authority.revoke()
        let failure = @AssertThrows[IOException](stream.reader().read(Array<Byte>(4, repeat: 0u8), options: IOOptions()))
        @Expect(failure.kind, IOErrorKind.Closed)
        stream.close()
    }

    /* Publication wins once and reserves delivery: the fixture proves it
     * publishes before it notifies, so no case above can depend on a wake
     * subscription having already run. */
    @TestCase
    func authorityPublishesBeforeItsNotifications(): Unit {
        let authority = FenceSwitch()
        let notified = AtomicInt64(0)
        let dnsWatch = authority.token.subscribe({ => let _ = notified.fetchAdd(1) })
        @Expect(!authority.fence.revoked())
        @Expect(authority.publishDns())
        @Expect(authority.dnsRequested())
        // Requested on the original DNS source, but no observer has run yet.
        @Expect(notified.load(), 0)
        @Expect(authority.fence.revoked())
        @Expect(!authority.publishDns())
        authority.deliverDns()
        @Expect(notified.load(), 1)
        dnsWatch.unsubscribe()

        // The TLS leg keeps its own source and its own publication.
        let tlsAuthority = FenceSwitch()
        let tlsNotified = AtomicInt64(0)
        let tlsWatch = tlsAuthority.tlsToken.subscribe({ => let _ = tlsNotified.fetchAdd(1) })
        @Expect(!tlsAuthority.fence.revoked())
        @Expect(tlsAuthority.publishTls())
        @Expect(tlsAuthority.tlsRequested())
        @Expect(tlsNotified.load(), 0)
        @Expect(tlsAuthority.fence.revoked())
        tlsAuthority.deliverTls()
        @Expect(tlsNotified.load(), 1)
        tlsWatch.unsubscribe()
    }
}

/* ---- fixtures ---- */

/** The real stop sources a pooled opening carries: the pool cell, the DNS
 * cohort token and, on a TLS leg, the TLS cohort token. A security replacement
 * publishes a source ticket without delivering its notifications, so these
 * cases prove the commit-time reads rather than the wake path. */
@When[test]
private class FenceSwitch {
    private let poolCell = AtomicBool(false)
    private let dnsSource = CancellationSource()
    private let tlsSource = CancellationSource()
    private let dnsTicket: CancellationPublication
    private let tlsTicket: CancellationPublication
    var publication: CancellationPublication

    init() {
        dnsTicket = dnsSource.preparePublication()
        tlsTicket = tlsSource.preparePublication()
        publication = dnsTicket
    }

    prop fence: HttpConfigurationFence {
        get() { HttpConfigurationFence(Some(poolCell), Some(dnsSource.token), tls: Some(tlsSource.token)) }
    }

    /* One original source at a time, so a DNS-only or TLS-only publication is
       proven independently rather than through the combined shorthand. */
    prop dnsOnlyFence: HttpConfigurationFence {
        get() { HttpConfigurationFence(None, Some(dnsSource.token)) }
    }

    prop tlsOnlyFence: HttpConfigurationFence {
        get() { HttpConfigurationFence(None, None, tls: Some(tlsSource.token)) }
    }

    prop token: CancellationToken { get() { dnsSource.token } }
    prop tlsToken: CancellationToken { get() { tlsSource.token } }

    /* The graceful/pool path this fixture simulates: the pool cell latches. */
    func revoke(): Unit { poolCell.store(true) }

    /* DNS security: the source is published first, notification still held. */
    func publishDns(): Bool { let won = dnsTicket.publish(); let _ = won; won }

    /* TLS security: same publication-then-notification separation. */
    func publishTls(): Bool { let won = tlsTicket.publish(); let _ = won; won }

    func dnsRequested(): Bool { dnsSource.token.isCancellationRequested }
    func tlsRequested(): Bool { tlsSource.token.isCancellationRequested }
    func deliverDns(): Unit { dnsTicket.deliver() }
    func deliverTls(): Unit { tlsTicket.deliver() }
}

/** Releases a parked scoped body without spinning a clock. */
@When[test]
private class FenceHold {
    private let gate = Monitor()
    private var released = false

    func await(): Unit { synchronized(gate) { while (!released) { gate.wait() } } }
    func release(): Unit { synchronized(gate) { released = true; gate.notifyAll() } }
}

/** Records what reached the transport; `afterFirstWrite` runs inside it. */
@When[test]
private class FenceWire <: DirectReader & DirectWriter & DirectResource {
    private let time = SystemClock()
    private let afterFirstWrite: ?() -> Unit
    private let maximumWrite: Int64
    let writeCalls = AtomicInt64(0)
    let bytesWritten = AtomicInt64(0)
    private var closedNow = false

    init(afterFirstWrite!: ?() -> Unit = None, maximumWrite!: Int64 = Int64.Max) {
        this.afterFirstWrite = afterFirstWrite
        this.maximumWrite = maximumWrite
    }

    public prop clock: Clock { get() { time } }
    public func isClosed(): Bool { closedNow }
    public func abort(): Unit { closedNow = true }
    public func close(options!: IOOptions): Unit { abort() }
    public func read(_: Array<Byte>, options!: IOOptions): Int64 { 0 }
    public func write(source: ByteView, options!: IOOptions): Int64 {
        options.checkActive(clock)
        let accepted = min(source.size, maximumWrite)
        let _ = bytesWritten.fetchAdd(accepted)
        if (writeCalls.fetchAdd(1) == 0) {
            if (let Some(action) <- afterFirstWrite) { action() }
        }
        accepted
    }
}

/** A scripted h2c peer over the public pipe transport. */
@When[test]
private class FencePeer {
    let reader: DirectReader
    let writer: DirectWriter
    let terminal: DirectResource
    private let inbound: DirectPipeWriter
    private let outbound: DirectPipeReader
    private let parser = Http2FrameParser()
    private let ready = ArrayList<Http2Frame>()
    // The client direction opens with the HTTP/2 magic, which the frame
    // parser does not consume. It is dropped before any frame is decoded.
    private var magicRemaining: Int64 = 24

    init() {
        let clock = SystemClock()
        let (clientReader, clientWriter) = pipeDirectOnClock(65536, clock)
        outbound = clientReader
        writer = clientWriter
        let (peerReader, peerWriter) = pipeDirectOnClock(65536, clock)
        reader = peerReader
        inbound = peerWriter
        terminal = FenceTerminal({ => peerWriter.close() }, { => peerWriter.abort() })
    }

    /* The peer half of the handshake is not scoped: a scoped body auto-runs,
       and a caller may need to supply the peer's SETTINGS before the client
       even starts. */
    func beginHandshake(): Unit { push(serializeHttp2Frame(encodeHttp2Settings([]))) }

    /* The client sends its own SETTINGS and then the ACK for ours. The ACK is
       located by its flag, but every frame on the way must still be SETTINGS,
       so no unrelated frame can be skipped here. */
    func awaitHandshakeAck(): Unit {
        var seen = 0
        while (true) {
            let frame = nextFrame()
            @Expect(http2FrameTypeCode(frame.header.frameType), 4u8)
            if (frame.header.flags.isAck()) { return }
            seen++
            @Expect(seen <= 1)
        }
        throw IllegalStateException("unreachable HTTP/2 SETTINGS ACK wait")
    }

    func push(bytes: Array<Byte>): Unit {
        var offset: Int64 = 0
        while (offset < bytes.size) {
            let count = inbound.write(ByteView(bytes.slice(offset, bytes.size - offset)), options: IOOptions())
            if (count <= 0) { break }
            offset += count
        }
    }

    /* The exact next frame, with no skipping: used to prove a refused head
       left no reset, window update or partial block behind it. */
    func exactNextKind(): Byte { http2FrameTypeCode(nextFrame().header.frameType) }

    /* A committed head, read as the very next frame on the wire. */
    func nextHead(): Http2Frame {
        let frame = nextFrame()
        if (http2FrameTypeCode(frame.header.frameType) != 1u8) {
            throw IllegalStateException("expected HEADERS as the next frame")
        }
        frame
    }

    private func nextFrame(): Http2Frame {
        while (ready.isEmpty()) {
            let buffer = Array<Byte>(65536, repeat: 0u8)
            let count = outbound.read(buffer, options: IOOptions())
            if (count <= 0) { throw IllegalStateException("peer ended before the expected frame") }
            var bytes = buffer[0..count]
            if (magicRemaining > 0) {
                let skipped = min(magicRemaining, bytes.size)
                magicRemaining -= skipped
                bytes = buffer[skipped..count]
            }
            if (bytes.isEmpty()) { continue }
            for (frame in parser.feed(bytes)) { ready.add(frame) }
        }
        ready.remove(at: 0)
    }

    func close(): Unit {
        try { inbound.abort() } catch (_: Exception) {}
        try { outbound.abort() } catch (_: Exception) {}
    }
}

@When[test]
private class FenceTerminal <: DirectResource {
    private let time = SystemClock()
    private let stop: () -> Unit
    private let discard: () -> Unit
    private var closedNow = false

    init(stop: () -> Unit, discard: () -> Unit) {
        this.stop = stop
        this.discard = discard
    }

    public prop clock: Clock { get() { time } }
    public func isClosed(): Bool { closedNow }
    public func close(options!: IOOptions): Unit { stop(); closedNow = true }
    public func abort(): Unit { discard(); closedNow = true }
}

@When[test]
private func fenceHeaderBatch(id: Http2StreamId, block: Array<Byte>): Array<Http2Frame> {
    [Http2Frame(Http2FrameHeader(1u32, Http2FrameType.Headers, Http2Flags(), id), block.slice(0, 1)),
        Http2Frame(Http2FrameHeader(UInt32(block.size - 1), Http2FrameType.Continuation, Http2Flags(raw: 4u8), id),
            block.slice(1, block.size - 1))]
}

/* Bounded poll for the peer end that a retained response head delivers.
 * The connection reader sets it when it accepts the frame, so reaching it
 * proves the head is stored before the fence is published. */
/* Decodes one HEADERS payload on the caller's peer decoder, so consecutive
 * blocks share the real dynamic table. */
@When[test]
private func recoveredPath(decoder: HpackDecoder, payload: Array<Byte>): String {
    let decoded = decoder.decode(payload)
    for (field in decoded) { if (field.name == ":path") { return field.value } }
    ""
}

@When[test]
private func awaitPeerEnd(stream: Http2Stream): Unit {
    let deadline = SystemClock().now() + Duration.second * 5
    while (!stream.isPeerEnded) {
        if (deadline - SystemClock().now() <= Duration.Zero) {
            throw IllegalStateException("peer response head was never retained")
        }
        sleep(Duration.millisecond)
    }
}

@When[test]
private func finishQuietly(connection: Http2Connection): Unit {
    try { connection.abort() } catch (_: Exception) {}
}
