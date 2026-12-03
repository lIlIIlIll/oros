/*
 * Linux managed network facade (`oros_linux.net`).
 *
 * This package is separate from the root `oros_linux` package on purpose: an
 * application that selects process or file I/O never links the network lane,
 * and this lane imports only the public `oros_linux.LinuxStreamEngine`.
 *
 * One owner per handle, one reactor thread per engine, and no descriptor or
 * poll set above this package. The `ol_network` ABI performs the system calls;
 * this layer owns admission, deadline and cancellation decisions, the live
 * request and endpoint registries, the completion hint lane, fault fencing and
 * the ordered shutdown.
 *
 * Acquisition rules (docs/oros/wirestack-interfaces.md §2, §WS-03):
 *   - A grant owns its stop sources. The scope registration, caller token and
 *     absolute deadline are installed before submission and released only after
 *     the original native record has been acknowledged and the managed outcome
 *     (adoption, publication or close) has finished.
 *   - A stop and a submission are serialized on one monitor, so a stop that
 *     wins first performs no system call, and a stop that wins after submission
 *     is published as its own class with the amount really transferred.
 *   - The native handle is detached from every callback before it is freed.
 *   - Exactly one side closes a transferred descriptor.
 *   - Endpoints are addressed by a monotonic managed identity, never by a raw
 *     pointer, so a closed handle can never be reached again through a reused
 *     address.
 *   - The caller's stream engine is the only place the clock is chosen. A
 *     deadline that starts on that clock is the same absolute instant in the
 *     acquisition lane, on its endpoints and on every adopted connection.
 */
package oros_linux.net

import oros.bytes.ByteView
import oros.concurrent.{CancellationRegistration, CancellationToken, RetirementRegistration,
    ScopeTask, TaskScope, spawnScoped}
import oros.io.*
import oros.net.{Datagram, DatagramSocket, TcpConnection, TcpDialer, TcpListener}
import oros.time.{Clock, MonotonicInstant, WakeToken}
import oros_linux.LinuxStreamEngine
import std.collection.{ArrayList, HashMap}
import std.net.IPSocketAddress
import std.sync.Monitor

/*
 * One decided acquisition, before the caller's layer interprets it.
 *
 * `fd` is filled in after the irreversible native take, so this whole object
 * (and every failure object beside it) is allocated before a descriptor leaves
 * the record and nothing allocation-bearing happens afterwards.
 */
class NetworkOutcome {
    let count: Int64
    let value: Int64
    var fd: Int32
    let local: ?IPSocketAddress
    let peer: ?IPSocketAddress

    init(count: Int64, value: Int64, fd: Int32, local: ?IPSocketAddress, peer: ?IPSocketAddress) {
        this.count = count
        this.value = value
        this.fd = fd
        this.local = local
        this.peer = peer
    }
}

/* One adopted connection that has not been handed to its caller yet. */
class PreparedConnection {
    let local: IPSocketAddress
    let remote: IPSocketAddress
    let views: StreamViews

    init(local: IPSocketAddress, remote: IPSocketAddress, views: StreamViews) {
        this.local = local
        this.remote = remote
        this.views = views
    }
}

/*
 * A one-shot acquisition result.
 *
 * Stop and submission share this monitor: `submit` refuses when a stop has
 * already latched, and `latchStop` performs the native stop under the same
 * monitor it just used to observe. A stop that wins before submission therefore
 * cannot race a system call, and one that wins after it is published as a stop
 * class with the real amount.
 */
class NetworkObservation {
    private let gate = Monitor()
    private var handle: ?CPointer<Unit> = None
    private var outcome: ?NetworkOutcome = None
    private var failure: ?IOException = None
    private var fatal: ?Error = None
    private var stopCode: Int32 = 0
    // A native decision is authoritative, but a successful connection still
    // has a managed hand-off. Its first stop stays live until delivery commits.
    private let deliveryArbitrated: Bool
    private var published = false

    init(deliveryArbitrated: Bool) {
        this.deliveryArbitrated = deliveryArbitrated
    }

    func attach(request: CPointer<Unit>): Unit {
        synchronized(gate) { handle = Some(request) }
    }

    /* Withdraws the handle so no later callback can reach a freed pointer. */
    func detach(): Unit {
        synchronized(gate) { handle = None }
    }

    /*
     * Runs `submit` unless a stop already won. The native submission happens
     * under the same monitor `latchStop` uses, which is what makes the early
     * stop and the syscall mutually exclusive.
     *
     * `expired` is evaluated inside that same monitor and latches the class
     * directly: the caller must not call `latchStop` from inside `action`,
     * which would re-enter this monitor.
     */
    func submit(action: () -> Unit, expired!: () -> Bool = { => false }): Bool {
        synchronized(gate) {
            if (stopCode != 0) { return false }
            if (expired()) {
                stopCode = IOErrorKind.TimedOut.statusCode
                gate.notifyAll()
                return false
            }
            action()
            true
        }
    }

    func succeed(result: NetworkOutcome): Unit {
        synchronized(gate) {
            if (!decidedLocked()) { outcome = Some(result) }
            gate.notifyAll()
        }
    }

    func fail(error: IOException): Unit {
        synchronized(gate) {
            if (!decidedLocked()) { failure = Some(error) }
            gate.notifyAll()
        }
    }

    func failFatal(error: Error): Unit {
        synchronized(gate) {
            if (!decidedLocked()) { fatal = Some(error) }
            gate.notifyAll()
        }
    }

    // A stop can lose at the reactor but still win the hand-off of a successful
    // connection. Keep the first stop even when the handle is already detached.
    // Failures and datagrams continue to resolve from their sealed record.
    func latchStop(code: Int32): Unit {
        synchronized(gate) {
            if (stopCode != 0 || published) { return }
            if (decidedLocked() && (!deliveryArbitrated || outcome.isNone())) { return }
            stopCode = code
            gate.notifyAll()
            if (let Some(request) <- handle) {
                /* A bounded native state call: it never runs managed code and
                 * never waits, so holding the monitor is safe. */
                unsafe { ol_net_request_stop(request, code); () }
            }
        }
    }

    // Only the successful connection path consults this before adopting its fd.
    func deliveryStop(): Int32 { synchronized(gate) { stopCode } }

    /*
     * Commits the managed publication. A stop latched before this point wins and
     * is returned; afterwards the success is sealed and nothing cancels it.
     */
    func commitDelivery(): Int32 {
        synchronized(gate) {
            if (stopCode != 0) { return stopCode }
            published = true
            gate.notifyAll()
            0
        }
    }

    /* The stop class this acquisition latched, or 0 when none did. */
    func latchedKind(): Int32 { synchronized(gate) { stopCode } }

    private func decidedLocked(): Bool { outcome.isSome() || failure.isSome() || fatal.isSome() }

    /* Waits for the decided record; every stop source was installed earlier. */
    func awaitDecided(): NetworkOutcome {
        synchronized(gate) {
            while (!decidedLocked()) { gate.wait() }
            resolve()
        }
    }

    /* All callers hold gate. */
    private func resolve(): NetworkOutcome {
        if (let Some(error) <- failure) { throw error }
        if (let Some(error) <- fatal) { throw error }
        match (outcome) {
            case Some(result) => result
            case None => throw IllegalStateException("Network acquisition settled without a result")
        }
    }
}

/* Installed stop sources for one acquisition; released exactly once. */
class NetworkStopSources {
    private var subscription: ?CancellationRegistration = None
    private var wake: ?WakeToken = None
    private var released = false

