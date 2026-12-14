package oros.io

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.{CancellationSource, spawnScoped}
@When[test]
import oros.time.{Clock, ClockDomain, MonotonicInstant, SystemClock, WakeToken}
@When[test]
import std.sync.{AtomicBool, Monitor}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private class ClaimStopFixture <: RequestAuthority {
    private let gate = Monitor()
    private var stopped: ?IOErrorKind = None
    private var claimed = false

    public func install(initialStop: Option<IOErrorKind>): Unit { synchronized(gate) { stopped = initialStop } }
    public func offerStop(kind: IOErrorKind): Bool {
        synchronized(gate) {
            if (claimed || stopped.isSome()) { return false }
            stopped = kind
            true
        }
    }
    func claim(): Completion {
        synchronized(gate) {
            if (let Some(kind) <- stopped) { return Completion(kind.statusCode) }
            claimed = true
            Completion(0, transferred: 1, value: 1)
        }
    }
}

@When[test]
private class ComposedClaimBinding <: ProviderBinding {
    private var pending: Option<(ProviderHost, Admission)> = None
    private let authority = ClaimStopFixture()

    public func attach(host: ProviderHost): AttachedProvider { ComposedClaimAdapter(host, this) }
    func delegate(host: ProviderHost, a: Admission): Unit {
        host.delegate(a, authority)
        pending = Some((host, a))
    }
    func wasDelegated(): Bool { pending.isSome() }
    func settleClaim(): Unit {
        let (host, a) = pending.getOrThrow()
        host.publish(a, authority.claim(), true)
        host.authorityRetired(a)
    }
}

@When[test]
private class ComposedClaimAdapter <: AttachedProvider {
    private let host: ProviderHost
    private let fixture: ComposedClaimBinding

    init(host: ProviderHost, fixture: ComposedClaimBinding) {
        this.host = host
        this.fixture = fixture
    }
    public func invoke(request: AdmittedRequest): Unit {
        match (request.request) {
            case WriteSeq(_) => fixture.delegate(host, request.admission)
            case _ => host.publish(request.admission, Completion(0), true)
        }
    }
    public func shutdown(): Unit { () }
}

@When[test]
@Test
func composedStopWinsClaimBeforeParentNotification(): Unit {
    for (variant in 0..4) {
        assertStopBeforeClaim(variant, false)
        assertStopBeforeClaim(variant, true)
    }
}

@When[test]
private func assertStopBeforeClaim(variant: Int64, tighten: Bool): Unit {
    let clock = SystemClock()
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
    let fixture = ComposedClaimBinding()
    let views = engine.bindFile(fixture, CapabilitySet(CapabilitySet.FileOperations, 8, 4096))
    try {
        spawnScoped {
            let parent = CompositeCall(clock, IOOptions(), closing: variant != 0)
            let middle = if (variant == 0) {
                CompositeCall(clock, parent.options)
            } else {
                CompositeCall(clock, IOOptions(), closing: true)
            }
            let gate = Monitor()
            let phase = Array<Int32>(1, repeat: 0)
            /* This subscriber runs before any child notification. */
            let paused = parent.register({ =>
                synchronized(gate) {
                    phase[0] = 1
                    gate.notifyAll()
                    while (phase[0] != 2) { gate.wait() }
                }
            })
            if (variant == 1) { middle.retainJoiningParent(parent) }
            let options = if (tighten) {
                middle.options.withEarlierDeadline(clock.now() + Duration.hour)
            } else { middle.options }
            let op = views.async.write(ByteView("x"), options: options)
            if (variant >= 2) { middle.retainJoiningParent(parent) }
            let expected = if (variant == 3) { IOErrorKind.Closed } else { IOErrorKind.Cancelled }
            let stop = spawn {
                if (variant == 3) { parent.forbidDrain() } else { parent.stop(IOErrorKind.Cancelled.statusCode) }
            }
            try {
                synchronized(gate) { while (phase[0] == 0) { gate.wait() } }
                fixture.settleClaim()
                try { op.await(); throw IllegalStateException("Child claimed after the parent stop won") }
                catch (error: IOException) {
                    if (error.kind != expected || error.transferred != 0) { throw error }
                }
            } finally {
                synchronized(gate) { phase[0] = 2; gate.notifyAll() }
                stop.get()
                parent.unregister(paused)
                views.async.abort().await()
            }
        }.await()
    } finally { engine.shutdown() }
}

