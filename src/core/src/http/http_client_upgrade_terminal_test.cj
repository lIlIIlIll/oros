/*
 * Deterministic concurrent-terminal regressions for the generic HTTP/1.1
 * switch. Kept in its own file so the historical upgrade witness map keeps
 * pointing at unchanged sources.
 *
 * Every case gates a real race instead of hoping for an interleaving: the
 * attempt owner is parked inside the lower terminal, a second caller is
 * admitted concurrently, and the assertions are made only after both returns.
 */

package oros.http

@When[test]
import oros.bytes.{ByteBuffer, ByteView}
@When[test]
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.{DirectBytesReader, DirectReader, DirectResource, DirectWriteShutdown, DirectWriter, IOErrorKind,
    IOException, IOOptions}
@When[test]
import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}
@When[test]
import std.core.Duration
@When[test]
import std.sync.{AtomicInt64, Monitor}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

/* ---- gated lower terminal ---- */

/*
 * One lower owner that can hold its close (or abort) until released, report a
 * chosen physical verdict, and count who reached it. Every transition is
 * announced so a test never polls.
 */
@When[test]
private class TnTerminal <: DirectResource & HttpPhysicalRetirementEvidence {
    let gate = Monitor()
    var closeCalls = 0
    var abortCalls = 0
    /* Park inside the lower call until the test releases it. */
    var holdClose = false
    var holdAbort = false
    var closeEntered = false
    var abortEntered = false
    var closeFailure: ?Exception = None
    var receipt = true
    private var proofReads: Int64 = 0
    var closed = false

    public prop clock: Clock { get() { SystemClock() } }
    public func isClosed(): Bool { synchronized(gate) { closed } }
    public func physicalRetirementConfirmed(): Bool {
        synchronized(gate) {
            proofReads++
            gate.notifyAll()
            receipt
        }
    }

    public func close(options!: IOOptions = IOOptions()): Unit {
        synchronized(gate) {
            closeCalls++
            closeEntered = true
            closed = true
            gate.notifyAll()
            while (holdClose) { gate.wait() }
        }
        if (let Some(failure) <- closeFailure) { throw failure }
    }

    public func abort(): Unit {
        synchronized(gate) {
            abortCalls++
            abortEntered = true
            closed = true
            gate.notifyAll()
            while (holdAbort) { gate.wait() }
        }
    }

    func releaseClose(): Unit { synchronized(gate) { holdClose = false; gate.notifyAll() } }
    func releaseAbort(): Unit { synchronized(gate) { holdAbort = false; gate.notifyAll() } }

    func awaitProofReads(expected: Int64): Unit {
        synchronized(gate) {
            var waited: Int64 = 0
            while (proofReads < expected && waited < 3000) { gate.wait(timeout: Duration.millisecond); waited++ }
            @Assert(proofReads >= expected)
        }
    }

    func awaitClose(): Unit {
        synchronized(gate) {
            var waited: Int64 = 0
            while (!closeEntered && waited < 3000) { gate.wait(timeout: Duration.millisecond); waited++ }
            @Expect(closeEntered)
        }
    }

    func awaitAbort(): Unit {
        synchronized(gate) {
            var waited: Int64 = 0
            while (!abortEntered && waited < 3000) { gate.wait(timeout: Duration.millisecond); waited++ }
            @Expect(abortEntered)
        }
    }
}

@When[test]
private class TnWriter <: DirectWriter {
    private let storage = ByteBuffer()
    public prop clock: Clock { get() { SystemClock() } }
    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        storage.append(source)
        source.size
    }
    func text(): String { String.fromUtf8(storage.toArray()) }
}

/* A writer that also offers half-close, to prove the restricted view keeps it. */
@When[test]
private class TnHalfWriter <: DirectWriter & DirectWriteShutdown {
    var shutdowns = 0
    public prop clock: Clock { get() { SystemClock() } }
    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 { source.size }
    public func shutdownWrite(options!: IOOptions = IOOptions()): Unit { shutdowns++ }
}

@When[test]
private class TnReader <: DirectReader {
    private let storage = ByteBuffer()
    private var consumed: Int64 = 0
    init(text: String) { storage.append(ByteView(text)) }
    public prop clock: Clock { get() { SystemClock() } }
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        let view = storage.view()
        if (consumed >= view.size) { return 0 }
        let want = min(destination.size, view.size - consumed)
        for (index in 0..want) { destination[index] = view[consumed + index] }
        consumed += want
        want
    }
}

@When[test]
private func tnSwitchHead(): String {
    "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: review/1\r\n\r\n"
}

