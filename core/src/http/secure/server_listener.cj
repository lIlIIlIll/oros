package oros.http.secure

import oros.concurrent.{CancellationSource, ScopeTask, TaskScope, spawnScoped, spawnScopedAfterDrain}
import oros.http.{Http1ChunkException, Http1FramingException, Http1ParseException, Http2ServerConfiguration,
    HttpServerAdmission, HttpServerGeneration, HttpServerGenerationState}
import oros.io.{DirectStream, IOErrorKind, IOException, IOOptions}
import oros.net.{NetworkObserver, TcpListener}
import oros.time.Clock
import oros.tls.{TlsProvider, TlsServerContext}
import std.collection.{ArrayList, HashSet}
import std.deriving.Derive
import std.sync.Monitor

@Derive[Equatable]
public enum HttpServerRotationPolicy {
    | Graceful | SecurityReplacement
}

/** Counts against the original listener. A physically unconfirmed wire
 * stays in connections even after the task stopped handling requests. */
public struct HttpServerResourceSnapshot {
    public let connections: Int64
    public let activeHandlers: Int64
    public let retainedGenerations: Int64
    public let tlsGeneration: UInt64

    init(connections: Int64, activeHandlers: Int64, retainedGenerations: Int64, tlsGeneration: UInt64) {
        this.connections = connections
        this.activeHandlers = activeHandlers
        this.retainedGenerations = retainedGenerations
        this.tlsGeneration = tlsGeneration
    }
}

class ServerCredentialEpoch {
    var permit: HttpServerGeneration
    let tls: ?(TlsProvider, TlsServerContext)
    var connections: Int64 = 0
    var clearing = false

    init(permit: HttpServerGeneration, tls: ?(TlsProvider, TlsServerContext)) {
        this.permit = permit
        this.tls = tls
    }

    func release(): Unit { if (let Some((_, context)) <- tls) { context.identity.privateKey.close() } }
}

/** One explicitly bound listener. On successful construction the server owns
 * the listener and its credential snapshots; it borrows the TLS provider. */
public class HttpServer {
    private static let RetainedGenerationLimit: Int64 = 64
    private let listener: TcpListener
    private let handlers: HttpServerHandlers
    let observer: ?NetworkObserver
    let http2Configuration: Http2ServerConfiguration
    private let connectionLimit: Int64
    private let admission: HttpServerAdmission
    private let gate = Monitor()
    private let acceptStop = CancellationSource()
    private let handlerParticipants = ArrayList<HttpServerHandlerTask>()
    private let wires = ArrayList<HttpServerWire>()
    // The single accept loop holds this owner even if allocating a wire record fails.
    private var accepted: ?DirectStream = None
    private let credentials = ArrayList<ServerCredentialEpoch>()
    private var active: ServerCredentialEpoch
    private let callbackThreads = HashSet<Int64>()
    private var preparing: ?Thread = None
    private var serving: ?Thread = None
    private var stopping: ?Thread = None
    private var finishing: ?Thread = None
    private var listenerClosed = false
    private var retirementFailure: ?() -> Nothing = None
    private var listenerFailure: ?() -> Nothing = None
    private var workerFailure: ?() -> Nothing = None
    private var stopClaimed = false
    private var acceptEpoch: UInt64 = 0

    /** An optional borrowed observer receives handler start and return, not wire completion.
     * Its sink may read resourceSnapshot but must not block serving or join the current handler. */
    public init(listener: TcpListener, handlers: HttpServerHandlers,
        tls!: ?(TlsProvider, TlsServerContext) = None, maximumConnections!: Int64 = 128,
        http2Configuration!: Http2ServerConfiguration = Http2ServerConfiguration(),
        observer!: ?NetworkObserver = None) {
        this.observer = observer
        if (maximumConnections <= 0 || maximumConnections > 4096) {
            throw IllegalArgumentException("HTTP server connection limit must be in 1..4096")
        }
        this.listener = listener
        this.handlers = handlers
        this.http2Configuration = http2Configuration
        connectionLimit = maximumConnections
        admission = HttpServerAdmission(outboundLimits: http2Configuration.outboundLimits, secure: tls.isSome())
        let initial = if (let Some((provider, context)) <- tls) {
            Some((provider, prepareHttpServerContext(provider, context)))
        } else { None<(TlsProvider, TlsServerContext)> }
        active = ServerCredentialEpoch(admission.current(), initial)
        try { credentials.add(active) } catch (failure: Error) { active.release(); throw failure }
    }