@When[test]
@Test
func eitherJoinedParentOffersItsExactKindBeforeCallbackDelivery(): Unit {
    for (preferCaller in [false, true]) {
        let clock = SystemClock()
        let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
        let fixture = ComposedClaimBinding()
        let views = engine.bindFile(fixture, CapabilitySet(CapabilitySet.FileOperations, 8, 4096))
        try {
            spawnScoped {
                let caller = CompositeCall(clock, IOOptions())
                let attachment = CompositeCall(clock, IOOptions())
                let winning = if (preferCaller) { caller } else { attachment }
                let other = if (preferCaller) { attachment } else { caller }
                let kind = if (preferCaller) { IOErrorKind.Closed } else { IOErrorKind.TimedOut }
                let notified = CompositionTestLatch()
                let resume = CompositionTestLatch()
                let first = winning.register({ => notified.open(); resume.awaitOpen() })
                try {
                    caller.options.withAdditionalBudget(attachment.options, clock, { joined =>
                        let operation = views.async.write(ByteView("x"), options: joined)
                        let stop = spawn { winning.stop(kind.statusCode) }
                        try {
                            notified.awaitOpen()
                            fixture.settleClaim()
                            let failure = @AssertThrows[IOException](operation.await())
                            @Expect(failure.kind == kind && failure.transferred == 0)
                            other.stop(IOErrorKind.Cancelled.statusCode)
                            let repeated = @AssertThrows[IOException](operation.await())
                            @Expect(repeated.kind == kind && repeated.transferred == 0)
                        } finally { resume.open(); stop.get() }
                    })
                } finally { winning.unregister(first); views.async.abort().await() }
            }.await()
        } finally { engine.shutdown() }
    }
}

@When[test]
@Test
func joinedExplicitStopOutranksNoDrainBeforeProviderDispatch(): Unit {
    let clock = SystemClock()
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
    let fixture = ComposedClaimBinding()
    let views = engine.bindFile(fixture, CapabilitySet(CapabilitySet.FileOperations, 8, 4096))
    try {
        spawnScoped {
            let caller = CompositeCall(clock, IOOptions(), closing: true)
            let attachment = CompositeCall(clock, IOOptions())
            caller.forbidDrain()
            attachment.stop(IOErrorKind.TimedOut.statusCode)
            try {
                caller.options.withAdditionalBudget(attachment.options, clock, { joined =>
                    let operation = views.async.write(ByteView("not dispatched"), options: joined)
                    let failure = @AssertThrows[IOException](operation.await())
                    @Expect(failure.kind == IOErrorKind.TimedOut && failure.transferred == 0)
                    @Expect(!fixture.wasDelegated())
                })
            } finally { views.async.abort().await() }
        }.await()
    } finally { engine.shutdown() }
}

@When[test]
@Test
func initialOfferKeepsAnExplicitAncestorFailureAboveLocalNoDrain(): Unit {
    let clock = SystemClock()
    let ancestor = CompositeCall(clock, IOOptions())
    let child = CompositeCall(clock, ancestor.options, closing: true)
    child.forbidDrain()
    ancestor.stop(IOErrorKind.TimedOut.statusCode)
    let authority = ClaimStopFixture()
    let offer = InheritedStopOffer({ code, _ => let _ = authority.offerStop(IOErrorKind.fromStatusCode(code)) })
    child.addOffer(offer)
    try {
        let expected = @AssertThrows[IOException](child.options.checkActive(clock))
        let actual = authority.claim()
        @Expect(expected.kind == IOErrorKind.TimedOut)
        @Expect(actual.status == expected.kind.statusCode && actual.transferred == 0)
    } finally { child.removeOffer(offer) }
}

@When[test]
@Test
func acquisitionOfferReachesAuthorityBeforeOrdinaryNotification(): Unit {
    let clock = SystemClock()
    let parent = CompositeCall(clock, IOOptions())
    let entered = CompositionTestLatch()
    let release = CompositionTestLatch()
    let delivered = AtomicBool(false)
    let blocker = parent.register({ => entered.open(); release.awaitOpen() })
    let authority = ClaimStopFixture()
    let lease = parent.options.registerInheritedStop(
        { kind => let _ = authority.offerStop(kind) },
        { kind => delivered.store(kind == IOErrorKind.Cancelled) }).getOrThrow()
    let caller = spawn { parent.stop(IOErrorKind.Cancelled.statusCode) }
    try {
        entered.awaitOpen()
        let decided = authority.claim()
        @Expect(decided.status == IOErrorKind.Cancelled.statusCode && decided.transferred == 0)
        @Expect(!delivered.load())
    } finally {
        release.open()
        caller.get()
        lease.unregister()
        parent.unregister(blocker)
    }
    @Expect(delivered.load())
}