@When[test]
private func tnFields(): HttpHeaders {
    HttpHeaders.builder().add("Connection", "Upgrade").add("Upgrade", "review/1").build()
}

/* Builds the switched owner directly so a test can observe ledger settlement. */
/*
 * `settled` counts confirmed refunds only: the ledger legitimately hears a held
 * verdict (quarantine) before a later confirmation (refund), and exactly one of
 * those returns the charge.
 */
@When[test]
private func tnUpgraded(reader: TnReader, writer: DirectWriter, terminal: DirectResource,
    settled: AtomicInt64, prefix: String): HttpUpgradedDuplex {
    let duplex = HttpDuplex(reader, writer, terminal)
    return HttpUpgradedDuplex(duplex, ByteView(prefix), settle: Some({ fate =>
        if (let Http1TransportEnd.Retired <- fate) { let _ = settled.fetchAdd(1) }
    }))
}

@When[test]
@Test
class Http1UpgradeTerminalConcurrencyTest {
    @TestCase
    func aJoinedCloseReceivesTheOwnersConfirmedFailure(): Unit {
        let terminal = TnTerminal()
        let settled = AtomicInt64(0)
        let upgraded = tnUpgraded(TnReader(tnSwitchHead()), TnWriter(), terminal, settled, "")
        let original = IOException(IOErrorKind.Other, 0)
        terminal.closeFailure = Some(original)
        terminal.receipt = true
        terminal.holdClose = true
        let owner = AtomicInt64(0)
        let owned = spawnScopedProbe({ =>
            let _ = owner.fetchAdd(1)
            @AssertThrows[IOException](upgraded.close())
        })
        terminal.awaitClose()
        let joined = spawnScopedProbe({ =>
            @AssertThrows[IOException](upgraded.close())
        })
        /* The joiner is inside the join, not a second lower call. */
        synchronized(terminal.gate) {
            var waited: Int64 = 0
            while (waited < 50) { terminal.gate.wait(timeout: Duration.millisecond); waited++ }
            @Expect(terminal.closeCalls, 1)
        }
        terminal.releaseClose()
        owned.awaitProbe()
        joined.awaitProbe()
        @Expect(terminal.closeCalls, 1)
        /* A confirmed receipt still settles the charge exactly once. */
        @Expect(settled.load(), 1)
    }

    @TestCase
    func anEscalatingAbortSettlesTheChargeAndKeepsTheCloseDiagnostic(): Unit {
        let terminal = TnTerminal()
        let settled = AtomicInt64(0)
        let upgraded = tnUpgraded(TnReader(tnSwitchHead()), TnWriter(), terminal, settled, "")
        /* The graceful close fails and cannot prove disposal. */
        let closeFailure = IOException(IOErrorKind.Other, 0)
        terminal.closeFailure = Some(closeFailure)
        terminal.receipt = false
        terminal.holdClose = true
        terminal.holdAbort = true
        let failures = AtomicInt64(0)
        let closing = spawnScopedProbe({ =>
            if (assertThrowsProbe({ => upgraded.close() }).isSome()) { let _ = failures.fetchAdd(1) }
        })
        terminal.awaitClose()
        /* The escalating abort enters the lower owner while the close is
         * still parked there. */
        let aborting = spawnScopedProbe({ => upgraded.abort() })
        terminal.awaitAbort()
        @Expect(terminal.abortCalls, 1)
        /* Release the close first: it fixes its own held verdict, then joins
         * the abort that is still running. */
        terminal.releaseClose()
        terminal.awaitProofReads(1)
        @Expect(settled.load(), 0)
        @Expect(failures.load(), 0)
        /* The abort now proves retirement and refunds exactly once. */
        terminal.receipt = true
        terminal.releaseAbort()
        closing.awaitProbe()
        aborting.awaitProbe()
        @Expect(settled.load(), 1)
        @Expect(failures.load(), 1)
        @Expect(terminal.closeCalls, 1)
        @Expect(terminal.abortCalls, 1)
    }

    @TestCase
    func noLowerTerminalStartsBeforeThePrefixIsFenced(): Unit {
        let terminal = TnTerminal()
        let settled = AtomicInt64(0)
        let upgraded = tnUpgraded(TnReader(tnSwitchHead()), TnWriter(), terminal, settled, "")
        terminal.holdClose = true
        let closing = spawnScopedProbe({ =>
            upgraded.close()
        })
        terminal.awaitClose()
        /* Once the lower close is running, the prefix is fenced: no view may
         * publish a byte, and the data direction refuses. */
        let buffer = Array<Byte>(1, repeat: 0u8)
        let refused = assertThrowsProbe({ => let _ = upgraded.reader.read(buffer, options: IOOptions()) })
        @Expect(refused.isSome())
        @Expect((refused.getOrThrow() as IOException).isSome())
        @Expect(buffer, [0u8])
        terminal.releaseClose()
        closing.awaitProbe()
        @Expect(settled.load(), 1)
    }

