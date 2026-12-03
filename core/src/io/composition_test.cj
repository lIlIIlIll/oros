package oros.io

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.spawnScoped
@When[test]
import oros.time.{Clock, ClockDomain, MonotonicInstant, SystemClock, WakeToken}
@When[test]
import std.sync.Monitor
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
    for (variant in 0..4) { assertStopBeforeClaim(variant) }
}

@When[test]
private func assertStopBeforeClaim(variant: Int64): Unit {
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
            let op = views.async.write(ByteView("x"), options: middle.options)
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
    let instant = SystemClock().now()
    var reads: Int64 = 0
    var onRead: () -> Unit = { => () }
    public func now(): MonotonicInstant { reads++; onRead(); instant }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        throw IllegalStateException("Unexpected wake installation")
    }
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