@When[test]
@Test
func guardedCancellationKeepsTheInheritedVerdictAndNotificationFailure(): Unit {
    let clock = SystemClock()
    for (callerWins in [false, true]) {
        let caller = CancellationSource()
        let owner = CancellationSource()
        let local = IOOptions(token: caller.token).withTimeout(5 * Duration.second, clock)
        let parent = CompositeCall(clock, local)
        let original = IllegalStateException("borrowed stop subscription")
        let guardActive = AtomicBool(false)
        parent.options.withAdditionalCancellation(owner.token, { active =>
            let subscriber = active.token.subscribe({ =>
                @Expect(guardActive.load())
                throw original
            })
            try {
                let source = if (callerWins) { caller } else { owner }
                @Expect(refEq(@AssertThrows[IllegalStateException](source.cancel()), original))
                let stopped = @AssertThrows[IOException](active.checkActive(clock))
                @Expect(stopped.kind == IOErrorKind.Cancelled && stopped.transferred == 0)
                parent.stop(IOErrorKind.TimedOut.statusCode)
                let inherited = @AssertThrows[IOException](active.checkActive(clock))
                @Expect(inherited.kind == IOErrorKind.TimedOut && inherited.transferred == 0)
                @Expect(active.deadline == local.deadline)
            } finally { subscriber.unsubscribe() }
        }, duringNotify: { forward =>
            guardActive.store(true)
            try { forward() } finally { guardActive.store(false) }
        })
        @Expect(!guardActive.load())
    }
}

@When[test]
private class RefusingAcquisitionStopParent <: StopContext {
    let original = IOException(IOErrorKind.Other, 0, nativeStatus: 5)
    private let failDuringSample: Bool
    private var registered = false

    init(failDuringSample: Bool) { this.failDuringSample = failDuringSample }

    public func state(): StopState {
        if (registered) { throw original }
        StopState(None, false, None)
    }
    public func register(_: () -> Unit): RegistrationToken {
        if (!failDuringSample) { throw original }
        let token = RegistrationToken({ => registered = false })
        registered = true
        token
    }
    public func unregister(token: RegistrationToken): Unit { token.fire() }
}

@When[test]
@Test
func failedAcquisitionRegistrationRetiresBothRoutes(): Unit {
    for (failDuringSample in [false, true]) {
        let clock = SystemClock()
        let parent = CompositeCall(clock, IOOptions())
        let refusal = RefusingAcquisitionStopParent(failDuringSample)
        let authority = ClaimStopFixture()
        let notified = AtomicBool(false)
        parent.options.withAdditionalBudget(IOOptions().withParentStop(refusal), clock, { joined =>
            let failure = @AssertThrows[IOException](joined.registerInheritedStop(
                { kind => let _ = authority.offerStop(kind) }, { _ => notified.store(true) }))
            @Expect(refEq(failure, refusal.original))
            @Expect(refusal.state().kind.isNone())
            parent.stop(IOErrorKind.TimedOut.statusCode)
            let result = authority.claim()
            @Expect(result.status == 0 && result.transferred == 1 && !notified.load())
        })
    }
}

@When[test]
class CompositionTestLatch {
    private let gate = Monitor()
    private var opened = false

    func open(): Unit { synchronized(gate) { opened = true; gate.notifyAll() } }
    func awaitOpen(): Unit { synchronized(gate) { while (!opened) { gate.wait() } } }
}

@When[test]
private func terminalFailure(op: Operation<Unit>, kind: IOErrorKind): IOException {
    try { op.await() } catch (error: IOException) {
        if (error.kind != kind || error.transferred != 0) { throw error }
        return error
    }
    throw IllegalStateException("Expected terminal failure")
}

@When[test]
private class SharedReleaseFailure <: AsyncResource {
    let entering = CompositionTestLatch()
    let cause = IOException(IOErrorKind.Other, 0)
    private let shared = Operation<Unit>.reserveCarried(None, None, None, None)
    public prop clock: Clock { get() { SystemClock() } }
    public func close(options!: IOOptions): Operation<Unit> { entering.open(); shared }
    public func abort(): Operation<Unit> { shared }
    public func isClosed(): Bool { shared.isCompleted }
    func release(): Unit { shared.finishFailure(cause) }
}

@When[test]
@Test
func composedTerminalReportsSharedChildCleanupFailureOnce(): Unit {
    spawnScoped {
        let child = SharedReleaseFailure()
        let wrapper = CompositeResource(child.clock)
        let release: (CompositeCall, Bool) -> Unit = { call, _ => call.closeChildAsync(child) }
        let close = wrapper.closeAsync(IOOptions(), { _ => () }, release)
        try {
            child.entering.awaitOpen()
            let abort = wrapper.abortAsync(release)
            if (close.isCompleted || abort.isCompleted) {
                throw IllegalStateException("Terminal completed before the shared child handle")
            }
            child.release()
            let stopped = terminalFailure(close, IOErrorKind.Cancelled)
            let aborted = terminalFailure(abort, IOErrorKind.Other)
            if (stopped.causes.size != 2 || !refEq(stopped.causes[1], child.cause) ||
                aborted.causes.size != 1 || !refEq(aborted.causes[0], child.cause) || !wrapper.isClosed()) {
                throw IllegalStateException("The shared cleanup failure was counted more than once")
            }
        } finally { if (!child.isClosed()) { child.release() } }
    }.await()
}

