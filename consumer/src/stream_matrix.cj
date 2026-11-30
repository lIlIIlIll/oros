/*
 * Stream assembly obligations that the host can decide without any native
 * backend.
 *
 * `SR-BIND`, `SR-OWNER` and `SR-SURFACE` are about declarations: which masks
 * are legal, which are refused before `attach`, and what a one-way profile
 * exposes. A fixture that never touches a socket proves all three, because a
 * legal declaration is refused *before* the adapter is reached and an illegal
 * one must not reach it either.
 */
package oros_consumer

import oros.io.*
import std.sync.Monitor
import oros.concurrent.*
import oros.time.Clock

/* Counts what the host did to a binding, without owning any handle. */
class StreamProbeBinding <: ProviderBinding {
    private let gate = Monitor()
    private var attached: Int64 = 0
    private var shut: Int64 = 0
    private var closed: Int64 = 0
    private var closeDrainForbidden = false
    private var attachFailure: Option<Exception> = None
    private var stopActionValue: Option<() -> Unit> = None
    private var stopRegistrationContext: Option<StopContext> = None
    private var stopRegistrationToken: Option<RegistrationToken> = None
    private var closeFailure: Option<Exception> = None
    private var closeError: Option<Error> = None
    private var publishDone = false

    public func attach(host: ProviderHost): AttachedProvider {
        let failure = synchronized(gate) {
            attached++
            let saved = attachFailure
            attachFailure = None
            saved
        }
        if (let Some(error) <- failure) { throw error }
        StreamProbeAdapter(host, this)
    }

    func failNextAttach(error: Exception): Unit {
        synchronized(gate) {
            require(attachFailure.isNone(), "previous attach failure was not used")
            attachFailure = Some(error)
        }
    }
    func noteShutdown(): Unit { synchronized(gate) { shut++ } }

    func noteClose(stop: StopState): Unit {
        synchronized(gate) {
            closed++
            closeDrainForbidden = stop.forbidsDrain
        }
    }

    prop attachCount: Int64 { get() { synchronized(gate) { attached } } }

    prop shutdownCount: Int64 { get() { synchronized(gate) { shut } } }

    prop closeCount: Int64 { get() { synchronized(gate) { closed } } }

    prop closeForbidsDrain: Bool { get() { synchronized(gate) { closeDrainForbidden } } }
    func setStopAction(action: () -> Unit): Unit {
        synchronized(gate) { stopActionValue = Some(action) }
    }

    func stopAction(): Option<() -> Unit> { synchronized(gate) { stopActionValue } }

    func rememberStop(context: StopContext, token: RegistrationToken): Unit {
        synchronized(gate) {
            stopRegistrationContext = Some(context)
            stopRegistrationToken = Some(token)
        }
    }

    func unregisterStop(): Unit {
        let (context, token) = synchronized(gate) {
            let savedContext = stopRegistrationContext
            let savedToken = stopRegistrationToken
            stopRegistrationContext = None
            stopRegistrationToken = None
            (savedContext, savedToken)
        }
        if (let Some(stop) <- context) {
            if (let Some(registration) <- token) { stop.unregister(registration) }
        }
    }

    func noteCloseFailure(error: Exception): Unit { synchronized(gate) { closeFailure = Some(error) } }

    func noteCloseError(error: Error): Unit { synchronized(gate) { closeError = Some(error) } }

    prop terminalCloseFailure: Option<Exception> { get() { synchronized(gate) { closeFailure } } }

    prop terminalCloseError: Option<Error> { get() { synchronized(gate) { closeError } } }

    func publishFinished(): Unit {
        synchronized(gate) {
            publishDone = true
            gate.notifyAll()
        }
    }

    func waitForPublish(): Unit {
        synchronized(gate) { while (!publishDone) { gate.wait() } }
    }
}

/* Fails the selected pre-reservation call with one stable exception object. */
class FailAtCompletionStorage <: CompletionStorage {
    private let failAt: Int64
    private let gate = Monitor()
    let failure: Exception
    private var calls: Int64 = 0
    private var rejectFuture = false

    public init(failAt: Int64, failure: Exception) {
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

    prop prepareCount: Int64 { get() { synchronized(gate) { calls } } }
}


class StreamProbeAdapter <: AttachedProvider {
    private let host: ProviderHost
    private let owner: StreamProbeBinding

    init(host: ProviderHost, owner: StreamProbeBinding) {
        this.host = host
        this.owner = owner
    }

