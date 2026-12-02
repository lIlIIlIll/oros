package oros.io

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.*
@When[test]
import oros.time.SystemClock
@When[test]
import std.sync.Monitor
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
private func terminalSequenceCapabilities(): CapabilitySet {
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
        engine.failNextStreamViewForTest(original)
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
private func terminalRegistrationErrorForTest(): OutOfMemoryError {
    try {
        let bytes = Array<Byte>(Int64.Max, repeat: 0).size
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
            views.async.close().await()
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
class AuthorityBoundaryTestBinding <: ProviderBinding {
    private let gate = Monitor()
    private var dataCalls: Int64 = 0
    private var closeCalls: Int64 = 0
    private var shutdowns: Int64 = 0
    private var heldHost: Option<ProviderHost> = None
    private var heldAdmission: Option<Admission> = None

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

    func publishFirst(): Unit {
        let (host, admission) = synchronized(gate) {
            (heldHost.getOrThrow(), heldAdmission.getOrThrow())
        }
        host.publish(admission, Completion(0, transferred: 1, value: 1), true)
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
                    host.delegate(admitted.admission, AuthorityBoundaryTestAuthority())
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
    public func install(initialStop: Int32): Unit {}
    public func offerStop(kind: Int32): Bool { true }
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
    private var closeStopKindValue: Option<Int32> = None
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
    prop closeStopKind: Option<Int32> { get() { synchronized(gate) { closeStopKindValue } } }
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

