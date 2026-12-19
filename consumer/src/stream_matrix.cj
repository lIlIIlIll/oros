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
import oros.bytes.ByteView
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
                                    Completion(IOErrorKind.Cancelled.statusCode, transferred: 0), true)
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
    require(writeViews.direct.reader.isNone() && writeViews.direct.writer.isSome(),
        "SR-SURFACE: Direct write-only projection differs")
    require(duplexViews.direct.reader.isSome() && duplexViews.direct.writer.isSome(),
        "SR-SURFACE: Direct duplex projection differs")
    println("[stream] surface profiles=read,write,duplex facades=async,direct")

    engine.shutdown()
    println("[stream] bind profiles=3 refused=${refused} attach-on-refusal=0")
}


/*
 * SR-CONTEXT / SR-SLOT / SR-BUDGET: host admission with no backend at all.
 *
 * The provider below owns no handle. It counts what the host dispatched and,
 * when armed, parks exactly one admitted request instead of settling it. A
 * parked request keeps its slot and its share of the engine budget until this
 * fixture publishes for it, so "held" and "refused" are observable without a
 * sleep and without a fake provider status. Nothing here proves TCP or OS pipe
 * data behaviour: every assertion is decided by the host before `invoke`, or
 * by an adapter that never touches an endpoint.
 */
class StreamAdmissionBinding <: ProviderBinding {
    private let gate = Monitor()
    private let retired = Latch()
    private var attached: Int64 = 0
    private var shut: Int64 = 0
    private var invoked: Int64 = 0
    private var reads: Int64 = 0
    private var writes: Int64 = 0
    private var halfCloses: Int64 = 0
    private var closes: Int64 = 0
    private var holdArmed = false
    private var parked: Option<AdmittedRequest> = None
    private var arrival = Latch()
    private var channel: Option<ProviderHost> = None

    public func attach(host: ProviderHost): AttachedProvider {
        synchronized(gate) {
            attached++
            channel = Some(host)
        }
        StreamAdmissionAdapter(host, this)
    }

    /*
     * Arm exactly one hold: the next dispatched read, write or half-close is
     * parked rather than settled. `Close` is deliberately not parkable, so
     * termination stays deliverable while a failed assertion unwinds.
     */
    func armHold(): Unit {
        let fresh = Latch()
        let available = synchronized(gate) {
            if (holdArmed || parked.isSome()) {
                false
            } else {
                holdArmed = true
                arrival = fresh
                true
            }
        }
        require(available, "SR-ADMIT: a stream request is already parked")
    }

    func waitParked(): Unit {
        let waiting = synchronized(gate) { arrival }
        waiting.wait()
    }

    func parkIfArmed(admitted: AdmittedRequest): Bool {
        let (parkedNow, latch) = synchronized(gate) {
            if (holdArmed && parked.isNone()) {
                holdArmed = false
                parked = Some(admitted)
                (true, Some(arrival))
            } else {
                (false, Option<Latch>.None)
            }
        }
        /* The latch belongs to the waiting side, so it is opened outside the lock. */
        if (let Some(waiting) <- latch) { waiting.open() }
        parkedNow
    }

    /*
     * Settle the parked request and free its slot, using the byte count the
     * request itself carried so a write still reports real progress. It also
     * disarms an unused hold: cleanup after a failed assertion cannot leave the
     * host waiting for a record this fixture will never send.
     */
    func releaseParked(): Bool {
        let outstanding = synchronized(gate) {
            holdArmed = false
            let current = parked
            parked = None
            current
        }
        if (let Some(admitted) <- outstanding) {
            let completion = match (admitted.request) {
                case WriteSeq(source) => Completion(0, transferred: source.size, value: source.size)
                case _ => Completion(0)
            }
            channel.getOrThrow().publish(admitted.admission, completion, true)
            return true
        }
        false
    }

