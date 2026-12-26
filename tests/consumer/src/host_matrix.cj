package oros_consumer

import oros.time.Clock
import oros.concurrent.*
import oros.io.*

private let hostCapabilities = CapabilitySet(CapabilitySet.FileOperations, 2, 0)

class HostTraceBinding <: ProviderBinding {
    private let invoked: (ProviderHost, AdmittedRequest) -> Unit
    private let detached: Latch
    private let attached = Latch()

    init(detached: Latch, invoked: (ProviderHost, AdmittedRequest) -> Unit) {
        this.invoked = invoked
        this.detached = detached
    }

    public func attach(host: ProviderHost): AttachedProvider {
        require(!attached.isOpen(), "duplicate attach of a single-use binding")
        attached.open()
        HostTraceAdapter(host, detached, invoked)
    }
}

class HostTraceAdapter <: AttachedProvider {
    private let host: ProviderHost
    private let detached: Latch
    private let invoked: (ProviderHost, AdmittedRequest) -> Unit

    init(host: ProviderHost, detached: Latch, invoked: (ProviderHost, AdmittedRequest) -> Unit) {
        this.host = host
        this.detached = detached
        this.invoked = invoked
    }

    public func invoke(request: AdmittedRequest): Unit {
        require(!detached.isOpen(), "provider invoked after shutdown")
        invoked(host, request)
    }

    public func shutdown(): Unit {
        require(!detached.isOpen(), "provider shutdown ran twice")
        detached.open()
    }
}

func expectProtocolFailure(body: () -> Unit): Unit {
    try { body() } catch (_: IllegalStateException) { return }
    throw IllegalStateException("invalid provider transition was accepted")
}

func hostStalePublication(clock: Clock): Unit {
    let engine = ProviderEngine(EngineLimits(2048, 2, 2), clock)
    let prior = Array<Option<Admission>>(1, repeat: None)
    let binding = HostTraceBinding(Latch(), { port, next =>
        match (next.request) {
            case Position =>
                if (let Some(old) <- prior[0]) {
                    require(old.sequence != next.admission.sequence, "reused an admission sequence")
                    expectProtocolFailure({ => port.publish(old, Completion(0, value: 99), true) })
                    expectProtocolFailure({ => port.publish(next.admission, Completion(0, value: 98), false) })
                    println("[host-matrix] rejected old=${old.sequence} current=${next.admission.sequence} retired=false")
                    port.publish(next.admission, Completion(0, value: 13), true)
                } else {
                    prior[0] = Some(next.admission)
                    port.publish(next.admission, Completion(0, value: 7), true)
                }
            case Close => port.publish(next.admission, Completion(0), true)
            case _ => throw IllegalStateException("unexpected host validity request")
        }
    })
    try {
        let view = engine.bindFile(binding, hostCapabilities)
        let first = spawnScoped {
            let op = view.async.position()
            require(op.await() == 7, "original completion changed")
            op
        }.await()
        require(spawnScoped { view.direct.position() }.await() == 13 && first.await() == 7,
            "bad record settled the live request or rewrote an old result")
    } finally { engine.shutdown() }
}

func hostSingleAttach(clock: Clock): Unit {
    let engine = ProviderEngine(EngineLimits(2048, 2, 2), clock)
    let binding = HostTraceBinding(Latch(), { port, request =>
        match (request.request) {
            case Position => port.publish(request.admission, Completion(0, value: 9), true)
            case Close => port.publish(request.admission, Completion(0), true)
            case _ => throw IllegalStateException("unexpected single-attach request")
        }
    })
    try {
        let first = engine.bindFile(binding, hostCapabilities)
        expectProtocolFailure({ => engine.bindFile(binding, hostCapabilities); () })
        require(spawnScoped { first.direct.position() }.await() == 9, "second attach replaced original host")
        println("[host-matrix] duplicate-attach rejected original=9")
    } finally { engine.shutdown() }
}

