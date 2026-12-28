package oros.io

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.*
@When[test]
import oros.time.{Clock, ClockDomain, MonotonicInstant, SystemClock, WakeToken}
@When[test]
import std.sync.{AtomicBool, Monitor}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
class TerminalSequenceTestBinding <: ProviderBinding {
    private let gate = Monitor()
    private var attached: Int64 = 0
    private var dataInvokes: Int64 = 0
    private var closes: Int64 = 0
    private var shutdowns: Int64 = 0
    private var closeSequenceValue: Int64 = 0
    private var closeForbidsDrainValue = false
    private let beforeShutdown: () -> Unit
    let closeResult: Completion

    init(beforeShutdown!: () -> Unit = { => () }, closeResult!: Completion = Completion(0)) {
        this.beforeShutdown = beforeShutdown
        this.closeResult = closeResult
    }

    public func attach(host: ProviderHost): AttachedProvider {
        synchronized(gate) { attached++ }
        TerminalSequenceTestAdapter(host, this)
    }

    func noteDataInvoke(): Unit { synchronized(gate) { dataInvokes++ } }

    func noteClose(sequence: Int64, forbidsDrain: Bool): Unit {
        synchronized(gate) {
            closes++
            closeSequenceValue = sequence
            closeForbidsDrainValue = forbidsDrain
        }
    }

    func noteShutdown(): Unit {
        beforeShutdown()
        synchronized(gate) { shutdowns++ }
    }

    prop attachCount: Int64 { get() { synchronized(gate) { attached } } }
    prop dataInvokeCount: Int64 { get() { synchronized(gate) { dataInvokes } } }
    prop closeCount: Int64 { get() { synchronized(gate) { closes } } }
    prop shutdownCount: Int64 { get() { synchronized(gate) { shutdowns } } }
    prop closeSequence: Int64 { get() { synchronized(gate) { closeSequenceValue } } }
    prop closeForbidsDrain: Bool { get() { synchronized(gate) { closeForbidsDrainValue } } }
}

@When[test]
class TerminalSequenceTestAdapter <: AttachedProvider {
    private let host: ProviderHost
    private let owner: TerminalSequenceTestBinding

    init(host: ProviderHost, owner: TerminalSequenceTestBinding) {
        this.host = host
        this.owner = owner
    }

    public func invoke(admitted: AdmittedRequest): Unit {
        match (admitted.request) {
            case Close =>
                owner.noteClose(admitted.admission.sequence, admitted.context.stop.state().forbidsDrain)
                host.publish(admitted.admission, owner.closeResult, true)
            case _ =>
                owner.noteDataInvoke()
                host.publish(admitted.admission, Completion(0, transferred: 0, value: 0), true)
        }
    }

    public func shutdown(): Unit { owner.noteShutdown() }
}

@When[test]
func terminalSequenceCapabilities(): CapabilitySet {
    CapabilitySet(CapabilitySet.StreamDuplexOperations, 8, 4096)
}
@When[test]
private func fileCapabilitiesForAdmissionDispatch(): CapabilitySet {
    CapabilitySet(CapabilitySet.FileOperations, 8, 4096)
}


@When[test]
@Test
func terminalSequenceReservationAtInt64Boundary(): Unit {
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), SystemClock())
    engine.seedAdmissionSequenceForTest(Int64.Max - 1)
    let firstBinding = TerminalSequenceTestBinding()
    let views = engine.bindStream(firstBinding, terminalSequenceCapabilities())
    let secondBinding = TerminalSequenceTestBinding()
    var secondBindRefused = false
    var ordinarySequenceRefused = false
    try {
        try {
            engine.bindStream(secondBinding, terminalSequenceCapabilities())
        } catch (_: IllegalStateException) {
            secondBindRefused = true
        }
        ordinarySequenceRefused = spawnScoped {
            try {
                views.async.reader.getOrThrow().read(Array<Byte>(1, repeat: 0), options: IOOptions())
                false
            } catch (_: IllegalStateException) {
                true
            }
        }.await()
    } finally {
        engine.shutdown()
    }
    if (!secondBindRefused || secondBinding.attachCount != 0 || !ordinarySequenceRefused ||
        firstBinding.attachCount != 1 || firstBinding.dataInvokeCount != 0 ||
        firstBinding.closeCount != 1 || firstBinding.closeSequence != Int64.Max ||
        firstBinding.shutdownCount != 1 || !views.direct.isClosed()) {
        throw IllegalStateException("Terminal sequence reservation crossed the Int64 boundary")
    }
}

@When[test]
@Test
func streamViewRefusalLeavesBindingInCallerOwnership(): Unit {
    let engine = ProviderEngine(EngineLimits(8192, 1, 1), SystemClock())
    let binding = TerminalSequenceTestBinding()
    let capabilities = terminalSequenceCapabilities()
    let original = IllegalStateException("stream view preparation refused")
    try {
        engine.failNextViewForTest(original)
        var observed = false
        try { engine.bindStream(binding, capabilities) }
        catch (error: Exception) { observed = refEq(original, error) }
        if (!observed || binding.attachCount != 0 || binding.closeCount != 0 ||
            engine.boundControlSlotsForTest() != 0) {
            throw IllegalStateException("A failed stream view transferred the caller's binding")
        }
        let owned = engine.bindStream(binding, capabilities)
        spawnScoped({ => owned.direct.close() }).await()
        if (!owned.direct.isClosed() || binding.attachCount != 1 || binding.closeCount != 1 ||
            binding.shutdownCount != 1) {
            throw IllegalStateException("Retry did not transfer and retire the same binding once")
        }
    } finally { engine.shutdown() }
}


@When[test]
@Test
func fileViewRefusalLeavesBindingInCallerOwnership(): Unit {
    let engine = ProviderEngine(EngineLimits(4096, 1, 1), SystemClock())
    let binding = TerminalSequenceTestBinding()
    let original = IllegalStateException("file view preparation refused")
    try {
        engine.failNextViewForTest(original)
        let error = @AssertThrows[IllegalStateException](engine.bindFile(binding, fileCapabilitiesForAdmissionDispatch()))
        @Assert(refEq(error, original))
        @Assert(binding.attachCount, 0)
        let file = engine.bindFile(binding, fileCapabilitiesForAdmissionDispatch())
        spawnScoped { file.direct.close() }.await()
        @Assert(binding.closeCount, 1)
        @Assert(binding.shutdownCount, 1)
    } finally { engine.shutdown() }
}

@When[test]
private func terminalRegistrationErrorForTest(): OutOfMemoryError {
    try {
        let bytes = blackBox(Array<Byte>(Int64.Max, repeat: 0)).size
        throw IllegalStateException("Expected registration Error; allocated ${bytes} bytes")
    } catch (error: OutOfMemoryError) {
        error
    }
}

@When[test]
@Test
func terminalCloseSettlesAfterScopeRegistrationError(): Unit {
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), SystemClock())
    let binding = TerminalSequenceTestBinding()
    let views = engine.bindStream(binding, terminalSequenceCapabilities())
    let expected = terminalRegistrationErrorForTest()
    let preserved = spawnScoped {
        engine.failNextScopeRegistrationForTest(expected)
        try {
            let op = views.async.close()
            @Assert(op.isCompleted && views.direct.isClosed())
            op.await()
            false
        } catch (error: Error) {
            refEq(error, expected)
        } catch (_: Exception) {
            false
        }
    }.await()
    engine.shutdown()
    if (!preserved || !views.direct.isClosed() || !binding.closeForbidsDrain ||
        binding.closeCount != 1 || binding.shutdownCount != 1) {
        throw IllegalStateException("Scope registration Error stranded terminal cleanup")
    }
}

@When[test]
private class TerminalReadClock <: Clock {
    let initial = SystemClock().now()
    var onRead: () -> Unit = { => () }
    var reads = 0
    public func now(): MonotonicInstant { reads++; onRead(); initial }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        throw IllegalStateException("Unexpected timer registration")
    }
}

