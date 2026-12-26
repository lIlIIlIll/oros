/*
 * One-generation retirement over the existing HTTP/2 pool ledger.
 *
 * Every fixture is a real capability path: a scripted h2c peer over the public
 * `DirectPipe` transport, the real `Http2Client` pool, and the shared
 * `HttpPoolRetirement` receipt. No socket, resolver or TLS provider participates.
 *
 * Cases cover the edges the design calls out:
 *   - a fully received but unread response is revocable after its wire entry
 *     detached, without consuming the detached credit twice or a sibling's;
 *   - graceful retirement queues one bounded NO_ERROR GOAWAY behind already
 *     authorized HEADERS, before the active body ends, and finishes only after
 *     admitted view leases return;
 *   - the bounded drain slot survives a saturated ordinary write queue;
 *   - a seal denies a granted but unstarted factory, and a stopped receipt
 *     waiter gives up only its own wait.
 */
package oros.http

@When[test]
import std.collection.ArrayList
@When[test]
import std.sync.{AtomicInt64, Monitor}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*
@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.{CancellationSource, spawnScoped}
@When[test]
import oros.http.h2.{
    HpackEncoder,
    Http2ErrorCode,
    Http2GoAway,
    Http2Flags,
    Http2Frame,
    Http2FrameHeader,
    Http2FrameParser,
    Http2FrameType,
    Http2StreamId,
    decodeHttp2GoAway,
    decodeHttp2Ping,
    decodeHttp2WindowUpdate,
    encodeHttp2Ping,
    encodeHttp2GoAway,
    encodeHttp2RstStream,
    encodeHttp2Settings,
    http2ClientPreface,
    Http2Setting,
    Http2SettingId,
    serializeHttp2Frame,
    http2ErrorCodeToWire,
    http2FrameTypeCode
}
@When[test]
import oros.io.{
    DirectBytesReader,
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
import oros.net.{NetworkEventBuffer, NetworkEventKind, NetworkEventOutcome, NetworkObserver, NetworkTimeoutPolicy}
@When[test]
import oros.testing.ManualClock
@When[test]
import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}
@When[test]
import std.time.MonoTime

@When[test]
@Test
class Http2GenerationRetirementTest {
    @TestCase
    func strictH2RetryUsesOneAdmissionAndBindsOnlyTheDeliveredView(): Unit {
        let assembly = H2GenAssembly()
        let events = NetworkEventBuffer()
        let quota = HttpRequestPolicy(maximumRequests: 1, maximumRequestsPerOrigin: 1, maximumOwners: 1,
            maximumWaiters: 0, observer: Some(NetworkObserver(events)))
        let pool = Http2Client(HttpRoute(assembly), policy: Http2PoolPolicy(quota))
        let url = "http://example.test/held"
        let request = Http1ClientRequest(HttpMethod("GET"))
        try {
            let opening = spawnScoped { pool.request(url, request, retry: Some(HttpRetryPolicy())) }
            let first = assembly.awaitWire()
            assembly.handshake(first, 2u32)
            spawnScoped {
                requireOrderedHeaders(first, 1u32)
                first.pushServerBytes(serializeHttp2Frame(encodeHttp2GoAway(
                    Http2GoAway(Http2StreamId(0u32), Http2ErrorCode.NoError, []))))
            }.await()
            let peer = assembly.awaitWire(index: 1)
            assembly.handshake(peer, 2u32)
            spawnScoped { requireOrderedHeaders(peer, 1u32) }.await()
            peerRespond(peer, Http2StreamId(1u32), 204, [])
            let view = opening.await()
            let seen = events.drain()
            @Assert(seen.size, 7)
            @Expect(seen[6].connectionId.isSome() && seen[6].streamId == Some(1))
            let invalid = @AssertThrows[HttpAssemblyException](pool.request("https://example.test/", request))
            @Expect(match (invalid.code) { case SecureRouteUnavailable => true; case _ => false })
            @Expect(events.drain().isEmpty())
            @Expect(seen.all({ e => e.requestId.isSome() && e.requestId == seen[0].requestId }))
            @Expect(seen[1].attemptId != seen[3].attemptId)
            @Expect(match ((seen[2].outcome, seen[4].outcome)) {
                case (NetworkEventOutcome.Failed, NetworkEventOutcome.Succeeded) => true
                case _ => false
            })
            @Expect(match ((seen[5].kind, seen[6].kind)) {
                case (NetworkEventKind.RequestCompleted, NetworkEventKind.BodyStarted) => true
                case _ => false
            })
            let held = pool.requestSnapshot().getOrThrow()
            @Expect(held.activeRequests == 1 && held.owners == 1 && held.highWaterRequests == 1)
            let refusal = @AssertThrows[IOException](pool.request(url, request))
            @Expect(refusal.kind == IOErrorKind.Busy && refusal.transferred == 0)
            @Expect(events.drain().size, 2)
            let low = spawnScoped { pool.openRequest(url, "GET", endStreamOnHeaders: true) }.await()
            @Expect(pool.requestSnapshot().getOrThrow().activeRequests, 1)
            spawnScoped { low.close() }.await()
            @Expect(events.drain().isEmpty())
            spawnScoped { pool.retire() }.await()
            @Expect(pool.requestSnapshot().getOrThrow().isSealed)
            @Expect(pool.requestSnapshot().getOrThrow().activeRequests, 1)
            let closed = @AssertThrows[IOException](pool.request(url, request))
            @Expect(closed.kind, IOErrorKind.Closed)
            @Expect(events.drain().size, 2)
            spawnScoped { view.close(); view.close() }.await()
            let tail = events.drain()
            @Assert(tail.size, 1)
            @Expect(match (tail[0].kind) { case BodyCompleted => true; case _ => false })
            @Expect(tail[0].connectionId == seen[6].connectionId && tail[0].streamId == seen[6].streamId)
            @Expect(assembly.dialCount(), 2)
            @Expect(pool.requestSnapshot().getOrThrow().activeRequests, 0)
        } finally { assembly.cleanup(pool) }
    }

    /* Security replacement must reach a body that the wire already let go of.
     * The peer advertises one concurrent stream, so a sibling is only admitted
     * once the first stream really left the connection's registry. */
    @TestCase
    func securityReplacementRejectsDetachedUnreadBodyWithoutTouchingSibling(): Unit {
        let assembly = H2GenAssembly()
        let client = assembly.pool()
        try {
            let first = spawnScoped { client.openRequest("http://example.test/unread", "GET",
                endStreamOnHeaders: true) }
            let wire = assembly.awaitWire()
            assembly.handshake(wire, 1u32)
            let stream = first.await()
            // Complete response: HEADERS, then one END_STREAM DATA frame.
            peerRespond(wire, stream.id, 200, [("content-length", "4")], endStream: false)
            peerData(wire, stream.id, "body", end: true)
            // Detachment is proved by admitting a sibling on the same
            // max-one-stream connection.
            let sibling = spawnScoped { client.openRequest("http://example.test/sibling", "GET",
                endStreamOnHeaders: true) }.await()
            @Expect(sibling.id.value, 3u32)
            @Expect(stream.bufferedBytes, 4)
            @Expect(client.pooledViewCountForTest(), 2)

            // Security replacement joins the closed protocol tasks, exactly
            // like `close`, so it runs on the caller's scoped task.
            let receipt = spawnScoped {
                client.retireGeneration(HttpPoolRetirementMode.SecurityReplacement)
            }.await()
            @Expect(!receipt.isRetired)

            // New reads fail before copying: the sentinel stays unchanged and
            // the prefix is exactly zero.
            let sentinel = Array<Byte>(4, repeat: 0x2a)
            let rejected = @AssertThrows[IOException](stream.reader().read(sentinel, options: IOOptions()))
            @Expect(rejected.kind, IOErrorKind.Closed)
            @Expect(rejected.transferred, 0)
            for (index in 0..sentinel.size) { @Expect(sentinel[index], 0x2au8) }
            // A zero-capacity read is still a read of a revoked view.
            let empty = Array<Byte>()
            let zero = @AssertThrows[IOException](stream.reader().read(empty, options: IOOptions()))
            @Expect(zero.kind, IOErrorKind.Closed)

            // The held view withholds the receipt; only its own close settles
            // that charge, and a second close returns nothing.
            // Security replacement already aborted and joined the physical
            // entry; the receipt is withheld by the two view records, not by
            // an entry counter (a logical stream count is not a receipt).
            @Expect(client.pooledViewCountForTest(), 2)
            closeTolerantly(stream)
            @Expect(client.pooledViewCountForTest(), 1)
            @Expect(!receipt.isRetired)
            // A second close of the same view returns nothing.
            closeTolerantly(stream)
            @Expect(client.pooledViewCountForTest(), 1)
            closeTolerantly(sibling)
            waitH2GenerationRetired(receipt)
            @Expect(client.pooledViewCountForTest(), 0)
            @Expect(client.observationSnapshot().streamLeases, 0)
            // No replay, no second dial: the ledger never re-establishes.
            @Expect(assembly.dialCount(), 1)
        } finally { assembly.cleanup(client) }
    }

