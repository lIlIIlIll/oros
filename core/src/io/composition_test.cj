package oros.io

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.spawnScoped
@When[test]
import oros.time.{Clock, SystemClock}
@When[test]
import std.sync.Monitor
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private class ClaimStopFixture <: RequestAuthority {
    private let gate = Monitor()
    private var stopped: Int32 = 0
    private var claimed = false

    public func install(initialStop: Int32): Unit { synchronized(gate) { stopped = initialStop } }
    public func offerStop(kind: Int32): Bool {
        synchronized(gate) {
            if (claimed || stopped != 0) { return false }
            stopped = kind
            true
        }
    }
    func claim(): Completion {
        synchronized(gate) {
            if (stopped != 0) { return Completion(stopped) }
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
                if (variant == 3) { parent.forbidDrain() } else { parent.stop(IOErrorKind.Cancelled) }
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
private class CompositionTestLatch {
    private let gate = Monitor()
    private var opened = false

    func open(): Unit { synchronized(gate) { opened = true; gate.notifyAll() } }
    func awaitOpen(): Unit { synchronized(gate) { while (!opened) { gate.wait() } } }
}

@When[test]
private func terminalFailure(op: Operation<Unit>, kind: Int32): IOException {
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
            owner.stop(IOErrorKind.TimedOut)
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