    public func invoke(admitted: AdmittedRequest): Unit {
        match (admitted.request) {
            case ReadSeq(_, _) =>
                if (let Some(onStop) <- owner.stopAction()) {
                    let stop = admitted.context.stop
                    let token = stop.register({ =>
                        spawn {
                            try {
                                host.publish(admitted.admission,
                                    Completion(IOErrorKind.Cancelled, transferred: 0), true)
                            } finally {
                                owner.unregisterStop()
                                owner.publishFinished()
                            }
                        }
                        onStop()
                    })
                    owner.rememberStop(stop, token)
                } else {
                    host.publish(admitted.admission, Completion(0, transferred: 0, value: 0), true)
                }
            case WriteSeq(src) => host.publish(admitted.admission, Completion(0, transferred: src.size, value: src.size), true)
            case ShutdownWrite => host.publish(admitted.admission, Completion(0, transferred: 0, value: 0), true)
            case Close =>
                owner.noteClose(admitted.context.stop.state())
                host.publish(admitted.admission, Completion(0, transferred: 0, value: 0), true)
            case _ => throw IllegalStateException("A stream received a non-stream operation")
        }
    }

    public func shutdown(): Unit { owner.noteShutdown() }
}

func streamCapabilities(operations: UInt64): CapabilitySet {
    CapabilitySet(operations, 8, 4096)
}

func expectIllegalArgument(body: () -> Unit, label: String): Unit {
    try { body() } catch (_: IllegalArgumentException) { return }
    throw IllegalStateException("expected IllegalArgumentException: ${label}")
}

/*
 * SR-BIND: exact profile match, and nothing illegal ever reaches `attach`.
 */
func streamBinding(clock: Clock): Unit {
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)

    /* Three legal profiles assemble once each. */
    let read = StreamProbeBinding()
    let readViews = engine.bindStream(read, streamCapabilities(CapabilitySet.StreamReadOperations))
    require(read.attachCount == 1, "SR-BIND: read profile did not attach once")

    let write = StreamProbeBinding()
    let writeViews = engine.bindStream(write, streamCapabilities(CapabilitySet.StreamWriteOperations))
    require(write.attachCount == 1, "SR-BIND: write profile did not attach once")

    let duplex = StreamProbeBinding()
    let duplexViews = engine.bindStream(duplex, streamCapabilities(CapabilitySet.StreamDuplexOperations))
    require(duplex.attachCount == 1, "SR-BIND: duplex profile did not attach once")

    /*
     * Illegal declarations: each must fail before `attach`, so the binding is
     * never touched and no control slot is consumed.
     */
    let rejects: Array<(String, CapabilitySet)> = [
        /* A file mask is not a stream mask. */
        ("file mask", streamCapabilities(CapabilitySet.FileOperations)),
        /* A stream with positioning is not one of the profiles. */
        ("extra seek bit", streamCapabilities(CapabilitySet.StreamReadOperations | 16)),
        /* A write end without half-close cannot release its direction. */
        ("write without half-close", streamCapabilities(4 | 256)),
        /* Close alone describes neither direction. */
        ("close only", streamCapabilities(256)),
        /* An unknown high bit is not ignored. */
        ("unknown bit", streamCapabilities(CapabilitySet.StreamReadOperations | (1 << 40))),
        /* Empty operations. */
        ("empty", streamCapabilities(0))
    ]
    /* Counted, not written by hand: the summary reports what actually ran. */
    var refused: Int64 = 0
    for ((label, capabilities) in rejects) {
        let probe = StreamProbeBinding()
        expectIllegalArgument({ => engine.bindStream(probe, capabilities); () }, label)
        require(probe.attachCount == 0, "SR-BIND: ${label} reached attach")
        require(probe.shutdownCount == 0, "SR-BIND: ${label} needed cleanup, so it was past attach")
        refused++
    }
    /* Capacity errors are argument errors too, not Busy. */
    let badCapacity = StreamProbeBinding()
    expectIllegalArgument({ => engine.bindStream(badCapacity, CapabilitySet(CapabilitySet.StreamReadOperations, 0, 0)); () },
        "zero payload capacity")
    require(badCapacity.attachCount == 0, "SR-BIND: zero capacity reached attach")
    refused++

    /* After all refusals, a legal binding still succeeds. */
    let late = StreamProbeBinding()
    engine.bindStream(late, streamCapabilities(CapabilitySet.StreamReadOperations))
    require(late.attachCount == 1, "SR-BIND: refusals corrupted the engine")