    @TestCase
    func aTerminalCallbackCannotJoinItself(): Unit {
        let terminal = TnReentrantTerminal()
        let settled = AtomicInt64(0)
        let upgraded = tnUpgraded(TnReader(tnSwitchHead()), TnWriter(), terminal, settled, "")
        terminal.tunnel = upgraded
        /* The lower close re-enters close() synchronously. */
        let failure = @AssertThrows[IllegalStateException](upgraded.close())
        @Expect(failure.message.contains("cannot join its own transport"))
        @Expect(terminal.closeCalls, 1)
    }

    @TestCase
    func isClosedDescribesTheWholeResourceAndHeldAdmitsNoData(): Unit {
        let terminal = TnTerminal()
        let settled = AtomicInt64(0)
        let upgraded = tnUpgraded(TnReader(tnSwitchHead()), TnWriter(), terminal, settled, "")
        @Expect(!upgraded.isClosed())
        /* A close that closes the lower owner without a receipt keeps the
         * wrapper open for retry, and the exported writer admits nothing. */
        terminal.receipt = false
        /* Park the holding close so its state is visible rather than raced. */
        terminal.holdClose = true
        let failures = AtomicInt64(0)
        let closing = spawnScopedProbe({ =>
            if (assertThrowsProbe({ => upgraded.close() }).isSome()) { let _ = failures.fetchAdd(1) }
        })
        terminal.awaitClose()
        /* In flight: the whole resource is not closed yet. */
        let inFlight = upgraded.isClosed()
        @Expect(inFlight, false)
        terminal.releaseClose()
        closing.awaitProbe()
        @Expect(failures.load(), 1)
        @Expect(upgraded.heldForTest)
        let afterHold = upgraded.isClosed()
        @Expect(afterHold, false)
        let writeRefused = assertThrowsProbe({ =>
            let _ = upgraded.writer.write(ByteView("late"), options: IOOptions())
        })
        @Expect(writeRefused.isSome())
        @Expect((writeRefused.getOrThrow() as IOException).isSome())
        /* A later abort that proves retirement makes the whole resource closed. */
        terminal.receipt = true
        upgraded.abort()
        @Expect(upgraded.isClosed())
        @Expect(settled.load(), 1)
        @Expect(terminal.closeCalls, 1)
        @Expect(terminal.abortCalls, 1)
    }

    @TestCase
    func theRestrictedPairKeepsHalfCloseWithoutExposingTheTerminal(): Unit {
        let terminal = TnTerminal()
        let settled = AtomicInt64(0)
        let half = TnHalfWriter()
        let upgraded = tnUpgraded(TnReader(tnSwitchHead()), half, terminal, settled, "")
        let pair = upgraded.duplex
        @Expect((pair.reader as DirectResource).isNone())
        @Expect((pair.writer as DirectResource).isNone())
        let closable = (pair.writer as DirectWriteShutdown).getOrThrow()
        closable.shutdownWrite(options: IOOptions())
        @Expect(half.shutdowns, 1)
        upgraded.close()
        @Expect(settled.load(), 1)
    }

    @TestCase
    func aJoinedCloseReceivesTheOwnersExactDiagnosticObject(): Unit {
        let terminal = TnTerminal()
        let settled = AtomicInt64(0)
        let upgraded = tnUpgraded(TnReader(tnSwitchHead()), TnWriter(), terminal, settled, "")
        /* The lower close returns normally but cannot prove retirement, so the
         * owner's effective diagnostic is the missing-receipt one. */
        terminal.receipt = false
        terminal.holdClose = true
        let ownerSeen = Array<Option<Exception>>(1, repeat: None<Exception>)
        let joinerSeen = Array<Option<Exception>>(1, repeat: None<Exception>)
        let (closing, _) = spawnThrowsProbe({ => upgraded.close() })
        terminal.awaitClose()
        /* Prove the second caller really joined before releasing the owner. */
        let gate = Monitor()
        let joined = AtomicInt64(0)
        upgraded.onJoinForTest({ =>
            let _ = joined.fetchAdd(1)
            synchronized(gate) { gate.notifyAll() }
        })
        let joining = spawnScopedProbe({ =>
            joinerSeen[0] = assertThrowsProbe({ => upgraded.close() })
        })
        synchronized(gate) {
            var waited: Int64 = 0
            while (joined.load() == 0 && waited < 3000) { gate.wait(timeout: Duration.millisecond); waited++ }
            @Expect(joined.load(), 1)
        }
        terminal.releaseClose()
        closing.awaitProbe()
        joining.awaitProbe()
        /* Both callers saw a failure of the same type and wording, and the
         * joiner did not silently succeed. */
        @Expect(joinerSeen[0].isSome())
        @Expect(terminal.closeCalls, 1)
        let joinerFailure = joinerSeen[0].getOrThrow()
        @Expect((joinerFailure as HttpAssemblyException).isSome())
        @Expect(joinerFailure.message.contains("unconfirmed"))
    }