    public prop clock: Clock { get() { listener.clock } }
    public func tlsGeneration(): UInt64 {
        synchronized(gate) { if (active.tls.isSome()) { active.permit.id } else { 0u64 } }
    }

    public func resourceSnapshot(): HttpServerResourceSnapshot {
        synchronized(gate) {
            let version = if (active.tls.isSome()) { active.permit.id } else { 0u64 }
            HttpServerResourceSnapshot(wires.size + (if (accepted.isSome()) { 1 } else { 0 }),
                callbackThreads.size, credentials.size, version)
        }
    }

    /** Runs the only accept loop in a caller's scope. Stopping it also seals
     * the owned listener and joins every admitted connection. */
    public func serve(options!: IOOptions = IOOptions()): Unit {
        options.checkActive(clock)
        if (TaskScope.current().isNone()) { throw IllegalStateException("HTTP serving requires an Oros task scope") }
        synchronized(gate) {
            if (stopClaimed || serving.isSome()) { throw IllegalStateException("HTTP server cannot start accepting") }
            serving = Some(Thread.currentThread)
        }
        let (reaper, operation) = try {
            let task = spawnScoped { reapWhileServing() }
            (Some(task), captureServeFailure({ => acceptLoop(options) }))
        } catch (failure: Exception) {
            (None<ScopeTask<Unit>>, captureServeFailure({ => throw failure }))
        } catch (failure: Error) {
            (None<ScopeTask<Unit>>, captureServeFailure({ => throw failure }))
        }
        let cleanup = captureServeFailure({ => stopListener() })
        let reaped = captureServeFailure({ => if (let Some(task) <- reaper) { task.await() } })
        let joined = captureServeFailure({ => joinWires(joinRunning: true) })
        let acceptedCleanup = captureServeFailure(retryAccepted)
        synchronized(gate) { serving = None; gate.notifyAll() }
        collectCredentials()
        if (let Some(raise) <- operation) { raise() }
        if (let Some(raise) <- reaped) { raise() }
        if (let Some(raise) <- cleanup) { raise() }
        if (let Some(raise) <- synchronized(gate) { listenerFailure }) { raise() }
        if (let Some(raise) <- joined) { raise() }
        if (let Some(raise) <- acceptedCleanup) { raise() }
        if (let Some(raise) <- synchronized(gate) { retirementFailure }) { raise() }
    }

    private func acceptLoop(options: IOOptions): Unit {
        options.withAdditionalCancellation(acceptStop.token, { acquisition =>
            acquisition.withStopNotifications(clock, { => synchronized(gate) { wakeAcceptLocked() } }, { =>
                while (admitAccept(acquisition)) {
                    let peer = listener.accept(options: acquisition)
                    let raw = peer.views.direct
                    let (wire, serving) = registerAcceptedWire(raw)
                    if (!serving) {
                        try { wire.retryRaw() } finally { settleJoinedWire(wire) }
                        return
                    }
                    startWire(wire, options)
                }
            })
        })
    }

    private func admitAccept(options: IOOptions): Bool {
        while (true) {
            let epoch = synchronized(gate) { acceptEpoch }
            options.checkActive(clock)
            synchronized(gate) {
                if (stopClaimed || workerFailure.isSome()) { return false }
                if (wires.size < connectionLimit) { return true }
                if (wires.all({ wire => isJoined(wire.task) })) {
                    throw IllegalStateException("HTTP server has no physically retired connection slot")
                }
                if (acceptEpoch == epoch) { gate.wait() }
            }
        }
        false
    }

    private func registerAcceptedWire(raw: DirectStream): (HttpServerWire, Bool) {
        synchronized(gate) {
            accepted = Some(raw)
            let wire = HttpServerWire(raw, active, handlers)
            wires.add(wire)
            active.connections++
            accepted = None
            (wire, !stopClaimed && workerFailure.isNone())
        }
    }

