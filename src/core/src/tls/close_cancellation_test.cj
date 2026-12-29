/*
 * Close, cancellation and release bounds for `TlsSession`.
 *
 * Adapted from Wirestack `src/internal/tls_engine/connection_test.cj` at
 * commit d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-intake.md): the cases
 * `closeCancellationInterruptsAnExistingBackgroundReadWithinTheBound`,
 * `closeCancellationDoesNotWaitBehindAnExistingCiphertextWrite`,
 * `closeDeadlineExpiresWhileAnExistingBackgroundReadOwnsPumpAdmission` and
 * `concurrentCloseAndAbortReleaseUnderlyingResourcesOnce`.
 *
 * Changed for Oros: the duplex is a scripted `oros.io` transport on an injected
 * `ManualClock`, so every fact asserted here belongs to `TlsSession` and not to
 * the kernel. Each case keeps one upstream obligation — a stop that arrives
 * while a direction owns the pump decides the close within the caller's budget,
 * the blocked direction is woken rather than abandoned, and the engine and
 * duplex are released exactly once — and fixes the release point Oros adds: the
 * engine lives until the direction that owns it really returns. The upstream
 * "close does not wait behind an in-flight ciphertext write" case is asserted as
 * the Oros contract instead: `close` never stages close_notify while another
 * direction owns the ciphertext pump, so the write keeps its exact prefix.
 */

package oros.tls

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.{CancellationRegistration, CancellationSource}
@When[test]
import oros.io.{DirectReader, DirectResource, DirectWriter, IOErrorKind, IOException, IOOptions}
@When[test]
import oros.testing.ManualClock
@When[test]
import oros.time.Clock
@When[test]
import std.collection.ArrayList
@When[test]
import std.sync.{AtomicInt64, Monitor}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

/* ---- fixtures ---- */

/*
 * A scripted engine with no plaintext of its own. The handshake needs no peer
 * record; shutdown can be made to wait for one, which is the only way a peer
 * can hold `close` inside its shutdown loop.
 */
@When[test]
private class ClosureEngine <: TlsEngine {
    private let needPeerRecordForShutdown: Bool
    private var pending: Int64 = 0
    private var fed: Int64 = 0
    private var shutdownFed: Int64 = -1
    private var closed = false
    let closes = AtomicInt64(0)
    var handshakeFailure: ?TlsException = None
    var readFailure: ?IOException = None
    let shutdownCalls = AtomicInt64(0)

    init(needPeerRecordForShutdown!: Bool = false) {
        this.needPeerRecordForShutdown = needPeerRecordForShutdown
    }

    public func handshakeStep(): TlsHandshakeStep {
        if (let Some(failure) <- handshakeFailure) { throw failure }
        pending += 3
        TlsHandshakeStep.Complete
    }

    public func pendingCiphertext(): Int64 { pending }

    public func drainCiphertext(destination: Array<Byte>): Int64 {
        let count = min(pending, destination.size)
        for (index in 0..count) { destination[index] = 0x7a }
        pending -= count
        count
    }

    public func feedCiphertext(source: ByteView): Int64 {
        fed += source.size
        source.size
    }

    public func readPlaintext(destination: Array<Byte>): TlsPlaintextRead {
        if (let Some(failure) <- readFailure) { throw failure }
        TlsPlaintextRead.WantRead
    }

    public func writePlaintext(source: ByteView): TlsPlaintextWrite {
        pending += source.size
        TlsPlaintextWrite.Consumed(source.size)
    }

    public func shutdownStep(): TlsShutdownStep {
        let _ = shutdownCalls.fetchAdd(1)
        if (needPeerRecordForShutdown) {
            if (shutdownFed < 0) { shutdownFed = fed }
            if (fed == shutdownFed) { return TlsShutdownStep.WantRead }
        }
        pending += 2
        TlsShutdownStep.Complete
    }

    public func close(): Unit {
        let _ = closes.fetchAdd(1)
        closed = true
    }