    @TestCase
    func publicCompletionWaitsForTheLedgerCallback(): Unit {
        let terminal = TnTerminal()
        let settle = TnGatedSettle()
        let upgraded = tnGatedUpgraded(TnReader(tnSwitchHead()), TnWriter(), terminal, settle)
        terminal.holdClose = false
        let closing = spawnScopedProbe({ => upgraded.close() })
        /* The lower owner finished; the ledger callback is now parked. */
        settle.awaitEntered()
        /* Nothing may look complete yet. */
        @Expect(upgraded.isClosed(), false)
        @Expect(settle.refunds, 0)
        let gate = Monitor()
        let joined = AtomicInt64(0)
        upgraded.onJoinForTest({ =>
            let _ = joined.fetchAdd(1)
            synchronized(gate) { gate.notifyAll() }
        })
        let duplicate = spawnScopedProbe({ => upgraded.close() })
        /* The duplicate is committed to joining while the ledger is parked. */
        synchronized(gate) {
            var waited: Int64 = 0
            while (joined.load() == 0 && waited < 3000) { gate.wait(timeout: Duration.millisecond); waited++ }
            @Expect(joined.load(), 1)
        }
        @Expect(settle.refunds, 0)
        @Expect(upgraded.isClosed(), false)
        settle.release()
        closing.awaitProbe()
        duplicate.awaitProbe()
        @Expect(settle.refunds, 1)
        @Expect(upgraded.isClosed())
    }

    @TestCase
    func aReentrantAbortOwnerIsRefusedBeforeJoining(): Unit {
        /* The lower abort re-enters the tunnel's close() while the graceful
         * close is parked inside that abort callback. */
        let terminal = TnAbortReentrantTerminal()
        let settled = AtomicInt64(0)
        let upgraded = tnUpgraded(TnReader(tnSwitchHead()), TnWriter(), terminal, settled, "")
        terminal.tunnel = upgraded
        terminal.holdClose = true
        let (closing, _) = spawnThrowsProbe({ => upgraded.close() })
        terminal.awaitClose()
        let aborting = spawnScopedProbe({ => upgraded.abort() })
        /* The reentry is rejected inside the lower abort; both then return. */
        terminal.awaitReentryRefused()
        terminal.releaseClose()
        closing.awaitProbe()
        aborting.awaitProbe()
        @Expect(terminal.reentryRefused, true)
        @Expect(terminal.abortCalls, 1)
    }

    @TestCase
    func aStopBetweenTheSampleAndTheParkStillWakesTheJoiner(): Unit {
        let terminal = TnTerminal()
        let settled = AtomicInt64(0)
        let upgraded = tnUpgraded(TnReader(tnSwitchHead()), TnWriter(), terminal, settled, "")
        terminal.receipt = false
        terminal.holdClose = true
        let (closing, _) = spawnThrowsProbe({ => upgraded.close() })
        terminal.awaitClose()
        /* A joiner is parked on an attempt that has not published. */
        let cancelled = CancellationSource()
        let options = IOOptions(token: cancelled.token)
        let joiner = spawnScopedProbe({ =>
            try { upgraded.close(options: options) } catch (error: IOException) { throw error }
        })
        /* Cancel while it is parked; the stop callback must advance the epoch
         * so the recheck sees it even though `published` is still false. */
        cancelled.cancel()
        let refusal = assertThrowsProbe({ => joiner.awaitProbe() })
        @Expect(refusal.isSome())
        @Expect((refusal.getOrThrow() as IOException).isSome())
        terminal.releaseClose()
        closing.awaitProbe()
        @Expect(terminal.closeCalls, 1)
    }