    func noteInvoke(): Unit { synchronized(gate) { invoked++ } }
    func noteRead(): Unit { synchronized(gate) { reads++ } }
    func noteWrite(): Unit { synchronized(gate) { writes++ } }
    func noteHalfClose(): Unit { synchronized(gate) { halfCloses++ } }
    func noteClose(): Unit { synchronized(gate) { closes++ } }

    /* Retirement is the worker's last act, so waiting on it is exact. */
    func noteShutdown(): Unit {
        synchronized(gate) { shut++ }
        retired.open()
    }

    func waitRetired(): Unit { retired.wait() }

    prop attachCount: Int64 { get() { synchronized(gate) { attached } } }
    prop shutdownCount: Int64 { get() { synchronized(gate) { shut } } }
    prop invokeCount: Int64 { get() { synchronized(gate) { invoked } } }
    prop readInvocations: Int64 { get() { synchronized(gate) { reads } } }
    prop writeInvocations: Int64 { get() { synchronized(gate) { writes } } }
    prop halfCloseInvocations: Int64 { get() { synchronized(gate) { halfCloses } } }
    prop closeInvocations: Int64 { get() { synchronized(gate) { closes } } }
}

class StreamAdmissionAdapter <: AttachedProvider {
    private let host: ProviderHost
    private let owner: StreamAdmissionBinding

    init(host: ProviderHost, owner: StreamAdmissionBinding) {
        this.host = host
        this.owner = owner
    }

    public func invoke(admitted: AdmittedRequest): Unit {
        owner.noteInvoke()
        match (admitted.request) {
            case Close =>
                owner.noteClose()
                host.publish(admitted.admission, Completion(0), true)
            case ShutdownWrite =>
                owner.noteHalfClose()
                if (!owner.parkIfArmed(admitted)) {
                    host.publish(admitted.admission, Completion(0), true)
                }
            case ReadSeq(_, _) =>
                owner.noteRead()
                if (!owner.parkIfArmed(admitted)) {
                    host.publish(admitted.admission, Completion(0), true)
                }
            case WriteSeq(source) =>
                owner.noteWrite()
                if (!owner.parkIfArmed(admitted)) {
                    host.publish(admitted.admission, Completion(0, transferred: source.size, value: source.size), true)
                }
            case _ => throw IllegalStateException("A stream received a non-stream operation")
        }
    }

    public func shutdown(): Unit { owner.noteShutdown() }
}

/*
 * SR-CONTEXT: the calling context, empty requests, and a stopped admission.
 *
 * All four outcomes are decided in the host entry point, so one duplex binding
 * that is never invoked is enough. The empty cases matter twice over: a healthy
 * empty request must return 0 even when the caller's own token is already
 * cancelled, and the same request on a stopped engine must be `Closed(0)`.
 */