@When[test]
private class AbortAfterFlushSink <: AsyncWriter & AsyncFlusher & AsyncResource {
    let enteringClose = CompositionTestLatch()
    let flushFault = IOException(IOErrorKind.Other, 0)
    private let settlement = Operation<Unit>.reserveCarried(None, None, None, None)
    var abortCount: Int64 = 0
    public prop clock: Clock { get() { SystemClock() } }
    public func write(source: ByteView, options!: IOOptions): Operation<Int64> { Operation<Int64>.completed(source.size) }
    public func flush(options!: IOOptions): Operation<Unit> {
        let op = Operation<Unit>.reserveCarried(None, None, None, None)
        op.finishFailure(flushFault)
        op
    }
    public func close(options!: IOOptions): Operation<Unit> { enteringClose.open(); settlement }
    public func abort(): Operation<Unit> { abortCount++; settlement }
    public func isClosed(): Bool { settlement.isCompleted }
    func finishRelease(): Unit { settlement.finishValue(()) }
}

@When[test]
@Test
func bufferedCloseFlushFailureStillAllowsOwnedAbort(): Unit {
    spawnScoped {
        let child = AbortAfterFlushSink()
        let writer = AsyncBufferedWriter(child, capacity: 4, leaveOpen: false)
        writer.write(ByteView("xy")).await()
        let close = writer.close()
        try {
            child.enteringClose.awaitOpen()
            let aborted = writer.abort()
            if (child.abortCount != 1 || aborted.isCompleted || close.isCompleted) {
                throw IllegalStateException("Close flush failure did not propagate an owned abort during release")
            }
            child.finishRelease()
            aborted.await()
            let error = terminalFailure(close, IOErrorKind.Other)
            let flush = (error.causes[0] as IOException).getOrThrow()
            if (error.causes.size != 1 || flush.transferred != 2 || !refEq(flush.causes[0], child.flushFault) ||
                !writer.isClosed()) {
                throw IllegalStateException("Abort lost the original flush failure or its layer progress")
            }
        } finally { if (!child.isClosed()) { child.finishRelease() } }
    }.await()
}

@When[test]
private class CompositeTerminalClock <: Clock {
    var instant = SystemClock().now()
    var reads: Int64 = 0
    var onRead: () -> Unit = { => () }
    public func now(): MonotonicInstant { reads++; onRead(); instant }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        throw IllegalStateException("Unexpected wake installation")
    }
}

@When[test]
@Test
func protocolDeadlineUsesTheTimeAfterEveryChainMemberIsValidated(): Unit {
    let first = CompositeTerminalClock()
    let second = CompositeTerminalClock()
    let deadline = first.instant + Duration.second
    second.onRead = { => first.instant = deadline }
    let clock = ChainClock(first, 2, { index => if (index == 0) { first } else { second } })
    let error = @AssertThrows[IOException](IOOptions(deadline: Some(deadline)).checkActive(clock))
    @Expect(error.kind == IOErrorKind.TimedOut && error.transferred == 0)
}

@When[test]
private class DeadlineCrossingParent <: StopContext {
    private let clock: CompositeTerminalClock
    private let deadline: MonotonicInstant
    init(clock: CompositeTerminalClock, deadline: MonotonicInstant) {
        this.clock = clock
        this.deadline = deadline
    }
    public func state(): StopState {
        clock.instant = deadline
        StopState(None<IOErrorKind>, false, None<TerminationMode>)
    }
    public func register(onStop: () -> Unit): RegistrationToken {
        throw IllegalStateException("preflight must not register a notification")
    }
    public func unregister(token: RegistrationToken): Unit {
        throw IllegalStateException("preflight must not unregister a notification")
    }
}

@When[test]
@Test
func protocolDeadlineObservesExpiryDuringAnInheritedStopQuery(): Unit {
    let clock = CompositeTerminalClock()
    let deadline = clock.instant + Duration.second
    let options = IOOptions(deadline: Some(deadline)).withParentStop(DeadlineCrossingParent(clock, deadline))
    let error = @AssertThrows[IOException](options.checkActive(clock))
    @Expect(error.kind == IOErrorKind.TimedOut && error.transferred == 0)
}