    /* Graceful retirement is not an abort: the GOAWAY is on the wire while the
     * active response body is still open, that body still finishes, and the
     * connection closes only after its view lease returns. */
    @TestCase
    func gracefulDrainSendsGoAwayBeforeBodyEndsAndFinishesAdmittedStream(): Unit {
        let assembly = H2GenAssembly()
        let client = assembly.pool()
        try {
            let pending = spawnScoped { client.openRequest("http://example.test/streaming", "GET",
                endStreamOnHeaders: true) }
            let wire = assembly.awaitWire()
            assembly.handshake(wire, 2u32)
            let stream = pending.await()
            peerRespond(wire, stream.id, 200, [], endStream: false)
            peerData(wire, stream.id, "part", end: false)
            @Expect(readText(stream, 4), "part")
            @Expect(stream.streamRegistryCountForTest(), 1)
            @Expect(stream.flow.activeStreamCount, 1)

            let receipt = client.retireGeneration(HttpPoolRetirementMode.Graceful)
            // GOAWAY before the body's END_STREAM, with no abort behind it.
            let goAway = spawnScoped { decodeHttp2GoAway(wire.requireFrame(7u8)) }.await()
            @Expect(http2ErrorCodeToWire(goAway.errorCode), 0u32)
            @Expect(wire.terminal.abortCalls.load(), 0)
            @Expect(!receipt.isRetired)
            // The sealed generation starts nothing new and does not reset the
            // admitted stream.
            let denied = @AssertThrows[IOException](spawnScoped {
                client.openRequest("http://example.test/after-seal", "GET")
            }.await())
            @Expect(denied.kind, IOErrorKind.Closed)

            peerData(wire, stream.id, "-tail", end: true)
            @Expect(readText(stream, 5), "-tail")
            let waitEntered = H2GrantLatch()
            client.beforeGenerationWaitForTest = Some({ => waitEntered.enter() })
            let waiting = spawnScoped { receipt.awaitRetired() }
            waitEntered.awaitEntry()
            waitEntered.release()
            closeTolerantly(stream)
            waiting.await()
            @Expect(stream.streamRegistryCountForTest(), 0)
            @Expect(stream.flow.activeStreamCount, 0)
            @Expect(wire.terminal.closeCalls, 1)
            @Expect(wire.terminal.abortCalls.load(), 0)
            @Expect(assembly.dialCount(), 1)
        } finally { assembly.cleanup(client) }
    }

    @TestCase
    func drainObserverClockCanJoinASecondPoolObserverWhileGoAwayIsHeld(): Unit {
        let clock = DrainObserverClock()
        let assembly = H2GenAssembly(clockValue: clock)
        let client = assembly.pool()
        try {
            let opening = spawnScoped { client.openRequest("http://example.test/prior", "GET",
                endStreamOnHeaders: true) }
            let peer = assembly.awaitWire()
            assembly.handshake(peer, 1u32)
            let stream = opening.await()
            spawnScoped { requireOrderedHeaders(peer, 1u32) }.await()
            peerRespond(peer, stream.id, 204, [])
            @Expect(stream.awaitResponse().status, 204)
            stream.close()
            peer.writerBarrier.pause()
            clock.inspect = { =>
                spawnScoped { @Expect(client.observationSnapshot().draining, 1) }.await()
                peer.writerBarrier.resume()
            }
            client.beforeGenerationWaitForTest = Some(clock.arm)
            let options = IOOptions().withTimeout(Duration.second, clock)
            let done = client.retireGeneration(HttpPoolRetirementMode.Graceful, options: options)
            done.awaitRetired(options: options)
            @Expect(clock.completed.load(), 1)
            @Expect(peer.terminal.closeCalls, 1)
            @Expect(peer.terminal.abortCalls.load(), 0)
        } finally { assembly.cleanup(client) }
    }

    @TestCase
    func explicitCloseCanInspectAndJoinAnAbortThatRetiredDespiteADiagnostic(): Unit {
        let clock = DrainObserverClock()
        let assembly = H2GenAssembly(clockValue: clock)
        let client = assembly.pool()
        try {
            let opening = spawnScoped { client.openRequest("http://example.test/prior", "GET", endStreamOnHeaders: true) }
            let peer = assembly.awaitWire()
            assembly.handshake(peer, 1u32)
            let stream = opening.await()
            spawnScoped { requireOrderedHeaders(peer, 1u32) }.await()
            peerRespond(peer, stream.id, 204, [])
            @Expect(stream.awaitResponse().status, 204)
            stream.close()
            verifyCloseTakesOverDrain(client, peer, clock)
        } finally { assembly.cleanup(client) }
    }

    private func verifyCloseTakesOverDrain(client: Http2Client, peer: H2GenTransport, clock: DrainObserverClock): Unit {
        let retired = H2GrantLatch()
        let selected = H2GrantLatch()
        let chosen = AtomicInt64(-1)
        let closer = AtomicInt64(-1)
        peer.terminal.afterAbort = { =>
            retired.enter()
            throw IOException(IOErrorKind.Faulted, 0, nativeStatus: 5)
        }
        clock.inspect = { =>
            spawnScoped { @Expect(client.observationSnapshot().draining, 1) }.await()
            retired.awaitEntry()
            retired.release()
            peer.writerBarrier.resume()
        }
        client.beforeGenerationWaitForTest = Some({ =>
            if (closer.load() == Thread.currentThread.id) { clock.arm() }
        })
        // The write barrier alone does not prove the disposal worker owns the
        // entry in graceful mode: the GOAWAY it pauses was queued by the
        // retiring caller before the worker sampled anything. Publish `close`
        // only after the worker really selected graceful finish.
        let onModeSelected: (Bool) -> Unit = { graceful =>
            chosen.store(if (graceful) { 1 } else { 0 })
            if (graceful) { selected.enter() }
        }
        client.afterDisposalModeSampleForTest = Some(onModeSelected)
        peer.writerBarrier.pause()
        let draining = spawnScoped {
            let failure = @AssertThrows[IOException](client.retireGeneration(HttpPoolRetirementMode.Graceful))
            @Expect(failure.kind == IOErrorKind.Cancelled && failure.transferred == 0)
        }
        peer.writerBarrier.awaitPausedWrite()
        try {
            @Expect(awaitH2DisposalModeChoice(chosen), 1)
            selected.release()
            closer.store(Thread.currentThread.id)
            client.close(options: IOOptions().withTimeout(Duration.second, clock))
            draining.await()
            @Expect(clock.completed.load(), 1)
            @Expect(client.isClosed() && client.observationSnapshot().quarantined == 0)
            @Expect(peer.terminal.abortCalls.load() == 1 && peer.terminal.closeCalls == 0)
        } finally {
            selected.release()
            client.afterDisposalModeSampleForTest = None
            retired.release()
            peer.writerBarrier.resume()
        }
    }

    /* The reverse interleaving: the disposal worker is parked before it
     * samples its mode, so `close` publishes first and the worker must take
     * the direct abort. Physical retirement then precedes the writer join,
     * which is the only thing that may still withhold every completion. */
    @TestCase
    func abortSelectedAfterClosePublicationWaitsForTheHeldWriterJoin(): Unit {
        let assembly = H2GenAssembly()
        let client = assembly.pool()
        let modeSample = H2GrantLatch()
        let retired = H2GrantLatch()
        let injected = IOException(IOErrorKind.Faulted, 0, nativeStatus: 5)
        let closeDone = AtomicInt64(0)
        let retireDone = AtomicInt64(0)
        try {
            let opening = spawnScoped { client.openRequest("http://example.test/prior", "GET",
                endStreamOnHeaders: true) }
            let peer = assembly.awaitWire()
            assembly.handshake(peer, 1u32)
            let stream = opening.await()
            spawnScoped { requireOrderedHeaders(peer, 1u32) }.await()
            peerRespond(peer, stream.id, 204, [])
            @Expect(stream.awaitResponse().status, 204)
            stream.close()
            peer.terminal.afterAbort = { =>
                retired.enter()
                throw injected
            }
            // Hold the writer task after its transport retired, so only the
            // join is outstanding when the entry is ready to settle.
            peer.writerBarrier.holdNextWrite()
            peer.writerBarrier.pause()
            client.beforeDisposalModeSampleForTest = Some(modeSample.enter)
            let draining = spawnScoped {
                try { let _ = client.retireGeneration(HttpPoolRetirementMode.Graceful) }
                finally { let _ = retireDone.fetchAdd(1) }
            }
            peer.writerBarrier.awaitPausedWrite()
            modeSample.awaitEntry()
            let closer = spawnScoped {
                try { client.close(options: IOOptions().withTimeout(10 * Duration.second, SystemClock())) }
                finally { let _ = closeDone.fetchAdd(1) }
            }
            // Publication of the close claim, not mere scheduling, must
            // precede the worker's mode sample.
            client.awaitCloseClaimForTest()
            modeSample.release()
            client.beforeDisposalModeSampleForTest = None
            retired.awaitEntry()
            retired.release()
            // The abort confirmed physical retirement while the writer task
            // is parked before its own transport write.
            peer.writerBarrier.awaitHeldWrite()
            @Expect(peer.terminal.isClosed() && peer.terminal.abortCalls.load() == 1)
            @Expect(peer.terminal.closeCalls == 0)
            @Expect(closeDone.load() == 0 && retireDone.load() == 0)
            @Expect(client.observationSnapshot().quarantined == 0)
            // The generation receipt is still withheld while the writer join
            // is outstanding, even though the transport already retired.
            let receipt = client.retireGeneration(HttpPoolRetirementMode.Graceful)
            @Expect(!receipt.isRetired)
            peer.writerBarrier.releaseHeldWrite()
            // A successful close is itself the receipt: it throws otherwise.
            closer.await()
            @Expect(closeDone.load() == 1)
            let failure = @AssertThrows[IOException](draining.await())
            // Exactly the injected abort diagnostic, neither replaced by a
            // cancellation nor rebased by the join.
            @Expect(refEq(failure, injected))
            @Expect(failure.kind == IOErrorKind.Faulted && failure.transferred == 0)
            @Expect(failure.nativeStatus, 5i32)
            @Expect(retireDone.load() == 1)
            waitH2GenerationRetired(receipt)
            @Expect(receipt.isRetired)
            @Expect(client.isClosed() && client.observationSnapshot().quarantined == 0)
            @Expect(peer.terminal.abortCalls.load() == 1 && peer.terminal.closeCalls == 0)
        } finally {
            retired.release()
            modeSample.release()
            client.beforeDisposalModeSampleForTest = None
            wireBarrierReleaseHeldWrite(assembly)
            wireBarrierResume(assembly)
            assembly.cleanup(client)
        }
    }