    public func isClosed(): Bool { closed }
}

/*
 * A read direction whose first `parkingCalls` calls park. `honourStop` is the
 * difference between the two real transports this file needs: one that returns
 * the caller's own stop (a deadline- or cancellation-aware socket) and one that
 * reports a bare end of stream only when the host is really gone. After
 * `releaseAll` nothing parks again, so a later handshake or shutdown read is
 * not held by a fixture that has already served its purpose.
 */
@When[test]
private class ClosureParkedReader <: DirectReader {
    let clockSource: Clock
    private let gate = Monitor()
    private var calls = 0
    private var released = 0
    private var parkingCalls: Int64
    private let honourStop: Bool
    private var localAbort = false

    private let skippedReads: Int64

    init(clock: Clock, honourStop!: Bool, parkingCalls!: Int64 = 1, skippedReads!: Int64 = 0) {
        clockSource = clock
        this.honourStop = honourStop
        this.parkingCalls = parkingCalls
        this.skippedReads = skippedReads
    }

    public prop clock: Clock { get() { clockSource } }

    func awaitCalls(count: Int64): Unit {
        synchronized(gate) {
            while (calls < count) { gate.wait() }
        }
    }

    func abortRead(): Unit {
        synchronized(gate) {
            localAbort = true
            released = calls
            gate.notifyAll()
        }
    }

    func releaseOne(): Unit {
        synchronized(gate) {
            released++
            gate.notifyAll()
        }
    }

    func releaseAll(): Unit {
        synchronized(gate) {
            parkingCalls = 0
            released = calls
            gate.notifyAll()
        }
    }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        let subscription: ?CancellationRegistration = if (honourStop) {
            Some(options.token.subscribe({ => releaseOne() }))
        } else { None<CancellationRegistration> }
        try {
            synchronized(gate) {
                calls++
                gate.notifyAll()
                if (calls > skippedReads && calls <= skippedReads + parkingCalls) {
                    while (released < calls) { gate.wait() }
                }
                if (localAbort) { throw IOException(IOErrorKind.Closed, 0) }
            }
            /* A stop-aware transport reports the caller's stop; a bare one just
             * ends, and the session classifies that as truncation. */
            if (honourStop) { options.checkActive(clockSource) }
            0
        } finally {
            match (subscription) {
                case Some(value) => value.unsubscribe()
                case None => ()
            }
        }
    }
}

/*
 * A write direction whose first `parkingWrites` calls park inside the
 * ciphertext flush. Only the "in-flight write" case uses it; every other case
 * constructs it already released.
 */
@When[test]
private class ClosureParkedWriter <: DirectWriter {
    let clockSource: Clock
    private let gate = Monitor()
    private var calls = 0
    private var released = 0
    private var parkingWrites: Int64
    private let skippedWrites: Int64
    let written = ArrayList<Byte>()
    var writeFailure: ?IOException = None

    init(clock: Clock, parkingWrites!: Int64 = 0, skippedWrites!: Int64 = 0) {
        clockSource = clock
        this.parkingWrites = parkingWrites
        this.skippedWrites = skippedWrites
    }

    public prop clock: Clock { get() { clockSource } }

    func awaitCalls(count: Int64): Unit {
        synchronized(gate) {
            while (calls < count) { gate.wait() }
        }
    }

    func releaseAll(): Unit {
        synchronized(gate) {
            parkingWrites = 0
            released = calls
            gate.notifyAll()
        }
    }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        synchronized(gate) {
            calls++
            gate.notifyAll()
            if (calls > skippedWrites && calls <= skippedWrites + parkingWrites) {
                while (released < calls) { gate.wait() }
            }
        }
        if (let Some(failure) <- writeFailure) { throw failure }
        for (index in 0..source.size) { written.add(source[index]) }
        source.size
    }
}

/*
 * The terminal handle. `onAbort` is what the stopped duplex does to the
 * directions it owns; a test that keeps one of them parked installs a different
 * action to observe the interval between "stop requested" and "read returned".
 */