@When[test]
private class DelayedClockSink <: AsyncWriter & AsyncResource {
    let clockValue = CompositeTerminalClock()
    let caller = ThreadLocal<Bool>()
    let entered = CompositionTestLatch()
    private let release = Operation<Unit>.reserveCarried(None, None, None, None)
    var ranInCaller = false
    public prop clock: Clock { get() { clockValue } }
    public func write(source: ByteView, options!: IOOptions): Operation<Int64> { return Operation<Int64>.completed(source.size) }
    public func close(options!: IOOptions): Operation<Unit> {
        ranInCaller = caller.get().isSome()
        entered.open()
        release
    }
    public func abort(): Operation<Unit> { close(options: IOOptions()) }
    public func isClosed(): Bool { release.isCompleted }
    func settle(): Unit { release.finishValue(()) }
}

@When[test]
@Test
func registeredClockFailureReturnsBeforeBorrowedCleanupFinishes(): Unit {
    spawnScoped {
        let child = DelayedClockSink()
        let writer = AsyncBufferedWriter(child, leaveOpen: false)
        let expected = IllegalStateException("clock entry fault")
        child.clockValue.onRead = { => throw expected }
        /* Let the old synchronous path fail instead of hanging; the new path
         * cannot settle until the test observes its pending handle. */
        let catchInline = spawn {
            child.entered.awaitOpen()
            if (child.ranInCaller) { child.settle() }
        }
        child.caller.set(Some(true))
        let close = try {
            writer.close(options: IOOptions(deadline: Some(child.clockValue.instant)))
        } finally { child.caller.set(None) }
        try {
            catchInline.get()
            if (child.ranInCaller || close.isCompleted || writer.isClosed()) {
                throw IllegalStateException("Registered close blocked its caller or published before child release")
            }
        } finally { if (!child.isClosed()) { child.settle() } }
        let error = @AssertThrows[IllegalStateException](close.await())
        @Assert(refEq(error, expected))
        @Assert(writer.isClosed())
    }.await()
}

@When[test]
@Test
func failedTerminalDispatchRetiresInlineAndKeepsFirstProgramFault(): Unit {
    for (failClock in [false, true]) {
        spawnScoped {
            let child = DelayedClockSink()
            let writer = AsyncBufferedWriter(child, leaveOpen: false)
            let dispatched = IllegalStateException("dispatch refused")
            let clockFault = IllegalStateException("clock failed first")
            if (failClock) { child.clockValue.onRead = { => throw clockFault } }
            let watcher = spawn { child.entered.awaitOpen(); child.settle() }
            let options = if (failClock) { IOOptions(deadline: Some(child.clockValue.instant)) } else { IOOptions() }
            child.caller.set(Some(true))
            terminalDispatchFailureForTest.set(Some(dispatched))
            let close = try { writer.close(options: options) } finally {
                terminalDispatchFailureForTest.set(None)
                child.caller.set(None)
            }
            watcher.get()
            @Assert(child.ranInCaller && child.isClosed() && writer.isClosed() && close.isCompleted)
            let error = @AssertThrows[IllegalStateException](close.await())
            @Assert(refEq(error, if (failClock) { clockFault } else { dispatched }))
            writer.abort().await()
        }.await()
    }
}

@When[test]
@Test
func ordinaryWakeCleanupReleasesCreditWithoutOverwritingDataFailure(): Unit {
    spawnScoped {
        let child = DirectCompositeWakeSink()
        let writer = DirectBufferedWriter(child)
        let options = IOOptions(deadline: Some(child.clock.now() + Duration.minute))
        let failure = @AssertThrows[IllegalStateException](writer.write(ByteView("a"), options: options))
        @Assert(refEq(failure, child.clockValue.failure))
        @Assert(writer.write(ByteView("b")), 1)
        let ioFailure = IOException(IOErrorKind.Other, 1)
        let observed = @AssertThrows[IOException](composeDirect<Int64>(child.clock, options,
            { _ => throw ioFailure }))
        @Assert(refEq(observed, ioFailure))
        writer.abort()
        @Assert(writer.isClosed())
    }.await()
}

@When[test]
private class FailingCompositeWake <: WakeToken {
    FailingCompositeWake(let token: WakeToken, let failure: Exception) {}
    public func cancelWake(): Unit { token.cancelWake(); throw failure }
}

@When[test]
private class CompositeWakeClock <: Clock {
    private let real = SystemClock()
    let failure = IllegalStateException("wake detached then failed")
    public func now(): MonotonicInstant { real.now() }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        FailingCompositeWake(real.scheduleWake(at, onDue), failure)
    }
}

@When[test]
private class AsyncCompositeWakeSink <: AsyncWriter & AsyncResource {
    let clockValue = CompositeWakeClock()
    var releases: Int64 = 0
    public prop clock: Clock { get() { clockValue } }
    public func write(source: ByteView, options!: IOOptions): Operation<Int64> { Operation<Int64>.completed(source.size) }
    public func close(options!: IOOptions): Operation<Unit> { releases++; Operation<Unit>.completed(()) }
    public func abort(): Operation<Unit> { close(options: IOOptions()) }
    public func isClosed(): Bool { releases != 0 }
}