    // Adapted from Wirestack src/internal/http1/http2_connection_pool_test.cj
    // (d496a242, Apache-2.0). Lifetime starts at acquisition, not at last use.
    @TestCase
    func drainsExpiredHttp2ConnectionAfterActiveStreamCompletion(): Unit {
        let time = ManualClock()
        let assembly = H2GenAssembly(clockValue: time)
        let pool = assembly.pool()
        try {
            let pending = spawnScoped { pool.openRequest("http://example.test/first", "GET",
                endStreamOnHeaders: true) }
            let wire = assembly.awaitWire()
            assembly.handshake(wire, 2u32)
            let first = pending.await()
            let second = spawnScoped { pool.openRequest("http://example.test/second", "GET",
                endStreamOnHeaders: true) }.await()
            time.advance(Http2PoolPolicy().connectionLifetime)
            @Expect(pool.observationSnapshot().availableStreams, 0)
            peerRespond(wire, first.id, 204, [])
            @Assert(first.awaitResponse().status, 204)
            spawnScoped { first.close() }.await()
            @Expect(wire.terminal.closeCalls, 0)
            @Expect(pool.observationSnapshot().streamLeases, 1)
            peerRespond(wire, second.id, 204, [])
            @Assert(second.awaitResponse().status, 204)
            spawnScoped { second.close() }.await()
            @Expect(wire.terminal.closeCalls, 1)
            @Expect(wire.terminal.abortCalls.load(), 0)
            @Expect(pool.observationSnapshot().draining, 0)
            @Expect(pool.observationSnapshot().streamLeases, 0)
        } finally { assembly.cleanup(pool) }
    }

    @TestCase
    func cancelledExpiryDrainKeepsItsSlotWithoutRejoiningTheBlockedWriter(): Unit {
        let time = ManualClock()
        let assembly = H2GenAssembly(clockValue: time)
        let pool = assembly.pool()
        try {
            let opening = spawnScoped { pool.openRequest("http://example.test/start", "GET",
                endStreamOnHeaders: true) }
            let wire = assembly.awaitWire()
            assembly.handshake(wire, 1u32)
            let view = opening.await()
            peerRespond(wire, view.id, 204, [])
            @Assert(view.awaitResponse().status, 204)
            time.advance(Http2PoolPolicy().connectionLifetime)
            wire.writerBarrier.pause()
            let stop = CancellationSource()
            let closing = spawnScoped { view.close(options: IOOptions(token: stop.token)) }
            try {
                wire.writerBarrier.awaitPausedWrite()
                stop.cancel()
                let failure = @AssertThrows[IOException](closing.await())
                @Expect(failure.kind == IOErrorKind.Cancelled && failure.transferred == 0)
                let snapshot = pool.observationSnapshot()
                @Expect(snapshot.draining == 1 && snapshot.streamLeases == 0 && snapshot.availableStreams == 0)
                @Expect(wire.terminal.closeCalls, 0)
            } finally { wire.writerBarrier.resume() }
            spawnScoped { pool.close() }.await()
            @Expect(wire.terminal.abortCalls.load() + wire.terminal.closeCalls, 1)
        } finally { assembly.cleanup(pool) }
    }