@When[test]
@Test
func terminalClockFailureRetiresBeforeObservation(): Unit {
    let original = IllegalArgumentException("clock read failed")
    let memory = terminalRegistrationErrorForTest()
    for (direct in [false, true]) {
        let clock = TerminalReadClock()
        let engine = ProviderEngine(EngineLimits(4096, 1, 1), clock)
        let binding = TerminalSequenceTestBinding()
        let file = engine.bindFile(binding, fileCapabilitiesForAdmissionDispatch())
        let options = IOOptions(deadline: Some(clock.initial))
        let initialized = clock.reads
        try {
            spawnScoped {
                clock.onRead = { =>
                    // Re-entry while now() is running must already see the terminal intent.
                    let closed = @AssertThrows[IOException](file.direct.length())
                    @Assert(closed.kind, IOErrorKind.Closed)
                    if (direct) { throw memory }
                    throw original
                }
                let foreignDue = MonotonicInstant(clock.initial.toMonoTime(), domain: ClockDomain())
                @AssertThrows[IllegalArgumentException](file.async.close(options: IOOptions(deadline: Some(foreignDue))))
                @Assert(clock.reads, initialized)
                @Assert(!file.direct.isClosed())
                if (direct) {
                    let error = @AssertThrows[Error](file.direct.close(options: options))
                    @Assert(refEq(error, memory))
                } else {
                    let op = file.async.close(options: options)
                    for (_ in 0..2) {
                        let error = @AssertThrows[Exception](op.await())
                        @Assert(refEq(error, original))
                    }
                }
                @Assert(file.direct.isClosed())
                file.direct.close(options: options)
                file.async.abort().await()
                @Assert(clock.reads, initialized + 1)
                @Assert(binding.dataInvokeCount, 0)
                @Assert(binding.closeForbidsDrain)
                @Assert(binding.closeCount, 1)
                @Assert(binding.shutdownCount, 1)
            }.await()
        } finally { engine.shutdown() }
    }
}

@When[test]
class AuthorityBoundaryTestBinding <: ProviderBinding {
    private let acceptsStop: Bool
    private let gate = Monitor()
    private var dataCalls: Int64 = 0
    private var closeCalls: Int64 = 0
    private var shutdowns: Int64 = 0
    private var heldHost: Option<ProviderHost> = None
    private var heldAdmission: Option<Admission> = None
    private var delegated = false

    init(acceptsStop!: Bool = true) { this.acceptsStop = acceptsStop }

    func didDelegate(): Unit { synchronized(gate) { delegated = true; gate.notifyAll() } }

    func waitForDelegation(): Unit { synchronized(gate) { while (!delegated) { gate.wait() } } }

    public func attach(host: ProviderHost): AttachedProvider {
        AuthorityBoundaryTestAdapter(host, this)
    }

    func beginData(host: ProviderHost, admission: Admission): Bool {
        synchronized(gate) {
            dataCalls++
            if (dataCalls == 1) {
                heldHost = Some(host)
                heldAdmission = Some(admission)
                true
            } else {
                false
            }
        }
    }

    func publishFirst(result!: Completion = Completion(0, transferred: 1, value: 1)): Unit {
        let (host, admission) = synchronized(gate) {
            (heldHost.getOrThrow(), heldAdmission.getOrThrow())
        }
        host.publish(admission, result, true)
    }

    func retireFirst(): Unit {
        let (host, admission) = synchronized(gate) {
            (heldHost.getOrThrow(), heldAdmission.getOrThrow())
        }
        host.authorityRetired(admission)
    }

    func noteClose(): Unit { synchronized(gate) { closeCalls++ } }
    func noteShutdown(): Unit { synchronized(gate) { shutdowns++ } }

    prop dataCallCount: Int64 { get() { synchronized(gate) { dataCalls } } }
    prop closeCount: Int64 { get() { synchronized(gate) { closeCalls } } }
    prop shutdownCount: Int64 { get() { synchronized(gate) { shutdowns } } }
    func authority(): RequestAuthority { AuthorityBoundaryTestAuthority(acceptsStop) }
}

@When[test]
class AuthorityBoundaryTestAdapter <: AttachedProvider {
    private let host: ProviderHost
    private let owner: AuthorityBoundaryTestBinding

    init(host: ProviderHost, owner: AuthorityBoundaryTestBinding) {
        this.host = host
        this.owner = owner
    }

    public func invoke(admitted: AdmittedRequest): Unit {
        match (admitted.request) {
            case WriteSeq(source) =>
                let first = owner.beginData(host, admitted.admission)
                if (first) {
                    host.delegate(admitted.admission, owner.authority())
                    owner.didDelegate()
                } else {
                    host.publish(admitted.admission,
                        Completion(0, transferred: source.size, value: source.size), true)
                }
            case Close =>
                owner.noteClose()
                host.publish(admitted.admission, Completion(0, transferred: 0, value: 0), true)
            case _ =>
                host.publish(admitted.admission, Completion(0, transferred: 0, value: 0), true)
        }
    }

    public func shutdown(): Unit { owner.noteShutdown() }
}

@When[test]
class AuthorityBoundaryTestAuthority <: RequestAuthority {
    private let acceptsStop: Bool
    init(acceptsStop: Bool) { this.acceptsStop = acceptsStop }
    public func install(initialStop: Option<IOErrorKind>): Unit {}
    public func offerStop(kind: IOErrorKind): Bool { acceptsStop }
}

@When[test]
class AuthorityBoundaryTestWindow {
    private let gate = Monitor()
    private var firstOperation: Option<Operation<Int64>> = None
    private var returned = false
    private var released = false

    func setFirstOperation(operation: Operation<Int64>): Unit {
        synchronized(gate) {
            firstOperation = Some(operation)
            gate.notifyAll()
        }
    }

    func waitForFirstOperation(): Operation<Int64> {
        synchronized(gate) {
            while (firstOperation.isNone()) { gate.wait() }
            firstOperation.getOrThrow()
        }
    }

    func holdAfterAuthorityReturn(): Unit {
        synchronized(gate) {
            returned = true
            gate.notifyAll()
            while (!released) { gate.wait() }
        }
    }

    func waitForAuthorityReturn(): Unit {
        synchronized(gate) {
            while (!returned) { gate.wait() }
        }
    }

    func releaseAuthorityReturn(): Unit {
        synchronized(gate) {
            released = true
            gate.notifyAll()
        }
    }
}

@When[test]
@Test
func authorityRetirementReturnsResourcesBeforePublicCompletion(): Unit {
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), SystemClock())
    let binding = AuthorityBoundaryTestBinding()
    let views = engine.bindStream(binding, terminalSequenceCapabilities())
    let window = AuthorityBoundaryTestWindow()
    let firstTask = spawnScoped {
        let operation = views.async.writer.getOrThrow().write(ByteView("a"), options: IOOptions())
        window.setFirstOperation(operation)
        operation.await()
    }
    let operation = window.waitForFirstOperation()
    engine.pauseAfterAuthorityReturnForTest({ => window.holdAfterAuthorityReturn() })
    binding.publishFirst()
    let retirementTask = spawnScoped { binding.retireFirst() }
    var secondResult: Int64 = 0
    var firstStillPending = false
    try {
        window.waitForAuthorityReturn()
        secondResult = spawnScoped {
            views.async.writer.getOrThrow().write(ByteView("b"), options: IOOptions()).await()
        }.await()
        firstStillPending = !operation.isCompleted
    } finally {
        window.releaseAuthorityReturn()
    }
    retirementTask.await()
    let firstResult = firstTask.await()
    engine.shutdown()
    if (!firstStillPending || secondResult != 1 || firstResult != 1 || binding.dataCallCount != 2 ||
        binding.closeCount != 1 || binding.shutdownCount != 1 || !views.direct.isClosed()) {
        throw IllegalStateException("Authority resources were not returned before public completion")
    }
}
@When[test]
@Test
func directWriterWaitsForDeliveryAndSharesTheAsyncSlot(): Unit {
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), SystemClock())
    let binding = AuthorityBoundaryTestBinding()
    let views = engine.bindStream(binding, terminalSequenceCapabilities())
    let window = AuthorityBoundaryTestWindow()
    let returned = AtomicBool(false)
    let first = spawnScoped {
        try {
            views.direct.writer.getOrThrow().write(ByteView("a"), options: IOOptions())
        } finally {
            returned.store(true)
        }
    }
    binding.waitForDelegation()
    engine.pauseAfterAuthorityReturnForTest({ => window.holdAfterAuthorityReturn() })
    binding.publishFirst()
    let retirement = spawnScoped {
        try {
            let attempt = views.async.writer.getOrThrow().write(ByteView("b"), options: IOOptions())
            let busy = @AssertThrows[IOException](attempt.await())
            @Assert(busy.kind == IOErrorKind.Busy && busy.transferred == 0)
        } finally {
            binding.retireFirst()
        }
    }
    try {
        window.waitForAuthorityReturn()
        let second = spawnScoped {
            views.async.writer.getOrThrow().write(ByteView("bc"), options: IOOptions()).await()
        }.await()
        @Assert(second, 2)
        @Assert(!returned.load())
    } finally {
        window.releaseAuthorityReturn()
        try { retirement.await() } finally { engine.shutdown() }
    }
    @Assert(first.await(), 1)
    @Assert(binding.dataCallCount, 2)
}