func hostStopBeforeInvoke(clock: Clock): Unit {
    let admitted = Latch()
    let stopObserved = Latch()
    let dispatch = Latch()
    let invoked = Latch()
    let finished = Latch()
    let detached = Latch()
    let closePublished = Latch()
    let leaveClose = Latch()
    /*
     * Parking in `invoke` pins the dispatched-but-not-published window.
     * The admitted-before-invoke window is fixed by the file-specific core
     * test hook, separately from this independent consumer fixture.
     */
    let engine = ProviderEngine(EngineLimits(2048, 1, 2), clock)
    let adapter = HostTraceBinding(detached, { port, request =>
        match (request.request) {
            case Position =>
                require(!invoked.isOpen(), "ordinary request invoked twice")
                let stopToken = request.context.stop.register({ => stopObserved.open() })
                admitted.open()
                try {
                    dispatch.wait()
                    invoked.open()
                    let stopped = port.decideBeforeDelegation(request.admission, Completion(0, value: 5))
                    require(stopped.status == IOErrorKind.Closed.statusCode, "shutdown intent missed already-admitted request")
                    port.publish(request.admission, stopped, true)
                } finally {
                    request.context.stop.unregister(stopToken)
                }
            case Close =>
                require(invoked.isOpen(), "control close overtook the admitted request")
                port.publish(request.admission, Completion(0), true)
                closePublished.open()
                leaveClose.wait()
            case _ => throw IllegalStateException("unexpected dispatch-order request")
        }
    })
    let a = engine.bindFile(adapter, hostCapabilities)
    let pending = spawnScoped { expectIO(IOErrorKind.Closed, 0, { => a.direct.position(); () }) }
    admitted.wait()
    let stopping = spawn { engine.shutdown(); finished.open() }
    try {
        stopObserved.wait()
        let closed = spawnScoped {
            try { a.direct.position(); false }
            catch (e: IOException) { e.kind == IOErrorKind.Closed }
        }.await()
        require(closed && !finished.isOpen() && !invoked.isOpen() && !detached.isOpen(),
            "shutdown overtook an admitted but undispatched request")
    } finally { dispatch.open() }
    try {
        closePublished.wait()
        pending.await()
        require(!finished.isOpen() && !detached.isOpen(), "shutdown detached a provider still in invoke")
    } finally { leaveClose.open() }
    stopping.get()
    require(finished.isOpen() && detached.isOpen(), "host did not retire the original binding")
    spawnScoped { expectIO(IOErrorKind.Closed, 0, { => a.direct.position(); () }) }.await()
    println("[host-matrix] windows=dispatched-only invoked-once=1 detach-after-invoke=1")
}

private func b_direct_close(a: FileViews): Unit { a.direct.close() }

/*
 * A binding that happily attaches again: it keeps no self-guard, so only the
 * engine can reject assembling two resources from one binding. This separates
 * "the fixture remembers" from "the host enforces" (§12 一个资源一个绑定).
 */
class ReusableBinding <: ProviderBinding {
    private var attachments: Int64 = 0

    public func attach(host: ProviderHost): AttachedProvider {
        attachments++
        ReusableAdapter(host)
    }

    prop count: Int64 { get() { attachments } }
}

class ReusableAdapter <: AttachedProvider {
    private let host: ProviderHost

    init(host: ProviderHost) { this.host = host }

    public func invoke(request: AdmittedRequest): Unit {
        match (request.request) {
            case Position => host.publish(request.admission, Completion(0, value: 6), true)
            case Close => host.publish(request.admission, Completion(0), true)
            case _ => throw IllegalStateException("unexpected reusable-binding request")
        }
    }

    public func shutdown(): Unit {}
}

/*
 * §3.3/§7: the host builds the CallContext and hands the provider its own
 * verdict through it. A provider must see a fresh, complete context for every
 * request: owner identity, stop token, slot, direction and suspendable.
 */