@When[test]
private class DirectCompositeWakeSink <: DirectWriter & DirectResource {
    let clockValue = CompositeWakeClock()
    var releases: Int64 = 0
    let childFailure = IllegalStateException("child release failed first")
    public prop clock: Clock { get() { clockValue } }
    public func write(source: ByteView, options!: IOOptions): Int64 { source.size }
    public func close(options!: IOOptions): Unit { releases++; throw childFailure }
    public func abort(): Unit { close(options: IOOptions()) }
    public func isClosed(): Bool { releases != 0 }
}

@When[test]
@Test
func wakeUnregistrationFailureStillPublishesClosedAndRetires(): Unit {
    let asyncSink = AsyncCompositeWakeSink()
    let async = AsyncBufferedWriter(asyncSink, leaveOpen: false)
    let options = IOOptions(deadline: Some(asyncSink.clock.now() + Duration.minute))
    /* Drop observation until after scope exit: retirement entails a published result. */
    let close = spawnScoped { async.close(options: options) }.await()
    @Assert(close.isCompleted && async.isClosed() && asyncSink.releases == 1)
    for (_ in 0..2) {
        let error = @AssertThrows[IllegalStateException](close.await())
        @Assert(refEq(error, asyncSink.clockValue.failure))
    }
    spawnScoped { async.close(options: options).await(); async.abort().await() }.await()
    @Assert(asyncSink.releases == 1)

    let syncSink = DirectCompositeWakeSink()
    let direct = DirectBufferedWriter(syncSink, leaveOpen: false)
    spawnScoped {
        let options = IOOptions(deadline: Some(syncSink.clock.now() + Duration.minute))
        let error = @AssertThrows[IllegalStateException](direct.close(options: options))
        @Assert(refEq(error, syncSink.childFailure) && direct.isClosed())
        direct.close(options: options)
        direct.abort()
    }.await()
    @Assert(syncSink.releases == 1)
}

@When[test]
private class TerminalClockSink <: AsyncWriter & AsyncResource {
    let clockValue = CompositeTerminalClock()
    var writes: Int64 = 0
    var closes: Int64 = 0
    public prop clock: Clock { get() { clockValue } }
    public func write(source: ByteView, options!: IOOptions): Operation<Int64> {
        writes++
        Operation<Int64>.completed(source.size)
    }
    public func close(options!: IOOptions): Operation<Unit> { closes++; Operation<Unit>.completed(()) }
    public func abort(): Operation<Unit> { close(options: IOOptions()) }
    public func isClosed(): Bool { closes != 0 }
}

@When[test]
@Test
func bufferedCloseClockFailureStillReleasesOwnedSink(): Unit {
    spawnScoped {
        let child = TerminalClockSink()
        let writer = AsyncBufferedWriter(child, capacity: 4, leaveOpen: false)
        writer.write(ByteView("x")).await()
        let clock = child.clockValue
        let expected = IllegalStateException("terminal clock read failed")
        let initialReads = clock.reads
        clock.onRead = { =>
            try { writer.write(ByteView.empty).await(); throw IllegalArgumentException("data still admitted") }
            catch (error: IOException) { if (error.kind != IOErrorKind.Closed) { throw error } }
            throw expected
        }
        let wrong = MonotonicInstant(clock.instant.toMonoTime(), domain: ClockDomain())
        try {
            writer.close(options: IOOptions(deadline: Some(wrong)))
            throw IllegalStateException("Foreign terminal deadline was accepted")
        } catch (_: IllegalArgumentException) {}
        if (clock.reads != initialReads || writer.isClosed()) {
            throw IllegalStateException("Invalid deadline read the clock or committed close")
        }
        let options = IOOptions(deadline: Some(clock.instant))
        let close = writer.close(options: options)
        for (_ in 0..2) {
            try { close.await(); throw IllegalArgumentException("Clock failure was lost") }
            catch (error: IllegalStateException) { if (!refEq(error, expected)) { throw error } }
        }
        writer.close(options: options).await()
        if (!writer.isClosed() || writer.bufferedBytes != 0 || child.closes != 1 || child.writes != 0 ||
            clock.reads != initialReads + 1) {
            throw IllegalStateException("Clock failure replayed drain, skipped release or reread the clock")
        }
    }.await()
}