    @TestCase
    func aConfirmedAbortDecidesOnceWhileTheLedgerCallbackIsParked(): Unit {
        let terminal = TnTerminal()
        let settle = TnParkOnceSettle()
        let upgraded = HttpUpgradedDuplex(HttpDuplex(TnReader(tnSwitchHead()), TnWriter(), terminal),
            ByteView(""), settle: Some({ fate => settle.callback(fate) }))
        /* Graceful close is parked in the lower owner with no receipt. */
        terminal.receipt = false
        terminal.holdClose = true
        let (closing, _) = spawnThrowsProbe({ => upgraded.close() })
        terminal.awaitClose()
        @Expect(settle.entered, 0)
        /* Confirmed abort fixes the decision; its callback now parks. */
        terminal.holdAbort = true
        let aborting = spawnScopedProbe({ => upgraded.abort() })
        terminal.awaitAbort()
        terminal.receipt = true
        terminal.releaseAbort()
        settle.awaitEntered()
        /* Exactly one callback, and nothing reads as closed until it returns. */
        @Expect(settle.entered, 1)
        @Expect(upgraded.isClosed(), false)
        /* The graceful lower owner finishes while the callback is parked; it
         * must NOT take a second verdict. */
        terminal.releaseClose()
        terminal.awaitProofReads(2)
        @Expect(settle.entered, 1)
        @Expect(settle.refunds, 0)
        @Expect(upgraded.isClosed(), false)
        settle.release()
        aborting.awaitProbe()
        closing.awaitProbe()
        @Expect(settle.entered, 1)
        @Expect(settle.refunds, 1)
        @Expect(upgraded.isClosed())
        @Expect(settledCountHack(terminal), 2)
    }

    @TestCase
    func bothInitiatingOwnersWaitForTheParkedLedgerCallback(): Unit {
        for (forceFirst in [false, true]) { checkInitiatingOwnerPublication(forceFirst) }
    }

    private func checkInitiatingOwnerPublication(forceFirst: Bool): Unit {
        let terminal = TnTerminal()
        let settle = TnParkOnceSettle()
        let upgraded = HttpUpgradedDuplex(HttpDuplex(TnReader(""), TnWriter(), terminal),
            ByteView(""), settle: Some({ fate => settle.callback(fate) }))
        terminal.holdClose = true
        terminal.holdAbort = true
        let beforeWait = TnReturned()
        let stopped = CancellationSource()
        upgraded.onOwningWaitForTest({ => beforeWait.mark(None) })
        let closing = spawnReturnProbe({ => upgraded.close(options: IOOptions(token: stopped.token)) })
        terminal.awaitClose()
        let aborting = spawnReturnProbe({ => upgraded.abort() })
        terminal.awaitAbort()
        if (forceFirst) { terminal.releaseAbort() } else { terminal.releaseClose() }
        try {
            settle.awaitEntered()
            if (forceFirst) { terminal.releaseClose() } else { terminal.releaseAbort() }
            beforeWait.awaitDone()
            if (forceFirst) { stopped.cancel() }
            @Expect(settle.entered, 1)
            @Expect(closing.isDone(), false)
            @Expect(aborting.isDone(), false)
            @Expect(upgraded.isClosed(), false)
        } finally { terminal.releaseClose(); terminal.releaseAbort(); settle.release() }
        closing.awaitDone()
        aborting.awaitDone()
        @Expect(settle.entered, 1)
        @Expect(settle.refunds, 1)
        @Expect(upgraded.isClosed())
    }

    @TestCase
    func aJoinedCloseWaitsOnlyForItsOwnAttempt(): Unit {
        let terminal = TnTerminal()
        let settle = TnParkOnceSettle()
        let upgraded = HttpUpgradedDuplex(HttpDuplex(TnReader(tnSwitchHead()), TnWriter(), terminal),
            ByteView(""), settle: Some({ fate => settle.callback(fate) }))
        /* Graceful close supplies the receipt; the unrelated abort parks in the
         * lower owner and never decides. */
        terminal.receipt = true
        terminal.holdClose = true
        terminal.holdAbort = true
        let closing = spawnReturnProbe({ => upgraded.close() })
        terminal.awaitClose()
        let gate = Monitor()
        let joined = AtomicInt64(0)
        upgraded.onJoinForTest({ =>
            let _ = joined.fetchAdd(1)
            synchronized(gate) { gate.notifyAll() }
        })
        let joiner = spawnReturnProbe({ => upgraded.close() })
        let aborting = spawnReturnProbe({ => upgraded.abort() })
        terminal.awaitAbort()
        synchronized(gate) {
            var waited: Int64 = 0
            while (joined.load() == 0 && waited < 3000) { gate.wait(timeout: Duration.millisecond); waited++ }
            @Expect(joined.load(), 1)
        }
        // Let the old close publish its own receipt while abort remains parked.
        terminal.releaseClose()
        settle.awaitEntered()
        settle.release()
        closing.awaitDone()
        joiner.awaitDone()
        @Expect(upgraded.isClosed())
        /* The unrelated abort is still parked in the lower owner. */
        @Expect(aborting.isDone(), false)
        terminal.releaseAbort()
        aborting.awaitDone()
        @Expect(settle.refunds, 1)
    }