func streamAdmissionContext(clock: Clock): Unit {
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
    let binding = StreamAdmissionBinding()
    let views = engine.bindStream(binding, streamCapabilities(CapabilitySet.StreamDuplexOperations))
    let reader = views.async.reader.getOrThrow()
    let writer = views.async.writer.getOrThrow()
    let directReader = views.direct.reader.getOrThrow()
    let directWriter = views.direct.writer.getOrThrow()
    try {
        /*
         * A plain task is the caller, so no Oros scope is installed. Ordinary
         * and empty calls on both entry points must fail synchronously.
         */
        let noScope = spawn {
            var rejected: Int64 = 0
            let byte = Array<Byte>(1, repeat: 0x58)
            let nothing = Array<Byte>()
            try {
                directReader.read(byte, options: IOOptions())
                ()
            } catch (_: IllegalStateException) {
                rejected++
                ()
            }
            try {
                directWriter.write(ByteView(byte), options: IOOptions())
                ()
            } catch (_: IllegalStateException) {
                rejected++
                ()
            }
            try {
                reader.read(nothing, options: IOOptions())
                ()
            } catch (_: IllegalStateException) {
                rejected++
                ()
            }
            try {
                writer.write(ByteView(nothing), options: IOOptions())
                ()
            } catch (_: IllegalStateException) {
                rejected++
                ()
            }
            rejected
        }.get()
        require(noScope == 4, "SR-CONTEXT: an unscoped stream call was not refused synchronously")
        require(binding.invokeCount == 0, "SR-CONTEXT: an unscoped stream call reached the provider")

        /*
         * Healthy empty requests: success with no provider access, including
         * an already-cancelled token, because the empty case is decided before
         * any stop is consulted.
         */
        let stop = CancellationSource()
        stop.cancel()
        let emptyDirectRead = spawnScoped { directReader.read(Array<Byte>(), options: IOOptions()) }.await()
        let emptyDirectWrite = spawnScoped { directWriter.write(ByteView.empty, options: IOOptions()) }.await()
        let emptyAsyncRead = spawnScoped {
            reader.read(Array<Byte>(), options: IOOptions(token: stop.token)).await()
        }.await()
        let emptyAsyncWrite = spawnScoped {
            writer.write(ByteView.empty, options: IOOptions(token: stop.token)).await()
        }.await()
        require(emptyDirectRead == 0 && emptyDirectWrite == 0 && emptyAsyncRead == 0 && emptyAsyncWrite == 0,
            "SR-CONTEXT: a healthy empty request did not return 0")
        require(binding.invokeCount == 0, "SR-CONTEXT: a healthy empty request reached the provider")
        println("[stream] admission context no-scope=${noScope} invoke=${binding.invokeCount} empty-open=${emptyDirectRead},${emptyDirectWrite} cancel-token=${emptyAsyncRead},${emptyAsyncWrite}")

        /*
         * Admission stopped: lifecycle precedes even the empty exception, and a
         * legal profile is refused before `attach`, so no handle transfers and
         * no control slot is reserved.
         */
        engine.stopAdmission()
        spawnScoped {
            expectIO(IOErrorKind.Closed, 0, { => directReader.read(Array<Byte>(), options: IOOptions()); () })
            expectIO(IOErrorKind.Closed, 0, { => directWriter.write(ByteView.empty, options: IOOptions()); () })
        }.await()
        let late = StreamAdmissionBinding()
        var bindKind: ?IOErrorKind = None
        try {
            engine.bindStream(late, streamCapabilities(CapabilitySet.StreamReadOperations))
        } catch (e: IOException) {
            bindKind = e.kind
        }
        require(bindKind == Some(IOErrorKind.Closed),
            "SR-CONTEXT: a stopped engine refused a new binding for the wrong reason")
        require(late.attachCount == 0 && late.shutdownCount == 0,
            "SR-CONTEXT: a refused binding was attached or cleaned up as if admitted")
        require(binding.invokeCount == 0, "SR-CONTEXT: a stopped engine dispatched an empty request")
        println("[stream] admission context closed empty=Closed(0) bind=Closed(0) attach=${late.attachCount} invoke=${binding.invokeCount}")
    } finally {
        try {
            spawnScoped { views.direct.close() }.await()
        } catch (_: Exception) {
        } catch (_: Error) {
        }
        engine.shutdown()
    }
}

/*
 * SR-SLOT: one slot per direction, shared by every operation of that direction.
 *
 * While a read is parked in the provider the write direction still accepts,
 * because it owns a different slot; a second read is `Busy(0)` with no extra
 * `invoke`. The write slot then repeats the argument for a write, a half-close
 * and another write.
 */