@When[test]
class AdmissionDispatchWindow {
    private let gate = Monitor()
    private var entered = false
    private var released = false
    private var stopObserved = false
    private var shutdownFinished = false

    func hold(context: CallContext): Unit {
        let token = context.stop.register({ => this.noteStopObserved() })
        synchronized(gate) {
            entered = true
            gate.notifyAll()
            while (!released) { gate.wait() }
        }
        context.stop.unregister(token)
    }

    private func noteStopObserved(): Unit {
        synchronized(gate) {
            stopObserved = true
            gate.notifyAll()
        }
    }

    func waitForEntry(): Unit {
        synchronized(gate) {
            while (!entered) { gate.wait() }
        }
    }

    func waitForStop(): Unit {
        synchronized(gate) {
            while (!stopObserved) { gate.wait() }
        }
    }

    func release(): Unit {
        synchronized(gate) {
            released = true
            gate.notifyAll()
        }
    }

    func noteShutdownFinished(): Unit {
        synchronized(gate) {
            shutdownFinished = true
            gate.notifyAll()
        }
    }

    prop isShutdownFinished: Bool { get() { synchronized(gate) { shutdownFinished } } }
}

@When[test]
class AdmissionDispatchTestBinding <: ProviderBinding {
    private let gate = Monitor()
    private var dataInvokes = 0
    private var closeInvokes = 0
    private var shutdownInvokes = 0
    private var eventOrder: Int64 = 0
    private var dataPublishedOrderValue: Int64 = 0
    private var closeOrderValue: Int64 = 0
    private var shutdownOrderValue: Int64 = 0
    private var dataSawClosed = false

    public func attach(host: ProviderHost): AttachedProvider {
        AdmissionDispatchTestAdapter(host, this)
    }

    func noteData(sawClosed: Bool): Unit {
        synchronized(gate) {
            dataInvokes++
            dataSawClosed = sawClosed
        }
    }

    func noteDataPublished(): Unit {
        synchronized(gate) {
            eventOrder++
            dataPublishedOrderValue = eventOrder
        }
    }
    func noteClose(): Unit {
        synchronized(gate) {
            closeInvokes++
            eventOrder++
            closeOrderValue = eventOrder
        }
    }
    func noteShutdown(): Unit {
        synchronized(gate) {
            shutdownInvokes++
            eventOrder++
            shutdownOrderValue = eventOrder
        }
    }

    prop dataInvokeCount: Int64 { get() { synchronized(gate) { dataInvokes } } }
    prop closeInvokeCount: Int64 { get() { synchronized(gate) { closeInvokes } } }
    prop shutdownInvokeCount: Int64 { get() { synchronized(gate) { shutdownInvokes } } }
    prop dataPublishedOrder: Int64 { get() { synchronized(gate) { dataPublishedOrderValue } } }
    prop closeOrder: Int64 { get() { synchronized(gate) { closeOrderValue } } }
    prop shutdownOrder: Int64 { get() { synchronized(gate) { shutdownOrderValue } } }
    prop dataSawClosedStop: Bool { get() { synchronized(gate) { dataSawClosed } } }
}

@When[test]
class AdmissionDispatchTestAdapter <: AttachedProvider {
    private let host: ProviderHost
    private let owner: AdmissionDispatchTestBinding

    init(host: ProviderHost, owner: AdmissionDispatchTestBinding) {
        this.host = host
        this.owner = owner
    }

    public func invoke(admitted: AdmittedRequest): Unit {
        match (admitted.request) {
            case WriteSeq(source) =>
                let stop = admitted.context.stop.state()
                owner.noteData(stop.kind.isSome() && stop.kind.getOrThrow() == IOErrorKind.Closed)
                let completion = host.decideBeforeDelegation(admitted.admission,
                    Completion(0, transferred: source.size, value: source.size))
                host.publish(admitted.admission, completion, true)
                owner.noteDataPublished()
            case Close =>
                owner.noteClose()
                host.publish(admitted.admission, Completion(0), true)
            case _ => throw IllegalStateException("Unexpected request in admission-dispatch test")
        }
    }

    public func shutdown(): Unit { owner.noteShutdown() }
}

@When[test]
@Test
func admittedFileRequestStoppedBeforeProviderInvokeSettlesBeforeClose(): Unit {
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), SystemClock())
    let binding = AdmissionDispatchTestBinding()
    let views = engine.bindFile(binding, fileCapabilitiesForAdmissionDispatch())
    let window = AdmissionDispatchWindow()
    engine.pauseBeforeProviderInvokeForTest({ context => window.hold(context) })
    let request = spawnScoped {
        try {
            views.async.write(ByteView("m"), options: IOOptions()).await()
            false
        } catch (e: IOException) {
            e.kind == IOErrorKind.Closed && e.transferred == 0
        }
    }
    window.waitForEntry()
    let shutdown = spawnScoped {
        engine.shutdown()
        window.noteShutdownFinished()
    }
    window.waitForStop()
    let shutdownWaited = !window.isShutdownFinished
    let providerNotInvoked = binding.dataInvokeCount == 0 && binding.closeInvokeCount == 0 &&
        !views.direct.isClosed()
    window.release()
    let requestClosed = request.await()
    shutdown.await()
    if (!shutdownWaited || !providerNotInvoked || !requestClosed || !binding.dataSawClosedStop ||
        binding.dataInvokeCount != 1 || binding.closeInvokeCount != 1 || binding.shutdownInvokeCount != 1 ||
        binding.dataPublishedOrder <= 0 || binding.dataPublishedOrder >= binding.closeOrder ||
        binding.closeOrder >= binding.shutdownOrder || !views.direct.isClosed()) {
        throw IllegalStateException("An admitted file request was not published before its binding closed")
    }
}

@When[test]
class FailAtCompletionStorage <: CompletionStorage {
    private let failAt: Int64
    private let gate = Monitor()
    let failure: Exception
    private var calls: Int64 = 0
    private var rejectFuture = false

    init(failAt: Int64, failure: Exception) {
        this.failAt = failAt
        this.failure = failure
    }

    public func prepare(): Unit {
        let rejected = synchronized(gate) {
            calls++
            calls == failAt || rejectFuture
        }
        if (rejected) { throw failure }
    }

    func rejectFuturePreparations(): Unit { synchronized(gate) { rejectFuture = true } }
    func allowFuturePreparations(): Unit { synchronized(gate) { rejectFuture = false } }
    prop prepareCount: Int64 { get() { synchronized(gate) { calls } } }
}

@When[test]
@Test
func terminalResultReservationsFailBeforeAttach(): Unit {
    for (failAt in [2, 3]) {
        let failure = IllegalStateException("terminal result reservation sentinel")
        let storage = FailAtCompletionStorage(failAt, failure)
        let engine = ProviderEngine(EngineLimits(16384, 4, 4), SystemClock(), storage: storage)
        let binding = TerminalSequenceTestBinding()
        var sameFailure = false
        try {
            try {
                engine.bindStream(binding, terminalSequenceCapabilities())
            } catch (error: Exception) {
                sameFailure = refEq(error, failure)
            }
            if (!sameFailure || storage.prepareCount != failAt || binding.attachCount != 0) {
                throw IllegalStateException("Terminal result reservation failed after binding transfer")
            }
        } finally {
            engine.shutdown()
        }
    }
}