@When[test]
private class ClosureTerminal <: DirectResource {
    let clockSource: Clock
    var onAbort: () -> Unit = { => () }
    let aborts = AtomicInt64(0)

    init(clock: Clock) { clockSource = clock }

    public prop clock: Clock { get() { clockSource } }

    let gracefulCloses = AtomicInt64(0)

    public func close(options!: IOOptions = IOOptions()): Unit {
        let _ = gracefulCloses.fetchAdd(1)
        abort()
    }

    public func abort(): Unit {
        let _ = aborts.fetchAdd(1)
        onAbort()
    }

    public func isClosed(): Bool { aborts.load() > 0 }
}

@When[test]
private class ClosureProvider <: TlsProvider {
    private let manifestValue = TlsProviderManifest("closure", "1", "closure", "scripted", "0", 0x67fu64)
    private let engine: TlsEngine

    init(engine: TlsEngine) { this.engine = engine }

    public func manifest(): TlsProviderManifest { manifestValue }

    public func capabilities(): TlsCapabilities { TlsCapabilities.fromManifest(manifestValue) }

    public func runtimeSnapshot(): TlsRuntimeSnapshot {
        TlsRuntimeSnapshot(manifestValue, "scripted", "scripted", false, "scripted",
            Array<String>(), Array<String>(), Array<String>())
    }

    public func createClientEngine(context: TlsClientContext, reference: TlsReferenceIdentity,
        serverName!: ?String = None, peerPort!: ?UInt16 = None): TlsEngine { engine }

    public func createServerEngine(context: TlsServerContext): TlsEngine { engine }

    public func fillSecureRandom(output: Array<Byte>): Unit { () }

    public func close(): Unit { () }
}

@When[test]
private func closureSession(engine: TlsEngine, reader: DirectReader, writer: DirectWriter,
    terminal: DirectResource): TlsSession {
    let provider = ClosureProvider(engine)
    let capabilities = TlsCapabilities.fromManifest(provider.manifest(), systemTrustAvailable: true)
    let trust = TlsTrustPolicy.customRoots(TlsCertificateChain([TlsCertificate([0x30u8])]))
    let context = TlsClientContext.builder(capabilities).trust(trust).build()
    TlsSession.connect(provider, context, TlsReferenceIdentity.dns("closure.example"), reader, writer, terminal,
        ciphertextChunk: 64)
}

/* ---- cases ---- */

@When[test]
@Test
func handshakeOwnershipKeepsPlaintextEngineLocalAndReleasesOnce(): Unit {
    let wire = ForbiddenRecordIO()
    let engine = BoundaryOwnershipEngine()
    let terminal = ClosureTerminal(wire.clock)
    let session = closureSession(engine, wire, wire, terminal)
    let output = [77u8, 77u8]
    @Expect(session.read(output), 1)
    @Expect(output, [42u8, 77u8])
    @Expect(session.write(ByteView([1u8, 2u8, 3u8])), 3)
    @Expect(engine.written, [1u8, 2u8, 3u8])
    @Expect(session.plaintextBytesRead == 1 && session.plaintextBytesWritten == 3 && wire.calls == 0)
    session.close()
    session.close()
    @Expect(engine.closes == 1 && terminal.aborts.load() == 1 && terminal.gracefulCloses.load() == 0)
    @Expect(session.isClosed() && session.closureEvidence == Some(TlsClosureEvidence.CloseNotify))
}

@When[test]
@Test
func closeFlushFailurePreservesTransportFailureAndReleasesOnce(): Unit {
    let clock = ManualClock()
    let reader = ClosureParkedReader(clock, honourStop: false, parkingCalls: 0)
    let writer = ClosureParkedWriter(clock)
    let terminal = ClosureTerminal(clock)
    let engine = ClosureEngine()
    let session = closureSession(engine, reader, writer, terminal)
    let before = writer.written.size
    let original = IOException(IOErrorKind.BrokenPipe, 0, nativeStatus: 32)
    writer.writeFailure = Some(original)
    let failure = @AssertThrows[IOException](session.close())
    @Expect(refEq(failure, original) && failure.transferred == 0 && writer.written.size == before)
    @Expect(session.isClosed() && session.state == TlsConnectionState.Aborted)
    @Expect(session.closureEvidence, Some(TlsClosureEvidence.LocalAbort))
    session.abort()
    @Expect(engine.closes.load() == 1 && terminal.aborts.load() == 1 && terminal.gracefulCloses.load() == 0)
}