    @TestCase
    func expiredConnectionDoesNotContributeSnapshotCapacity(): Unit {
        for (age in [false, true]) {
            let time = ManualClock()
            let assembly = H2GenAssembly(clockValue: time)
            let policy = Http2PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1,
                idleTimeout: 2 * Duration.second, connectionLifetime: 3 * Duration.second)
            let pool = Http2Client(HttpRoute(assembly), policy: policy)
            try {
                let pending = spawnScoped { pool.openRequest("http://example.test/start", "GET",
                    endStreamOnHeaders: true) }
                let wire = assembly.awaitWire()
                assembly.handshake(wire, 1u32)
                let held = pending.await()
                if (age) { time.advance(2 * Duration.second) }
                peerRespond(wire, held.id, 204, [])
                @Assert(held.awaitResponse().status, 204)
                spawnScoped { held.close() }.await()
                @Expect(pool.observationSnapshot().availableStreams, 1)
                time.advance(if (age) { Duration.second } else { 2 * Duration.second })
                let snapshot = pool.observationSnapshot()
                @Expect(snapshot.availableStreams, 0)
                @Expect(snapshot.draining, 1)
                @Expect(wire.terminal.closeCalls, 0)
                let next = spawnScoped { pool.openRequest("http://example.test/new", "GET",
                    endStreamOnHeaders: true) }
                let fresh = assembly.awaitWire(index: 1)
                @Expect(wire.terminal.closeCalls, 1)
                assembly.handshake(fresh, 1u32)
                let view = next.await()
                @Expect(view.id.value, 1u32)
                peerRespond(fresh, view.id, 204, [])
                @Assert(view.awaitResponse().status, 204)
                spawnScoped { view.close() }.await()
                @Expect(pool.observationSnapshot().availableStreams, 1)
                @Expect(assembly.dialCount(), 2)
            } finally { assembly.cleanup(pool) }
        }
    }

    @TestCase
    func cancelledCrossOriginWaiterClearsHttp2YieldAndRestoresSameKeyReuse(): Unit {
        let assembly = H2GenAssembly()
        let pool = assembly.pool()
        try {
            let opening = spawnScoped { pool.openRequest("http://example.test/first", "GET",
                endStreamOnHeaders: true) }
            let peer = assembly.awaitWire()
            assembly.handshake(peer, 2u32)
            let first = opening.await()
            let held = spawnScoped { pool.openRequest("http://example.test/held", "GET") }.await()
            let stop = CancellationSource()
            let waiter = spawnScoped { pool.openRequest("http://other.test/wait", "GET",
                options: IOOptions(token: stop.token)) }
            pool.awaitWaitersForTest(1)
            peerRespond(peer, first.id, 204, [])
            @Assert(first.awaitResponse().status, 204)
            spawnScoped { first.close() }.await()
            let yielded = pool.observationSnapshot()
            @Expect(yielded.draining == 1 && yielded.waiting == 1 && yielded.availableStreams == 0)
            @Expect(yielded.streamLeases, 1)
            stop.cancel()
            let failure = @AssertThrows[IOException](waiter.await())
            @Expect(failure.kind == IOErrorKind.Cancelled && failure.transferred == 0)
            let restored = pool.observationSnapshot()
            @Expect(restored.waiting == 0 && restored.draining == 0 && restored.availableStreams == 1)
            let renewed = spawnScoped { pool.openRequest("http://example.test/refill", "GET",
                options: IOOptions().withTimeout(Duration.second, pool.clock)) }.await()
            @Expect(renewed.id.value, 5u32)
            @Expect(assembly.dialCount(), 1)
            @Expect(pool.observationSnapshot().streamLeases, 2)
            spawnScoped { renewed.close(); held.close() }.await()
        } finally { assembly.cleanup(pool) }
    }

    @TestCase
    func fullBoundedPoolHonorsOneCallerDeadline(): Unit {
        let time = ManualClock()
        let assembly = H2GenAssembly(clockValue: time)
        let pool = assembly.pool()
        try {
            let opening = spawnScoped { pool.openRequest("http://example.test/held", "GET") }
            let peer = assembly.awaitWire()
            assembly.handshake(peer, 1u32)
            let held = opening.await()
            let options = IOOptions(deadline: Some(time.now() + Duration.second))
            let waiter = spawnScoped { pool.openRequest("http://example.test/wait", "GET", options: options) }
            pool.awaitWaitersForTest(1)
            time.advance(Duration.second)
            let waited = @AssertThrows[IOException](waiter.await())
            @Expect(waited.kind == IOErrorKind.TimedOut && waited.transferred == 0)
            let expired = @AssertThrows[IOException](spawnScoped {
                pool.openRequest("http://example.test/expired", "GET", options: options)
            }.await())
            @Expect(expired.kind == IOErrorKind.TimedOut && expired.transferred == 0)
            @Expect(pool.observationSnapshot().waiting, 0)
            @Expect(pool.observationSnapshot().streamLeases, 1)
            @Expect(assembly.dialCount(), 1)
            spawnScoped { held.close() }.await()
        } finally { assembly.cleanup(pool) }
    }

    /* The drain slot is separate from the ordinary queue: a full writer must
     * still carry the GOAWAY, and queue pressure never becomes an abort. */
    @TestCase
    func saturatedWriterStillQueuesTheBoundedGenerationGoAway(): Unit {
        let assembly = H2GenAssembly()
        let client = H2GenClient(assembly, Http2ConnectionLimits(maxPendingWrites: 1u32))
        try {
            let first = spawnScoped { client.pool.openRequest("http://example.test/held", "GET",
                endStreamOnHeaders: true) }
            let wire = assembly.awaitWire()
            assembly.handshake(wire, 8u32)
            let held = first.await()
            spawnScoped { requireOrderedHeaders(wire, held.id.value) }.await()
            // Pause after the first HEADERS is written, so the next request
            // fills the single ordinary queue slot and cannot be drained.
            wire.writerBarrier.pause()
            // One HEADERS is claimed by the blocked writer, one fills the only
            // ordinary queue slot, so the next admission must be refused.
            let active = spawnScoped { client.pool.openRequest("http://example.test/active", "GET",
                endStreamOnHeaders: true) }.await()
            @Expect(active.id.value, 3u32)
            wire.writerBarrier.awaitPausedWrite()
            let queued = spawnScoped { client.pool.openRequest("http://example.test/queued", "GET",
                endStreamOnHeaders: true) }.await()
            @Expect(queued.id.value, 5u32)
            let _ = @AssertThrows[Http2WriteQueueFullException](spawnScoped {
                client.pool.openRequest("http://example.test/over-limit", "GET",
                    endStreamOnHeaders: true)
            }.await())
            // The bounded slot admits the GOAWAY; a refused drain would raise.
            let receipt = spawnScoped {
                client.pool.retireGeneration(HttpPoolRetirementMode.Graceful)
            }.await()
            @Expect(!receipt.isRetired)
            wire.writerBarrier.resume()
            let goAway = spawnScoped {
                requireOrderedHeaders(wire, active.id.value)
                requireOrderedHeaders(wire, queued.id.value)
                decodeHttp2GoAway(wire.nextFrame())
            }.await()
            @Expect(http2ErrorCodeToWire(goAway.errorCode), 0u32)
            @Expect(wire.terminal.abortCalls.load(), 0)
            // This case abandons three unanswered streams; their resets are
            // the caller's own cleanup, so only the transport's single
            // terminal is asserted here. The bounded GOAWAY (already checked
            // above, with no abort at that point) is what this case proves.
            closeTolerantly(held)
            closeTolerantly(active)
            closeTolerantly(queued)
            waitH2GenerationRetired(receipt)
            @Expect(wire.terminal.closeCalls + wire.terminal.abortCalls.load(), 1)
        } finally {
            wireBarrierResume(assembly)
            assembly.cleanup(client.pool)
        }
    }

    @TestCase
    func configuredRequestWriteCapStopsAnUnconfirmedHeadBeforeProducerAdmission(): Unit {
        let time = ManualClock()
        let assembly = H2GenAssembly(clockValue: time)
        let pool = assembly.pool()
        try {
            let started = spawnScoped { pool.openRequest("http://example.test/sibling", "GET",
                endStreamOnHeaders: true) }
            let wire = assembly.awaitWire()
            assembly.handshake(wire, 8u32)
            let sibling = started.await()
            spawnScoped { requireOrderedHeaders(wire, sibling.id.value) }.await()
            let opens = AtomicInt64(0)
            let body = Http1MessageBody(Some(1), { =>
                opens.fetchAdd(1)
                throw IllegalStateException("body must not open after the write deadline")
            }, ownership: HttpBodyOwnership.Replayable)
            let request = Http1ClientRequest(HttpMethod("PUT"),
                NetworkTimeoutPolicy(requestWrite: Some(Duration.second)), body: Some(body))
            let root = IOOptions().withTimeout(10 * Duration.second, time)
            wire.writerBarrier.pause()
            let upload = spawnScoped { pool.request("http://example.test/paused-head", request,
                options: root, retry: Some(HttpRetryPolicy())) }
            wire.writerBarrier.awaitPausedWrite()
            try { time.advance(Duration.second) } finally { wire.writerBarrier.resume() }
            let refusal = @AssertThrows[IOException](upload.await())
            @Expect(refusal.kind == IOErrorKind.TimedOut && refusal.transferred == 0)
            @Expect(opens.load() == 0 && pool.observationSnapshot().streamLeases == 1)
            @Expect(assembly.dialCount(), 1)
            root.checkActive(time)
            peerRespond(wire, sibling.id, 204, [], endStream: true)
            @Expect(sibling.awaitResponse().status, 204)
            sibling.close()
        } finally { assembly.cleanup(pool) }
    }

    @TestCase
    func responseHeadCapStartsAfterUploadAndDoesNotBecomeTheBodyDeadline(): Unit {
        for (expire in [false, true]) { verifyResponseHeadBudget(expire) }
    }

    @TestCase
    func localWriteCapCancelsReadersWithoutLeakingAClockOrWaitingForItself(): Unit {
        for (sameClock in [false, true]) { verifyUploadDeadlineCallback(sameClock) }
    }

    private func verifyUploadDeadlineCallback(sameClock: Bool): Unit {
        let time = ManualClock()
        let assembly = H2GenAssembly(clockValue: time)
        let pool = assembly.pool()
        let reentry = AtomicInt64(0)
        let bodyClock = if (sameClock) { time } else { ManualClock() }
        let producer = UploadDeadlineReader(bodyClock, { =>
            try { pool.retireGeneration(HttpPoolRetirementMode.SecurityReplacement).awaitRetired() }
            catch (_: IllegalStateException) { let _ = reentry.fetchAdd(1) }
        })
        try {
            let message = Http1MessageBody(Some(2), { => producer }, ownership: HttpBodyOwnership.Replayable)
            let request = Http1ClientRequest(HttpMethod("PUT"),
                NetworkTimeoutPolicy(requestWrite: Some(Duration.second)), body: Some(message))
            let pending = spawnScoped { pool.request("http://example.test/foreign", request,
                retry: Some(HttpRetryPolicy())) }
            let wire = assembly.awaitWire()
            assembly.handshake(wire, 8u32)
            producer.lateRead.awaitEntry()
            try {
                spawnScoped {
                    requireOrderedHeaders(wire, 1u32)
                    @Expect(wire.nextFrame().payload, [b'a'])
                }.await()
                time.advance(Duration.second)
                @Expect(reentry.load(), 1)
            } finally { producer.lateRead.release() }
            let outcome = @AssertThrows[IOException](pending.await())
            @Expect(outcome.kind == IOErrorKind.TimedOut && outcome.transferred == 1)
            @Expect(pool.observationSnapshot().streamLeases, 0)
            @Expect(assembly.dialCount(), 1)
        } finally { assembly.cleanup(pool) }
    }

    @TestCase
    func gracefulSealDoesNotOvertakeTheFirstPrefaceOrReusedHeaders(): Unit {
        for (reuse in [false, true]) { checkStartedHeaders(reuse) }
    }

    private func checkStartedHeaders(reuse: Bool): Unit {
        let assembly = H2GenAssembly(holdPreface: !reuse)
        let client = assembly.pool()
        let claimed = H2GrantLatch()
        try {
            let first = spawnScoped { client.openRequest("http://example.test/first", "GET",
                endStreamOnHeaders: true) }
            let wire = assembly.awaitWire()
            let opening = if (reuse) {
                assembly.handshake(wire, 2u32)
                let old = first.await()
                spawnScoped { requireOrderedHeaders(wire, old.id.value) }.await()
                client.beforeReusedHeadersForTest = Some({ => claimed.enter() })
                let next = spawnScoped { client.openRequest("http://example.test/reused", "GET",
                    endStreamOnHeaders: true) }
                claimed.awaitEntry()
                (next, Some(old))
            } else {
                wire.writerBarrier.awaitPausedWrite()
                (first, None<Http2Stream>)
            }
            let receipt = client.retireGeneration(HttpPoolRetirementMode.Graceful)
            @Expect(!receipt.isRetired)
            if (!reuse) {
                wire.writerBarrier.resume()
                assembly.handshake(wire, 2u32)
            } else { claimed.release() }
            let stream = opening[0].await()
            let goAway = spawnScoped {
                requireOrderedHeaders(wire, stream.id.value)
                decodeHttp2GoAway(wire.nextFrame())
            }.await()
            @Expect(http2ErrorCodeToWire(goAway.errorCode), 0u32)
            @Expect(wire.terminal.abortCalls.load(), 0)
            spawnScoped { stream.close() }.await()
            if (let Some(old) <- opening[1]) { spawnScoped { old.close() }.await() }
            receipt.awaitRetired()
            @Expect(wire.terminal.closeCalls, 1)
            @Expect(assembly.dialCount(), 1)
        } finally {
            claimed.release()
            wireBarrierResume(assembly)
            assembly.cleanup(client)
        }
    }

    @TestCase
    func committedFirstHeadersDoNotHoldGoAwayForOpeningNotificationDetach(): Unit {
        let assembly = H2GenAssembly()
        let client = assembly.pool()
        let pendingDetach = H2GrantLatch()
        client.beforeFirstHeadersDetachForTest = Some({ _ => pendingDetach.enter() })
        try {
            let opening = spawnScoped { client.openRequest("http://example.test/first-commit", "GET",
                endStreamOnHeaders: true) }
            let wire = assembly.awaitWire()
            assembly.handshake(wire, 1u32)
            pendingDetach.awaitEntry()
            let receipt = client.retireGeneration(HttpPoolRetirementMode.Graceful)
            @Expect(!receipt.isRetired)
            spawnScoped {
                requireOrderedHeaders(wire, 1u32)
                @Expect(http2ErrorCodeToWire(decodeHttp2GoAway(wire.nextFrame()).errorCode), 0u32)
            }.await()
            @Expect(wire.terminal.abortCalls.load(), 0)
            pendingDetach.release()
            closeTolerantly(opening.await())
            waitH2GenerationRetired(receipt)
            @Expect(wire.terminal.closeCalls, 1)
        } finally {
            pendingDetach.release()
            assembly.cleanup(client)
        }
    }

    @TestCase
    func rejectedFirstViewRetiresItsCompletedUnreadBody(): Unit {
        verifyRejectedFirstView(faultOnDetach: false)
    }

    @TestCase
    func notificationDetachFaultRetiresTheUnpublishedFirstView(): Unit {
        verifyRejectedFirstView(faultOnDetach: true)
    }

    private func verifyRejectedFirstView(faultOnDetach!: Bool): Unit {
        let detach = H2OpeningDetachClock()
        let assembly = H2GenAssembly(clockValue: detach)
        let client = assembly.pool()
        let unregistered = H2GrantLatch()
        let retained = [None<Http2Stream>]
        client.beforeFirstHeadersDetachForTest = Some({ view =>
            retained[0] = Some(view)
            unregistered.enter()
        })
        try {
            let opening = spawnScoped {
                let deadline = detach.now() + Duration.second
                client.openRequest("http://example.test/unregistered", "GET", endStreamOnHeaders: true,
                    options: IOOptions(deadline: Some(deadline)))
            }
            let wire = assembly.awaitWire()
            assembly.handshake(wire, 1u32)
            unregistered.awaitEntry()
            let view = retained[0].getOrThrow()
            spawnScoped { requireOrderedHeaders(wire, view.id.value) }.await()
            peerRespond(wire, view.id, 200, [("content-length", "4")], endStream: false)
            peerData(wire, view.id, "body", end: true)
            spawnScoped {
                let stamp = Array<Byte>(8, repeat: 0x47u8)
                wire.pushServerBytes(serializeHttp2Frame(encodeHttp2Ping(stamp)))
                let ping = decodeHttp2Ping(wire.nextFrame())
                @Expect(ping.ack && ping.opaqueData == stamp)
            }.await()
            @Expect(view.isPeerEnded && view.bufferedBytes == 4)
            @Expect(client.pooledViewCountForTest(), 0)

            let receipt = if (faultOnDetach) {
                detach.arm()
                None<HttpPoolRetirement>
            } else {
                let retired = client.retireGeneration(HttpPoolRetirementMode.SecurityReplacement)
                @Expect(!retired.isRetired)
                Some(retired)
            }
            unregistered.release()
            if (faultOnDetach) {
                let error = @AssertThrows[IllegalStateException](opening.await())
                @Expect(refEq(error, detach.failure))
            } else {
                let error = @AssertThrows[IOException](opening.await())
                @Expect(error.kind == IOErrorKind.Closed && error.transferred == 0)
            }
            @Expect(view.isClosed() && view.bufferedBytes == 0)
            if (let Some(retired) <- receipt) { waitH2GenerationRetired(retired) }
            @Expect(client.observationSnapshot().streamLeases, 0)
        } finally {
            unregistered.release()
            assembly.cleanup(client)
        }
    }

    @TestCase
    func revokedViewDoesNotRetainLateDataAndRefundsItsExactFlowDebit(): Unit {
        let assembly = H2GenAssembly()
        let client = assembly.pool()
        let beforeAbort = H2GrantLatch()
        client.beforeRevokedWireSweepForTest = Some(beforeAbort.enter)
        try {
            let opening = spawnScoped { client.openRequest("http://example.test/late-data", "GET",
                endStreamOnHeaders: true) }
            let wire = assembly.awaitWire()
            assembly.handshake(wire, 1u32)
            let stream = opening.await()
            spawnScoped { requireOrderedHeaders(wire, stream.id.value) }.await()
            peerRespond(wire, stream.id, 200, [("content-length", "32770")], endStream: false)
            let revoker = spawnScoped { client.retireGeneration(HttpPoolRetirementMode.SecurityReplacement) }
            beforeAbort.awaitEntry()
            try {
                spawnScoped { verifyDiscardedDataCredit(wire, stream.id) }.await()
                @Expect(stream.bufferedBytes, 0)
                @Expect(wire.terminal.abortCalls.load(), 0)
            } finally { beforeAbort.release() }
            let receipt = revoker.await()
            @Expect(!receipt.isRetired)
            closeTolerantly(stream)
            waitH2GenerationRetired(receipt)
            @Expect(assembly.dialCount(), 1)
        } finally {
            beforeAbort.release()
            assembly.cleanup(client)
        }
    }

    /* A granted but unstarted factory is denied by the seal: no dial and no
     * HEADERS. A stopped receipt waiter stops only its own wait and never takes
     * over the cleanup it was waiting on. */
    @TestCase
    func sealedGenerationDeniesGrantedFactoryAndStoppedWaiterKeepsCleanup(): Unit {
        let assembly = H2GenAssembly()
        let client = H2GenClient(assembly, Http2ConnectionLimits(), connections: 2)
        try {
            let first = spawnScoped { client.pool.openRequest("http://example.test/held", "GET",
                endStreamOnHeaders: true) }
            let wire = assembly.awaitWire()
            assembly.handshake(wire, 4u32)
            let stream = first.await()
            let latch = H2GrantLatch()
            client.pool.beforeGrantedStartForTest = Some({ => latch.enter() })
            // A different origin is the only way to ask for a fresh dial under
            // this per-origin cap; the seal must deny that granted factory.
            let late = spawnScoped { client.pool.openRequest("http://other.example.test/late", "GET") }
            latch.awaitEntry()
            client.pool.beforeGrantedStartForTest = None

            let receipt = spawnScoped {
                client.pool.retireGeneration(HttpPoolRetirementMode.SecurityReplacement)
            }.await()
            // Repeated calls return the identical receipt.
            @Expect(refEq(receipt, client.pool.retireGeneration(HttpPoolRetirementMode.Graceful)))
            @Expect(!receipt.isRetired)
            latch.release()
            let refused = @AssertThrows[IOException](late.await())
            @Expect(refused.kind, IOErrorKind.Closed)
            // The granted dial never became a second wire and never wrote HEADERS.
            @Expect(assembly.dialCount(), 1)

            let stop = CancellationSource()
            stop.cancel()
            let stopped = @AssertThrows[IOException](receipt.awaitRetired(
                options: IOOptions(token: stop.token)))
            @Expect(stopped.kind, IOErrorKind.Cancelled)
            @Expect(!receipt.isRetired)
            closeTolerantly(stream)
            waitH2GenerationRetired(receipt)
            @Expect(client.pool.pooledViewCountForTest(), 0)
        } finally { assembly.cleanup(client.pool) }
    }
}