@When[test]
@Test
func abortingOwnerJoinKeepsItsAlreadyLatchedTimeout(): Unit {
    spawnScoped {
        let clock = SystemClock()
        let wrapper = CompositeResource(clock)
        let borrowed = CompositionTestLatch()
        let giveBack = CompositionTestLatch()
        let released = CompositionTestLatch()
        let drain: (CompositeCall) -> Unit = { _ => throw IllegalStateException("Stopped terminal drained") }
        let release: (CompositeCall, Bool) -> Unit = { _, aborting =>
            if (!aborting) { throw IllegalStateException("Owner upgrade used normal release") }
            released.open()
        }
        let active = wrapper.start(IOOptions(), Option<Unit>.None, { call =>
            borrowed.open()
            giveBack.awaitOpen()
            call.check()
        })
        try {
            borrowed.awaitOpen()
            let original = wrapper.closeAsync(IOOptions(), drain, release)
            let owner = CompositeCall(clock, IOOptions(), closing: true)
            owner.stop(IOErrorKind.TimedOut.statusCode)
            owner.escalate()
            let joined = wrapper.closeAsync(owner.options, drain, release)
            if (original.isCompleted || joined.isCompleted) {
                throw IllegalStateException("Abort bypassed an outstanding borrow")
            }
            giveBack.open()
            terminalFailure(active, IOErrorKind.Closed)
            terminalFailure(original, IOErrorKind.TimedOut)
            joined.await()
            released.awaitOpen()
            if (!wrapper.isClosed()) { throw IllegalStateException("Joined abort did not terminate resource") }
        } finally { giveBack.open() }
    }.await()
}

@When[test]
@Test
func copyReservesOnlyRepresentableProgressBeforeReading(): Unit {
    let clock = SystemClock()
    let workspace = Array<Byte>(3, repeat: 0x58)
    let last = copyReadTarget(CompositeCall(clock, IOOptions()), workspace, Int64.Max - 1)
    if (last.size != 1) { throw IllegalStateException("The final read request can overflow copy progress") }
    last[0] = 0x61
    if (workspace[0] != 0x61 || workspace[1] != 0x58) {
        throw IllegalStateException("The final read request did not borrow the exact workspace prefix")
    }
    try {
        copyReadTarget(CompositeCall(clock, IOOptions()), workspace, Int64.Max)
    } catch (error: CopyException) {
        if (error.kind != IOErrorKind.LimitExceeded || error.readBytes != Int64.Max ||
            error.writtenBytes != Int64.Max || error.transferred != Int64.Max || error.pending.size != 0) {
            throw error
        }
        return
    }
    throw IllegalStateException("Copy could probe the source at the representation limit")
}

@When[test]
@Test
func readToEndDoesNotRequestUnrepresentableProbe(): Unit {
    let call = CompositeCall(SystemClock(), IOOptions())
    let finalByte = Int64.Max - 1
    if (readToEndRequestSize(call, finalByte, 1, 8) != 1) {
        throw IllegalStateException("readToEnd requested a probe beyond representable progress")
    }
    if (readToEndRequestSize(call, 3, 0, 8) != 1) {
        throw IllegalStateException("readToEnd lost the ordinary limit probe")
    }
    try {
        readToEndRequestSize(call, Int64.Max, 0, 8)
    } catch (error: IOException) {
        if (error.kind != IOErrorKind.LimitExceeded || error.transferred != Int64.Max) { throw error }
        return
    }
    throw IllegalStateException("readToEnd could read after exhausting representable progress")
}

@When[test]
private class NotifiedDetach <: WakeToken {
    NotifiedDetach(let started: CompositionTestLatch) {}
    public func cancelWake(): Unit { started.open() }
}

@When[test]
private class DetachPointClock <: Clock {
    let detach = CompositionTestLatch()
    public func now(): MonotonicInstant { SystemClock().now() }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken { NotifiedDetach(detach) }
}

@When[test]
@Test
class ProtocolWaitTest {
    @TestCase
    func installedCallerTokenAndHiddenStopAreBothObserved(): Unit {
        let clock = SystemClock()
        let source = CancellationSource()
        let parent = CompositeCall(clock, IOOptions(token: source.token))
        let child = parent.options
        let wakes = Array<Int64>(1, repeat: 0)
        child.withStopNotifications(clock, { => wakes[0]++ }, { =>
            parent.stop(IOErrorKind.Closed.statusCode)
            @Expect(wakes[0], 1)
            let closed = @AssertThrows[IOException](child.checkActive(clock))
            @Expect(closed.kind == IOErrorKind.Closed)
            source.cancel()
            @Expect(wakes[0], 2)
        })
        let pre = IOOptions(token: source.token)
        pre.withStopNotifications(clock, { => wakes[0]++ }, { =>
            @Expect(wakes[0], 3)
            let cancelled = @AssertThrows[IOException](pre.checkActive(clock))
            @Expect(cancelled.kind == IOErrorKind.Cancelled)
        })
    }