func streamAdmissionSlots(clock: Clock): Unit {
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
    let binding = StreamAdmissionBinding()
    let views = engine.bindStream(binding, streamCapabilities(CapabilitySet.StreamDuplexOperations))
    let reader = views.async.reader.getOrThrow()
    let writer = views.async.writer.getOrThrow()
    let directReader = views.direct.reader.getOrThrow()
    let directWriter = views.direct.writer.getOrThrow()
    try {
        let destination = Array<Byte>(1, repeat: 0x58)
        let readExposed = Latch()
        let pendingRead = Array<Option<Operation<Int64>>>(1, repeat: None)
        binding.armHold()
        let holding = spawnScoped {
            let operation = reader.read(destination, options: IOOptions())
            pendingRead[0] = Some(operation)
            readExposed.open()
            operation.await()
        }
        binding.waitParked()
        readExposed.wait()
        require(!pendingRead[0].getOrThrow().isCompleted && destination[0] == 0x58,
            "SR-SLOT: the parked read completed or touched its destination")

        /* Different direction: admitted, dispatched once, real byte count. */
        let peerByte: Array<Byte> = [0x62]
        let beforePeerWrite = binding.invokeCount
        let written = spawnScoped { directWriter.write(ByteView(peerByte), options: IOOptions()) }.await()
        require(written == 1, "SR-SLOT: the write direction was refused while the read slot was held")
        require(binding.invokeCount == beforePeerWrite + 1, "SR-SLOT: the peer write was not dispatched exactly once")

        /* Same direction: refused in the host, so `invoke` does not move. */
        let beforeReadRefusal = binding.invokeCount
        spawnScoped {
            expectIO(IOErrorKind.Busy, 0, { => directReader.read(Array<Byte>(1, repeat: 0), options: IOOptions()); () })
            expectIO(IOErrorKind.Busy, 0, { => reader.read(Array<Byte>(1, repeat: 0), options: IOOptions()).await(); () })
        }.await()
        require(binding.invokeCount == beforeReadRefusal, "SR-SLOT: a competing read reached the provider")
        require(binding.readInvocations == 1, "SR-SLOT: the read direction was admitted more than once")
        let readRefusalDelta = binding.invokeCount - beforeReadRefusal
        require(binding.releaseParked(), "SR-SLOT: the parked read was not released")
        require(holding.await() == 0, "SR-SLOT: the released read lost its completion")
        println("[stream] admission slot read held=true peer-write=${written} same-read=async,Direct:Busy(0) invoke-delta=${readRefusalDelta} read-invokes=${binding.readInvocations} peer-write-invokes=${binding.writeInvocations}")

        /* The write slot: a half-close and another write both contend for it. */
        let writeSource: Array<Byte> = [0x63, 0x64]
        let writeExposed = Latch()
        let pendingWrite = Array<Option<Operation<Int64>>>(1, repeat: None)
        binding.armHold()
        let writing = spawnScoped {
            let operation = writer.write(ByteView(writeSource), options: IOOptions())
            pendingWrite[0] = Some(operation)
            writeExposed.open()
            operation.await()
        }
        binding.waitParked()
        writeExposed.wait()
        require(!pendingWrite[0].getOrThrow().isCompleted, "SR-SLOT: the parked write completed before release")
        let beforeWriteRefusal = binding.invokeCount
        spawnScoped {
            expectIO(IOErrorKind.Busy, 0, { => writer.shutdownWrite(options: IOOptions()).await(); () })
            expectIO(IOErrorKind.Busy, 0, { => directWriter.shutdownWrite(options: IOOptions()); () })
            expectIO(IOErrorKind.Busy, 0, { => directWriter.write(ByteView(writeSource), options: IOOptions()); () })
        }.await()
        require(binding.invokeCount == beforeWriteRefusal,
            "SR-SLOT: a competing write-direction request reached the provider")
        require(binding.halfCloseInvocations == 0, "SR-SLOT: a Busy half-close still reached the provider")
        require(binding.writeInvocations == 2, "SR-SLOT: the write direction was admitted more than once")
        let writeRefusalDelta = binding.invokeCount - beforeWriteRefusal
        require(binding.releaseParked(), "SR-SLOT: the parked write was not released")
        require(writing.await() == 2, "SR-SLOT: the released write lost its completion")
        println("[stream] admission slot write held=true half-close=async,Direct:Busy(0) same-write=Direct:Busy(0) invoke-delta=${writeRefusalDelta} write-invokes=${binding.writeInvocations} half-close-invokes=${binding.halfCloseInvocations}")
    } finally {
        binding.releaseParked()
        try {
            spawnScoped { views.direct.close() }.await()
        } catch (_: Exception) {
        } catch (_: Error) {
        }
        engine.shutdown()
    }
}