@When[test]
@Test
func mixedFileStreamShutdownUsesReservedResults(): Unit {
    let storage = FailAtCompletionStorage(100, IllegalStateException("unused storage sentinel"))
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), SystemClock(), storage: storage)
    try {
        let fileBinding = TerminalSequenceTestBinding()
        let streamBinding = TerminalSequenceTestBinding()
        let file = engine.bindFile(fileBinding, fileCapabilitiesForAdmissionDispatch())
        let stream = engine.bindStream(streamBinding, terminalSequenceCapabilities())
        let prepared = storage.prepareCount
        storage.rejectFuturePreparations()

        engine.shutdown()
        engine.shutdown()

        if (prepared != 5 || storage.prepareCount != prepared || !file.direct.isClosed() ||
            !stream.direct.isClosed() || fileBinding.closeCount != 1 || streamBinding.closeCount != 1 ||
            fileBinding.shutdownCount != 1 || streamBinding.shutdownCount != 1) {
            throw IllegalStateException("Mixed shutdown did not reuse its reserved terminal results")
        }
    } finally {
        engine.shutdown()
    }
}

@When[test]
class TerminalDetachTestWindow {
    private let gate = Monitor()
    private var detaching = false
    private var released = false

    func hold(): Unit {
        synchronized(gate) {
            detaching = true
            gate.notifyAll()
            while (!released) { gate.wait() }
        }
    }

    func waitForDetach(): Unit { synchronized(gate) { while (!detaching) { gate.wait() } } }
    func waitForDetachWithin(timeout: Duration): Bool {
        let clock = SystemClock()
        let end = clock.now() + timeout
        synchronized(gate) {
            while (!detaching) {
                let left = end - clock.now()
                if (left <= Duration.Zero) { return false }
                gate.wait(timeout: left)
            }
            true
        }
    }
    func release(): Unit { synchronized(gate) { released = true; gate.notifyAll() } }
}

@When[test]
@Test
func closeReturnsBindingSlotOnlyAfterAdapterRetirement(): Unit {
    let window = TerminalDetachTestWindow()
    let first = TerminalSequenceTestBinding(beforeShutdown: { => window.hold() })
    let engine = ProviderEngine(EngineLimits(4096, 1, 1), SystemClock())
    let file = engine.bindFile(first, fileCapabilitiesForAdmissionDispatch())
    let replacement = TerminalSequenceTestBinding()
    try {
        spawnScoped {
            let close = file.async.close()
            try {
                window.waitForDetach()
                if (close.isCompleted || file.direct.isClosed()) {
                    throw IllegalStateException("Close became observable before adapter retirement")
                }
                let refused = try {
                    engine.bindStream(replacement, terminalSequenceCapabilities())
                    false
                } catch (error: IOException) {
                    error.kind == IOErrorKind.Busy && error.transferred == 0
                }
                if (!refused || replacement.attachCount != 0) {
                    throw IllegalStateException("Binding slot became reusable before adapter retirement")
                }
            } finally {
                window.release()
            }
            close.await()
            let stream = engine.bindStream(replacement, terminalSequenceCapabilities())
            if (!file.direct.isClosed() || first.shutdownCount != 1 || replacement.attachCount != 1) {
                throw IllegalStateException("Close returned without releasing the binding slot")
            }
            stream.direct.close()
        }.await()
    } finally {
        window.release()
        engine.shutdown()
    }
}

@When[test]
@Test
func adapterTeardownExceptionDoesNotStrandCloseWaiters(): Unit {
    let late = IllegalStateException("adapter teardown failed after Close retired")
    let earlier: Exception = IllegalArgumentException("original Close failure")
    let memory = terminalRegistrationErrorForTest()
    verifyAdapterTeardownFailure(Completion(0), { => throw late }, Some(late), None)
    verifyAdapterTeardownFailure(Completion(0), { => throw memory }, None, Some(memory))
    verifyAdapterTeardownFailure(Completion(0, raised: Some(earlier)), { => throw memory }, Some(earlier), None)
    verifyAdapterTeardownFailure(Completion(0, raisedError: Some(memory)), { => throw late }, None, Some(memory))
}

@When[test]
private func verifyAdapterTeardownFailure(closeResult: Completion, teardown: () -> Unit,
    expected: Option<Exception>, expectedError: Option<Error>): Unit {
    let engine = ProviderEngine(EngineLimits(4096, 1, 1), SystemClock())
    let binding = TerminalSequenceTestBinding(beforeShutdown: teardown, closeResult: closeResult)
    let file = engine.bindFile(binding, fileCapabilitiesForAdmissionDispatch())
    spawnScoped {
        let op = file.async.close()
        for (_ in 0..2) {
            let observed = try {
                op.await()
                false
            } catch (error: Exception) {
                expected.isSome() && refEq(error, expected.getOrThrow())
            } catch (error: Error) {
                expectedError.isSome() && refEq(error, expectedError.getOrThrow())
            }
            if (!observed) { throw IllegalStateException("Close lost the original teardown failure") }
        }
        file.direct.close()
    }.await()
    let replacement = TerminalSequenceTestBinding()
    let faulted = try {
        engine.bindStream(replacement, terminalSequenceCapabilities())
        false
    } catch (error: IOException) {
        error.kind == IOErrorKind.Closed && error.transferred == 0
    }
    if (!faulted || binding.closeCount != 1 || !file.direct.isClosed() || replacement.attachCount != 0 ||
        engine.boundControlSlotsForTest() != 1) {
        throw IllegalStateException("An unproved detach reopened admission")
    }
}

@When[test]
class CompletionRefusalTestBinding <: ProviderBinding {
    private let gate = Monitor()
    private let storage: FailAtCompletionStorage
    let failure: Exception
    private var dataCalls: Int64 = 0
    private var closeCalls: Int64 = 0
    private var shutdowns: Int64 = 0

    init(storage: FailAtCompletionStorage, failure: Exception) {
        this.storage = storage
        this.failure = failure
    }

    public func attach(host: ProviderHost): AttachedProvider {
        CompletionRefusalTestAdapter(host, this)
    }

    func rejectFuturePreparations(): Unit { storage.rejectFuturePreparations() }
    func noteData(): Int64 { synchronized(gate) { dataCalls++; dataCalls } }
    func noteClose(): Unit { synchronized(gate) { closeCalls++ } }
    func noteShutdown(): Unit { synchronized(gate) { shutdowns++ } }

    prop dataCallCount: Int64 { get() { synchronized(gate) { dataCalls } } }
    prop closeCount: Int64 { get() { synchronized(gate) { closeCalls } } }
    prop shutdownCount: Int64 { get() { synchronized(gate) { shutdowns } } }
}

@When[test]
class CompletionRefusalTestAdapter <: AttachedProvider {
    private let host: ProviderHost
    private let owner: CompletionRefusalTestBinding

    init(host: ProviderHost, owner: CompletionRefusalTestBinding) {
        this.host = host
        this.owner = owner
    }

    public func invoke(admitted: AdmittedRequest): Unit {
        match (admitted.request) {
            case Close =>
                owner.noteClose()
                host.publish(admitted.admission, Completion(0), true)
            case _ =>
                if (owner.noteData() == 1) {
                    owner.rejectFuturePreparations()
                    host.publish(admitted.admission, Completion(0, raised: Some(owner.failure)), true)
                } else {
                    host.publish(admitted.admission, Completion(0), true)
                }
        }
    }

    public func shutdown(): Unit { owner.noteShutdown() }
}