    /*
     * SR-OWNER: one binding assembles one resource. Repeating the same entry
     * point is refused, and so is crossing from the stream entry to the file
     * entry — the guard is shared, not per entry point.
     */
    let reused = try {
        engine.bindStream(read, streamCapabilities(CapabilitySet.StreamReadOperations))
        false
    } catch (_: IllegalStateException) { true }
    require(reused, "SR-OWNER: a reused binding was accepted")
    require(read.attachCount == 1, "SR-OWNER: a reused binding attached twice")

    let crossed = try {
        engine.bindFile(read, CapabilitySet(CapabilitySet.FileOperations, 8, 4096))
        false
    } catch (_: IllegalStateException) { true }
    require(crossed, "SR-OWNER: a binding was reused across entry points")
    require(read.attachCount == 1, "SR-OWNER: the cross-entry reuse attached twice")
    println("[stream] owner same-entry-refused=${reused} cross-entry-refused=${crossed} attach-count=${read.attachCount}")

    /*
     * SR-SURFACE: the profile decides which directions exist, and neither
     * facade exposes positioning, sizing, at-access or flush.
     */
    require(readViews.async.reader.isSome(), "SR-SURFACE: a read end has no reader")
    require(readViews.async.writer.isNone(), "SR-SURFACE: a read end exposes a writer")
    require(writeViews.async.reader.isNone(), "SR-SURFACE: a write end exposes a reader")
    require(writeViews.async.writer.isSome(), "SR-SURFACE: a write end has no writer")
    require(duplexViews.async.reader.isSome() && duplexViews.async.writer.isSome(),
        "SR-SURFACE: a duplex stream lost a direction")
    require(readViews.direct.reader.isSome() && readViews.direct.writer.isNone(),
        "SR-SURFACE: the direct facade disagrees with the async one")

    engine.shutdown()
    println("[stream] bind profiles=3 refused=${refused} attach-on-refusal=0")
}

/*
 * P002/P003, S003/T002: terminal storage must be prepared before attach takes
 * ownership. Failure at either reserved result leaves the socket with caller.
 */
func streamCloseReservePrepare(clock: Clock): Unit {
    var firstIdentity = false
    var secondIdentity = false
    var firstCalls: Int64 = 0
    var secondCalls: Int64 = 0
    var firstAttach: Int64 = 0
    var secondAttach: Int64 = 0
    var firstReleased = false
    var secondReleased = false
    var firstPeerOpen = false
    var secondPeerOpen = false

    for (failAt in [2, 3]) {
        let pair = StreamPair()
        let expected = IllegalStateException("terminal reserve preparation sentinel")
        let storage = FailAtCompletionStorage(failAt, expected)
        let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock, storage: storage)
        let binding = StreamProbeBinding()
        var bindFailed = false
        var failurePreserved = false
        var accepted = false
        var released = false
        var peerOpen = false
        try {
            try {
                engine.bindStream(binding, streamCapabilities(CapabilitySet.StreamDuplexOperations))
                accepted = true
            } catch (e: Exception) {
                bindFailed = true
                failurePreserved = refEq(e, expected)
            }
            require(bindFailed && failurePreserved && !accepted,
                "SR-CLOSE-RESERVE: reserve failure did not preserve its original identity")
            require(storage.prepareCount == failAt,
                "SR-CLOSE-RESERVE: terminal result was not prepared before attach")
            require(binding.attachCount == 0,
                "SR-CLOSE-RESERVE: failed terminal reserve transferred the binding")
            require(unsafe { ol_test_fd_is_open(pair.local) } == 1,
                "SR-CLOSE-RESERVE: caller lost its endpoint before commit")
            let closeStatus = unsafe { close(pair.local) }
            released = closeStatus == 0 && unsafe { ol_test_fd_is_open(pair.local) } == 0
            peerOpen = unsafe { ol_test_fd_is_open(pair.peer) } == 1
            require(released && peerOpen,
                "SR-CLOSE-RESERVE: caller did not release only its endpoint")
            engine.shutdown()
        } finally {
            if (unsafe { ol_test_fd_is_open(pair.local) } == 1) { unsafe { close(pair.local); () } }
            pair.closePeer()
        }
        if (failAt == 2) {
            firstIdentity = failurePreserved
            firstCalls = storage.prepareCount
            firstAttach = binding.attachCount
            firstReleased = released
            firstPeerOpen = peerOpen
        } else {
            secondIdentity = failurePreserved
            secondCalls = storage.prepareCount
            secondAttach = binding.attachCount
            secondReleased = released
            secondPeerOpen = peerOpen
        }
    }
    let tracking = FailAtCompletionStorage(100, IllegalStateException("unused completion storage sentinel"))
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock, storage: tracking)
    let binding = StreamProbeBinding()
    engine.bindStream(binding, streamCapabilities(CapabilitySet.StreamDuplexOperations))
    let preparedOnBind = tracking.prepareCount
    require(preparedOnBind == 3, "SR-CLOSE-RESERVE: engine and binding control results were not prepared")
    engine.shutdown()
    require(tracking.prepareCount == preparedOnBind,
        "SR-CLOSE-RESERVE: terminal dispatch prepared new completion storage")
    require(binding.closeCount == 1 && binding.shutdownCount == 1,
        "SR-CLOSE-RESERVE: reserved terminal result did not retire its adapter")
    println("[stream] close-reserve-prepare fail-at=2,3 same-identity=${firstIdentity},${secondIdentity} prepare-count=${firstCalls},${secondCalls} attach-count=${firstAttach},${secondAttach} caller-release=${firstReleased},${secondReleased} peer-open=${firstPeerOpen},${secondPeerOpen} prepared-on-bind=${preparedOnBind} terminal-prepare-delta=0 close-count=${binding.closeCount} adapter-shutdown=${binding.shutdownCount}")
}

