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

    func noteShutdown(): Unit { synchronized(gate) { shutdowns++ } }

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
                host.publish(admitted.admission, Completion(0, transferred: 0, value: 0), true)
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