@When[test]
@Test
func directReadPreservesReservationFailureAndRecovers(): Unit {
    let failure = IllegalStateException("direct reservation refused")
    let storage = FailAtCompletionStorage(100, failure)
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), SystemClock(), storage: storage)
    let binding = CompletionRefusalTestBinding(storage, failure)
    let views = engine.bindStream(binding, terminalSequenceCapabilities())
    try {
        spawnScoped {
            let reader = views.direct.reader.getOrThrow()
            let bytes = [0x58u8]
            let options = IOOptions()
            let original = @AssertThrows[IllegalStateException](reader.read(bytes, options: options))
            @Assert(refEq(original, failure))
            let empty = @AssertThrows[IllegalStateException](reader.read(Array<Byte>(), options: options))
            @Assert(refEq(empty, failure))
            let refused = @AssertThrows[IllegalStateException](reader.read(bytes, options: options))
            @Assert(refEq(refused, failure))
            @Assert(binding.dataCallCount, 1)
            storage.allowFuturePreparations()
            @Assert(reader.read(bytes, options: options), 0)
            @Assert(bytes[0], 0x58u8)
            @Assert(binding.dataCallCount, 2)
        }.await()
    } finally {
        engine.shutdown()
    }
}

@When[test]
@Test
func reservedOperationSurvivesFutureReservationRefusal(): Unit {
    let failure = IllegalStateException("future result reservation refused")
    let storage = FailAtCompletionStorage(100, failure)
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), SystemClock(), storage: storage)
    try {
        let binding = CompletionRefusalTestBinding(storage, failure)
        let views = engine.bindStream(binding, terminalSequenceCapabilities())
        let (firstCompleted, firstInitialFailure, firstRepeatedFailure) = spawnScoped {
            let operation = views.async.reader.getOrThrow().read(Array<Byte>(1, repeat: 0), options: IOOptions())
            let firstFailure = try {
                operation.await()
                false
            } catch (error: Exception) {
                refEq(error, failure)
            }
            let repeatedFailure = try {
                operation.await()
                false
            } catch (error: Exception) {
                refEq(error, failure)
            }
            (operation.isCompleted, firstFailure, repeatedFailure)
        }.await()
        let refused = spawnScoped {
            try {
                views.async.reader.getOrThrow().read(Array<Byte>(1, repeat: 0), options: IOOptions())
                false
            } catch (error: Exception) {
                refEq(error, failure)
            }
        }.await()
        storage.allowFuturePreparations()
        let recovered = spawnScoped {
            views.async.reader.getOrThrow().read(Array<Byte>(1, repeat: 0), options: IOOptions()).await() == 0
        }.await()
        let preparedBeforeShutdown = storage.prepareCount
        engine.shutdown()

        if (!firstCompleted || !firstInitialFailure || !firstRepeatedFailure || !refused || !recovered ||
            binding.dataCallCount != 2 || binding.closeCount != 1 || binding.shutdownCount != 1 ||
            storage.prepareCount != preparedBeforeShutdown || !views.direct.isClosed()) {
            throw IllegalStateException("Future reservation refusal changed an already reserved operation")
        }
    } finally {
        engine.shutdown()
    }
}

@When[test]
class TerminalContextTestBinding <: ProviderBinding {
    private let gate = Monitor()
    private var closeOwner: Int64 = -1
    private var closeSuspendableValue = false
    private var closeDirectionIsControl = false
    private var closeStopViewUsableValue = false
    private var closeStopKindValue: Option<IOErrorKind> = None
    private var closeForbidsDrainValue = false
    private var closes: Int64 = 0
    private var shutdowns: Int64 = 0
    private var dataInvokes: Int64 = 0

    public func attach(host: ProviderHost): AttachedProvider {
        TerminalContextTestAdapter(host, this)
    }

    /*
     * Records what the provider actually received. `stopViewUsable` proves the
     * context carries a live subscription to this admission's own notifier, not
     * a detached or stale one: registering and unregistering a callback must
     * both return without disturbing the dispatch.
     */
    func noteClose(context: CallContext): Unit {
        var usable = false
        try {
            let token = context.stop.register({ => () })
            context.stop.unregister(token)
            usable = true
        } catch (_: Exception) {
            usable = false
        }
        let control = match (context.direction) {
            case Direction.Control => true
            case _ => false
        }
        let slotControl = match (context.slot.direction) {
            case Direction.Control => true
            case _ => false
        }
        let state = context.stop.state()
        synchronized(gate) {
            closes++
            closeStopKindValue = state.kind
            closeForbidsDrainValue = state.forbidsDrain
            closeOwner = context.owner
            closeSuspendableValue = context.suspendable
            closeDirectionIsControl = control && slotControl
            closeStopViewUsableValue = usable
        }
    }

    func noteData(): Unit { synchronized(gate) { dataInvokes++ } }
    func noteShutdown(): Unit { synchronized(gate) { shutdowns++ } }

    prop closeCount: Int64 { get() { synchronized(gate) { closes } } }
    prop closeOwnerIdentity: Int64 { get() { synchronized(gate) { closeOwner } } }
    prop closeSuspendable: Bool { get() { synchronized(gate) { closeSuspendableValue } } }
    prop closeControlDirection: Bool { get() { synchronized(gate) { closeDirectionIsControl } } }
    prop closeStopViewUsable: Bool { get() { synchronized(gate) { closeStopViewUsableValue } } }
    prop closeStopKind: Option<IOErrorKind> { get() { synchronized(gate) { closeStopKindValue } } }
    prop closeForbidsDrain: Bool { get() { synchronized(gate) { closeForbidsDrainValue } } }
    prop shutdownCount: Int64 { get() { synchronized(gate) { shutdowns } } }
}

@When[test]
class TerminalContextTestAdapter <: AttachedProvider {
    private let host: ProviderHost
    private let owner: TerminalContextTestBinding

    init(host: ProviderHost, owner: TerminalContextTestBinding) {
        this.host = host
        this.owner = owner
    }

    public func invoke(admitted: AdmittedRequest): Unit {
        match (admitted.request) {
            case Close =>
                owner.noteClose(admitted.context)
                host.publish(admitted.admission, Completion(0), true)
            case _ =>
                owner.noteData()
                host.publish(admitted.admission, Completion(0, transferred: 0, value: 0), true)
        }
    }

    public func shutdown(): Unit { owner.noteShutdown() }
}

/*
 * §3.3/§7: a close is dispatched on the binding worker, but its caller context
 * must still name the requesting scope and carry that caller's suspendability
 * verdict. Preparing the whole context at assembly would freeze owner=0 and
 * suspendable=false, silently misreporting every caller-driven close.
 */
@When[test]
@Test
func closeContextReportsItsRequesterNotTheAssembly(): Unit {
    let engine = ProviderEngine(EngineLimits(4096, 2, 2), SystemClock())
    let callerBinding = TerminalContextTestBinding()
    let engineBinding = TerminalContextTestBinding()
    let file = engine.bindFile(callerBinding, fileCapabilitiesForAdmissionDispatch())
    let driven = engine.bindFile(engineBinding, fileCapabilitiesForAdmissionDispatch())
    let callerIdentity = spawnScoped {
        let identity = TaskScope.current().getOrThrow().identity
        file.async.close().await()
        identity
    }.await()
    engine.shutdown()
    if (callerBinding.closeCount != 1 || callerBinding.closeOwnerIdentity != callerIdentity ||
        callerIdentity <= 0 || !callerBinding.closeSuspendable || !callerBinding.closeControlDirection ||
        !callerBinding.closeStopViewUsable || callerBinding.shutdownCount != 1 || !file.direct.isClosed()) {
        throw IllegalStateException("A caller-driven close did not report its requesting scope")
    }
    if (engineBinding.closeCount != 1 || engineBinding.closeOwnerIdentity != 0 ||
        engineBinding.closeSuspendable || !engineBinding.closeControlDirection ||
        !engineBinding.closeStopViewUsable || engineBinding.shutdownCount != 1 || !driven.direct.isClosed()) {
        throw IllegalStateException("An engine-driven close claimed a caller it never had")
    }
    /*
     * A healthy close drains and carries no failure. Together with the
     * pre-cancelled case below this pins the reserved view to the admission's
     * own notifier: a fresh or unrelated notifier would report open in both.
     */
    if (callerBinding.closeStopKind.isSome() || callerBinding.closeForbidsDrain) {
        throw IllegalStateException("A healthy close reported a stop it never received")
    }
}