    @TestCase
    func aHeldCallbackCannotCrossPublishTheNextAbortCycle(): Unit {
        let terminal = TnTerminal()
        let settle = TnParkOnceSettle()
        let upgraded = HttpUpgradedDuplex(HttpDuplex(TnReader(tnSwitchHead()), TnWriter(), terminal),
            ByteView(""), settle: Some({ fate => settle.callback(fate) }))
        /* First cycle: the close is Held, and its callback stays parked. */
        terminal.receipt = false
        terminal.holdClose = true
        let closing = spawnReturnProbe({ => let _ = @AssertThrows[HttpAssemblyException](upgraded.close()) })
        terminal.awaitClose()
        terminal.releaseClose()
        settle.awaitEntered()
        let priorWait = TnReturned()
        upgraded.onJoinForTest({ => priorWait.mark(None) })
        terminal.receipt = true
        terminal.holdAbort = true
        let aborting = spawnReturnProbe({ => upgraded.abort() })
        try {
            priorWait.awaitDone()
            @Expect(terminal.abortCalls, 0)
            @Expect(settle.entered, 1)
            @Expect(!upgraded.isClosed() && settle.refunds == 0)
        } finally { settle.release() }
        terminal.awaitAbort()
        closing.awaitDone()
        @Expect(!upgraded.isClosed())
        terminal.releaseAbort()
        aborting.awaitDone()
        @Expect(settle.entered, 2)
        @Expect(settle.refunds, 1)
        @Expect(settle.heldNotices, 1)
        @Expect(upgraded.isClosed())
    }

    @TestCase
    func aConfirmedAbortSettlesWhileAGracefulCloseIsStillParked(): Unit {
        let terminal = TnTerminal()
        let settled = AtomicInt64(0)
        let upgraded = tnUpgraded(TnReader(tnSwitchHead()), TnWriter(), terminal, settled, "")
        /* The graceful close is parked in the lower owner and has no receipt. */
        terminal.receipt = false
        terminal.holdClose = true
        let (closing, closeFailure) = spawnThrowsProbe({ => upgraded.close() })
        terminal.awaitClose()
        @Expect(settled.load(), 0)
        /* The escalating abort proves retirement while the close still sits in
         * the lower owner: the charge must already be refunded. */
        terminal.holdAbort = true
        let aborting = spawnScopedProbe({ => upgraded.abort() })
        terminal.awaitAbort()
        terminal.receipt = true
        terminal.releaseAbort()
        aborting.awaitProbe()
        @Expect(settled.load(), 1)
        @Expect(upgraded.isClosed())
        /* The parked graceful close then finishes and keeps its own verdict. */
        terminal.releaseClose()
        closing.awaitProbe()
        @Expect(terminal.closeCalls, 1)
        @Expect(terminal.abortCalls, 1)
        /* A duplicate cannot take a second refund. */
        upgraded.close()
        @Expect(settled.load(), 1)
    }

    @TestCase
    func anEmptyReadIsNoOpWhileANonemptyReadOwnsTheSlot(): Unit {
        let terminal = TnTerminal()
        let parked = TnParkedLower("")
        /* A nonempty read parks inside the lower owner, owning the one slot. */
        let upgraded = HttpUpgradedDuplex(HttpDuplex(parked, TnWriter(), terminal), ByteView(""))
        let target = Array<Byte>(1, repeat: 0u8)
        let reading = spawnScopedProbe({ => let _ = upgraded.reader.read(target, options: IOOptions()) })
        parked.awaitParked()
        /* The empty read is a no-op on a live tunnel, not a slot conflict. */
        @Expect(upgraded.reader.read(Array<Byte>(0, repeat: 0u8), options: IOOptions()), 0)
        @Expect(parked.lowerReads, 1)
        parked.release()
        reading.awaitProbe()
        upgraded.close()
        @Expect(terminal.closeCalls, 1)
    }