func hostCallContext(clock: Clock): Unit {
    let engine = ProviderEngine(EngineLimits(2048, 2, 2), clock)
    let seen = Latch()
    let binding = HostTraceBinding(Latch(), { port, request =>
        match (request.request) {
            case ReadSeq(_, _) =>
                /*
                 * §3.4: an ordinary request starts with no stop reason, drain
                 * allowed and no termination intent.
                 */
                let open = request.context.stop.state()
                require(open.kind.isNone(), "a fresh read must not carry a stop reason")
                require(!open.forbidsDrain, "an ordinary request must allow drain")
                require(open.termination.isNone(), "an ordinary request has no terminal intent")
                /* Context fields are host-authored; the provider only reads them. */
                require(request.context.suspendable, "a dispatched context must be suspendable")
                require(request.context.owner > 0, "context lost the owner identity")
                let readDir = match (request.context.direction) {
                    case Direction.Read => true
                    case _ => false
                }
                let slotDir = match (request.context.slot.direction) {
                    case Direction.Read => true
                    case _ => false
                }
                require(readDir, "context lost the direction")
                require(slotDir, "slot lost the direction")
                require(request.context.slot.owner > 0, "slot lost the resource identity")
                seen.open()
                /* A read success must report identical value and progress. */
                port.publish(request.admission, Completion(0, transferred: 2, value: 2), true)
            case Close =>
                /* §3.4: a close names its intent and a healthy one may drain. */
                let probeState = request.context.stop.state()
                require(probeState.forbidsDrain || probeState.kind.isNone(),
                    "a stopped close must not keep drain permission")
                let closing = request.context.stop.state()
                let isClose = match (closing.termination) {
                    case Some(TerminationMode.Close) => true
                    case _ => false
                }
                require(isClose, "close must report the Close intent")
                /* Close runs on a worker, but the verdict belongs to the caller. */
                require(request.context.suspendable, "an allowed close must stay suspendable")
                require(!closing.forbidsDrain, "a healthy close may drain")
                require(closing.kind.isNone(), "a healthy close has no stop reason")
                let control = match (request.context.direction) {
                    case Direction.Control => true
                    case _ => false
                }
                require(control, "close direction is control")
                port.publish(request.admission, Completion(0), true)
            case _ => throw IllegalStateException("unexpected context request")
        }
    })
    let views = engine.bindFile(binding, hostCapabilities)
    let destination = Array<Byte>(4, repeat: 0)
    require(spawnScoped { views.direct.read(destination) }.await() == 2, "context read result")
    require(seen.isOpen(), "no context was delivered")
    /* Close inside a scope, then let the engine retire without live requests. */
    spawnScoped { views.direct.close() }.await()
    engine.shutdown()
    println("[host-matrix] call-context owner=set stop=open slot=resource-slot suspendable=true close=Close-drainable")
}

/*
 * §7: without a registered scope the host refuses before admission, so a
 * non-suspendable caller can never reach a provider.
 */
func hostSuspendabilityRefused(clock: Clock): Unit {
    let engine = ProviderEngine(EngineLimits(2048, 2, 2), clock)
    let invoked = Latch()
    let binding = HostTraceBinding(Latch(), { port, request =>
        invoked.open()
        match (request.request) {
            case Close => port.publish(request.admission, Completion(0), true)
            case _ => port.publish(request.admission, Completion(0, value: 0), true)
        }
    })
    let views = engine.bindFile(binding, hostCapabilities)
    expectProtocolFailure({ => views.direct.position(); () })
    require(!invoked.isOpen(), "an unregistered context reached the provider")
    spawnScoped { views.direct.close() }.await()
    engine.shutdown()
    println("[host-matrix] non-suspendable refused-before-invoke invoked=0")
}

/*
 * §3.1/§12: the single-binding guard must also cover an `attach` that is still
 * running. This binding blocks inside `attach` so the second call races it.
 */
class SlowBinding <: ProviderBinding {
    private let entered: Latch
    private let release: Latch
    private var attachments: Int64 = 0

    init(entered: Latch, release: Latch) {
        this.entered = entered
        this.release = release
    }

    public func attach(host: ProviderHost): AttachedProvider {
        attachments++
        entered.open()
        release.wait()
        ReusableAdapter(host)
    }

    prop count: Int64 { get() { attachments } }
}

func hostAttachInFlight(clock: Clock): Unit {
    let engine = ProviderEngine(EngineLimits(2048, 2, 2), clock)
    let entered = Latch()
    let release = Latch()
    let binding = SlowBinding(entered, release)
    let first = spawn { engine.bindFile(binding, hostCapabilities) }
    entered.wait()
    /* The first attach has not committed yet; the second must still be refused. */
    var refused = false
    try {
        engine.bindFile(binding, hostCapabilities)
    } catch (e: IllegalStateException) {
        refused = true
    }
    release.open()
    let views = try { first.get() } catch (e: Exception) { throw e }
    require(refused, "an in-flight attach allowed a second assembly")
    require(binding.count == 1, "the binding attached twice")
    spawnScoped { views.direct.close() }.await()
    engine.shutdown()
    println("[host-matrix] attach-in-flight refused attachments=1")
}

/*
 * §3.4/§7: a provider waiting on stop learns about it while the close is still
 * in flight, and that same stop withdraws its drain permission.
 */