@When[test]
@Test
func cancelledCloseDecidesWhileBackgroundReadOwnsPump(): Unit {
    let clock = ShutdownWaitClock()
    let reader = ClosureParkedReader(clock, honourStop: false)
    let terminal = ClosureTerminal(clock)
    terminal.onAbort = reader.abortRead
    let engine = ClosureEngine(needPeerRecordForShutdown: true)
    let session = closureSession(engine, reader, ClosureParkedWriter(clock), terminal)
    let reading = spawn { @AssertThrows[IOException](session.read([77u8])) }
    let stop = CancellationSource()
    try {
        reader.awaitCalls(1)
        let due = clock.now() + Duration.second
        let closing = spawn {
            @AssertThrows[IOException](session.close(options: IOOptions(token: stop.token, deadline: Some(due))))
        }
        clock.awaitRegistration(due)
        @Assert(session.state, TlsConnectionState.Closing)
        stop.cancel()
        let failure = closing.get(Duration.second)
        @Expect(failure.kind == IOErrorKind.Cancelled && failure.transferred == 0)
        let interrupted = reading.get(Duration.second)
        @Expect(interrupted.kind == IOErrorKind.Closed && interrupted.transferred == 0)
        @Expect(clock.base.pending == 0 && engine.shutdownCalls.load() == 0)
        @Expect(session.isClosed() && session.closureEvidence == Some(TlsClosureEvidence.LocalAbort))
        @Expect(engine.closes.load() == 1 && terminal.aborts.load() == 1)
    } finally { reader.releaseAll(); stop.cancel() }
}

// The wait is the engine's peer record, not an extra transport.close call.
@When[test]
@Test
func shutdownPeerRecordAndDeadlineHaveDistinctTerminalEvidence(): Unit {
    for (expired in [false, true]) {
        let reader = ShutdownRecordReader()
        let terminal = ClosureTerminal(reader.clock)
        let writer = ClosureParkedWriter(reader.clock)
        let engine = ClosureEngine(needPeerRecordForShutdown: true)
        let session = closureSession(engine, reader, writer, terminal)
        let handshake = writer.written.size
        let due = reader.clock.now() + 50 * Duration.millisecond
        let closing = spawn {
            try {
                session.close(options: IOOptions(deadline: Some(due)))
                None<IOException>
            } catch (error: IOException) { Some(error) }
        }
        try {
            reader.awaitRead()
            reader.time.advance(49 * Duration.millisecond)
            @Assert(reader.time.pending > 0 && !session.isClosed() && terminal.aborts.load() == 0)
            if (expired) {
                reader.time.advance(Duration.millisecond)
                let failure = closing.get(Duration.second).getOrThrow()
                @Expect(failure.kind == IOErrorKind.TimedOut && failure.transferred == 0)
                @Expect(session.state, TlsConnectionState.Aborted)
                @Expect(session.closureEvidence, Some(TlsClosureEvidence.LocalAbort))
                @Expect(writer.written.size, handshake)
            } else {
                reader.deliver()
                @Expect(closing.get(Duration.second).isNone())
                @Expect(session.state, TlsConnectionState.Closed)
                @Expect(session.closureEvidence, Some(TlsClosureEvidence.CloseNotify))
                @Expect(session.transportBytesRead == 1 && session.ciphertextBytesFed == 1)
                @Expect(writer.written.size, handshake + 2)
            }
            @Expect(session.isClosed() && engine.closes.load() == 1 && reader.time.pending == 0)
            @Expect(terminal.aborts.load() == 1 && terminal.gracefulCloses.load() == 0)
        } finally { reader.deliver() }
    }
}