    func install(token: CancellationToken, at: ?MonotonicInstant, clock: Clock,
        onStop: (Int32) -> Unit): Unit {
        subscription = Some(token.subscribe({ => onStop(IOErrorKind.Cancelled.statusCode) }))
        match (at) {
            case Some(due) => wake = Some(clock.scheduleWake(due, { => onStop(IOErrorKind.TimedOut.statusCode) }))
            case None => ()
        }
    }

    /*
     * Both registrations are retired even when one of them faults.
     *
     * `unsubscribe` and `cancelWake` are public, caller-supplied callbacks, so
     * either may throw. Losing the wake cancellation because an unsubscribe
     * failed would leave a live alarm holding this grant's scope credit, so each
     * step is attempted and the first failure is reported afterwards.
     */
    func release(): Unit {
        if (released) { return }
        released = true
        var failure: ?Exception = None
        var fatal: ?Error = None
        if (let Some(active) <- subscription) {
            subscription = None
            try {
                active.unsubscribe()
            } catch (error: Exception) {
                failure = Some(error)
            } catch (error: Error) {
                fatal = Some(error)
            }
        }
        if (let Some(active) <- wake) {
            wake = None
            try {
                active.cancelWake()
            } catch (error: Exception) {
                if (failure.isNone() && fatal.isNone()) { failure = Some(error) }
            } catch (error: Error) {
                if (failure.isNone() && fatal.isNone()) { fatal = Some(error) }
            }
        }
        if (let Some(error) <- fatal) { throw error }
        if (let Some(error) <- failure) { throw error }
    }
}

/*
 * One acquisition from staging until its managed outcome is finished.
 *
 * The scope registration and the caller's stop sources live in the grant, so
 * every path - a native failure, a stop, an adoption failure, or a successful
 * adoption - retires them exactly once, after the original record was
 * acknowledged and the managed outcome was delivered.
 */
class NetworkGrant {
    private let gate = Monitor()
    let observation: NetworkObservation
    let opcode: Int32
    let endpointId: Int64
    /* Receive buffer supplied by the caller; only the dispatcher writes it. */
    let destination: ?Array<Byte>
    private var retirement: ?RetirementRegistration = None
    private let stopSources = NetworkStopSources()
    private var finished = false
    var submitted = false

    init(opcode: Int32, endpointId: Int64, destination: ?Array<Byte>,
        observation: NetworkObservation) {
        this.opcode = opcode
        this.endpointId = endpointId
        this.destination = destination
        this.observation = observation
    }

    func install(registration: RetirementRegistration): Unit {
        retirement = Some(registration)
    }

    func installSources(token: CancellationToken, at: ?MonotonicInstant, clock: Clock,
        onStop: (Int32) -> Unit): Unit {
        stopSources.install(token, at, clock, onStop)
    }

    /* A connect or accept record carries the socket it produced. */
    func needsDescriptor(): Bool { opcode == NetOp.Connect || opcode == NetOp.Accept }

    /*
     * Claims the once-only retirement. The caller that wins this owns the
     * lease bookkeeping (endpoint pin and admission credit) for the grant.
     */
    func claimRetirement(): Bool {
        synchronized(gate) {
            if (finished) { false } else { finished = true; true }
        }
    }

    /*
     * Retires the stop sources and then the scope registration.
     *
     * The registration is released even when a caller-supplied stop source
     * faults: a scope that never hears `retired()` would keep this acquisition
     * alive and refuse the next one. The original fault is rethrown afterwards.
     */
    func release(): Unit {
        var failure: ?Exception = None
        var fatal: ?Error = None
        try {
            stopSources.release()
        } catch (error: Exception) {
            failure = Some(error)
        } catch (error: Error) {
            fatal = Some(error)
        }
        if (let Some(active) <- retirement) {
            retirement = None
            try {
                active.retired()
            } catch (error: Exception) {
                if (failure.isNone() && fatal.isNone()) { failure = Some(error) }
            } catch (error: Error) {
                if (failure.isNone() && fatal.isNone()) { fatal = Some(error) }
            }
        }
        if (let Some(error) <- fatal) { throw error }
        if (let Some(error) <- failure) { throw error }
    }
}

/* A registered endpoint: monotonic identity plus the native handle. */
class NetworkEndpoint {
    var slot: Int64
    let handle: CPointer<Unit>
    /* Requests that reference this endpoint and have not retired yet. */
    var live: Int64 = 0
    var closeRequested = false

    init(slot: Int64, handle: CPointer<Unit>) {
        this.slot = slot
        this.handle = handle
    }
}

/*
 * Linux TCP/UDP acquisition engine.
 *
 * `streams` is the caller's qualified stream engine; a selected connection is
 * adopted there, so its descriptor becomes an ordinary Oros stream. The private
 * control engine exists only to read the completion hint lane.
 */
public class LinuxNetworkEngine <: TcpDialer {
    private static let ControlPayload: Int64 = 1
    private static let ControlReservation: Int64 = 65536
    /*
     * `bindFD` halves a duplex authority, so one direction must hold the stream
     * request overhead plus the payload. 4096 bytes of payload inside a
     * 16384-byte direction keeps that invariant clear of the overhead.
     */
    private static let DataPayload: Int64 = 4096
    private static let DataReservation: Int64 = 16384
    private static let DrainBatch: Int64 = 32
    /* Bounded backoff when the completion hint channel is gone. */
    private static let DispatcherFaultBackoff: Duration = Duration.millisecond * 5

    private let gate = Monitor()
    private let hint = Array<Byte>(1, repeat: 0)
    private var jobs = HashMap<UIntNative, NetworkGrant>()
    private var endpoints = HashMap<Int64, NetworkEndpoint>()
    private let capacity: Int64
    private let payloadLimit: Int64
    private let streams: LinuxStreamEngine
    private let native: CPointer<Unit>
    private let control: LinuxStreamEngine
    private var wakeViews: ?StreamViews = None
    private var dispatcher: ?ScopeTask<Unit> = None
    // Dense endpoint IDs are reserved at open, never allocated after fencing.
    private var endpointIds: ?ArrayList<Int64> = Some(ArrayList<Int64>())
    /* Identity 0 is reserved for "no endpoint" (CONNECT). */
    private var nextEndpointId: Int64 = 1
    /* Staged or submitted acquisitions, including grants not yet delivered. */
    private var preparing: Int64 = 0
    private var stopping = false
    private var shutdownStarted = false
    private var shutdownDone = false
    private var shutdownFailure: ?Exception = None
    private var shutdownFatal: ?Error = None
    /* The first terminal channel failure, kept without translating read errors. */
    private var channelFailure: ?Exception = None
    private var channelFatal: ?Error = None
    private var channelErrno: Int32 = 0
    /* An Error raised while delivering one record; reported at shutdown. */
    private var dispatcherFatal: ?Error = None
    /* Set once hints cannot be relied on; drain records without reading again. */
    private var hintBroken = false