    private func startWire(wire: HttpServerWire, options: IOOptions): Unit {
        try {
            let task = spawnScopedAfterDrain({ => runWire(wire, options) }, { => markFinished(wire) })
            synchronized(gate) { wire.task = HttpServerWireTask.Running(task); wakeAcceptLocked() }
        } catch (failure: Error) {
            try { wire.raw.abort() } finally { settleJoinedWire(wire) }
            throw failure
        }
    }

    private func runWire(wire: HttpServerWire, options: IOOptions): Unit {
        synchronized(gate) { wire.owner = Some(Thread.currentThread) }
        try {
            try { wire.run(this, options) }
            catch (_: IOException) { () }
            catch (_: Http1ParseException) { () }
            catch (_: Http1FramingException) { () }
            catch (_: Http1ChunkException) { () }
        } finally {
            if (!wire.confirmed()) { wire.retryRaw() }
        }
    }

    private func markFinished(wire: HttpServerWire): Unit {
        synchronized(gate) { wire.finished = true; wakeAcceptLocked() }
    }

    private func wakeAcceptLocked(): Unit {
        acceptEpoch++
        gate.notifyAll()
    }

    private func reapWhileServing(): Unit {
        while (synchronized(gate) {
            while (!stopClaimed && !wires.any(canJoinFinishedWire)) { gate.wait() }
            !stopClaimed
        }) {
            if (let Some(raise) <- captureServeFailure({ => joinWires(joinRunning: false) })) {
                let _ = captureServeFailure(stopListener)
                raise()
            }
        }
    }

    private static func isJoined(state: HttpServerWireTask): Bool {
        if (let HttpServerWireTask.Joined <- state) { return true }
        false
    }

    private static func canJoinFinishedWire(wire: HttpServerWire): Bool {
        if (let HttpServerWireTask.Running(_) <- wire.task) { return wire.finished }
        false
    }

    private func joinWires(joinRunning!: Bool): Unit {
        if (!joinRunning && !synchronized(gate) { wires.any({ wire => wire.finished }) }) { return }
        var failure: ?() -> Nothing = None
        let candidates = synchronized(gate) { wires.toArray() }
        for (wire in candidates) {
            let state = synchronized(gate) {
                if (joinRunning || wire.finished) { wire.task } else { HttpServerWireTask.Unattached }
            }
            match (state) {
                case HttpServerWireTask.Unattached => ()
                case HttpServerWireTask.Running(owner) =>
                    let result = captureServeFailure({ => owner.await() })
                    if (failure.isNone()) { failure = result }
                    settleJoinedWire(wire, failure: result)
                case HttpServerWireTask.Joined => settleJoinedWire(wire)
            }
        }
        collectCredentials()
        if (let Some(raise) <- failure) { raise() }
    }

    private func settleJoinedWire(wire: HttpServerWire, failure!: ?() -> Nothing = None): Unit {
        let confirmed = wire.confirmed()
        synchronized(gate) {
            // Accept must not see a joined, physically retired wire still
            // charging the last slot. A failed retirement keeps its charge.
            if (workerFailure.isNone()) { workerFailure = failure }
            wire.task = HttpServerWireTask.Joined
            wire.owner = None
            wire.finished = true
            if (confirmed) {
                for (index in 0..wires.size) {
                    if (refEq(wires[index], wire)) {
                        let _ = wires.remove(at: index)
                        wire.generation.connections--
                        break
                    }
                }
            }
            wakeAcceptLocked()
        }
    }

    func withHandler<T>(permit: HttpServerGeneration, action: () -> T): T {
        let thread = Thread.currentThread.id
        synchronized(gate) {
            if (permit.state() == HttpServerGenerationState.Revoked) { throw IOException(IOErrorKind.Closed, 0) }
            callbackThreads.add(thread)
        }
        try { action() } finally { synchronized(gate) { callbackThreads.remove(thread) } }
    }

    func registerHandler(handler: HttpServerHandlerTask): Unit {
        synchronized(gate) { handlerParticipants.add(handler) }
    }

    func enterHandler(handler: HttpServerHandlerTask): Unit {
        synchronized(gate) { handler.owner = Some(Thread.currentThread.id) }
    }