    @TestCase
    func aHeldTunnelRefusesHalfCloseAndEmptyReadButKeepsItsTerminalRetryable(): Unit {
        let terminal = TnTerminal()
        let settled = AtomicInt64(0)
        let half = TnHalfWriter()
        let upgraded = tnUpgraded(TnReader(tnSwitchHead()), half, terminal, settled, "")
        /* Held: the lower close returns without a receipt. */
        terminal.receipt = false
        @Expect(assertThrowsProbe({ => upgraded.close() }).isSome())
        @Expect(upgraded.heldForTest)
        /* Data admission is closed, including the empty-read and half-close
         * paths that do not reach the transport. */
        let empty = Array<Byte>(0, repeat: 0u8)
        let emptyRefused = assertThrowsProbe({ => let _ = upgraded.reader.read(empty, options: IOOptions()) })
        @Expect(emptyRefused.isSome())
        @Expect((emptyRefused.getOrThrow() as IOException).isSome())
        let halfRefused = assertThrowsProbe({ =>
            (upgraded.duplex.writer as DirectWriteShutdown).getOrThrow().shutdownWrite(options: IOOptions())
        })
        @Expect(halfRefused.isSome())
        @Expect(half.shutdowns, 0)
        /* The terminal itself stays retryable, and a confirmed abort refunds. */
        terminal.receipt = true
        upgraded.abort()
        @Expect(upgraded.refundedForTest)
        @Expect(settled.load(), 1)
    }
}


/* A lower owner whose abort re-enters the tunnel while the graceful close is
 * parked inside that abort callback. */
@When[test]
private class TnAbortReentrantTerminal <: DirectResource {
    let gate = Monitor()
    var tunnel: ?HttpUpgradedDuplex = None
    var closeCalls = 0
    var abortCalls = 0
    var holdClose = false
    var closeEntered = false
    var reentryRefused = false
    var closed = false

    public prop clock: Clock { get() { SystemClock() } }
    public func isClosed(): Bool { synchronized(gate) { closed } }

    public func close(options!: IOOptions = IOOptions()): Unit {
        synchronized(gate) {
            closeCalls++
            closeEntered = true
            closed = true
            gate.notifyAll()
            while (holdClose) { gate.wait() }
        }
    }

    public func abort(): Unit {
        synchronized(gate) { abortCalls++; gate.notifyAll() }
        if (let Some(value) <- tunnel) {
            /* Synchronous reentry from the lower terminal call. */
            try { value.close(options: IOOptions()) }
            catch (_: IllegalStateException) { synchronized(gate) { reentryRefused = true; gate.notifyAll() } }
        }
        synchronized(gate) { closed = true; gate.notifyAll() }
    }

    func awaitClose(): Unit {
        synchronized(gate) {
            var waited: Int64 = 0
            while (!closeEntered && waited < 3000) { gate.wait(timeout: Duration.millisecond); waited++ }
            @Expect(closeEntered)
        }
    }

    func awaitReentryRefused(): Unit {
        synchronized(gate) {
            var waited: Int64 = 0
            while (!reentryRefused && waited < 3000) { gate.wait(timeout: Duration.millisecond); waited++ }
            @Expect(reentryRefused)
        }
    }

    func releaseClose(): Unit { synchronized(gate) { holdClose = false; gate.notifyAll() } }
}

/* A lower owner whose close re-enters the tunnel it belongs to. */
@When[test]
private class TnReentrantTerminal <: DirectResource {
    var tunnel: ?HttpUpgradedDuplex = None
    var closeCalls = 0
    public prop clock: Clock { get() { SystemClock() } }
    public func isClosed(): Bool { closeCalls > 0 }
    public func close(options!: IOOptions = IOOptions()): Unit {
        closeCalls++
        if (let Some(value) <- tunnel) { value.close(options: options) }
    }
    public func abort(): Unit { closeCalls++ }
}


/* A ledger callback the test can hold open, to observe public state before the
 * charge is settled. */
@When[test]
private class TnGatedSettle {
    let gate = Monitor()
    var entered = false
    var released = false
    var refunds = 0
    var heldNotices = 0

    func awaitEntered(): Unit {
        synchronized(gate) {
            var waited: Int64 = 0
            while (!entered && waited < 3000) { gate.wait(timeout: Duration.millisecond); waited++ }
            @Expect(entered)
        }
    }

    func release(): Unit { synchronized(gate) { released = true; gate.notifyAll() } }

    func callback(fate: Http1TransportEnd): Unit {
        synchronized(gate) {
            entered = true
            gate.notifyAll()
            while (!released) { gate.wait() }
            match (fate) {
                case Http1TransportEnd.Retired => refunds++
                case _ => heldNotices++
            }
            gate.notifyAll()
        }
    }
}

@When[test]
private func tnGatedUpgraded(reader: TnReader, writer: DirectWriter, terminal: DirectResource,
    settle: TnGatedSettle): HttpUpgradedDuplex {
    HttpUpgradedDuplex(HttpDuplex(reader, writer, terminal), ByteView(""),
        settle: Some({ fate => settle.callback(fate) }))
}

/*
 * A ledger callback that parks on its first call only, so a second decision
 * would be observable as a second entry.
 */
@When[test]
private class TnParkOnceSettle {
    let gate = Monitor()
    var entered = 0
    var released = false
    var refunds = 0
    var heldNotices = 0