    public init(streams!: LinuxStreamEngine, requestCapacity!: Int64 = 64,
        payloadCapacity!: Int64 = 262144) {
        if (requestCapacity <= 0 || payloadCapacity <= 0) {
            throw IllegalArgumentException("Network capacity must be positive")
        }
        /* Everything is built in locals first, so a failure retires the lanes it
         * already started without touching a half-initialized engine. */
        /* The caller's stream engine is the only place the clock is chosen, so
         * the private control lane reads deadlines in that same domain. */
        let controlLane = LinuxStreamEngine(limits: EngineLimits(2 * ControlReservation, 4, 4),
            clock: streams.clock)
        var reactor: ?CPointer<Unit> = None
        try {
            reactor = Some(newNetworkDriver(requestCapacity, payloadCapacity))
        } catch (failure: Exception) {
            shutdownQuietly(controlLane)
            throw failure
        } catch (failure: Error) {
            shutdownQuietly(controlLane)
            throw failure
        }
        let nativeHandle = reactor.getOrThrow()
        var views: ?StreamViews = None
        try {
            views = Some(adoptControlWake(controlLane, nativeHandle))
        } catch (failure: Exception) {
            retireNetworkDriverQuietly(nativeHandle)
            shutdownQuietly(controlLane)
            throw failure
        } catch (failure: Error) {
            retireNetworkDriverQuietly(nativeHandle)
            shutdownQuietly(controlLane)
            throw failure
        }
        this.streams = streams
        this.capacity = requestCapacity
        this.payloadLimit = payloadCapacity
        this.control = controlLane
        this.native = nativeHandle
        this.wakeViews = views
        try {
            this.dispatcher = Some(spawnScoped { dispatchLoop() })
        } catch (failure: Exception) {
            abortHintLaneInScope(views.getOrThrow())
            retireNetworkDriverQuietly(nativeHandle)
            shutdownQuietly(controlLane)
            throw failure
        } catch (failure: Error) {
            abortHintLaneInScope(views.getOrThrow())
            retireNetworkDriverQuietly(nativeHandle)
            shutdownQuietly(controlLane)
            throw failure
        }
    }

    /* Static teardown helpers, usable before every member is initialized. */
    private static func shutdownQuietly(lane: LinuxStreamEngine): Unit {
        try {
            lane.shutdown()
        } catch (_: Exception) {
        } catch (_: Error) {
        }
    }

    private static func retireNetworkDriverQuietly(engine: CPointer<Unit>): Unit {
        try {
            retireNetworkDriver(engine)
        } catch (_: Exception) {
        } catch (_: Error) {
        }
    }

    /*
     * Ends a hint lane from an engine-owned task. `abort` is an ordinary
     * operation, so it needs a registered scope; a destructor caller is not
     * required to be inside one.
     */
    private static func abortHintLaneInScope(views: StreamViews): Unit {
        try {
            spawnScoped { views.direct.abort() }.await()
        } catch (_: Exception) {
        } catch (_: Error) {
        }
    }

    /*
     * Takes the completion read end once and adopts it into the control lane.
     * If adoption fails, the descriptor this call took is closed, so the
     * transfer never leaves an unmanaged descriptor behind.
     */
    private static func adoptControlWake(lane: LinuxStreamEngine, engine: CPointer<Unit>): StreamViews {
        let fd = takeNetworkWakeFD(engine)
        var committed = false
        try {
            let views = lane.adopt(fd, CapabilitySet(
                CapabilitySet.StreamReadOperations, ControlPayload, ControlReservation))
            committed = true
            views
        } finally {
            if (!committed) { closeOwnedFD(fd) }
        }
    }

    public prop clock: Clock { get() { streams.clock } }

    /* ---- client acquisition ---- */

    public func connect(peer: IPSocketAddress, options!: IOOptions): TcpConnection {
        let grant = acquire(NetOp.Connect, 0, 0, Some(peer), None, None, options)
        /*
         * Preparation can adopt the descriptor, so it must finish before the
         * lease is retired: an acquisition error keeps precedence, and a
         * cleanup error surfaces only when nothing else failed. The connection
         * is published after the grant is fully retired, so an unpublished
         * binding is never left behind by a cleanup fault.
         */
        var prepared: Option<PreparedConnection> = Option<PreparedConnection>.None
        try {
            prepared = Some(prepareConnection(grant))
        } catch (failure: Exception) {
            finishQuietly(grant)
            throw failure
        } catch (failure: Error) {
            finishQuietly(grant)
            throw failure
        }
        publishConnection(grant, prepared.getOrThrow())
    }

    /*
     * Retires the lease, then publishes the prepared connection.
     *
     * A cleanup fault is the caller's own failure on a path where nothing else
     * failed, so the adopted-but-unpublished binding is aborted and the fault
     * is rethrown: no connection escapes, no descriptor is lost, and the scope
     * registration was already retired by the same call.
     */
    private func publishConnection(grant: NetworkGrant,
        prepared: PreparedConnection): TcpConnection {
        try {
            finishGrant(grant)
        } catch (failure: Exception) {
            discardPrepared(prepared)
            throw failure
        } catch (failure: Error) {
            discardPrepared(prepared)
            throw failure
        }
        TcpConnection(prepared.local, prepared.remote, prepared.views)
    }

    /* Reclaims a binding that was adopted but never published. */
    private static func discardPrepared(prepared: PreparedConnection): Unit {
        try {
            discardViews(prepared.views)
        } catch (_: Exception) {
        } catch (_: Error) {
        }
    }

    /* ---- server and datagram endpoints ---- */

    public func listen(address: IPSocketAddress, backlog!: Int32 = 128): LinuxTcpListener {
        if (backlog <= 0) { throw IllegalArgumentException("Backlog must be positive") }
        let (id, local) = createEndpoint(address, backlog, true)
        try {
            LinuxTcpListener(this, id, local)
        } catch (failure: Exception) {
            discardEndpoint(id)
            throw failure
        } catch (failure: Error) {
            discardEndpoint(id)
            throw failure
        }
    }

    public func bindDatagram(address: IPSocketAddress): LinuxDatagramSocket {
        let (id, local) = createEndpoint(address, 0, false)
        try {
            LinuxDatagramSocket(this, id, local)
        } catch (failure: Exception) {
            discardEndpoint(id)
            throw failure
        } catch (failure: Error) {
            discardEndpoint(id)
            throw failure
        }
    }

    /*
     * Retires an endpoint this call registered but never published. The public
     * facade construction is the only step between registration and delivery,
     * so a refusal there must not leave a bound TCP or UDP owner behind.
     */
    private func discardEndpoint(id: Int64): Unit {
        try {
            closeEndpoint(id)
        } catch (failure: Exception) {
            recordHardFault(-5)
        } catch (failure: Error) {
            recordHardFault(-5)
        }
    }

    /* Monotonic endpoint identity, or -1 when the counter is exhausted. */
    private func allocateEndpointId(): Int64 {
        if (nextEndpointId == Int64.Max) { return -1 }
        let id = nextEndpointId
        nextEndpointId++
        id
    }