/*
 * The reserved stop view must be the admission's own notifier. A close whose
 * caller already cancelled latches `Cancelled` on that notifier before dispatch,
 * so the provider sees it; a context built from any other notifier would look
 * open and silently lose the stop.
 */
@When[test]
@Test
func preCancelledCloseStillCarriesItsLatchedStop(): Unit {
    let engine = ProviderEngine(EngineLimits(4096, 2, 2), SystemClock())
    let binding = TerminalContextTestBinding()
    let file = engine.bindFile(binding, fileCapabilitiesForAdmissionDispatch())
    spawnScoped {
        let cancel = CancellationSource()
        cancel.cancel()
        try { file.async.close(options: IOOptions(token: cancel.token)).await() } catch (_: Exception) {}
    }.await()
    engine.shutdown()
    let kind = binding.closeStopKind
    if (binding.closeCount != 1 || kind.isNone() || kind.getOrThrow() != IOErrorKind.Cancelled ||
        !binding.closeForbidsDrain || !binding.closeStopViewUsable || binding.shutdownCount != 1 ||
        !file.direct.isClosed()) {
        throw IllegalStateException("A pre-cancelled close lost the stop latched on its notifier")
    }
}

@When[test]
@Test
func nestedCloseObservesStopBeforeDeliveryReachesParent(): Unit {
    let clock = SystemClock()
    let engine = ProviderEngine(EngineLimits(4096, 1, 1), clock)
    let binding = TerminalContextTestBinding()
    let file = engine.bindFile(binding, fileCapabilitiesForAdmissionDispatch())
    try {
        spawnScoped {
            let outer = CompositeCall(clock, IOOptions(), closing: true)
            let middle = CompositeCall(clock, outer.options, closing: true)
            let window = TerminalDetachTestWindow()
            let first = outer.register({ => window.hold() })
            middle.attach(TaskScope.current().getOrThrow())
            let delivery = spawn { outer.stop(IOErrorKind.Cancelled.statusCode) }
            try {
                window.waitForDetach()
                let cancelled = try { file.direct.close(options: middle.options); false }
                    catch (error: IOException) { error.kind == IOErrorKind.Cancelled && error.transferred == 0 }
                if (!cancelled || !binding.closeForbidsDrain || binding.closeCount != 1 ||
                    binding.shutdownCount != 1) {
                    throw IllegalStateException("A delayed ancestor notification allowed a leaf to drain")
                }
            } finally {
                window.release()
                delivery.get()
                middle.detachSignals()
                middle.retire()
                outer.unregister(first)
            }
        }.await()
    } finally { engine.shutdown() }
}

@When[test]
private class HostThrowingWake <: WakeToken {
    private let armed: WakeToken
    private let afterQuiet: () -> Unit
    init(armed: WakeToken, afterQuiet: () -> Unit) { this.armed = armed; this.afterQuiet = afterQuiet }
    public func cancelWake(): Unit { armed.cancelWake(); afterQuiet() }
}

@When[test]
private class HostRetirementClock <: Clock {
    private let source = SystemClock()
    private let gate = Monitor()
    private var retired: Int64 = 0
    var onQuiet: () -> Unit
    var onRead: () -> Unit = { => () }
    init(fail: () -> Unit) { this.onQuiet = fail }
    public func now(): MonotonicInstant { onRead(); source.now() }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        HostThrowingWake(source.scheduleWake(at, onDue), { => synchronized(gate) { retired++ }; onQuiet() })
    }
    prop quietCount: Int64 { get() { synchronized(gate) { retired } } }
}

@When[test]
private class TerminalHandleWindow {
    private let gate = Monitor()
    private var op: ?Operation<Unit> = None
    func put(handle: Operation<Unit>): Unit { synchronized(gate) { op = Some(handle); gate.notifyAll() } }
    func take(): Operation<Unit> {
        synchronized(gate) { while (op.isNone()) { gate.wait() }; op.getOrThrow() }
    }
}

@When[test]
@Test
func terminalWakeFailureSealsOnlyAfterRealRelease(): Unit {
    let cleanup = terminalRegistrationErrorForTest()
    let prior = IllegalArgumentException("provider release failed first")
    for (failed in [false, true]) {
        let clock = HostRetirementClock({ => throw cleanup })
        let engine = ProviderEngine(EngineLimits(4096, 1, 1), clock)
        let detach = TerminalDetachTestWindow()
        let record = if (failed) { Completion(0, raised: Some(prior)) } else { Completion(0) }
        let binding = TerminalSequenceTestBinding(beforeShutdown: { => detach.hold() }, closeResult: record)
        let file = engine.bindFile(binding, fileCapabilitiesForAdmissionDispatch())
        let handles = TerminalHandleWindow()
        let owner = spawnScoped {
            handles.put(file.async.close(options: IOOptions(deadline: Some(clock.now() + Duration.hour))))
            // Drop the handle: the scope, not an explicit await, owns retirement.
        }
        let exit = spawn { owner.await(); (handles.take().isCompleted, binding.shutdownCount) }
        try {
            let old = handles.take()
            detach.waitForDetach()
            let join = try {
                @Assert(clock.quietCount, 1)
                @Assert(!old.isCompleted && !file.direct.isClosed())
                // Detached is held. The dropped handle must keep the actual scope join pending.
                @AssertThrows[TimeoutException](exit.get(Duration.millisecond * 25))
                let busy = @AssertThrows[IOException](engine.bindFile(TerminalSequenceTestBinding(), fileCapabilitiesForAdmissionDispatch()))
                @Assert(busy.kind, IOErrorKind.Busy)
                spawnScoped { file.async.abort() }.await()
            } finally { detach.release() }
            let (published, released) = exit.get()
            @Assert(published && released == 1)
            for (op in [old, join]) {
                @Assert(op.isCompleted)
                if (failed) {
                    let error = @AssertThrows[Exception](op.await())
                    @Assert(refEq(error, prior))
                } else {
                    let error = @AssertThrows[Error](op.await())
                    @Assert(refEq(error, cleanup))
                }
            }
            @Assert(file.direct.isClosed() && binding.closeCount == 1 && binding.shutdownCount == 1)
            let next = engine.bindFile(TerminalSequenceTestBinding(), fileCapabilitiesForAdmissionDispatch())
            spawnScoped { next.direct.close() }.await()
        } finally { detach.release(); engine.shutdown() }
    }
}

@When[test]
@Test
func delegatedWakeFailureWaitsForAuthorityAndReturnsScope(): Unit {
    let original = IllegalStateException("alarm retired then reported failure")
    let clock = HostRetirementClock({ => throw original })
    let engine = ProviderEngine(EngineLimits(8192, 1, 2), clock)
    let binding = AuthorityBoundaryTestBinding()
    let stream = engine.bindStream(binding, terminalSequenceCapabilities())
    let other = engine.bindFile(TerminalSequenceTestBinding(), fileCapabilitiesForAdmissionDispatch())
    let handles = AuthorityBoundaryTestWindow()
    clock.onQuiet = { =>
        @Assert(TaskScope.current().isSome())
        @AssertThrows[IllegalStateException](handles.waitForFirstOperation().await())
        @AssertThrows[IllegalStateException](engine.shutdown())
        throw original
    }
    try {
        let owner = spawnScoped {
            let op = stream.async.writer.getOrThrow().write(ByteView("a"),
                options: IOOptions(deadline: Some(clock.now() + Duration.hour)))
            handles.setFirstOperation(op)
            let error = @AssertThrows[Exception](op.await())
            @Assert(refEq(error, original))
        }
        let op = handles.waitForFirstOperation()
        spawnScoped { binding.publishFirst() }.await()
        @Assert(clock.quietCount, 1)
        @Assert(!op.isCompleted)
        spawnScoped {
            let busy = @AssertThrows[IOException](other.direct.length())
            @Assert(busy.kind, IOErrorKind.Busy)
        }.await()
        binding.retireFirst()
        owner.await()
        let repeated = @AssertThrows[Exception](op.await())
        @Assert(refEq(repeated, original))
        @Assert(spawnScoped { other.direct.length() }.await(), 0)
    } finally { engine.shutdown() }
}