@When[test]
@Test
func failedGoAwayCreditReturnCannotAuthorizeAnotherSubmission(): Unit {
    let assembly = H2GenAssembly()
    let pool = H2GenClient(assembly, Http2ConnectionLimits(), connections: 2).pool
    try {
        let opening = spawnScoped { pool.openRequest("http://example.test/sibling", "GET", endStreamOnHeaders: true) }
        let peer = assembly.awaitWire()
        assembly.handshake(peer, 10u32)
        let sibling = opening.await()
        spawnScoped { requireOrderedHeaders(peer, sibling.id.value) }.await()
        let origin = HttpOrigin.parse("http://example.test/excluded")
        let request = Http1ClientRequest(HttpMethod("GET"))
        let stream = spawnScoped { pool.openPrepared(origin, adaptiveH2Request(origin, request), IOOptions()) }.await()
        let waiting = spawnScoped { completeH2Exchange(stream, None, IOOptions(), { => () }) }
        spawnScoped { requireOrderedHeaders(peer, stream.id.value) }.await()
        peerRespond(peer, sibling.id, 200, [], endStream: false)
        peerData(peer, sibling.id, "a", end: false)
        let buffer = [0u8]
        @Expect(spawnScoped { sibling.reader().read(buffer, options: IOOptions()) }.await(), 1)
        @Expect(buffer, [b'a'])
        // The one consumed byte is below the batching threshold. The real
        // excluded-stream reset flushes it into a now-sealed write scheduler.
        sibling.writer.close()
        spawnScoped {
            peer.pushServerBytes(serializeHttp2Frame(encodeHttp2GoAway(
                Http2GoAway(sibling.id, Http2ErrorCode.NoError, []))))
        }.await()
        let failure = @AssertThrows[IOException](waiting.await())
        @Expect(failure.kind == IOErrorKind.BrokenPipe && failure.transferred == 0)
        @Expect(stream.isClosed() && stream.goAwayEvidence.getOrThrow().definitelyNotProcessed)
        @Expect(pool.observationSnapshot().streamLeases, 1)
        sibling.close()
        @Expect(peer.terminal.abortCalls.load(), 1)
        @Expect(assembly.dialCount(), 1)
    } finally { assembly.cleanup(pool) }
}