    /*
     * Creates and registers one endpoint under the gate.
     *
     * Endpoints and live requests share the engine's one native request
     * capacity (`ol_net_prepare` admits an endpoint handle against the same
     * count), so the managed budget must charge both or admission here would
     * pass and be refused later by the native side. The identity and the
     * registry record are prepared before the native socket exists, and the
     * descriptor is retired on every failure; nothing is left bound.
     */
    private func createEndpoint(address: IPSocketAddress, backlog: Int32,
        listening: Bool): (Int64, IPSocketAddress) {
        synchronized(gate) {
            if (stopping) { throw IOException(IOErrorKind.Closed, 0) }
            if (endpoints.size >= capacity - preparing) {
                throw IOException(IOErrorKind.Busy, 0,
                    causes: [IOException(IOErrorKind.Busy, "Network endpoint capacity is exhausted")])
            }
            let id = allocateEndpointId()
            if (id < 0) {
                throw IOException(IOErrorKind.Busy, 0,
                    causes: [IllegalStateException("Endpoint identity exhausted")])
            }
            let ids = endpointIds.getOrThrow()
            let slot = ids.size
            if (ObserveNetworkFences) { checkNetworkStorageForQualification("endpoint") }
            ids.add(id)
            var created: ?CPointer<Unit> = None
            var registered = false
            try {
                let handle = if (listening) {
                    createNetworkListener(native, address, backlog)
                } else {
                    createNetworkDatagram(native, address)
                }
                created = Some(handle)
                let bound = readNetworkAddress(handle, NetAddressSelector.Local)
                if (bound.isNone()) { throw IllegalStateException("Endpoint has no local address") }
                endpoints[id] = NetworkEndpoint(slot, handle)
                registered = true
                (id, bound.getOrThrow())
            } finally {
                if (!registered) {
                    if (let Some(handle) <- created) {
                        /* No request ever referenced this handle, so the close
                         * really clears the descriptor here; the free is proven
                         * rather than swallowed, and the count is returned even
                         * when it was not. */
                        requestEndpointClose(handle)
                        if (!freeClosedEndpoint(handle)) { recordHardFault(-5) }
                    }
                    ids.remove(at: slot)
                    gate.notifyAll()
                }
            }
        }
    }

    /* The live handle for one endpoint identity, pinned for a request. */
    private func pinEndpoint(id: Int64): CPointer<Unit> {
        synchronized(gate) {
            match (endpoints.get(id)) {
                case Some(endpoint) =>
                    if (endpoint.closeRequested || stopping) { throw IOException(IOErrorKind.Closed, 0) }
                    endpoint.live++
                    endpoint.handle
                case None => throw IOException(IOErrorKind.Closed, 0,
                    causes: [IOException(IOErrorKind.Closed, "Endpoint is closed")])
            }
        }
    }

    private func unpinEndpoint(id: Int64): Unit {
        synchronized(gate) {
            if (let Some(endpoint) <- endpoints.get(id)) { endpoint.live-- }
            gate.notifyAll()
        }
    }

    /* ---- acquisition machinery ---- */

    /*
     * Stages one request, installs its stop sources, and returns the grant that
     * owns them. Every failure before the grant exists frees the reservation.
     */
    private func acquire(opcode: Int32, endpointId: Int64, size: Int64,
        peer: ?IPSocketAddress, source: ?ByteView, destination: ?Array<Byte>,
        options: IOOptions): NetworkGrant {
        if (let Some(at) <- options.deadline) {
            if (!refEq(at.domain, clock.now().domain)) {
                throw IllegalArgumentException("Network deadline belongs to another clock domain")
            }
        }
        let scope = match (TaskScope.current()) {
            case Some(active) => active
            case None => throw IllegalStateException("Network acquisition needs a registered task scope")
        }
        /* A stop that already won performs no system call at all. */
        if (options.token.isCancellationRequested) { throw IOException(IOErrorKind.Cancelled, 0) }
        if (let Some(at) <- options.deadline) {
            if (clock.now() - at >= Duration.Zero) { throw IOException(IOErrorKind.TimedOut, 0) }
        }
        let observation = NetworkObservation(opcode == NetOp.Connect || opcode == NetOp.Accept)
        let grant = NetworkGrant(opcode, endpointId, destination, observation)
        /* An endpoint request holds its pin before staging, so the handle cannot
         * be freed while the native request references it. */
        let endpointHandle: ?CPointer<Unit> = if (endpointId == 0) {
            None<CPointer<Unit>>
        } else {
            Some(pinEndpoint(endpointId))
        }
        var staged: ?CPointer<Unit> = None
        try {
            if (ObserveNetworkFences) { checkNetworkStorageForQualification("stage") }
            let request = synchronized(gate) {
                if (stopping) {
                    throw IOException(IOErrorKind.Closed, 0,
                        causes: [IOException(IOErrorKind.Closed, "Network engine is stopping")])
                }
                // Ack returns a native slot, not the managed grant. A caller
                // still unregistering its wake or adopting its fd owns its credit.
                if (size > payloadLimit) {
                    throw IOException(IOErrorKind.LimitExceeded, "Datagram exceeds the network payload budget")
                }
                if (endpoints.size >= capacity - preparing) {
                    throw IOException(IOErrorKind.Busy, "Network acquisition capacity is exhausted")
                }
                let reserved = prepareNetworkRequest(native, opcode, endpointHandle, size)
                preparing++
                reserved
            }
            staged = Some(request)
            observation.attach(request)
            if (let Some(address) <- peer) { setNetworkRequestPeer(request, address) }
            if (opcode == NetOp.SendTo) {
                match (source) {
                    /* Written once, straight into the reservation this request
                     * already holds; no intermediate managed copy. */
                    case Some(bytes) => writeNetworkPayload(request, bytes, size)
                    case None => throw IllegalStateException("A datagram send needs its bytes")
                }
            }
            /* The registration and the caller's sources belong to the grant, so
             * they outlive this call and are released by its single owner. */
            let retirement: RetirementRegistration = scope.registerRetirement({ =>
                observation.latchStop(IOErrorKind.Closed.statusCode)
            })
            grant.install(retirement)
            grant.installSources(options.token, options.deadline, clock,
                { code => observation.latchStop(code) })
            /*
             * Qualification window: the request is pinned, prepared, charged and
             * its stop sources (including the caller's absolute deadline on the
             * public clock) are installed, but nothing was submitted. A fence
             * that wins here must still be observed by this staged request.
             */
            if (ObserveNetworkFences) { holdStagedShutdown() }
            synchronized(gate) {
                if (stopping) {
                    throw IOException(IOErrorKind.Closed, 0,
                        causes: [IOException(IOErrorKind.Closed, "Network engine is stopping")])
                }
            }
            /*
             * Submission is serialized with the stop latch inside the
             * observation, so an early stop never reaches a system call. The
             * deadline check runs under that monitor — never under the engine
             * gate — so an already-expired instant latches TimedOut before any
             * syscall without re-entering this monitor from inside the action.
             *
             * The association is published inside the action, before the native
             * call, because a submission that is not yet registered can be
             * decided by the reactor immediately: the dispatcher would then take
             * a record whose grant is missing, report a protocol fault and later
             * read a freed handle. Inserting first is safe because at that
             * moment there is neither a native fact nor any public callback for
             * this request; a refused submission is withdrawn under the same
             * lock, so nothing that was never submitted ever appears in `jobs`.
             * Nothing that can fail is allocated after the native call returns,
             * and `submitted` is latched before the gate is released, so a
             * decided record can never be withdrawn by this caller.
             */
            let ran = observation.submit({ =>
                synchronized(gate) {
                    jobs[netHandleIdentity(request)] = grant
                    let status = unsafe { ol_net_submit(native, request) }
                    if (status < 0) {
                        jobs.remove(netHandleIdentity(request))
                        /*
                         * Qualification only: this snapshot is taken under the
                         * gate, after the refusal withdrew its own association
                         * and before anything else can remove it, so it states
                         * whether this exact request is still registered. The
                         * later `withdraw` removal is not what answers here.
                         */
                        if (ObserveNetworkFences) {
                            noteNetworkRefusalRollback(
                                jobs.get(netHandleIdentity(request)).isSome(), jobs.size)
                        }
                        checkNetCall(status, "Network request submission was refused")
                    }
                    grant.submitted = true
                    gate.notifyAll()
                }
            }, expired: { =>
                match (options.deadline) {
                    case Some(at) => clock.now() - at >= Duration.Zero
                    case None => false
                }
            })
            if (!ran) { throw IOException(IOErrorKind.fromStatusCode(observation.latchedKind()), 0) }
            if (ObserveNetworkFences) { noteNetworkRequestSubmitted() }
            /*
             * Qualification window: the submission really reached the reactor
             * and this caller has not returned yet. It is outside the engine gate
             * and outside the observation monitor on purpose, so nothing that
             * needs either lock can be blocked by the witness.
             */
            if (ObserveNetworkFences) { holdSubmittedBeforeReturn() }
            grant
        } catch (failure: Exception) {
            if (!grant.submitted) { withdrawQuietly(grant, staged) }
            throw failure
        } catch (failure: Error) {
            if (!grant.submitted) { withdrawQuietly(grant, staged) }
            throw failure
        }
    }