/*
 * Host-level mixed File/Stream shutdown. No data path is claimed here; the
 * real LinuxCombined resources remain covered by stream-mixed-exit.
 */
func streamMixedShutdownUnderStorageRefusal(clock: Clock): Unit {
    let storage = FailAtCompletionStorage(100, IllegalStateException("shutdown storage refusal sentinel"))
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock, storage: storage)
    let fileBinding = StreamProbeBinding()
    let streamBinding = StreamProbeBinding()
    let file = engine.bindFile(fileBinding, CapabilitySet(CapabilitySet.FileOperations, 8, 4096))
    let stream = engine.bindStream(streamBinding, streamCapabilities(CapabilitySet.StreamDuplexOperations))
    let prepared = storage.prepareCount
    storage.rejectFuturePreparations()

    engine.shutdown()
    engine.shutdown()

    let after = storage.prepareCount
    let fileClosed = file.direct.isClosed()
    let streamClosed = stream.direct.isClosed()
    require(prepared == 5 && after == prepared && fileClosed && streamClosed &&
        fileBinding.closeCount == 1 && streamBinding.closeCount == 1 &&
        fileBinding.shutdownCount == 1 && streamBinding.shutdownCount == 1,
        "SR-CLOSE-RESERVE: mixed File/Stream shutdown allocated terminal completion storage or failed to retire once")
    println("[stream] terminal-mixed-shutdown file-closed=${fileClosed} stream-closed=${streamClosed} prepared=${prepared} prepare-delta=${after - prepared} file-close=${fileBinding.closeCount} stream-close=${streamBinding.closeCount} adapter-shutdown=${fileBinding.shutdownCount},${streamBinding.shutdownCount}")
}

private func streamRegistrationOutOfMemory(): OutOfMemoryError {
    try {
        let bytes = Array<Byte>(Int64.Max, repeat: 0).size
        throw IllegalStateException("Expected terminal-registration Error; allocated ${bytes} bytes")
    } catch (e: OutOfMemoryError) {
        e
    }
}

private func streamRegistrationExceptionCase(clock: ManualClock, expected: Exception): (Bool, Bool) {
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
    let binding = StreamProbeBinding()
    let views = engine.bindStream(binding, streamCapabilities(CapabilitySet.StreamDuplexOperations))
    clock.failNextSchedule(expected)
    let options = IOOptions(deadline: Some(clock.now() + Duration.second))
    let preserved = spawnScoped {
        try {
            views.async.close(options: options).await()
            false
        } catch (e: Exception) {
            refEq(e, expected)
        } catch (e: Error) {
            false
        }
    }.await()
    let forbidsDrain = binding.closeForbidsDrain
    engine.shutdown()
    require(preserved, "SR-CLOSE-RESERVE: registration Exception identity changed")
    require(forbidsDrain, "SR-CLOSE-RESERVE: Exception registration failure allowed provider drain")
    (preserved, forbidsDrain)
}

private func streamRegistrationErrorCase(clock: ManualClock, expected: Error): (Bool, Bool) {
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
    let binding = StreamProbeBinding()
    let views = engine.bindStream(binding, streamCapabilities(CapabilitySet.StreamDuplexOperations))
    clock.failNextScheduleError(expected)
    let options = IOOptions(deadline: Some(clock.now() + Duration.second))
    let preserved = spawnScoped {
        try {
            views.async.close(options: options).await()
            false
        } catch (e: Exception) {
            false
        } catch (e: Error) {
            refEq(e, expected)
        }
    }.await()
    let forbidsDrain = binding.closeForbidsDrain
    engine.shutdown()
    require(preserved, "SR-CLOSE-RESERVE: registration Error identity changed")
    require(forbidsDrain, "SR-CLOSE-RESERVE: Error registration failure allowed provider drain")
    (preserved, forbidsDrain)
}