    func retireHandler(handler: HttpServerHandlerTask): Unit {
        synchronized(gate) {
            for (index in 0..handlerParticipants.size) {
                if (refEq(handlerParticipants[index], handler)) {
                    let _ = handlerParticipants.remove(at: index)
                    break
                }
            }
        }
    }

    /** Prepares without touching the listener, then publishes and stops old
     * admission. The returned generation does not imply old scopes joined. */
    public func rotateTls(candidate: TlsServerContext,
        policy!: HttpServerRotationPolicy = HttpServerRotationPolicy.Graceful): UInt64 {
        checkJoinCaller()
        if (TaskScope.current().isNone()) { return spawnScoped { rotateOwned(candidate, policy) }.await() }
        rotateOwned(candidate, policy)
    }

    private func rotateOwned(candidate: TlsServerContext, policy: HttpServerRotationPolicy): UInt64 {
        collectCredentials()
        let (provider, expected) = synchronized(gate) { reserveReplacement() }
        let result = try { prepareAndPublish(provider, expected, candidate, policy) }
            finally { synchronized(gate) { preparing = None; gate.notifyAll() } }
        collectCredentials()
        result
    }

    private func reserveReplacement(): (TlsProvider, HttpServerGeneration) {
        if (stopClaimed || workerFailure.isSome() || preparing.isSome()) {
            throw IllegalStateException("HTTP server cannot prepare a TLS replacement")
        }
        let (provider, _) = active.tls.getOrThrow({ => IllegalStateException("a cleartext listener cannot rotate TLS") })
        if (credentials.size >= RetainedGenerationLimit) {
            throw IllegalStateException("HTTP server retained generation limit reached")
        }
        preparing = Some(Thread.currentThread)
        (provider, active.permit)
    }

    private func prepareAndPublish(provider: TlsProvider, expected: HttpServerGeneration, candidate: TlsServerContext,
        policy: HttpServerRotationPolicy): UInt64 {
        let prepared = ServerCredentialEpoch(expected, Some((provider, prepareHttpServerContext(provider, candidate))))
        let targets = try {
            synchronized(gate) {
                if (stopClaimed || workerFailure.isSome()) {
                    throw IllegalStateException("HTTP server closed before TLS publication")
                }
                let targets = wires.toArray()
                credentials.add(prepared)
                try { prepared.permit = admission.publish(expected.id, security: policy == HttpServerRotationPolicy.SecurityReplacement) }
                catch (failure: Exception) { let _ = credentials.remove(at: credentials.size - 1); throw failure }
                active = prepared
                targets
            }
        } catch (failure: Exception) { prepared.release(); throw failure }
          catch (failure: Error) { prepared.release(); throw failure }
        let cleanup = captureServeFailure({ => wakeConnections(targets) })
        if (cleanup.isSome()) {
            synchronized(gate) { if (retirementFailure.isNone()) { retirementFailure = cleanup } }
        }
        prepared.permit.id
    }

    private func collectCredentials(): Unit {
        while (true) {
            let next: ?ServerCredentialEpoch = synchronized(gate) {
                var result: ?ServerCredentialEpoch = None
                for (key in credentials) {
                    if (!key.clearing && key.connections == 0 && (stopClaimed || !refEq(key, active))) {
                        key.clearing = true
                        result = Some(key)
                        break
                    }
                }
                result
            }
            if (let Some(key) <- next) {
                key.release()
                synchronized(gate) {
                    for (index in 0..credentials.size) {
                        if (refEq(credentials[index], key)) { let _ = credentials.remove(at: index); break }
                    }
                    gate.notifyAll()
                }
            } else { return }
        }
    }

    private func wakeConnections(targets: Array<HttpServerWire>): Unit {
        var failure: ?() -> Nothing = None
        for (wire in targets) {
            let next = captureServeFailure(wire.applyFence)
            if (failure.isNone()) { failure = next }
        }
        if (let Some(raise) <- failure) { raise() }
    }