@When[test]
@Test
func handshakeFailureAbortsTransportAndReleasesEngineExactlyOnce(): Unit {
    let clock = ManualClock()
    let engine = ClosureEngine()
    let terminal = ClosureTerminal(clock)
    let original = TlsException(TlsErrorCode.ProviderFailure, "handshake step failed")
    engine.handshakeFailure = Some(original)
    let writer = ClosureParkedWriter(clock)
    let error = @AssertThrows[TlsException](closureSession(engine, ClosureParkedReader(clock, honourStop: true),
        writer, terminal))
    @Expect(refEq(error, original) && writer.written.isEmpty())
    @Expect(engine.closes.load() == 1 && terminal.aborts.load() == 1 && terminal.gracefulCloses.load() == 0)
}

@When[test]
@Test
func expiredHandshakeDeadlineStillConsumesAndAbortsBothInputs(): Unit {
    let clock = ManualClock()
    let engine = ClosureEngine()
    let terminal = ClosureTerminal(clock)
    let provider = ClosureProvider(engine)
    let capabilities = TlsCapabilities.fromManifest(provider.manifest(), systemTrustAvailable: true)
    let trust = TlsTrustPolicy.customRoots(TlsCertificateChain([TlsCertificate([0x30u8])]))
    let context = TlsClientContext.builder(capabilities).trust(trust).build()
    let writer = ClosureParkedWriter(clock)
    let expired = IOOptions(deadline: Some(clock.now()))
    let error = @AssertThrows[IOException](TlsSession.connect(provider, context,
        TlsReferenceIdentity.dns("closure.example"), ClosureParkedReader(clock, honourStop: true), writer,
        terminal, options: expired))
    @Expect(error.kind == IOErrorKind.TimedOut && error.transferred == 0 && writer.written.isEmpty())
    @Expect(engine.closes.load() == 1 && terminal.aborts.load() == 1 && terminal.gracefulCloses.load() == 0)
}

@When[test]
@Test
func ioFailureAbortsAndRepeatedTerminalCallsDoNotReleaseTwice(): Unit {
    let clock = ManualClock()
    let engine = ClosureEngine()
    let terminal = ClosureTerminal(clock)
    let session = closureSession(engine, ClosureParkedReader(clock, honourStop: true), ClosureParkedWriter(clock), terminal)
    let original = IOException(IOErrorKind.TimedOut, 0)
    engine.readFailure = Some(original)
    let byte = [77u8]
    let failure = @AssertThrows[IOException](session.read(byte))
    @Expect(failure.kind == IOErrorKind.TimedOut && failure.transferred == 0 && byte[0] == 77u8)
    @Assert(failure.causes.size, 1)
    @Expect(refEq(failure.causes[0], original))
    @Expect(session.isClosed() && session.state == TlsConnectionState.Aborted)
    session.abort()
    session.close()
    @Expect(engine.closes.load() == 1 && terminal.aborts.load() == 1 && terminal.gracefulCloses.load() == 0)
}

/*
 * A graceful close retires the blocked application read and still completes the
 * shutdown. The read reports the owned retirement, never the caller's own stop
 * replayed as an application failure, and the session reaches close_notify.
 */