@When[test]
@Test
func registeredTerminalClockRejectsSelfWaitButAllowsIndependentJoin(): Unit {
    let original = IllegalArgumentException("clock refused the first close")
    let clock = TerminalReadClock()
    let engine = ProviderEngine(EngineLimits(8192, 2, 2), clock)
    let binding = TerminalContextTestBinding()
    let file = engine.bindFile(binding, fileCapabilitiesForAdmissionDispatch())
    let sibling = engine.bindFile(TerminalSequenceTestBinding(), fileCapabilitiesForAdmissionDispatch())
    let reading = TerminalDetachTestWindow()
    let handles = TerminalHandleWindow()
    try {
        clock.onRead = { =>
            @Assert(TaskScope.current().isSome())
            let saved = handles.take()
            @Assert(refEq(saved, file.async.close())) // joining without waiting is safe
            @AssertThrows[IllegalStateException](saved.await())
            @AssertThrows[IllegalStateException](file.direct.close())
            @AssertThrows[IllegalStateException](engine.shutdown())
            reading.hold()
            throw original
        }
        let owner = spawnScoped {
            let op = file.async.close(options: IOOptions(deadline: Some(clock.initial)))
            handles.put(op)
            let error = @AssertThrows[Exception](op.await())
            @Assert(refEq(error, original))
        }
        let op = handles.take()
        reading.waitForDetach()
        let abort = try {
            let joined = spawnScoped { file.async.close() }.await()
            @Assert(refEq(op, joined) && !op.isCompleted && !file.direct.isClosed())
            @Assert(spawnScoped { sibling.direct.length() }.await(), 0)
            let upgrade = spawnScoped { file.async.abort() }.await()
            @Assert(!upgrade.isCompleted)
            upgrade
        } finally { reading.release() }
        owner.await()
        for (handle in [op, abort]) {
            let error = @AssertThrows[Exception](handle.await())
            @Assert(refEq(error, original))
        }
        @Assert(binding.closeStopKind.getOrThrow(), IOErrorKind.Cancelled)
        @Assert(binding.closeForbidsDrain && binding.closeCount == 1 && binding.shutdownCount == 1)
        @Assert(file.direct.isClosed())
    } finally { reading.release(); engine.shutdown() }
}

@When[test]
private class ScopedPublication <: ProviderBinding {
    private let binding: ProviderBinding
    init(binding: ProviderBinding) { this.binding = binding }
    public func attach(host: ProviderHost): AttachedProvider { ScopedPublicationAdapter(binding.attach(host)) }
}

@When[test]
private class ScopedPublicationAdapter <: AttachedProvider {
    private let original: AttachedProvider
    init(original: AttachedProvider) { this.original = original }
    public func invoke(request: AdmittedRequest): Unit { spawnScoped { original.invoke(request) }.await() }
    public func shutdown(): Unit { original.shutdown() }
}

@When[test]
@Test
func terminalCancelWakeRejectsSavedWaitAndReportsProgramOverIO(): Unit {
    let original = terminalRegistrationErrorForTest()
    let clock = HostRetirementClock({ => throw original })
    let engine = ProviderEngine(EngineLimits(8192, 2, 2), clock)
    let provider = TerminalSequenceTestBinding(closeResult: Completion(5)) // the native EIO record shape
    let file = engine.bindFile(ScopedPublication(provider), fileCapabilitiesForAdmissionDispatch())
    let other = engine.bindFile(TerminalSequenceTestBinding(), fileCapabilitiesForAdmissionDispatch())
    let saved = TerminalHandleWindow()
    try {
        let settled = spawnScoped { other.async.length() }.await()
        clock.onQuiet = { =>
            // This publisher really has a scope: a refusal cannot be a missing-scope fallback.
            @Assert(TaskScope.current().isSome())
            let op = saved.take()
            @Assert(refEq(op, file.async.close()))
            @AssertThrows[IllegalStateException](op.await())
            @AssertThrows[IllegalStateException](file.async.abort().await())
            @AssertThrows[IllegalStateException](file.direct.close())
            @AssertThrows[IllegalStateException](file.direct.abort())
            @AssertThrows[IllegalStateException](engine.shutdown())
            @Assert(settled.await(), 0)
            @Assert(other.direct.length(), 0)
            throw original
        }
        spawnScoped {
            let op = file.async.close(options: IOOptions(deadline: Some(clock.now() + Duration.hour)))
            saved.put(op)
            let failure = @AssertThrows[Error](op.await())
            @Assert(refEq(failure, original))
        }.await()
        let replay = @AssertThrows[Error](saved.take().await())
        @Assert(refEq(replay, original))
        @Assert(file.direct.isClosed() && provider.closeCount == 1 && provider.shutdownCount == 1 && clock.quietCount == 1)
    } finally { engine.shutdown() }
}

@When[test]
private func checkTerminalWakeIO(op: Operation<Unit>, stopped: Bool, native: Int32, cleanup: IOException): Unit {
    let top = @AssertThrows[IOException](op.await())
    let expected = if (stopped) { IOErrorKind.Cancelled } else if (native != 0) { IOErrorKind.Other } else { cleanup.kind }
    let status = if (stopped) { 0i32 } else if (native != 0) { native } else { cleanup.nativeStatus }
    @Assert(top.kind == expected && top.transferred == 0 && top.nativeStatus == status)
    let causes = top.causes
    let before: Int64 = if (stopped) { 1 } else { 0 }
    let count: Int64 = if (native != 0) { 1 } else { 0 }
    @Assert(causes.size, before + count + 1)
    if (stopped) {
        let stop = (causes[0] as IOException).getOrThrow()
        @Assert(stop.kind == IOErrorKind.Cancelled && stop.transferred == 0)
    }
    if (native != 0) {
        let release = (causes[before] as IOException).getOrThrow()
        @Assert(release.kind == IOErrorKind.Other && release.nativeStatus == native && release.transferred == 0)
    }
    @Assert(refEq(causes[before + count], cleanup) && cleanup.transferred == 7)
    let again = @AssertThrows[IOException](op.await())
    @Assert(refEq(top, again))
}

@When[test]
@Test
func terminalWakeIOKeepsStopReleaseAndChildProgressInOrder(): Unit {
    let cleanup = IOException(IOErrorKind.InvalidData, 7, nativeStatus: 74)
    for (native in [0i32, 5i32]) {
        for (stopped in [false, true]) {
            let clock = HostRetirementClock({ => throw cleanup })
            let engine = ProviderEngine(EngineLimits(4096, 1, 1), clock)
            let detach = TerminalDetachTestWindow()
            let binding = TerminalSequenceTestBinding(beforeShutdown: { => detach.hold() }, closeResult: Completion(native))
            let file = engine.bindFile(binding, fileCapabilitiesForAdmissionDispatch())
            let saved = TerminalHandleWindow()
            let cancel = CancellationSource()
            if (stopped) { cancel.cancel() }
            try {
                let owner = spawnScoped {
                    let op = file.async.close(options: IOOptions(token: cancel.token, deadline: Some(clock.now() + Duration.hour)))
                    saved.put(op)
                    checkTerminalWakeIO(op, stopped, native, cleanup)
                }
                detach.waitForDetach()
                let abort = try {
                    @Assert(!saved.take().isCompleted && !file.direct.isClosed())
                    spawnScoped { file.async.abort() }.await()
                } finally { detach.release() }
                owner.await()
                checkTerminalWakeIO(abort, false, native, cleanup)
                @Assert(file.direct.isClosed() && binding.closeCount == 1 && binding.shutdownCount == 1 && clock.quietCount == 1)
            } finally { detach.release(); engine.shutdown() }
        }
    }
}
@When[test]
private class TerminalStopReadBinding <: ProviderBinding & AttachedProvider {
    private let gate = Monitor()
    private var host: ?ProviderHost = None
    private var byteReady = false
    private var stopped = false
    private var closes: Int64 = 0
    private var releases: Int64 = 0