@When[test]
@Test
func goAwayAfterCommittedHeadDoesNotOpenTheExcludedStreamsProducer(): Unit {
    let assembly = H2GenAssembly()
    let pool = H2GenClient(assembly, Http2ConnectionLimits(), connections: 2).pool
    try {
        let first = spawnScoped { pool.openRequest("http://example.test/sibling", "GET", endStreamOnHeaders: true) }
        let peer = assembly.awaitWire()
        assembly.handshake(peer, 10u32)
        let sibling = first.await()
        spawnScoped { requireOrderedHeaders(peer, sibling.id.value) }.await()
        let opens = AtomicInt64(0)
        let body = Http1MessageBody(Some(1), { =>
            opens.fetchAdd(1)
            throw IllegalStateException("excluded upload opened the producer")
        }, ownership: HttpBodyOwnership.Replayable)
        let origin = HttpOrigin.parse("http://example.test/excluded")
        let request = Http1ClientRequest(HttpMethod("PUT"), body: Some(body))
        let stream = spawnScoped { pool.openPrepared(origin, adaptiveH2Request(origin, request), IOOptions()) }.await()
        spawnScoped {
            requireOrderedHeaders(peer, stream.id.value)
            peer.pushServerBytes(serializeHttp2Frame(encodeHttp2GoAway(
                Http2GoAway(sibling.id, Http2ErrorCode.NoError, []))))
        }.await()
        peerRespond(peer, sibling.id, 204, [], endStream: true)
        @Expect(spawnScoped { sibling.awaitResponse() }.await().status, 204)
        let completed = completeH2Exchange(stream, Some(body), IOOptions(), { =>
            throw IllegalStateException("excluded upload reached delivery")
        })
        match (completed) {
            case Http2CompleteAttempt.Excluded(error) =>
                @Expect(error.kind == IOErrorKind.BrokenPipe && error.transferred == 0)
            case _ => throw IllegalStateException("the excluded upload became a response")
        }
        @Expect(opens.load() == 0 && stream.isClosed())
        @Expect(pool.observationSnapshot().streamLeases, 1)
        sibling.close()
    } finally { assembly.cleanup(pool) }
}

@When[test]
private class LateH2Producer <: DirectReader {
    private let timing: Clock
    private let lateCount: Int64
    private var initial = true
    let readGate = H2GrantLatch()
    let stopGate = H2GrantLatch()
    let failure: ?IOException

    init(clock: Clock, lateCount: Int64, failure: ?IOException) {
        timing = clock
        this.lateCount = lateCount
        this.failure = failure
    }

    public prop clock: Clock { get() { timing } }

    public func read(target: Array<Byte>, options!: IOOptions): Int64 {
        if (initial) {
            initial = false
            target[0] = b'a'
            target[1] = b'b'
            return 2
        }
        options.withStopNotifications(clock, stopGate.enter, { =>
            readGate.enter()
            target[0] = b'c'
            target[1] = b'd'
            if (let Some(error) <- failure) { throw error }
            lateCount
        })
    }
}

@When[test]
private func observeH2UploadAfterGoAway(count: Int64, producerFailure: ?IOException,
    failingWake!: Int64 = -1, wakeFailure!: ?IOException = None): Unit {
    let clock = H2UploadFaultClock(failingWake, wakeFailure)
    let assembly = H2GenAssembly(clockValue: clock)
    let pool = H2GenClient(assembly, Http2ConnectionLimits(), connections: 2).pool
    let source = LateH2Producer(pool.clock, count, producerFailure)
    try {
        let first = spawnScoped { pool.openRequest("http://example.test/sibling", "GET", endStreamOnHeaders: true) }
        let peer = assembly.awaitWire()
        assembly.handshake(peer, 10u32)
        let sibling = first.await()
        spawnScoped { requireOrderedHeaders(peer, sibling.id.value) }.await()
        let origin = HttpOrigin.parse("http://example.test/upload")
        let body = Http1MessageBody(Some(4), { => source }, ownership: HttpBodyOwnership.Replayable)
        let request = Http1ClientRequest(HttpMethod("PUT"), body: Some(body))
        let stream = spawnScoped { pool.openPrepared(origin, adaptiveH2Request(origin, request), IOOptions()) }.await()
        stream.confirmInitialHead(IOOptions())
        let options = if (failingWake > 0) { IOOptions(deadline: Some(clock.now() + Duration.minute)) }
            else { IOOptions() }
        let waiting = spawnScoped { =>
            try {
                let result = completeH2Exchange(stream, Some(body), options, { => () })
                (Some(result), None<Exception>)
            } catch (failure: Exception) { (None<Http2CompleteAttempt>, Some(failure)) }
        }
        spawnScoped {
            requireOrderedHeaders(peer, stream.id.value)
            let accepted = peer.nextFrame()
            @Expect(accepted.header.streamId.value == stream.id.value && accepted.payload == [b'a', b'b'])
        }.await()
        source.readGate.awaitEntry()
        spawnScoped {
            peer.pushServerBytes(serializeHttp2Frame(encodeHttp2GoAway(
                Http2GoAway(sibling.id, Http2ErrorCode.NoError, []))))
        }.await()
        source.stopGate.awaitEntry()
        peerRespond(peer, sibling.id, 204, [], endStream: true)
        @Expect(spawnScoped { sibling.awaitResponse() }.await().status, 204)
        source.stopGate.release()
        source.readGate.release()
        let (completion, error) = waiting.await()
        if (failingWake > 0) {
            @Expect(completion.isNone() && refEq(error.getOrThrow(), clock.failure))
            @Expect(clock.failedCancellations.load() == 1)
            options.checkActive(clock)
            @Expect(assembly.dialCount(), 1)
        } else if (let Some(original) <- producerFailure) {
            @Expect(assembly.dialCount(), 1)
            @Assert(completion.isNone())
            let failure = (error.getOrThrow() as IOException).getOrThrow()
            @Expect(failure.kind == original.kind && failure.transferred == 2)
            let projected = (failure.causes[0] as IOException).getOrThrow()
            if (original.transferred == 2) { @Expect(refEq(projected, original)) }
            else {
                @Expect(projected.transferred, 2)
                @Expect(refEq(projected.causes[0], original))
            }
        } else {
            match (completion.getOrThrow()) {
                case Http2CompleteAttempt.Excluded(refusal) =>
                    @Expect(error.isNone() && refusal.kind == IOErrorKind.BrokenPipe && refusal.transferred == 2)
                case _ => throw IllegalStateException("the original producer returned an excluded response")
            }
        }
        let opaque: Array<Byte> = [9, 7, 5, 3, 1, 2, 4, 6]
        spawnScoped {
            peer.pushServerBytes(serializeHttp2Frame(encodeHttp2Ping(opaque)))
            let ping = decodeHttp2Ping(peer.nextFrame())
            @Expect(ping.ack && ping.opaqueData == opaque)
        }.await()
        @Expect(pool.observationSnapshot().streamLeases, 1)
        sibling.close()
    } finally {
        source.stopGate.release()
        source.readGate.release()
        assembly.cleanup(pool)
    }
}

@When[test]
@Test
func goAwayReplaysNeitherLateSourceBytesNorProducerErrorsOnTheOriginalStream(): Unit {
    observeH2UploadAfterGoAway(2, None<IOException>)
    observeH2UploadAfterGoAway(0, None<IOException>)
    observeH2UploadAfterGoAway(0, Some(IOException(IOErrorKind.Cancelled, 2)))
    observeH2UploadAfterGoAway(0, Some(IOException(IOErrorKind.BrokenPipe, 2)))
}


@When[test]
private class UploadDeadlineReader <: DirectReader {
    private let bodyClock: Clock
    private let stopped: () -> Unit
    private var calls = 0
    let lateRead = H2GrantLatch()

    init(bodyClock: Clock, stopped: () -> Unit) { this.bodyClock = bodyClock; this.stopped = stopped }
    public prop clock: Clock { get() { bodyClock } }
    public func read(destination: Array<Byte>, options!: IOOptions): Int64 {
        @Expect(options.deadline.isNone())
        calls++
        if (calls == 1) { destination[0] = b'a'; return 1 }
        return options.withStopNotifications(clock, stopped, { =>
            lateRead.enter()
            destination[0] = b'b'
            1
        })
    }
}

@When[test]
private class H2OpeningDetachClock <: Clock {
    private let clock = ManualClock()
    private let armed = AtomicInt64(0)
    let failure = IllegalStateException("first HTTP/2 view notification failed to detach")

    func arm(): Unit { armed.store(1) }
    public func now(): MonotonicInstant { clock.now() }
    public func scheduleWake(at: MonotonicInstant, notify: () -> Unit): WakeToken {
        H2OpeningDetachWake(clock.scheduleWake(at, notify), armed, failure)
    }
}

@When[test]
private class H2OpeningDetachWake <: WakeToken {
    H2OpeningDetachWake(let alarm: WakeToken, let armed: AtomicInt64, let failure: IllegalStateException) {}

    public func cancelWake(): Unit {
        alarm.cancelWake()
        if (armed.compareAndSwap(1, 0)) { throw failure }
    }
}

@When[test]
private class DrainObserverClock <: Clock {
    private let source = ManualClock()
    private let state = AtomicInt64(0)
    public let completed = AtomicInt64(0)
    var inspect: () -> Unit = { => () }
    private let observer = AtomicInt64(-1)

    func arm(): Unit {
        observer.store(Thread.currentThread.id)
        let _ = state.compareAndSwap(0, 1)
    }

    public func now(): MonotonicInstant {
        if (observer.load() == Thread.currentThread.id && state.compareAndSwap(1, 2)) {
            inspect()
            let _ = completed.fetchAdd(1)
        }
        source.now()
    }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        source.scheduleWake(at, onDue)
    }
}

@When[test]
private class H2ResponsePhaseClock <: Clock {
    let manual = ManualClock()
    let armed = H2GrantLatch()
    var scheduled: ?MonotonicInstant = None

    public func now(): MonotonicInstant { manual.now() }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        let alarm = manual.scheduleWake(at, onDue)
        scheduled = Some(at)
        armed.enter()
        alarm
    }
}