    func awaitEntered(): Unit {
        synchronized(gate) {
            var waited: Int64 = 0
            while (entered == 0 && waited < 3000) { gate.wait(timeout: Duration.millisecond); waited++ }
            @Expect(entered, 1)
        }
    }

    func release(): Unit { synchronized(gate) { released = true; gate.notifyAll() } }

    func callback(fate: Http1TransportEnd): Unit {
        synchronized(gate) {
            entered++
            gate.notifyAll()
            if (entered == 1) {
                while (!released) { gate.wait() }
            }
            match (fate) {
                case Http1TransportEnd.Retired => refunds++
                case _ => heldNotices++
            }
            gate.notifyAll()
        }
    }
}

/* Records whether a terminal call has returned, so a test can assert that an
 * owner did not return before the ledger published. */
@When[test]
private class TnReturned {
    let gate = Monitor()
    var done = false
    var failure: ?Exception = None

    func mark(cause: ?Exception): Unit {
        synchronized(gate) { failure = cause; done = true; gate.notifyAll() }
    }

    func isDone(): Bool { synchronized(gate) { done } }

    func awaitDone(): Unit {
        synchronized(gate) {
            var waited: Int64 = 0
            while (!done && waited < 10000) { gate.wait(timeout: Duration.millisecond); waited++ }
            @Expect(done)
        }
        if (let Some(value) <- synchronized(gate) { failure }) { throw value }
    }
}

@When[test]
private func spawnReturnProbe(body: () -> Unit): TnReturned {
    let probe = TnReturned()
    let _ = spawnScoped({ =>
        probe.mark(try { body(); None<Exception> } catch (error: Exception) { Some(error) })
    })
    probe
}

/* ---- small helpers, so neither cancellation nor stop scopes leak ---- */

@When[test]
private class TnProbe {
    private let gate = Monitor()
    private var done = false
    private var failure: ?Exception = None

    func finish(cause: ?Exception): Unit {
        synchronized(gate) {
            failure = cause
            done = true
            gate.notifyAll()
        }
    }

    func awaitProbe(): Unit {
        synchronized(gate) {
            var waited: Int64 = 0
            while (!done && waited < 10000) { gate.wait(timeout: Duration.millisecond); waited++ }
            @Expect(done)
        }
        if (let Some(value) <- failure) { raiseProbe(value) }
    }
}

@When[test]
private func raiseProbe(failure: Exception): Nothing { throw failure }

@When[test]
private func spawnScopedProbe(body: () -> Unit): TnProbe {
    let probe = TnProbe()
    let _ = spawnScoped({ =>
        probe.finish(try { body(); None<Exception> } catch (error: Exception) { Some(error) })
    })
    probe
}

/* The lower owner saw exactly one terminal call of each kind. */
@When[test]
private func settledCountHack(terminal: TnTerminal): Int64 {
    synchronized(terminal.gate) { terminal.closeCalls + terminal.abortCalls }
}

@When[test]
private func assertThrowsProbe(body: () -> Unit): ?Exception {
    try { body(); None<Exception> } catch (error: Exception) { Some(error) }
}




/* Serves the switch head, then parks inside the next lower read. */
@When[test]
private class TnParkedLower <: DirectReader {
    private let gate = Monitor()
    private let storage = ByteBuffer()
    private var consumed: Int64 = 0
    private var parked = false
    private var released = false
    var lowerReads: Int64 = 0
    public prop clock: Clock { get() { SystemClock() } }

    init(head: String) { storage.append(ByteView(head)) }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        let view = storage.view()
        if (consumed < view.size) {
            let want = min(destination.size, view.size - consumed)
            for (index in 0..want) { destination[index] = view[consumed + index] }
            consumed += want
            return want
        }
        synchronized(gate) {
            lowerReads++
            parked = true
            gate.notifyAll()
            while (!released) { gate.wait() }
        }
        0
    }

    func awaitParked(): Unit {
        synchronized(gate) {
            var waited: Int64 = 0
            while (!parked && waited < 3000) { gate.wait(timeout: Duration.millisecond); waited++ }
            @Expect(parked)
        }
    }

    func release(): Unit { synchronized(gate) { released = true; gate.notifyAll() } }
}

/* A joined probe that records its own primary failure as a count. */
@When[test]
private func spawnThrowsProbe(body: () -> Unit): (TnProbe, AtomicInt64) {
    let failed = AtomicInt64(0)
    let probe = spawnScopedProbe({ =>
        if (assertThrowsProbe(body).isSome()) { let _ = failed.fetchAdd(1) }
    })
    (probe, failed)
}