    /*
     * Withdraws a request whose caller already holds a failure, so a cleanup
     * fault can never replace that failure. The lease is still retired.
     */
    private func withdrawQuietly(grant: NetworkGrant, staged: ?CPointer<Unit>): Unit {
        try {
            withdraw(grant, staged, preserve: true)
        } catch (_: Exception) {
        } catch (_: Error) {
        }
    }

    /*
     * Withdraws a request that never reached the reactor: the registration is
     * removed, the handle detached, the reservation freed, and the grant's stop
     * sources released exactly once. A refused native free is a protocol fault,
     * never a quiet success.
     */
    private func withdraw(grant: NetworkGrant, staged: ?CPointer<Unit>,
        preserve!: Bool = false): Unit {
        if (let Some(request) <- staged) {
            synchronized(gate) { jobs.remove(netHandleIdentity(request)) }
            grant.observation.detach()
            if (unsafe { ol_net_free(request) } != 0) { recordHardFault(-5) }
        }
        finishGrant(grant, charged: staged.isSome(), preserve: preserve)
        /*
         * Releasing the admission debt is a managed fact, not a reactor record:
         * no native hint is produced for it. A dispatcher already parked on the
         * lane must therefore be woken here, or shutdown waits for a wake that
         * nothing will send. The wake is only a hint; every fact stays in the
         * counters and the ready queue.
         */
        synchronized(gate) { gate.notifyAll() }
    }

    /*
     * One lease spans staging, acknowledgement and publication/adoption, and it
     * retires in three deliberately ordered steps.
     *
     * The endpoint pin is not part of this lease: the native record no longer
     * references the endpoint once it was acknowledged and freed, so the pin is
     * returned first. Holding it across the caller's cleanup would deadlock a
     * `cancelWake` that synchronously closes its own socket and waits for that
     * endpoint, while this call waits for `cancelWake` to return.
     *
     * The admission credit and the scope registration are different: they stay
     * held until the caller-supplied `cancelWake`/`unsubscribe` callbacks have
     * really returned, so a second acquisition that would exceed the true
     * capacity is still refused during that window. They are returned in a
     * `finally`, so neither survives a cleanup `Exception` or `Error`; only an
     * earlier caller failure suppresses the cleanup failure itself.
     */
    private func finishGrant(grant: NetworkGrant, charged!: Bool = true,
        preserve!: Bool = false): Unit {
        if (!grant.claimRetirement()) { return }
        if (grant.endpointId != 0) { unpinEndpoint(grant.endpointId) }
        try {
            grant.release()
        } catch (error: Exception) {
            if (!preserve) { throw error }
        } catch (error: Error) {
            if (!preserve) { throw error }
        } finally {
            if (charged) {
                synchronized(gate) { preparing--; gate.notifyAll() }
            }
        }
    }

    /*
     * Prepares the managed connection without publishing it.
     *
     * Publication is the caller's final step, after the lease is retired, so a
     * cleanup that faults can still abort an adopted-but-unpublished binding.
     * The arbitrations stay separate:
     *
     *   1. A stop that won after the native record was sealed but before any
     *      adoption wins here; the still-unowned descriptor is closed once.
     *   2. The stream lane adopts the descriptor; from then on only the binding
     *      owns it.
     *   3. `commitDelivery` seals the publication intent. A stop that latched
     *      during adoption still wins and the binding is aborted.
     *
     * A failure on any step releases exactly one owner and keeps precedence.
     */
    private func prepareConnection(grant: NetworkGrant): PreparedConnection {
        let opcode = grant.opcode
        let outcome = grant.observation.awaitDecided()
        var raw = outcome.fd
        var adopted: ?StreamViews = None
        try {
            if (raw < 0) {
                throw IOException(IOErrorKind.Other, 0,
                    causes: [IllegalStateException("Decided acquisition transferred no descriptor")])
            }
            /*
             * Qualification only: the decided descriptor is unadopted and this
             * call is its only owner. A stop latched while parked here must be
             * seen by the arbitration below, which closes the raw descriptor.
             */
            if (ObserveHandOffStages) { handOffPark(opcode, NetHandOffStage.BeforeAdopt) }
            let latched = grant.observation.deliveryStop()
            if (latched != 0) {
                /* Nothing adopted yet: this code is the descriptor's only owner. */
                let stop = IOException(IOErrorKind.fromStatusCode(latched), 0)
                abandonHandOff(raw, None, preserve: true)
                raw = -1
                throw stop
            }
            let local = match (outcome.local) {
                case Some(value) => value
                case None => throw IOException(IOErrorKind.Other, 0,
                    causes: [IllegalStateException("Decided acquisition recorded no local address")])
            }
            let remote = match (outcome.peer) {
                case Some(value) => value
                case None => throw IOException(IOErrorKind.Other, 0,
                    causes: [IllegalStateException("Decided connection recorded no peer address")])
            }
            adopted = Some(adoptConnection(raw))
            raw = -1
            /*
             * Qualification only: the stream lane now owns the descriptor and
             * the publication intent is not sealed. A stop latched in this
             * window must abort the binding, never the raw descriptor.
             */
            if (ObserveHandOffStages) { handOffPark(opcode, NetHandOffStage.AdoptedBeforeCommit) }
            let late = grant.observation.commitDelivery()
            if (late != 0) {
                let stop = IOException(IOErrorKind.fromStatusCode(late), 0)
                abandonHandOff(-1, adopted, preserve: true)
                adopted = None
                throw stop
            }
            /*
             * Qualification only: publication is sealed. A stop that arrives
             * from here on is not a hand-off loser, so the connection must still
             * be returned and stay duplex.
             */
            if (ObserveHandOffStages) { handOffPark(opcode, NetHandOffStage.Committed) }
            PreparedConnection(local, remote, adopted.getOrThrow())
        } catch (failure: Exception) {
            abandonHandOff(raw, adopted, preserve: true)
            throw failure
        } catch (failure: Error) {
            abandonHandOff(raw, adopted, preserve: true)
            throw failure
        }
    }