/*
 * SR-BUDGET, shared bytes: two ordinary credits, but the engine's byte budget
 * admits only one duplex read (each read reserves half the binding's bytes).
 * The second binding must be refused for that reason alone,
 * with no `invoke`, and admitted once the reservation returns.
 */
func streamAdmissionByteBudget(clock: Clock): Unit {
    let limits = EngineLimits(3072, 2, 2)
    let engine = ProviderEngine(limits, clock)
    let first = StreamAdmissionBinding()
    let second = StreamAdmissionBinding()
    let capabilities = streamCapabilities(CapabilitySet.StreamDuplexOperations)
    let firstViews = engine.bindStream(first, capabilities)
    let secondViews = engine.bindStream(second, capabilities)
    let reader = firstViews.async.reader.getOrThrow()
    let secondReader = secondViews.direct.reader.getOrThrow()
    try {
        let exposed = Latch()
        let pending = Array<Option<Operation<Int64>>>(1, repeat: None)
        first.armHold()
        let holding = spawnScoped {
            let operation = reader.read(Array<Byte>(1, repeat: 0), options: IOOptions())
            pending[0] = Some(operation)
            exposed.open()
            operation.await()
        }
        first.waitParked()
        exposed.wait()
        require(!pending[0].getOrThrow().isCompleted, "SR-BUDGET: the parked read completed before release")
        let (heldCredits, heldBytes) = hostLedgerForQualification()
        require(heldCredits == 1 && heldBytes == capabilities.maxNativeBytes / 2,
            "SR-BUDGET: the held read did not reserve one credit and one duplex read's bytes")
        let creditHeadroom = limits.ordinaryCompletions - heldCredits
        require(creditHeadroom == 1, "SR-BUDGET: the byte round did not leave a completion credit free")
        spawnScoped {
            expectIO(IOErrorKind.Busy, 0, { => secondReader.read(Array<Byte>(1, repeat: 0), options: IOOptions()); () })
        }.await()
        require(second.invokeCount == 0, "SR-BUDGET: the byte-refused read reached the provider")
        println("[stream] admission budget bytes limit=${limits.ordinaryNativeBytes} reserved=${heldBytes} credit-headroom=${creditHeadroom} refusal=Busy(0) invoke=${second.invokeCount}")

        require(first.releaseParked(), "SR-BUDGET: the held read was not released")
        require(holding.await() == 0, "SR-BUDGET: the released read lost its completion")
        let (freeCredits, freeBytes) = hostLedgerForQualification()
        require(freeCredits == 0 && freeBytes == 0, "SR-BUDGET: the release did not return the whole reservation")
        let retried = spawnScoped { secondReader.read(Array<Byte>(1, repeat: 0), options: IOOptions()) }.await()
        require(retried == 0 && second.invokeCount == 1,
            "SR-BUDGET: the byte-refused read was not admissible after the release")
        println("[stream] admission budget bytes released-ledger=${freeCredits},${freeBytes} retried=${retried} second-invoke=${second.invokeCount}")
    } finally {
        first.releaseParked()
        try {
            spawnScoped { firstViews.direct.close() }.await()
        } catch (_: Exception) {
        } catch (_: Error) {
        }
        try {
            spawnScoped { secondViews.direct.close() }.await()
        } catch (_: Exception) {
        } catch (_: Error) {
        }
        engine.shutdown()
    }
}

/*
 * SR-BUDGET, shared completion credit: one ordinary credit. The holder keeps it
 * while an independent binding's terminal close settles, which the reserved
 * control path must allow, and neither the held record nor the ordinary ledger
 * may change as a result.
 */