func streamTerminalRegistrationFailure(clock: ManualClock): Unit {
    let expectedException = IllegalStateException("terminal registration Exception sentinel")
    let (exceptionIdentity, exceptionForbidsDrain) =
        streamRegistrationExceptionCase(clock, expectedException)
    let expectedError = streamRegistrationOutOfMemory()
    let (errorIdentity, errorForbidsDrain) = streamRegistrationErrorCase(clock, expectedError)
    println("[stream] terminal-registration-failure exception-identity=${exceptionIdentity} error-identity=${errorIdentity} forbid-drain=${exceptionForbidsDrain},${errorForbidsDrain}")
}
func streamTerminalWorkerRollback(clock: ManualClock): Unit {
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
    let binding = StreamProbeBinding()
    let expected = IllegalStateException("terminal worker attach rollback sentinel")
    binding.failNextAttach(expected)
    let failurePreserved = try {
        engine.bindStream(binding, streamCapabilities(CapabilitySet.StreamDuplexOperations))
        false
    } catch (e: Exception) {
        refEq(e, expected)
    }
    engine.shutdown()
    require(failurePreserved, "SR-CLOSE-RESERVE: attach rollback changed identity")
    require(binding.attachCount == 1 && binding.shutdownCount == 0,
        "SR-CLOSE-RESERVE: failed attach transferred or shut down an adapter")
    println("[stream] terminal-worker-rollback attach-identity=${failurePreserved} attached=${binding.attachCount} adapter-shutdown=${binding.shutdownCount}")
}

func streamTerminalScopeRegistrationFailure(clock: ManualClock): Unit {
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
    let binding = StreamProbeBinding()
    let views = engine.bindStream(binding, streamCapabilities(CapabilitySet.StreamDuplexOperations))
    let reader = views.async.reader.getOrThrow()
    let destination = Array<Byte>(1, repeat: 0)
    binding.setStopAction({ =>
        try {
            views.async.close().await()
        } catch (e: Exception) {
            binding.noteCloseFailure(e)
        } catch (e: Error) {
            binding.noteCloseError(e)
        }
    })
    let readOperation = spawnScoped {
        reader.read(destination, options: IOOptions())
    }.await()
    binding.waitForPublish()
    let scopeFailure = if (let Some(error) <- binding.terminalCloseFailure) {
        try {
            throw error
        } catch (_: IllegalStateException) {
            true
        } catch (_: Exception) {
            false
        }
    } else {
        false
    }
    let closed = views.direct.isClosed()
    require(closed, "SR-CLOSE-RESERVE: scope registration failure prevented terminal close")
    engine.shutdown()
    require(readOperation.isCompleted, "SR-CLOSE-RESERVE: scope-exit read did not retire")
    require(scopeFailure, "SR-CLOSE-RESERVE: draining scope registration did not fail")
    require(binding.terminalCloseError.isNone(), "SR-CLOSE-RESERVE: scope close raised an Error")
    require(binding.closeForbidsDrain, "SR-CLOSE-RESERVE: scope registration failure allowed drain")
    require(binding.closeCount == 1 && binding.shutdownCount == 1,
        "SR-CLOSE-RESERVE: scope registration failure stranded terminal cleanup")
    println("[stream] terminal-scope-registration-failure exception=true forbid-drain=true closed=true close-count=${binding.closeCount} adapter-shutdown=${binding.shutdownCount}")
}




func runStreamMatrix(scenario: String, clock: ManualClock): Bool {
    match (scenario) {
        case "stream-bind" =>
            streamBinding(clock)
            true
        case "stream-terminal-mixed-shutdown" =>
            streamMixedShutdownUnderStorageRefusal(clock)
            true
        case "stream-close-reserve-prepare" =>
            streamCloseReservePrepare(clock)
            true
        case "stream-terminal-registration-failure" =>
            streamTerminalRegistrationFailure(clock)
            true
        case "stream-terminal-scope-registration-failure" =>
            streamTerminalScopeRegistrationFailure(clock)
            true
        case "stream-terminal-worker-rollback" =>
            streamTerminalWorkerRollback(clock)
            true
        case _ => false
    }
}