    /*
     * Releases the single owner of a failed hand-off.
     *
     * `fd >= 0` means the descriptor is still unadopted, so it is closed
     * directly; otherwise the binding that adopted it is abandoned. A cleanup
     * fault is reported only when the caller has no earlier failure, because
     * that earlier failure is the fact the caller must see.
     */
    private static func abandonHandOff(fd: Int32, adopted: ?StreamViews,
        preserve!: Bool): Unit {
        try {
            /*
             * Qualification only: report which owner really released this
             * hand-off. `fd >= 0` is the unadopted descriptor closed directly;
             * an adopted binding is aborted instead. A call that owns neither
             * closes nothing and is not counted.
             */
            if (ObserveHandOffStages && (fd >= 0 || adopted.isSome())) { noteHandOffAbandon(adopted.isSome()) }
            match (adopted) {
                case Some(views) => discardViews(views)
                case None => closeOwnedFD(fd)
            }
        } catch (error: Exception) {
            if (!preserve) { throw error }
        } catch (error: Error) {
            if (!preserve) { throw error }
        }
    }

    /* Adopts a transferred descriptor into the caller's stream engine. */
    private func adoptConnection(fd: Int32): StreamViews {
        streams.adopt(fd, CapabilitySet(CapabilitySet.StreamDuplexOperations,
            DataPayload, DataReservation))
    }

    /*
     * Aborts a binding this function made but never published to a caller.
     *
     * The abort is the only thing that returns the binding's slots and its
     * descriptor, so its failure is reported rather than swallowed; callers
     * that already hold an earlier failure keep that one (see `abandonHandOff`).
     */
    private static func discardViews(views: StreamViews): Unit {
        spawnScoped { views.direct.abort() }.await()
    }

    /* ---- dispatcher ---- */

    /*
     * Healthy dispatch takes ready records then parks for a hint. A terminal
     * channel fault fences admission but never abandons a submitted record.
     * Normal shutdown leaves the lane open through the reactor's final hint.
     */
    /*
     * True once the engine really owes nothing: no submitted record is
     * undecided, no staging still holds an admission debt, and admission is
     * fenced. Both counters are managed facts, so this is evaluated under the
     * managed monitor, never inferred from a wake.
     */
    private func retirementReachedLocked(): Bool {
        stopping && jobs.size == 0 && preparing == 0
    }

    private func dispatchLoop(): Unit {
        while (true) {
            latchChannelFailure()
            var drained: Int64 = 0
            while (true) {
                let record = unsafe { ol_net_take(native) }
                if (unsafe { record.isNull() }) { break }
                settle(record)
                drained++
                if (drained == DrainBatch) { break }
            }
            let (retired, managedOnly, broken) = synchronized(gate) {
                (retirementReachedLocked(), stopping && jobs.size == 0 && preparing > 0, hintBroken)
            }
            if (retired) { return }
            if (drained == DrainBatch) { continue }
            if (managedOnly) {
                /* After the fence no further native record can arrive. The
                 * remaining grant returns its debt on this monitor, not the
                 * hint lane. Before the fence keep reading that lane so an
                 * independent native channel fault can still wake us. */
                synchronized(gate) {
                    while (jobs.size == 0 && preparing > 0) {
                        if (ObserveNetworkFences) { noteNetworkManagedWait(stopping, jobs.size, preparing) }
                        gate.wait()
                    }
                }
                continue
            }
            if (broken) {
                /* The lane cannot wake this loop again, so a bounded fault
                 * drain keeps taking real records without spinning. */
                sleep(DispatcherFaultBackoff)
                continue
            }
            waitForHint(hint)
        }
    }

    /* Protocol reports without an original throwable use a native status. */
    private func recordHardFault(code: Int32): Unit {
        latchChannelFailure(fallback: -code)
    }

    /*
     * Keeps a fatal delivery failure for the teardown report without fencing
     * admission: the affected caller already received it, and the records of
     * the other accepted acquisitions still belong to their owners.
     */
    private func recordDispatcherFatal(error: Error): Unit {
        synchronized(gate) { if (dispatcherFatal.isNone()) { dispatcherFatal = Some(error) } }
    }

    /*
     * One wait path for both idle and outstanding requests. Only an actual
     * zero-byte read is EOF; a thrown read failure retains its original object
     * and the dispatcher still drains all admitted generations.
     */
    private func waitForHint(hint: Array<Byte>): Unit {
        if (ObserveNetworkFences) { noteNetworkHintPark() }
        let count = try {
            let reader = wakeViews.getOrThrow().direct.reader.getOrThrow()
            if (ObserveNetworkFences) {
                readNetworkHintForQualification({ => reader.read(hint, options: IOOptions()) })
            } else {
                reader.read(hint, options: IOOptions())
            }
        } catch (failure: Exception) {
            latchChannelFailure(raised: Some(failure), broken: true)
            return
        } catch (failure: Error) {
            latchChannelFailure(fatal: Some(failure), broken: true)
            return
        }
        if (count == 0) {
            if (ObserveNetworkFences) { noteNetworkHintEof() }
            /* Ordinary shutdown ends with a hint byte, not EOF. If native
             * already latched a cause, that cause wins over this fallback. */
            latchChannelFailure(fallback: 32, broken: true)
        } else if (ObserveNetworkFences) {
            noteNetworkHintRead()
        }
    }

    /*
     * Sample and claim under one gate. The native fault latch shuts the writer
     * down before the read wakes, so an already-latched errno must be sampled
     * before interpreting either EOF or a raised read error. A later native
     * failure caused by stopping cannot replace an original read failure.
     */
    private func latchChannelFailure(raised!: ?Exception = None, fatal!: ?Error = None,
        fallback!: Int32 = 0, broken!: Bool = false): Unit {
        synchronized(gate) {
            if (broken) { hintBroken = true }
            if (channelFailure.isSome() || channelFatal.isSome() || channelErrno != 0) { return }
            let nativeFault = unsafe { ol_net_take_fault(native) }
            let errno = if (nativeFault < 0) { -nativeFault } else { fallback }
            if (nativeFault < 0 || (raised.isNone() && fatal.isNone() && errno != 0)) {
                channelErrno = errno
                if (nativeFault < 0) { hintBroken = true }
            } else if (raised.isSome() || fatal.isSome()) {
                channelFailure = raised
                channelFatal = fatal
            } else {
                return
            }
            stopping = true
            unsafe { ol_net_stop(native) }
            gate.notifyAll()
        }
    }

    private func networkChannelFault(errno: Int32): IOException {
        IOException(IOErrorKind.Faulted, 0, nativeStatus: errno,
            causes: [IOException(IOErrorKind.Faulted, "Network completion channel faulted")])
    }