func streamAdmissionCreditBudget(clock: Clock): Unit {
    let limits = EngineLimits(16384, 1, 2)
    let engine = ProviderEngine(limits, clock)
    let holder = StreamAdmissionBinding()
    let control = StreamAdmissionBinding()
    let capabilities = streamCapabilities(CapabilitySet.StreamDuplexOperations)
    let holderViews = engine.bindStream(holder, capabilities)
    let controlViews = engine.bindStream(control, capabilities)
    let reader = holderViews.async.reader.getOrThrow()
    let controlReader = controlViews.direct.reader.getOrThrow()
    try {
        let exposed = Latch()
        let pending = Array<Option<Operation<Int64>>>(1, repeat: None)
        holder.armHold()
        let holding = spawnScoped {
            let operation = reader.read(Array<Byte>(1, repeat: 0), options: IOOptions())
            pending[0] = Some(operation)
            exposed.open()
            operation.await()
        }
        holder.waitParked()
        exposed.wait()
        require(!pending[0].getOrThrow().isCompleted, "SR-BUDGET: the parked read completed before release")
        let (usedCredits, usedBytes) = hostLedgerForQualification()
        require(usedCredits == 1 && usedBytes == capabilities.maxNativeBytes / 2,
            "SR-BUDGET: the holder did not take the only ordinary credit")
        let byteHeadroom = limits.ordinaryNativeBytes - usedBytes
        require(byteHeadroom > capabilities.maxNativeBytes / 2, "SR-BUDGET: the credit round did not leave byte headroom")
        spawnScoped {
            expectIO(IOErrorKind.Busy, 0, { => controlReader.read(Array<Byte>(1, repeat: 0), options: IOOptions()); () })
        }.await()
        require(control.invokeCount == 0, "SR-BUDGET: the credit-refused read reached the provider")
        println("[stream] admission budget credit limit=${limits.ordinaryCompletions} used=${usedCredits} byte-headroom=${byteHeadroom} refusal=Busy(0) control-invoke=${control.invokeCount}")

        /* The independent terminal close uses its own reservation. */
        spawnScoped { controlViews.direct.close() }.await()
        require(controlViews.direct.isClosed(), "SR-BUDGET: ordinary exhaustion blocked an independent terminal close")
        control.waitRetired()
        let heldPending = !pending[0].getOrThrow().isCompleted
        require(heldPending, "SR-BUDGET: the terminal close overwrote the original record")
        let (afterCloseCredits, afterCloseBytes) = hostLedgerForQualification()
        require(afterCloseCredits == 1 && afterCloseBytes == usedBytes,
            "SR-BUDGET: the terminal close changed the ordinary ledger")
        require(holder.releaseParked(), "SR-BUDGET: the held read was not released")
        require(holding.await() == 0, "SR-BUDGET: the released read lost its completion")
        let (freeCredits, freeBytes) = hostLedgerForQualification()
        require(freeCredits == 0 && freeBytes == 0, "SR-BUDGET: the release did not return the whole reservation")
        println("[stream] admission budget credit control-close=settled control-retired=${control.shutdownCount} control-close-invokes=${control.closeInvocations} held-pending=${heldPending} ledger-after-close=${afterCloseCredits},${afterCloseBytes} released-ledger=${freeCredits},${freeBytes}")
    } finally {
        holder.releaseParked()
        try {
            spawnScoped { holderViews.direct.close() }.await()
        } catch (_: Exception) {
        } catch (_: Error) {
        }
        try {
            spawnScoped { controlViews.direct.close() }.await()
        } catch (_: Exception) {
        } catch (_: Error) {
        }
        engine.shutdown()
    }
}

/* `stream-admission`: the host-level admission obligations, no native data. */
func streamAdmission(clock: ManualClock): Unit {
    streamAdmissionContext(clock)
    streamAdmissionSlots(clock)
    streamAdmissionByteBudget(clock)
    streamAdmissionCreditBudget(clock)
}



func streamRegistrationOutOfMemory(): OutOfMemoryError {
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
        case "stream-wire-parity" =>
            streamWireParity(clock)
            true
        case "stream-admission" =>
            streamAdmission(clock)
            true
        case "stream-bind" =>
            streamBinding(clock)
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