    @TestCase
    func bothDeadlineOrdersAndPublicTokensAreBoundedWithoutErasingInheritedKinds(): Unit {
        let clock = SystemClock()
        let now = clock.now()
        for (callerExpires in [false, true]) {
            let elapsed = now - Duration.second
            let later = now + Duration.hour
            let caller = IOOptions(deadline: Some(if (callerExpires) { elapsed } else { later }))
            let attachment = IOOptions(deadline: Some(if (callerExpires) { later } else { elapsed }))
            caller.withAdditionalBudget(attachment, clock, { joined =>
                @Expect(joined.deadline, Some(elapsed))
                let timeout = @AssertThrows[IOException](joined.checkActive(clock))
                @Expect(timeout.kind == IOErrorKind.TimedOut)
            })
        }
        for (stopCaller in [false, true]) {
            let caller = CancellationSource()
            let attachment = CancellationSource()
            IOOptions(token: caller.token).withAdditionalBudget(IOOptions(token: attachment.token), clock, { joined =>
                if (stopCaller) { caller.cancel() } else { attachment.cancel() }
                let stopped = @AssertThrows[IOException](joined.checkActive(clock))
                @Expect(stopped.kind == IOErrorKind.Cancelled)
            })
        }
        let token = CancellationSource()
        token.cancel()
        let base = IOOptions(token: token.token, deadline: Some(now - Duration.second))
        let caller = CompositeCall(clock, base, closing: true)
        let attachment = CompositeCall(clock, base)
        caller.forbidDrain()
        attachment.stop(IOErrorKind.TimedOut.statusCode)
        caller.options.withAdditionalBudget(attachment.options, clock, { joined =>
            @Expect(@AssertThrows[IOException](joined.checkActive(clock)).kind == IOErrorKind.TimedOut)
            caller.stop(IOErrorKind.Closed.statusCode)
            @Expect(@AssertThrows[IOException](joined.checkActive(clock)).kind == IOErrorKind.Closed)
        })
        let differentDomain = MonotonicInstant(now.toMonoTime(), domain: ClockDomain())
        let _ = @AssertThrows[IllegalArgumentException](
            IOOptions().withAdditionalBudget(IOOptions(deadline: Some(differentDomain)), clock, { _ => () }))
    }

    @TestCase
    func bodyFailureSurvivesThrowingDetachAndNoSubscriptionEscapes(): Unit {
        let clock = CompositeWakeClock()
        let source = CancellationSource()
        let own = IllegalStateException("protocol wait body failed")
        let options = IOOptions(token: source.token, deadline: Some(clock.now() + Duration.hour))
        let wakes = Array<Int64>(1, repeat: 0)
        let failed = @AssertThrows[IllegalStateException](options.withStopNotifications<Unit>(
            clock, { => wakes[0]++ }, { => throw own }))
        @Expect(refEq(failed, own))
        let detach = @AssertThrows[IllegalStateException](options.withStopNotifications(
            clock, { => wakes[0]++ }, { => 42 }))
        @Expect(refEq(detach, clock.failure))
        source.cancel()
        @Expect(wakes[0], 0)
    }

    @TestCase
    func returningWaitJoinsEnteredStopCallbackBeforeScopeRetires(): Unit {
        let clock = DetachPointClock()
        let source = CancellationSource()
        let ready = CompositionTestLatch()
        let entered = CompositionTestLatch()
        let release = CompositionTestLatch()
        let returned = AtomicBool(false)
        let task = spawnScoped {
            IOOptions(token: source.token, deadline: Some(clock.now() + Duration.hour)).withStopNotifications(clock,
                { => entered.open(); release.awaitOpen(); returned.store(true) },
                { => ready.open(); entered.awaitOpen() })
            returned.load()
        }
        ready.awaitOpen()
        let cancel = spawn { source.cancel() }
        clock.detach.awaitOpen()
        release.open()
        @Expect(task.await())
        cancel.get()
    }

    @TestCase
    func scopeStopAndRealDeadlineWakeAProtocolWait(): Unit {
        let clock = SystemClock()
        let begun = CompositionTestLatch()
        let stopped = CompositionTestLatch()
        let task = spawnScoped {
            let options = IOOptions()
            options.withStopNotifications(clock, { => stopped.open() }, { =>
                begun.open(); stopped.awaitOpen()
                let error = @AssertThrows[IOException](options.checkActive(clock))
                error.kind == IOErrorKind.Cancelled
            })
        }
        begun.awaitOpen(); task.requestCancel()
        @Expect(task.await())
        let due = IOOptions(deadline: Some(clock.now() + 10 * Duration.millisecond))
        let alarm = CompositionTestLatch()
        due.withStopNotifications(clock, { => alarm.open() }, { =>
            alarm.awaitOpen()
            let error = @AssertThrows[IOException](due.checkActive(clock))
            @Expect(error.kind == IOErrorKind.TimedOut)
        })
    }
}