    /*
     * One decided record.
     *
     * Every allocation this path needs is prepared before the irreversible
     * descriptor take: the outcome object and the failure object exist first,
     * then at most one descriptor leaves the record. Addresses and the receive
     * prefix are read and copied while the record still owns everything, so a
     * copy failure can never strand an already transferred descriptor. The
     * record is detached, acknowledged and freed exactly once; a refused
     * retirement is a protocol fault, not a quiet success.
     *
     * Nothing here throws: a fatal error is delivered to the affected caller
     * and recorded for shutdown, while the dispatcher keeps draining so the
     * other accepted acquisitions still receive their own decision.
     */
    private func settle(record: CPointer<Unit>): Unit {
        let identity = netHandleIdentity(record)
        let grant = synchronized(gate) { jobs.remove(identity) }
        /*
         * Qualification only: the report is taken from the registry lookup
         * itself, so it states what `jobs` held for this record rather than
         * whether any record was seen at all.
         */
        if (ObserveNetworkFences) { noteNetworkRecordObserved(grant.isSome()) }
        match (grant) {
            case None =>
                /* An unregistered record is a protocol fault, not a routine
                 * case: retire it, then fence and report. */
                if (ObserveNetworkFences) { noteNetworkRecordUnregistered() }
                unsafe {
                    ol_net_ack(native, record)
                    ol_net_free(record)
                    ()
                }
                recordHardFault(-5)
            case Some(found) =>
                let observation = found.observation
                let status = unsafe { ol_net_result_status(record) }
                let count = unsafe { ol_net_result_count(record) }
                let value = unsafe { ol_net_result_value(record) }
                let nativeStatus = unsafe { ol_net_result_native(record) }
                if (ObserveHandOffStages && found.needsDescriptor()) {
                    handOffPark(found.opcode, NetHandOffStage.SealedBeforeDetach)
                }
                var failure: ?IOException = None
                let planned = try {
                    var local: ?IPSocketAddress = None
                    var peer: ?IPSocketAddress = None
                    try {
                        if (status == NetResult.NotDecided || count < 0) {
                            throw IllegalStateException("Invalid decided network status or count")
                        }
                        if (found.needsDescriptor()) {
                            local = readNetworkAddress(record, NetAddressSelector.Local)
                            peer = readNetworkAddress(record, NetAddressSelector.Peer)
                        } else if (found.opcode == NetOp.ReceiveFrom) {
                            if (count > 0) {
                                match (found.destination) {
                                    case Some(buffer) => readNetworkPayload(record, buffer, count)
                                    case None => throw IllegalStateException("Datagram receive has no buffer")
                                }
                            }
                            peer = readNetworkAddress(record, NetAddressSelector.Peer)
                        }
                    } catch (cause: Exception) {
                        failure = Some(IOException(IOErrorKind.Faulted, count, nativeStatus: 0, causes: [cause]))
                    }
                    if (ObserveNetworkFences) { checkNetworkStorageForQualification("settle") }
                    if (failure.isNone() && status != 0) { failure = Some(netResultFailure(status, nativeStatus, count)) }
                    let outcome = NetworkOutcome(count, value, -1, local, peer)
                    if (failure.isNone() && found.needsDescriptor()) {
                        let fd = unsafe { ol_net_take_fd(record) }
                        if (fd < 0) {
                            failure = Some(IOException(IOErrorKind.Other, 0,
                                causes: [IllegalStateException("Decided acquisition transferred no descriptor")]))
                        } else { outcome.fd = fd }
                    }
                    outcome
                } catch (error: Error) {
                    // No fallible preparation follows a successful descriptor take.
                    retireRecord(observation, record)
                    observation.failFatal(error)
                    recordDispatcherFatal(error)
                    return
                }
                retireRecord(observation, record)
                if (ObserveHandOffStages && found.needsDescriptor()) {
                    handOffPark(found.opcode, NetHandOffStage.DetachedBeforeDecision)
                }
                if (let Some(error) <- failure) {
                    observation.fail(error)
                } else {
                    observation.succeed(planned)
                }
        }
    }

    /*
     * Detaches the handle from callbacks, then retires admission and the record.
     * A refused acknowledgement or free is a protocol fault, reported through
     * the engine rather than silently advertising retirement.
     */
    private func retireRecord(observation: NetworkObservation, record: CPointer<Unit>): Unit {
        observation.detach()
        let acked = unsafe { ol_net_ack(native, record) }
        let released = unsafe { ol_net_free(record) }
        if (acked != 0 || released != 0) { recordHardFault(-5) }
    }

    /* ---- endpoint helpers shared with the listener and datagram types ---- */

    func acceptFrom(endpointId: Int64, options: IOOptions): TcpConnection {
        let grant = acquire(NetOp.Accept, endpointId, 0, None, None, None, options)
        /*
         * The local and peer addresses come from the accepted record itself,
         * not from the listener handle: a concurrent close may already have
         * removed that handle, and a decided success must not be turned into a
         * failure by a lookup that no longer has to succeed. The endpoint pin
         * keeps the listener alive until this transfer is finished, so
         * accepting and closing stay ordered.
         */
        var prepared: Option<PreparedConnection> = Option<PreparedConnection>.None
        try {
            prepared = Some(prepareConnection(grant))
        } catch (failure: Exception) {
            finishQuietly(grant)
            throw failure
        } catch (failure: Error) {
            finishQuietly(grant)
            throw failure
        }
        publishConnection(grant, prepared.getOrThrow())
    }

    /*
     * Releases a grant whose caller already holds a failure. The cleanup fault
     * is dropped on purpose: the caller's original error is the fact it must
     * observe, and the lease itself has still been retired.
     */
    private func finishQuietly(grant: NetworkGrant): Unit {
        try {
            finishGrant(grant, preserve: true)
        } catch (_: Exception) {
        } catch (_: Error) {
        }
    }

    func sendDatagram(endpointId: Int64, peer: IPSocketAddress, source: ByteView,
        options: IOOptions): Unit {
        let grant = acquire(NetOp.SendTo, endpointId, source.size, Some(peer), Some(source), None, options)
        /* The native decision is unchanged; only cleanup precedence is: an
         * earlier send failure is never replaced by a stop-source fault. */
        try {
            let outcome = grant.observation.awaitDecided()
            /* One datagram is never split: a short send is a transport result. */
            if (outcome.count != source.size) {
                throw IOException(IOErrorKind.Other, outcome.count,
                    causes: [IOException(IOErrorKind.Other, "Datagram send was shortened",
                        transferred: outcome.count)])
            }
        } catch (failure: Exception) {
            finishQuietly(grant)
            throw failure
        } catch (failure: Error) {
            finishQuietly(grant)
            throw failure
        }
        finishGrant(grant)
    }

    func receiveDatagram(endpointId: Int64, destination: Array<Byte>,
        options: IOOptions): Datagram {
        let grant = acquire(NetOp.ReceiveFrom, endpointId, destination.size, None, None,
            Some(destination), options)
        /* Same precedence rule as the send path; the receive result itself is
         * still decided only by the native record. */
        try {
            let outcome = grant.observation.awaitDecided()
            let source = match (outcome.peer) {
                case Some(value) => value
                case None => throw IOException(IOErrorKind.Other, 0,
                    causes: [IllegalStateException("Received datagram has no source address")])
            }
            let result = Datagram(source, outcome.count, outcome.value)
            finishGrant(grant)
            result
        } catch (failure: Exception) {
            finishQuietly(grant)
            throw failure
        } catch (failure: Error) {
            finishQuietly(grant)
            throw failure
        }
    }