    private func stopListener(): Unit {
        let targets = synchronized(gate) {
            if (stopClaimed) { return }
            let records = wires.toArray()
            stopClaimed = true
            stopping = Some(Thread.currentThread)
            admission.revoke()
            wakeAcceptLocked()
            records
        }
        let terminal = captureServeFailure(listener.close)
        // A refused listener close need not wake a pending accept. Its
        // original result must still settle before the serving task can join.
        if (terminal.isSome()) { let _ = captureServeFailure(acceptStop.cancel) }
        let wake = captureServeFailure({ => wakeConnections(targets) })
        synchronized(gate) {
            listenerClosed = terminal.isNone()
            listenerFailure = terminal
            if (retirementFailure.isNone()) { retirementFailure = wake }
            stopping = None
            gate.notifyAll()
        }
    }

    /** Closes the listener and joins the original serving task and all its
     * exchanges. A callback may not join itself. */
    public func close(): Unit {
        checkJoinCaller()
        if (TaskScope.current().isNone()) { spawnScoped { closeOwned() }.await(); return }
        closeOwned()
    }

    private func closeOwned(): Unit {
        stopListener()
        synchronized(gate) {
            while (serving.isSome() || preparing.isSome() || stopping.isSome() || finishing.isSome()) { gate.wait() }
            finishing = Some(Thread.currentThread)
        }
        try { finishClose() }
        finally { synchronized(gate) { finishing = None; gate.notifyAll() } }
    }

    private func finishClose(): Unit {
        let joined = captureServeFailure({ => joinWires(joinRunning: true) })
        let retried = captureServeFailure(retryUnconfirmedWires)
        let settled = captureServeFailure({ => joinWires(joinRunning: true) })
        synchronized(gate) {
            for (result in [joined, retried, settled]) {
                if (retirementFailure.isNone()) { retirementFailure = result }
            }
        }
        collectCredentials()
        let terminal = synchronized(gate) {
            while (credentials.any({ credential => credential.clearing })) { gate.wait() }
            if (listenerFailure.isSome()) { listenerFailure }
            else if (workerFailure.isSome()) { workerFailure }
            else if (retirementFailure.isSome()) { retirementFailure }
            else {
                if (!listenerClosed || accepted.isSome() || wires.size != 0 || credentials.size != 0) {
                    throw IllegalStateException("HTTP server physical retirement is still unconfirmed")
                }
                None<() -> Nothing>
            }
        }
        if (let Some(raise) <- terminal) { raise() }
    }

    private func checkJoinCaller(): Unit {
        let thread = Thread.currentThread.id
        let candidates = synchronized(gate) {
            checkParticipantLocked(thread)
            wires.toArray()
        }
        for (wire in candidates) { wire.checkProtocolJoin() }
    }

    private func checkParticipantLocked(thread: Int64): Unit {
        if (callbackThreads.contains(thread) || isServerThread(serving, thread) ||
            isServerThread(preparing, thread) || isServerThread(stopping, thread) || isServerThread(finishing, thread)) {
            throw IllegalStateException("HTTP server participant cannot join itself")
        }
        for (wire in wires) {
            if (isServerThread(wire.owner, thread)) { throw IllegalStateException("HTTP wire cannot join itself") }
        }
        for (handler in handlerParticipants) {
            if (handler.owner == Some(thread)) { throw IllegalStateException("HTTP handler cannot join itself") }
        }
    }

    private func retryUnconfirmedWires(): Unit {
        var failure = captureServeFailure(retryAccepted)
        let remaining = synchronized(gate) { wires.toArray() }
        for (wire in remaining) {
            if (wire.confirmed()) { continue }
            let result = captureServeFailure(wire.retryRaw)
            if (failure.isNone()) { failure = result }
        }
        if (let Some(raise) <- failure) { raise() }
    }

    private func retryAccepted(): Unit {
        if (let Some(raw) <- synchronized(gate) { accepted }) {
            try { if (!raw.endpointRetirementConfirmed()) { raw.abort() } }
            finally {
                if (raw.endpointRetirementConfirmed()) { synchronized(gate) { accepted = None } }
            }
        }
    }
}

private func isServerThread(owner: ?Thread, thread: Int64): Bool {
    if (let Some(participant) <- owner) { return participant.id == thread }
    false
}