@When[test]
private func verifyResponseHeadBudget(expire: Bool): Unit {
    let time = H2ResponsePhaseClock()
    let assembly = H2GenAssembly(clockValue: time)
    let client = assembly.pool()
    let body = Http1MessageBody(Some(3), { =>
        time.manual.advance(5 * Duration.second)
        DirectBytesReader(ByteView("abc"))
    }, ownership: HttpBodyOwnership.Replayable)
    let request = Http1ClientRequest(HttpMethod("PUT"),
        NetworkTimeoutPolicy(responseHeaders: Some(Duration.second)), body: Some(body))
    try {
        let pending = spawnScoped { client.request("http://example.test/staged-response", request) }
        let peer = assembly.awaitWire()
        assembly.handshake(peer, 8u32)
        spawnScoped {
            requireOrderedHeaders(peer, 1u32)
            @Expect(peer.nextFrame().payload, [b'a', b'b', b'c'])
            let ending = peer.nextFrame()
            @Expect(ending.header.flags.isEndStream() && ending.payload.isEmpty())
        }.await()
        time.armed.awaitEntry()
        let streamId = Http2StreamId(1u32)
        try {
            @Expect(time.scheduled, Some(time.now() + Duration.second))
            if (expire) {
                peerRespond(peer, streamId, 200, [], endStream: true)
                let echo = Array<Byte>(8, repeat: b'h')
                let reply = spawnScoped {
                    peer.pushServerBytes(serializeHttp2Frame(encodeHttp2Ping(echo)))
                    decodeHttp2Ping(peer.requireFrame(6u8))
                }.await()
                @Expect(reply.ack && reply.opaqueData == echo)
                time.manual.advance(Duration.second)
            } else { peerRespond(peer, streamId, 200, [], endStream: false) }
        } finally { time.armed.release() }
        if (expire) {
            let failure = @AssertThrows[IOException](pending.await())
            @Expect(failure.kind == IOErrorKind.TimedOut && failure.transferred == 3)
            @Expect(client.observationSnapshot().streamLeases, 0)
        } else {
            let stream = pending.await()
            time.manual.advance(Duration.second)
            peerData(peer, streamId, "done", end: true)
            @Expect(readText(stream, 4), "done")
            stream.close()
        }
        @Expect(assembly.dialCount(), 1)
    } finally { time.armed.release(); assembly.cleanup(client) }
}
@When[test]
@Test
func lateSourceExclusionDoesNotReplayAfterEitherWakeCleanupFails(): Unit {
    observeH2UploadAfterGoAway(2, None<IOException>, failingWake: 1)
    observeH2UploadAfterGoAway(2, None<IOException>, failingWake: 2)
}

@When[test]
private func foreignOrderlyUploadStop(): IOException {
    let assembly = H2GenAssembly()
    let pool = H2GenClient(assembly, Http2ConnectionLimits()).pool
    try {
        let opening = spawnScoped { pool.openRequest("http://example.test/other", "PUT", endStreamOnHeaders: false) }
        let peer = assembly.awaitWire()
        assembly.handshake(peer, 10u32)
        let stream = opening.await()
        return spawnScoped {
            requireOrderedHeaders(peer, stream.id.value)
            peerRespond(peer, stream.id, 204, [], endStream: true)
            peer.pushServerBytes(serializeHttp2Frame(encodeHttp2RstStream(stream.id, Http2ErrorCode.NoError)))
            let opaque: Array<Byte> = [0, 1, 2, 3, 4, 5, 6, 7]
            peer.pushServerBytes(serializeHttp2Frame(encodeHttp2Ping(opaque)))
            let ack = decodeHttp2Ping(peer.nextFrame())
            @Expect(ack.ack && ack.opaqueData == opaque)
            @Expect(stream.awaitResponse().status, 204)
            @AssertThrows[IOException](stream.output().write(ByteView("unwanted"), options: IOOptions()))
        }.await()
    } finally { assembly.cleanup(pool) }
}

@When[test]
@Test
func goAwayDoesNotAcceptAnotherConnectionsOrderlyResetAsAnUploadReceipt(): Unit {
    let otherClosure = foreignOrderlyUploadStop()
    @Expect(otherClosure.kind == IOErrorKind.Closed && otherClosure.transferred == 0)
    observeH2UploadAfterGoAway(0, Some(otherClosure))
    observeH2UploadAfterGoAway(2, None, failingWake: 1, wakeFailure: Some(otherClosure))
    observeH2UploadAfterGoAway(2, None, failingWake: 2, wakeFailure: Some(otherClosure))
}

@When[test]
private class H2UploadFaultClock <: Clock {
    private let time = SystemClock()
    private let faultAt: Int64
    private let armed = AtomicInt64(0)
    let failedCancellations = AtomicInt64(0)
    let failure: Exception

    init(faultAt: Int64, overrideFailure: ?IOException) {
        this.faultAt = faultAt
        failure = if (let Some(original) <- overrideFailure) { original }
            else { IllegalStateException("original upload wake cleanup failed") }
    }
    public func now(): MonotonicInstant { time.now() }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        let token = time.scheduleWake(at, onDue)
        // At upload entry the observer arms first, then the inner copy. No
        // earlier call uses a deadline in this fixture.
        if (armed.fetchAdd(1) + 1 == faultAt) { return H2UploadFaultWake(token, this) }
        token
    }
}

@When[test]
private class H2UploadFaultWake <: WakeToken {
    H2UploadFaultWake(let token: WakeToken, let owner: H2UploadFaultClock) {}
    public func cancelWake(): Unit {
        token.cancelWake()
        owner.failedCancellations.fetchAdd(1)
        throw owner.failure
    }
}

/* Pool plus its bounded policy, kept out of the assembly so a case can vary
 * connection limits without a second fixture type. */
@When[test]
private class H2GenClient {
    let pool: Http2Client

    init(assembly: H2GenAssembly, limits: Http2ConnectionLimits, connections!: Int64 = 1) {
        pool = Http2Client(HttpRoute(assembly), policy: Http2PoolPolicy(maximumConnections: connections,
            maximumConnectionsPerOrigin: connections), connectionLimits: limits)
    }
}

/* Blocks the pool at its post-grant start check until the test releases it. */
@When[test]
private class H2GrantLatch {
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
private func waitH2GenerationRetired(receipt: HttpPoolRetirement, milliseconds!: Int64 = 5000): Unit {
    let deadline = MonoTime.now() + Duration.millisecond * milliseconds
    while (!receipt.isRetired) {
        if (deadline - MonoTime.now() <= Duration.Zero) {
            throw IllegalStateException("HTTP/2 generation receipt did not settle")
        }
        sleep(Duration.millisecond)
    }
}

/* With one ordinary slot Resident in the paused writer, a third request must
 * be refused by the queue bound rather than queued. */
@When[test]
private func readText(stream: Http2Stream, size: Int64): String {
    let bytes = Array<Byte>(size, repeat: 0u8)
    let count = spawnScoped { stream.reader().read(bytes, options: IOOptions()) }.await()
    if (count != size) { throw IllegalStateException("short HTTP/2 read: ${count}") }
    String.fromUtf8(bytes)
}

/* A revoked or already-aborted view may report its own terminal refusal on
 * close; every case asserts the lease accounting separately. */
@When[test]
private func closeTolerantly(stream: Http2Stream): Unit {
    try { spawnScoped { stream.close() }.await() }
    catch (_: Exception) {} catch (_: Error) {}
}

@When[test]
private func wireBarrierResume(assembly: H2GenAssembly): Unit {
    if (let Some(wire) <- assembly.firstWire()) { wire.writerBarrier.resume() }
}

@When[test]
private func wireBarrierReleaseHeldWrite(assembly: H2GenAssembly): Unit {
    if (let Some(wire) <- assembly.firstWire()) { wire.writerBarrier.releaseHeldWrite() }
}

/* The disposal worker records its selection; -1 until then. A bounded wait
 * keeps a lost selection from turning into an unowned hang. */
@When[test]
private func awaitH2DisposalModeChoice(chosen: AtomicInt64, milliseconds!: Int64 = 5000): Int64 {
    let deadline = MonoTime.now() + Duration.millisecond * milliseconds
    while (chosen.load() < 0) {
        if (deadline - MonoTime.now() <= Duration.Zero) {
            throw IllegalStateException("HTTP/2 disposal worker never sampled its mode")
        }
        sleep(Duration.millisecond)
    }
    chosen.load()
}

@When[test]
private func requireOrderedHeaders(wire: H2GenTransport, expected: UInt32): Unit {
    let frame = wire.nextFrame()
    @Assert(http2FrameTypeCode(frame.header.frameType), 1u8)
    @Assert(frame.header.streamId.value, expected)
}

@When[test]
private func peerRespond(wire: H2GenTransport, id: Http2StreamId, status: Int64,
    fields: Array<(String, String)>, endStream!: Bool = true): Unit {
    let block = HpackEncoder().encode(encodeHttp2ResponseFields(status, fields))
    spawnScoped {
        wire.pushServerBytes(serializeHttp2Frame(Http2Frame(
            Http2FrameHeader(UInt32(block.size), Http2FrameType.Headers,
                Http2Flags(raw: if (endStream) { 5u8 } else { 4u8 }), id), block)))
    }.await()
}

@When[test]
private func peerData(wire: H2GenTransport, id: Http2StreamId, text: String, end!: Bool): Unit {
    let payload = text.toArray()
    spawnScoped {
        wire.pushServerBytes(serializeHttp2Frame(Http2Frame(
            Http2FrameHeader(UInt32(payload.size), Http2FrameType.Data,
                Http2Flags(raw: if (end) { 1u8 } else { 0u8 }), id), payload)))
    }.await()
}

@When[test]
private func verifyDiscardedDataCredit(wire: H2GenTransport, id: Http2StreamId): Unit {
    // Two maximum wire payloads cross both update thresholds. The first
    // includes two padding bytes and their length prefix; none may be copied.
    let block = Array<Byte>(16384, repeat: 0x58)
    block[0] = 2
    for (flags in [8u8, 0u8]) {
        wire.pushServerBytes(serializeHttp2Frame(Http2Frame(
            Http2FrameHeader(16384u32, Http2FrameType.Data, Http2Flags(raw: flags), id), block)))
    }
    let streamCredit = wire.nextFrame()
    @Expect(streamCredit.header.streamId.value, id.value)
    @Expect(decodeHttp2WindowUpdate(streamCredit), 32768u32)
    let connectionCredit = wire.nextFrame()
    @Expect(connectionCredit.header.streamId.value, 0u32)
    @Expect(decodeHttp2WindowUpdate(connectionCredit), 32768u32)
    // End the advertised message exactly. Detaching flushes only the final
    // connection credit; the PING then proves no reset preceded its ACK.
    wire.pushServerBytes(serializeHttp2Frame(Http2Frame(
        Http2FrameHeader(5u32, Http2FrameType.Data, Http2Flags(raw: 1u8), id), [1, 2, 3, 4, 5])))
    let opaque: Array<Byte> = [9, 7, 5, 3, 1, 2, 4, 6]
    wire.pushServerBytes(serializeHttp2Frame(encodeHttp2Ping(opaque)))
    let finalCredit = wire.nextFrame()
    @Expect(finalCredit.header.streamId.value, 0u32)
    @Expect(decodeHttp2WindowUpdate(finalCredit), 5u32)
    let ping = decodeHttp2Ping(wire.nextFrame())
    @Expect(ping.ack && ping.opaqueData == opaque)
}

/* Scripted h2c peer over two public DirectPipes. Client bytes are readable
 * through `requireFrame`; server bytes are pushed into the client's reader. */
@When[test]
private class H2GenTransport {
    let reader: DirectReader
    private let inboundWriter: DirectPipeWriter
    private let outboundReader: DirectPipeReader
    private let outboundWriter: DirectPipeWriter
    let terminal: H2GenTerminal
    let writerBarrier: H2GenBarrier
    private let parser = Http2FrameParser()
    private let readyFrames = ArrayList<Http2Frame>()