    /*
     * Closes one endpoint and returns only once its descriptor and its native
     * handle are really gone. The handle stays registered until then, so an
     * accept or receive that pinned it before this call keeps a valid native
     * reference, and a second closer joins this wait instead of returning on
     * a partially finished close.
     */
    func closeEndpoint(id: Int64): Unit {
        synchronized(gate) {
            var firstPass = ObserveNetworkFences
            while (let Some(endpoint) <- endpoints.get(id)) {
                let joining = endpoint.closeRequested
                if (!joining) {
                    endpoint.closeRequested = true
                    requestEndpointClose(endpoint.handle)
                    if (ObserveNetworkFences) { noteNetworkEndpointFenced() }
                }
                if (endpoint.live != 0) {
                    if (firstPass && joining) { noteNetworkEndpointCloseFollower() }
                    firstPass = false
                    gate.wait()
                    continue
                }
                /* All pins are gone. A descriptor still open here was deferred
                 * for a request that has since retired, so drive the close. */
                if (!endpointClosed(endpoint.handle)) {
                    requestEndpointClose(endpoint.handle)
                }
                if (!freeClosedEndpoint(endpoint.handle)) {
                    /* A request that pinned before our flag is still inside the
                     * native record; its hand-off notifies this monitor. */
                    gate.wait()
                    continue
                }
                // Once fenced, the ID vector is immutable and belongs to the
                // shutdown walk. The map remains the authority for live handles.
                if (!stopping) {
                    let ids = endpointIds.getOrThrow()
                    let last = ids.size - 1
                    if (endpoint.slot != last) {
                        let moved = ids[last]
                        ids[endpoint.slot] = moved
                        endpoints.get(moved).getOrThrow().slot = endpoint.slot
                    }
                    ids.remove(at: last)
                }
                endpoints.remove(id)
                gate.notifyAll()
                return
            }
        }
    }

    /* ---- shutdown ---- */

    /*
     * Ordered teardown: fence admission, drain every decided request, close
     * every endpoint, join the reactor, then retire the hint lane. Repeated
     * callers wait for the same completion and observe the same failure.
     */
    public func shutdown(): Unit {
        let run = synchronized(gate) {
            if (shutdownStarted) {
                false
            } else {
                shutdownStarted = true
                stopping = true
                gate.notifyAll()
                true
            }
        }
        if (!run) {
            synchronized(gate) {
                if (!shutdownDone && ObserveNetworkFences) { noteNetworkShutdownFollower() }
                while (!shutdownDone) { gate.wait() }
                if (let Some(error) <- shutdownFailure) { throw error }
                if (let Some(error) <- shutdownFatal) { throw error }
            }
            return
        }
        var failure: ?Exception = None
        var fatal: ?Error = None
        /*
         * Queued requests are still decided once and drained below.
         *
         * The control lane is not aborted here: `ol_net_stop` fences the
         * reactor, which decides every outstanding request and then publishes
         * one final completion wake before leaving. The dispatcher returns from
         * that real wake after draining its queue empty, so the lane is retired
         * only once nothing depends on it any more.
         */
        unsafe { ol_net_stop(native) }
        if (ObserveNetworkFences) { noteNetworkShutdownFenced() }
        if (let Some(task) <- dispatcher) {
            try {
                task.await()
            } catch (error: Exception) {
                failure = Some(error)
            } catch (error: Error) {
                fatal = Some(error)
            }
        }
        synchronized(gate) { while (preparing > 0) { gate.wait() } }
        /* A fault latched after the last drain is still a real report. */
        latchChannelFailure()
        /* Every request has retired, so every endpoint can be closed now. */
        let ids = synchronized(gate) {
            let owned = endpointIds.getOrThrow()
            endpointIds = None
            owned
        }
        for (i in 0..ids.size) {
            try {
                closeEndpoint(ids[i])
            } catch (error: Exception) {
                if (failure.isNone() && fatal.isNone()) { failure = Some(error) }
            } catch (error: Error) {
                if (failure.isNone() && fatal.isNone()) { fatal = Some(error) }
            }
        }
        let finalNativeFault: Int32 = try {
            retireNetworkDriver(native)
        } catch (error: Exception) {
            if (failure.isNone() && fatal.isNone()) { failure = Some(error) }
            0
        } catch (error: Error) {
            if (failure.isNone() && fatal.isNone()) { fatal = Some(error) }
            0
        }
        try {
            control.shutdown()
        } catch (error: Exception) {
            if (failure.isNone() && fatal.isNone()) { failure = Some(error) }
        } catch (error: Error) {
            if (failure.isNone() && fatal.isNone()) { fatal = Some(error) }
        }
        /* Channel failures precede the cleanup they triggered. Publish the
         * chosen outcome only after all resource and thread retirement. */
        synchronized(gate) {
            if (let Some(error) <- channelFailure) {
                failure = Some(error)
                fatal = None
            } else if (let Some(error) <- channelFatal) {
                failure = None
                fatal = Some(error)
            } else if (channelErrno != 0 || finalNativeFault < 0) {
                let code = if (channelErrno != 0) { channelErrno } else { -finalNativeFault }
                try {
                    if (ObserveNetworkFences) { checkNetworkStorageForQualification("report") }
                    failure = Some(networkChannelFault(code))
                    fatal = None
                } catch (error: Error) {
                    failure = None
                    fatal = Some(error)
                }
            } else if (failure.isNone() && fatal.isNone()) {
                fatal = dispatcherFatal
            }
            shutdownFailure = failure
            shutdownFatal = fatal
            shutdownDone = true
            gate.notifyAll()
        }
        if (let Some(error) <- failure) { throw error }
        if (let Some(error) <- fatal) { throw error }
    }
}

/* The engine that owns a listening descriptor. Closing it stops acquisition. */
public class LinuxTcpListener <: TcpListener {
    private let engine: LinuxNetworkEngine
    private let id: Int64
    private let local: IPSocketAddress
    private let gate = Monitor()
    private var closed = false

    init(engine: LinuxNetworkEngine, id: Int64, local: IPSocketAddress) {
        this.engine = engine
        this.id = id
        this.local = local
    }

    public prop clock: Clock { get() { engine.clock } }

    public prop localAddress: IPSocketAddress { get() { local } }

    /*
     * One accepted connection. The engine pins this endpoint identity for the
     * whole acquisition, so a concurrent `close` cannot free the handle the
     * native request still references.
     */
    public func accept(options!: IOOptions): TcpConnection {
        synchronized(gate) {
            if (closed) { throw IOException(IOErrorKind.Closed, 0) }
        }
        engine.acceptFrom(id, options)
    }

    /*
     * Closes the endpoint and returns once its descriptor and native handle are
     * really gone. A repeated call joins the same retirement instead of
     * returning while the first closer is still inside the native free; the
     * flag only stops new acquisitions.
     */
    public func close(): Unit {
        synchronized(gate) { closed = true }
        engine.closeEndpoint(id)
    }
}

/* A bound UDP socket. Each call handles exactly one datagram. */
public class LinuxDatagramSocket <: DatagramSocket {
    private let engine: LinuxNetworkEngine
    private let id: Int64
    private let local: IPSocketAddress
    private let gate = Monitor()
    private var closed = false

    init(engine: LinuxNetworkEngine, id: Int64, local: IPSocketAddress) {
        this.engine = engine
        this.id = id
        this.local = local
    }

    public prop clock: Clock { get() { engine.clock } }

    public prop localAddress: IPSocketAddress { get() { local } }

    public func sendTo(peer: IPSocketAddress, source: ByteView, options!: IOOptions): Unit {
        synchronized(gate) {
            if (closed) { throw IOException(IOErrorKind.Closed, 0) }
        }
        engine.sendDatagram(id, peer, source, options)
    }

    /*
     * `datagramBytes` is the kernel's full length, so a truncated read stays
     * distinguishable from a zero-byte datagram. On a losing stop the received
     * prefix is already in `destination` and the failure carries its amount.
     */
    public func receiveFrom(destination: Array<Byte>, options!: IOOptions): Datagram {
        synchronized(gate) {
            if (closed) { throw IOException(IOErrorKind.Closed, 0) }
        }
        engine.receiveDatagram(id, destination, options)
    }

    public func close(): Unit {
        synchronized(gate) { closed = true }
        engine.closeEndpoint(id)
    }
}