@When[test]
@Test
func gracefulCloseRetiresABlockedReadWithoutReplayingItsStop(): Unit {
    let clock = ManualClock()
    let reader = ClosureParkedReader(clock, honourStop: true)
    let writer = ClosureParkedWriter(clock)
    let terminal = ClosureTerminal(clock)
    terminal.onAbort = { => reader.releaseAll() }
    let engine = ClosureEngine()
    let session = closureSession(engine, reader, writer, terminal)
    let delivered = spawn {
        try {
            let _ = session.read(Array<Byte>(8, repeat: 0))
            ("data", "none")
        } catch (error: TlsException) {
            ("${error.tlsCode}", "${error.failureReason}")
        } catch (error: IOException) {
            ("${error.kind}", "none")
        }
    }
    try {
        reader.awaitCalls(1)
        session.close()
        let (outcome, reason) = delivered.get(Duration.second)
        @Expect(outcome, "TlsErrorCode.Closed")
        @Expect(reason, "Some(IOFailureReason.LocalReadRetired)")
        @Expect(session.state, TlsConnectionState.Closed)
        @Expect(session.closureEvidence, Some(TlsClosureEvidence.CloseNotify))
        @Expect(session.isClosed())
        @Expect(engine.closes.load(), 1)
        @Expect(terminal.aborts.load(), 1)
        @Expect(session.transportBytesRead, 0)
    } finally { reader.releaseAll() }
}

/*
 * Cancelling a close inside the peer-waiting shutdown interrupts that wait and
 * reports the caller's cancellation, not a shutdown timeout; the engine and the
 * duplex are released exactly once, with local-abort evidence.
 */
@When[test]
@Test
func cancelledCloseInterruptsAPeerWaitAndReportsTheCallerStop(): Unit {
    let clock = ManualClock()
    /* The handshake needs no record; the shutdown read is the one that parks. */
    let reader = ClosureParkedReader(clock, honourStop: true)
    let writer = ClosureParkedWriter(clock)
    let terminal = ClosureTerminal(clock)
    let engine = ClosureEngine(needPeerRecordForShutdown: true)
    let session = closureSession(engine, reader, writer, terminal)
    let stop = CancellationSource()
    let closing = spawn {
        try {
            session.close(options: IOOptions(token: stop.token))
            "closed"
        } catch (error: IOException) {
            "${error.kind}|${error.transferred}"
        }
    }
    try {
        reader.awaitCalls(1)
        stop.cancel()
        @Expect(closing.get(Duration.second), "IOErrorKind.Cancelled|0")
        @Expect(session.isClosed())
        @Expect(session.closureEvidence, Some(TlsClosureEvidence.LocalAbort))
        @Expect(engine.closes.load(), 1)
        @Expect(terminal.aborts.load(), 1)
    } finally { reader.releaseAll() }
}

/*
 * The upstream case accepts a close that returns at its budget while a read
 * still owns the pump. Oros keeps that bound and fixes where the release
 * happens: the close fails at the budget with the caller's timeout, the duplex
 * is stopped, and the engine is released only by the read when it really
 * returns.
 */
@When[test]
@Test
func closeBudgetDecidesWhileAReadOwnsThePumpAndReleaseWaitsForThatRead(): Unit {
    let clock = ShutdownWaitClock()
    let reader = ClosureParkedReader(clock, honourStop: false)
    let writer = ClosureParkedWriter(clock)
    let terminal = ClosureTerminal(clock)
    let engine = ClosureEngine(needPeerRecordForShutdown: true)
    let session = closureSession(engine, reader, writer, terminal)
    let application = spawn {
        try {
            let _ = session.read(Array<Byte>(8, repeat: 0))
            "data"
        } catch (error: TlsException) {
            "${error.tlsCode}"
        } catch (error: IOException) {
            "${error.kind}"
        }
    }
    reader.awaitCalls(1)
    let due = clock.now() + 50 * Duration.millisecond
    let closing = spawn {
        try {
            session.close(options: IOOptions(deadline: Some(due)))
            "closed"
        } catch (error: IOException) {
            "${error.kind}|${error.transferred}"
        }
    }
    try {
        clock.awaitRegistration(due)
        @Assert(session.state, TlsConnectionState.Closing)
        clock.base.advance(60 * Duration.millisecond)
        @Expect(closing.get(Duration.second), "IOErrorKind.TimedOut|0")
        @Expect(clock.base.pending == 0 && engine.shutdownCalls.load() == 0)
        @Expect(terminal.aborts.load(), 1)
        @Expect(session.state, TlsConnectionState.Aborted)
        @Expect(session.isClosed())
        /* The close gave up; the engine still waits for its real owner. */
        @Expect(engine.closes.load(), 0)
        reader.releaseOne()
        @Expect(application.get(Duration.second), "TlsErrorCode.PeerClosedWithoutCloseNotify")
        @Expect(engine.closes.load(), 1)
        @Expect(terminal.aborts.load(), 1)
        @Expect(session.closureEvidence, Some(TlsClosureEvidence.LocalAbort))
    } finally { reader.releaseAll() }
}