    init(clock: Clock) {
        let (clientSideReader, clientSideWriter) = pipeDirectOnClock(65536, clock)
        outboundReader = clientSideReader
        outboundWriter = clientSideWriter
        let (peerSideReader, peerSideWriter) = pipeDirectOnClock(65536, clock)
        reader = peerSideReader
        inboundWriter = peerSideWriter
        let barrier = H2GenBarrier(clientSideWriter)
        writerBarrier = barrier
        terminal = H2GenTerminal({ => barrier.resume(); peerSideWriter.close() },
            { => barrier.resume(); peerSideWriter.abort() })
    }

    prop writer: DirectWriter { get() { writerBarrier } }

    func pushServerBytes(bytes: Array<Byte>): Unit {
        var offset: Int64 = 0
        while (offset < bytes.size) {
            let count = inboundWriter.write(ByteView(bytes.slice(offset, bytes.size - offset)),
                options: IOOptions())
            if (count <= 0) { break }
            offset += count
        }
    }

    func readClientBytes(): Array<Byte> {
        let buffer = Array<Byte>(65536, repeat: 0u8)
        let count = outboundReader.read(buffer, options: IOOptions())
        if (count <= 0) { return Array<Byte>() }
        buffer[0..count]
    }

    func nextFrame(): Http2Frame {
        while (readyFrames.isEmpty()) {
            let bytes = readClientBytes()
            if (bytes.isEmpty()) { throw IllegalStateException("peer ended before expected HTTP/2 frame") }
            for (frame in parser.feed(bytes)) { readyFrames.add(frame) }
        }
        readyFrames.remove(at: 0)
    }

    func requireFrame(kind: Byte): Http2Frame {
        var frame = nextFrame()
        while (http2FrameTypeCode(frame.header.frameType) != kind) { frame = nextFrame() }
        frame
    }

    func closePipes(): Unit {
        try { inboundWriter.abort() } catch (_: Exception) {}
        try { outboundWriter.abort() } catch (_: Exception) {}
    }
}

@When[test]
private class H2GenBarrier <: DirectWriter {
    private let target: DirectWriter
    private let gate = Monitor()
    private var paused = false
    private var pausedWrite = false
    private var holdWrites = false
    private var heldWrite = false

    init(target: DirectWriter) { this.target = target }
    public prop clock: Clock { get() { target.clock } }

    func pause(): Unit { synchronized(gate) { pausedWrite = false; paused = true } }
    func awaitPausedWrite(): Unit { synchronized(gate) { while (!pausedWrite) { gate.wait() } } }
    func resume(): Unit { synchronized(gate) { paused = false; gate.notifyAll() } }

    /* Independent of `resume`: a terminal abort releases the pause, not this
     * hold, so the writer task can be held after its transport retired. */
    func holdNextWrite(): Unit { synchronized(gate) { holdWrites = true } }
    func awaitHeldWrite(): Unit { synchronized(gate) { while (!heldWrite) { gate.wait() } } }
    func releaseHeldWrite(): Unit { synchronized(gate) { holdWrites = false; gate.notifyAll() } }

    public func write(bytes: ByteView, options!: IOOptions): Int64 {
        synchronized(gate) {
            if (paused) { pausedWrite = true; gate.notifyAll() }
            while (paused) { gate.wait() }
            if (holdWrites) { heldWrite = true; gate.notifyAll() }
            while (holdWrites) { gate.wait() }
        }
        target.write(bytes, options: options)
    }
}

@When[test]
private class H2GenTerminal <: DirectResource & HttpPhysicalRetirementEvidence {
    private let gate = Monitor()
    private var closeCount: Int64 = 0
    private var closed = false
    public let abortCalls = AtomicInt64(0)
    private let stop: () -> Unit
    private let discard: () -> Unit
    var afterAbort: () -> Unit = { => () }

    init(stop: () -> Unit, discard: () -> Unit) {
        this.stop = stop
        this.discard = discard
    }

    public prop clock: Clock { get() { SystemClock() } }
    prop closeCalls: Int64 { get() { synchronized(gate) { closeCount } } }

    public func close(options!: IOOptions): Unit {
        synchronized(gate) { closeCount++ }
        stop()
        synchronized(gate) { closed = true }
    }

    public func abort(): Unit {
        let _ = abortCalls.fetchAdd(1)
        discard()
        synchronized(gate) { closed = true }
        afterAbort()
    }

    public func isClosed(): Bool { synchronized(gate) { closed } }
    public func physicalRetirementConfirmed(): Bool { isClosed() }
}

/* Each assembled origin gets a fresh scripted peer. */
@When[test]
private class H2GenAssembly <: HttpConnectionAssembly {
    private let gate = Monitor()
    private let transports = ArrayList<H2GenTransport>()
    private let holdPreface: Bool
    private let clockValue: Clock

    init(holdPreface!: Bool = false, clockValue!: Clock = SystemClock()) {
        this.holdPreface = holdPreface
        this.clockValue = clockValue
    }

    public prop clock: Clock { get() { clockValue } }

    public func assemble(origin: HttpOrigin, options!: IOOptions): HttpDuplex {
        options.checkActive(clock)
        let transport = H2GenTransport(clock)
        if (holdPreface) { transport.writerBarrier.pause() }
        synchronized(gate) { transports.add(transport); gate.notifyAll() }
        HttpDuplex(transport.reader, transport.writer, transport.terminal)
    }

    func pool(): Http2Client {
        Http2Client(HttpRoute(this), policy: Http2PoolPolicy(maximumConnections: 1,
            maximumConnectionsPerOrigin: 1))
    }

    func firstWire(): Option<H2GenTransport> {
        synchronized(gate) {
            if (transports.size == 0) { None<H2GenTransport> } else { Some(transports[0]) }
        }
    }

    func awaitWire(index!: Int64 = 0): H2GenTransport {
        synchronized(gate) {
            while (transports.size <= index) { gate.wait() }
            transports[index]
        }
    }

    func dialCount(): Int64 { synchronized(gate) { transports.size } }

    func handshake(peer: H2GenTransport, maximum: UInt32): Unit {
        let startup = spawnScoped { peer.readClientBytes() }.await()
        if (startup[0..24] != http2ClientPreface()) { throw IllegalStateException("missing client preface") }
        spawnScoped {
            peer.pushServerBytes(serializeHttp2Frame(encodeHttp2Settings(
                [Http2Setting(Http2SettingId.MaxConcurrentStreams, maximum)])))
        }.await()
        let ack = spawnScoped { peer.requireFrame(4u8) }.await()
        if (!ack.header.flags.isAck()) { throw IllegalStateException("missing SETTINGS ACK") }
    }

    func cleanup(client: Http2Client): Unit {
        spawnScoped {
            try { client.close() }
            finally { for (transport in transports) { transport.closePipes() } }
        }.await()
    }
}