    public func attach(port: ProviderHost): AttachedProvider { host = Some(port); this }
    func deliverByte(): Unit { synchronized(gate) { byteReady = true; gate.notifyAll() } }
    prop closeCount: Int64 { get() { synchronized(gate) { closes } } }
    prop releaseCount: Int64 { get() { synchronized(gate) { releases } } }

    public func invoke(request: AdmittedRequest): Unit {
        let port = host.getOrThrow()
        match (request.request) {
            case ReadSeq(into, _) =>
                let watch = request.context.stop.register({ => synchronized(gate) { stopped = true; gate.notifyAll() } })
                spawn {
                    let supply = synchronized(gate) {
                        while (!byteReady && !stopped) { gate.wait() }
                        byteReady && !stopped
                    }
                    request.context.stop.unregister(watch)
                    let record = if (supply) {
                        into[0] = 0x71
                        Completion(0, transferred: 1, value: 1)
                    } else { Completion(request.context.stop.state().kind.getOrThrow().statusCode) }
                    port.publish(request.admission, port.decideBeforeDelegation(request.admission, record), true)
                }
                ()
            case Close =>
                synchronized(gate) { closes++ }
                port.publish(request.admission, Completion(0), true)
            case _ => throw IllegalStateException("Unexpected request to a parked file reader")
        }
    }

    public func shutdown(): Unit { synchronized(gate) { releases++ } }
}

@When[test]
@Test
func terminalClockRejectsItsStopDependentReadButWaitsForSiblingRead(): Unit {
    let clock = TerminalReadClock()
    let engine = ProviderEngine(EngineLimits(8192, 2, 2), clock)
    let first = TerminalStopReadBinding()
    let second = TerminalStopReadBinding()
    let file = engine.bindFile(first, fileCapabilitiesForAdmissionDispatch())
    let sibling = engine.bindFile(second, fileCapabilitiesForAdmissionDispatch())
    let a = AuthorityBoundaryTestWindow()
    let b = AuthorityBoundaryTestWindow()
    let window = TerminalDetachTestWindow()
    let untouched: Array<Byte> = [0x58]
    let body: Array<Byte> = [0x59]
    try {
        let stopped = spawnScoped {
            let op = file.async.read(untouched)
            a.setFirstOperation(op)
            let error = @AssertThrows[IOException](op.await())
            @Assert(error.kind == IOErrorKind.Closed && error.transferred == 0)
        }
        let independent = spawnScoped {
            let op = sibling.async.read(body)
            b.setFirstOperation(op)
            op.await()
        }
        let dependent = a.waitForFirstOperation()
        let other = b.waitForFirstOperation()
        clock.onRead = { =>
            @Assert(!dependent.isCompleted && !other.isCompleted && TaskScope.current().isSome())
            let denied = @AssertThrows[IllegalStateException](dependent.await())
            @Assert(denied.message, "A callback cannot wait for its own retirement")
            window.hold()
            @Assert(other.await(), 1)
        }
        let closing = spawn {
            spawnScoped {
                let error = @AssertThrows[IOException](file.direct.close(options: IOOptions(deadline: Some(clock.initial))))
                @Assert(error.kind == IOErrorKind.TimedOut && error.transferred == 0)
            }.await()
        }
        try {
            @Assert(window.waitForDetachWithin(Duration.second * 2))
            window.release()
            @AssertThrows[TimeoutException](closing.get(Duration.millisecond * 25))
            @Assert(!dependent.isCompleted && !other.isCompleted && untouched[0] == 0x58 && body[0] == 0x59)
            second.deliverByte()
            closing.get(Duration.second * 2)
            @Assert(independent.await(), 1)
            stopped.await()
            @Assert(untouched[0] == 0x58 && body[0] == 0x71 && file.direct.isClosed() && !sibling.direct.isClosed())
            @Assert(first.releaseCount == 1 && second.releaseCount == 0)
        } finally { window.release(); first.deliverByte(); second.deliverByte() }
    } finally { engine.shutdown() }
}

@When[test]
@Test
func terminalClockMayWaitForSameFileAlreadySealedOnAnotherExecution(): Unit {
    let clock = TerminalReadClock()
    let engine = ProviderEngine(EngineLimits(4096, 1, 1), clock)
    let provider = AuthorityBoundaryTestBinding()
    let file = engine.bindFile(provider, fileCapabilitiesForAdmissionDispatch())
    let handles = AuthorityBoundaryTestWindow()
    let entered = TerminalDetachTestWindow()
    let sealed = TerminalDetachTestWindow()
    try {
        let owner = spawnScoped {
            let op = file.async.write(ByteView("x"))
            handles.setFirstOperation(op)
            op.await()
        }
        let op = handles.waitForFirstOperation()
        clock.onRead = { =>
            entered.hold()
            @Assert(!op.isCompleted)
            sealed.hold()
            @Assert(op.await(), 1)
        }
        let close = spawn {
            spawnScoped {
                let error = @AssertThrows[IOException](file.direct.close(options: IOOptions(deadline: Some(clock.initial))))
                @Assert(error.kind == IOErrorKind.TimedOut && error.transferred == 0)
            }.await()
        }
        var published = false
        try {
            @Assert(entered.waitForDetachWithin(Duration.second * 2))
            provider.publishFirst() // the clock is running, but the original operation is still publicly pending
            published = true
            entered.release()
            @Assert(sealed.waitForDetachWithin(Duration.second * 2))
            sealed.release()
            @AssertThrows[TimeoutException](close.get(Duration.millisecond * 25))
            @Assert(!op.isCompleted)
        } finally {
            entered.release(); sealed.release()
            if (!published) { provider.publishFirst() }
            provider.retireFirst()
        }
        @Assert(owner.await(), 1)
        close.get(Duration.second * 2)
        @Assert(file.direct.isClosed() && provider.closeCount == 1 && provider.shutdownCount == 1)
    } finally { entered.release(); sealed.release(); engine.shutdown() }
}

@When[test]
@Test
func terminalClockRefusesUndecidedReadThatLaterSucceedsOnSameFile(): Unit {
    let clock = HostRetirementClock({ => () })
    let engine = ProviderEngine(EngineLimits(4096, 1, 1), clock)
    let provider = TerminalStopReadBinding()
    let file = engine.bindFile(provider, fileCapabilitiesForAdmissionDispatch())
    let handles = AuthorityBoundaryTestWindow()
    let denied = TerminalDetachTestWindow()
    let body: Array<Byte> = [0x58, 0x59]
    let due = clock.now() + Duration.hour
    try {
        let reader = spawn {
            spawnScoped {
                let op = file.async.read(body)
                handles.setFirstOperation(op)
                op.await()
            }.await()
        }
        let read = handles.waitForFirstOperation()
        clock.onRead = { =>
            @Assert(TaskScope.current().isSome() && !read.isCompleted)
            @AssertThrows[IllegalStateException](read.await())
            @Assert(!read.isCompleted && body[0] == 0x58 && body[1] == 0x59)
            denied.hold()
            // The independent provider has now published and retired the read.
            @Assert(read.isCompleted)
            @Assert(read.await(), 1)
        }
        let closing = spawn {
            spawnScoped { file.direct.close(options: IOOptions(deadline: Some(due))) }.await()
        }
        try {
            @Assert(denied.waitForDetachWithin(Duration.second * 2))
            @Assert(!read.isCompleted && provider.closeCount == 0 && provider.releaseCount == 0)
            // Only this signal lets the provider's already running task choose and publish the data result.
            provider.deliverByte()
            @Assert(reader.get(Duration.second * 2), 1)
            @Assert(read.isCompleted && body[0] == 0x71 && body[1] == 0x59)
            @Assert(!file.direct.isClosed() && provider.closeCount == 0 && provider.releaseCount == 0)
        } finally { provider.deliverByte(); denied.release() }
        closing.get(Duration.second * 2) // a normal close, not a stop or the observer's rejection
        spawnScoped { file.direct.close(); file.direct.abort() }.await()
        @Assert(read.await(), 1)
        @Assert(file.direct.isClosed() && provider.closeCount == 1 && provider.releaseCount == 1 && clock.quietCount == 1)
    } finally { provider.deliverByte(); denied.release(); engine.shutdown() }
}
