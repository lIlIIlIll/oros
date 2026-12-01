package oros.io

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