/*
 * Oros contract replacing the upstream "close does not wait behind an in-flight
 * ciphertext write": `close` first waits for the other direction to return, so
 * no close_notify can be staged while that write owns the ciphertext pump. A
 * cancelled close still reports the caller's stop and leaves the write's real
 * prefix intact, and the engine is released once by the direction that returns
 * last.
 */
@When[test]
@Test
func closeStagesNoCloseNotifyWhileACiphertextWriteOwnsThePump(): Unit {
    let clock = ShutdownWaitClock()
    let reader = ClosureParkedReader(clock, honourStop: false)
    let writer = ClosureParkedWriter(clock, parkingWrites: 1, skippedWrites: 1)
    let terminal = ClosureTerminal(clock)
    let engine = ClosureEngine()
    let session = closureSession(engine, reader, writer, terminal)
    let writing = spawn {
        try {
            session.write(ByteView([1u8, 2u8, 3u8]))
            "written"
        } catch (error: IOException) {
            "${error.kind}"
        }
    }
    writer.awaitCalls(2)
    let handshakeBytes = writer.written.size
    let stop = CancellationSource()
    let due = clock.now() + Duration.second
    let closing = spawn {
        try {
            session.close(options: IOOptions(token: stop.token, deadline: Some(due)))
            "closed"
        } catch (error: IOException) {
            "${error.kind}|${error.transferred}"
        }
    }
    try {
        clock.awaitRegistration(due)
        @Assert(session.state, TlsConnectionState.Closing)
        stop.cancel()
        @Expect(closing.get(Duration.second), "IOErrorKind.Cancelled|0")
        @Expect(clock.base.pending == 0 && engine.shutdownCalls.load() == 0)
        @Expect(terminal.aborts.load(), 1)
        /* Nothing was staged behind the in-flight write, and nothing is released
         * while that write still owns the engine. */
        @Expect(writer.written.size, handshakeBytes)
        @Expect(engine.closes.load(), 0)
        writer.releaseAll()
        @Expect(writing.get(Duration.second), "written")
        @Expect(writer.written.size, handshakeBytes + 3)
        @Expect(engine.closes.load(), 1)
        @Expect(session.isClosed())
        @Expect(session.closureEvidence, Some(TlsClosureEvidence.LocalAbort))
        @Expect(session.plaintextBytesWritten, 3)
    } finally {
        writer.releaseAll()
        reader.releaseAll()
    }
}

/*
 * A concurrent graceful close and a local abort share one lifecycle: exactly
 * one of them releases the engine, and the duplex is stopped once, whichever
 * order the two terminals take.
 */
@When[test]
@Test
func concurrentCloseAndAbortReleaseTheEngineAndDuplexExactlyOnce(): Unit {
    for (_ in 0..100) {
        let clock = ManualClock()
        let reader = ClosureParkedReader(clock, honourStop: true)
        let writer = ClosureParkedWriter(clock)
        writer.releaseAll()
        let terminal = ClosureTerminal(clock)
        terminal.onAbort = { => reader.releaseAll() }
        let engine = ClosureEngine()
        let session = closureSession(engine, reader, writer, terminal)
        let closing = spawn { session.close() }
        let aborting = spawn { session.abort() }
        closing.get(Duration.second)
        aborting.get(Duration.second)
        reader.releaseAll()
        @Expect(engine.closes.load(), 1)
        @Expect(terminal.aborts.load(), 1)
        @Expect(session.isClosed())
    }
}