func hostCloseStopNotification(clock: Clock): Unit {
    let engine = ProviderEngine(EngineLimits(2048, 1, 2), clock)
    let entered = Latch()
    let sawStop = Latch()
    let release = Latch()
    let binding = HostTraceBinding(Latch(), { port, request =>
        match (request.request) {
            case Close =>
                let stops = request.context.stop
                let token = stops.register({ => sawStop.open() })
                entered.open()
                release.wait()
                /* §3.4: a delivered stop names its kind and forbids drain. */
                let stopped = stops.state()
                require(stopped.kind.isSome(), "the close did not observe its stop")
                require(stopped.forbidsDrain, "a stopped close kept drain permission")
                stops.unregister(token)
                /* The peer reports the stopped drain as a Cancelled close. */
                port.publish(request.admission, Completion(IOErrorKind.Cancelled.statusCode), true)
            case _ => throw IllegalStateException("unexpected close-stop request")
        }
    })
    let views = engine.bindFile(binding, hostCapabilities)
    /* The task returns whether its close reported Cancelled. */
    let closing = spawnScoped {
        try {
            views.async.close().await()
            false
        } catch (e: IOException) {
            e.kind == IOErrorKind.Cancelled && e.transferred == 0
        }
    }
    entered.wait()
    closing.requestCancel()
    release.open()
    require(closing.await(), "a stopped close must report Cancelled(0)")
    require(sawStop.isOpen(), "the provider's registration never saw the stop")
    engine.shutdown()
    println("[host-matrix] close-stop notified=1 kind=set drain=forbidden")
}

func hostDuplicateBinding(clock: Clock): Unit {
    let engine = ProviderEngine(EngineLimits(2048, 2, 2), clock)
    let binding = ReusableBinding()
    try {
        let first = engine.bindFile(binding, hostCapabilities)
        require(binding.count == 1, "first assembly did not attach")
        var rejected = false
        try {
            engine.bindFile(binding, hostCapabilities)
        } catch (e: IllegalStateException) {
            rejected = true
        }
        require(rejected, "engine assembled a second resource from one binding")
        require(binding.count == 1, "a rejected assembly still attached")
        /* The first host is untouched and still publishes. */
        require(spawnScoped { first.direct.position() }.await() == 6, "original host lost its resource")
        println("[host-matrix] binding-assembled-once attachments=1")
    } finally { engine.shutdown() }
}

/*
 * The fault path must stop managed admission without waiting for the request
 * its own dispatcher still has to deliver. This binding is only a trace port,
 * so an implementation change here cannot be hidden by the Linux leaf.
 */
func hostStopAdmission(clock: Clock): Unit {
    let detached = Latch()
    let invoked = Latch()
    let engine = ProviderEngine(EngineLimits(2048, 1, 2), clock)
    let binding = HostTraceBinding(detached, { port, request =>
        invoked.open()
        port.publish(request.admission, Completion(0, value: 4), true)
    })
    let a = engine.bindFile(binding, hostCapabilities)
    let pending = spawnScoped { a.async.position().await() }
    invoked.wait()
    engine.stopAdmission()
    let empty = Array<Byte>()
    spawnScoped {
        expectIO(IOErrorKind.Closed, 0, { => a.direct.read(empty); () })
        expectIO(IOErrorKind.Closed, 0, { => a.direct.position(); () })
    }.await()
    require(!detached.isOpen() && pending.await() == 4, "host-stop discarded an admitted request")
    spawnScoped { b_direct_close(a) }.await()
    try {
        engine.bindFile(HostTraceBinding(Latch(), { _, _ => () }), hostCapabilities)
        throw IllegalStateException("host accepted a binding after admission stopped")
    } catch (e: IOException) {
        require(e.kind == IOErrorKind.Closed, "host refused a new binding for the wrong reason")
    }
    engine.stopAdmission()
    engine.shutdown()
    require(detached.isOpen(), "shutdown did not retire the original binding")
    println("[host-matrix] host-stop-admission empty=Closed metadata=Closed binding=Closed admitted-preserved")
}

func runHostMatrix(scenario: String, clock: Clock): Bool {
    match (scenario) {
        case "hm-m13-stale" =>
            hostStalePublication(clock)
            true
        case "hm-m14-attach" =>
            hostSingleAttach(clock)
            true
        case "hm-m20-dispatch" =>
            hostStopBeforeInvoke(clock)
            true
        case "hm-m6-admission" =>
            hostStopAdmission(clock)
            true
        case "hm-m14-engine" =>
            hostDuplicateBinding(clock)
            true
        case "hm-close-stop" =>
            hostCloseStopNotification(clock)
            true
        case "hm-attach-inflight" =>
            hostAttachInFlight(clock)
            true
        case "hm-call-context" =>
            hostCallContext(clock)
            true
        case "hm-suspendability" =>
            hostSuspendabilityRefused(clock)
            true
        case _ => false
    }
}
