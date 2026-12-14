/* Protocol leases share the origin admission queue with HTTP/1. They
 * never own TCP I/O slots or clone the connection's stream registry. */
package oros.http

import std.collection.ArrayList
import std.deriving.Derive
import std.sync.Monitor
import oros.concurrent.{CancellationPublication, CancellationSource, CancellationToken, TaskScope, spawnScoped,
    spawnScopedAfterDrain}
import std.sync.AtomicBool
import oros.http.h2.{Http2ConnectionRole, Http2Limits}
import oros.io.{DirectResource, IOErrorKind, IOException, IOOptions}
import oros.net.{NetworkStage, Resolver}
import oros.time.{Clock, MonotonicInstant}

public class Http2PoolPolicy {
    public let maximumConnections: Int64
    public let maximumConnectionsPerOrigin: Int64
    public let maximumWaiters: Int64
    public let idleTimeout: Duration
    public let connectionLifetime: Duration
    public let outboundLimits: Http2OutboundLimits

    public init(maximumConnections!: Int64 = 128, maximumConnectionsPerOrigin!: Int64 = 16,
        maximumWaiters!: Int64 = 256, idleTimeout!: Duration = 90 * Duration.second,
        connectionLifetime!: Duration = 600 * Duration.second,
        outboundLimits!: Http2OutboundLimits = Http2OutboundLimits()) {
        if (maximumConnections < 1 || maximumConnections > 65536 || maximumConnectionsPerOrigin < 1 ||
            maximumConnectionsPerOrigin > maximumConnections || maximumWaiters < 0 || maximumWaiters > 65536 ||
            idleTimeout <= Duration.Zero || connectionLifetime <= Duration.Zero) {
            throw IllegalArgumentException("Invalid HTTP/2 pool limits")
        }
        this.maximumConnections = maximumConnections
        this.maximumConnectionsPerOrigin = maximumConnectionsPerOrigin
        this.maximumWaiters = maximumWaiters
        this.idleTimeout = idleTimeout
        this.connectionLifetime = connectionLifetime
        this.outboundLimits = outboundLimits
    }
}

public struct Http2PoolSnapshot {
    public let connecting: Int64
    public let reusable: Int64
    public let draining: Int64
    public let quarantined: Int64
    public let streamLeases: Int64
    public let availableStreams: Int64
    public let waiting: Int64

    init(connecting: Int64, reusable: Int64, draining: Int64, quarantined: Int64,
        streamLeases: Int64, availableStreams: Int64, waiting: Int64) {
        this.connecting = connecting
        this.reusable = reusable
        this.draining = draining
        this.quarantined = quarantined
        this.streamLeases = streamLeases
        this.availableStreams = availableStreams
        this.waiting = waiting
    }
}

private enum Http2PoolPhase {
    | Opening
    | Serving
    | Disposing
    | Quarantined
}

private enum PooledHttpTransport {
    | Unbound
    | Http1(HttpClientConnection)
    | Http2(Http2Connection)
}

private class PooledHttp2 {
    let origin: HttpOrigin
    let epoch: HttpRequestEpoch
    let born: MonotonicInstant
    let reusable: Bool
    var phase = Http2PoolPhase.Opening
    var claimant: ?Thread = Some(Thread.currentThread)
    var wire: ?DirectResource = None
    var intermediate: ?HttpAssemblyRetirement = None
    // The opening owns this view across every notification-detach boundary.
    var openingView: ?Http2Stream = None
    var transport = PooledHttpTransport.Unbound
    var refreshGeneration: UInt64 = 0
    var streamSlots: ?Int64 = None
    var replacement: ?PooledHttp2 = None
    var leases: Int64 = 1
    var idleSince: ?MonotonicInstant = None
    var yielding = false
    // Only the owner that claims dispatch can enqueue the pool drain. The
    // connection, not this claim, records whether its writer accepted it.
    var drainDispatched = false
    var firstHeadersCommitted = false
    var abortDispatched = false
    // A security publication selected this physical slot. The marker, not the
    // pool-wide generation latch, is what a deferred worker samples, so a
    // TLS/DNS replacement reaches a worker already inside disposal.
    var securitySelected = false
    var pinsReturned = false

    prop resolverEpoch: HttpResolverEpoch { get() { epoch.dns } }

    init(origin: HttpOrigin, epoch: HttpRequestEpoch, born: MonotonicInstant, reusable: Bool) {
        this.origin = origin
        this.epoch = epoch
        this.born = born
        this.reusable = reusable
    }

    func http2(): Http2Connection {
        if (let PooledHttpTransport.Http2(connection) <- transport) { return connection }
        throw IllegalStateException("physical HTTP slot does not own HTTP/2")
    }

    func expired(now: MonotonicInstant, policy: Http2PoolPolicy): Bool {
        if (now - born >= policy.connectionLifetime) { return true }
        if (let Some(idle) <- idleSince && leases == 0) { now - idle >= policy.idleTimeout } else { false }
    }
}

private enum Http2PoolPlan {
    | Dial(PooledHttp2)
    | Open(PooledHttp2)
    | Reclaim(PooledHttp2, PooledHttp2)
}

private enum Http2PoolChoice {
    | Dial
    | Open(PooledHttp2)
    | Reclaim(PooledHttp2)
}

private class Http2PoolWaiter <: HttpPoolWaiter<Http2PoolPlan> {
    let fresh: Bool
    let epoch: HttpRequestEpoch
    prop resolverEpoch: HttpResolverEpoch { get() { epoch.dns } }
    init(origin: HttpOrigin, epoch: HttpRequestEpoch, fresh: Bool) {
        super(origin)
        this.epoch = epoch
        this.fresh = fresh
    }
}

/* Accepting admits new starts; Draining refuses starts but delivers work that
 * already won one; Revoking additionally denies delivery. Escalation is one
 * way, and the latch changes eligibility, never physical accounting. */
@Derive[Equatable]
private enum Http2Generation { | Accepting | Draining | Revoking }

private enum Http2GenerationAction { | None | Drain | Revoke }

/* One selective configuration cutover over the existing roster. Targets are
 * claimed under the pool gate; their retirement and stop delivery run outside. */
private class Http2ConfigurationRevocation {
    let cohort: HttpConfigurationCohort
    let ticket: CancellationPublication
    let boundary: String
    let finishLocked: () -> Unit

    init(cohort: HttpConfigurationCohort, boundary: String, finishLocked!: () -> Unit = { => () }) {
        this.cohort = cohort
        this.ticket = cohort.preparePublication()
        this.boundary = boundary
        this.finishLocked = finishLocked
    }
}

private enum Http2SelectionAction { | Claim | Escalate | Skip }

private class Http2ConfigurationCutover {
    let selects: (HttpRequestEpoch) -> Bool
    let seals: (Http2PoolWaiter) -> Bool
    let install: () -> Unit
    let revocation: ?Http2ConfigurationRevocation
    let security: Bool
    let targets = ArrayList<PooledHttp2>()

    init(selects: (HttpRequestEpoch) -> Bool, seals: (Http2PoolWaiter) -> Bool, install: () -> Unit,
        revocation: ?Http2ConfigurationRevocation, security: Bool) {
        this.selects = selects
        this.seals = seals
        this.install = install
        this.revocation = revocation
        this.security = security
    }
}

// Pool gate publishes completion only after the terminal worker's scope drains.
private class Http2DnsDisposal {
    var retired = false
    var finished = false
    var failure: ?() -> Nothing = None
}

private class Http2DisposalAttempt {
    var beforeTerminal = false
    func beginTerminal(): Unit { beforeTerminal = false }
}

/* One settled application view of the current generation. The record outlives
 * the connection's stream-registry entry, so a fully received unread body
 * stays reachable for revocation after wire detachment. */
private class Http2PooledView {
    let stream: Http2Stream
    let epoch: HttpRequestEpoch
    var published = false

    init(stream: Http2Stream, epoch: HttpRequestEpoch) {
        this.stream = stream
        this.epoch = epoch
    }
}

/* The pair's immutable stop set for one attempt. Wake forwarding only serves
 * existing waits; admission reads the original authorities at the commit. */
private func epochFence(epoch: HttpRequestEpoch, pool!: ?AtomicBool = None): HttpConfigurationFence {
    HttpConfigurationFence(pool, Some(epoch.dns.cohort.token),
        tls: epoch.tls.map { security => security.cohort.token })
}

/* A sealed member denies a *new* start, reuse or retry. Completion of a start
 * that already won a graceful permit is not a new start. */
private func requireEpochAdmission(epoch: HttpRequestEpoch): Unit {
    if (epoch.dns.sealed) { throw HttpResolverLegSealed() }
    if (let Some(security) <- epoch.tls) {
        if (security.sealed) { throw HttpResolverLegSealed() }
    }
}

/* Final handoff authority. Only an actual security stop denies an already
 * committed response or stream; a graceful generation may finish delivering. */
private func requireEpochDelivery(epoch: HttpRequestEpoch): Unit { epoch.requireUnrevoked() }

/** Owns HTTP/2 prior-knowledge connections over the supplied Direct TCP
 * assembly. An opened stream is one lease, released by closing that view.
 * A stream lease never transfers ownership of its shared connection. */
public class Http2Client <: DirectResource {
    private let clockSource: Clock
    private let resolverEpochs: HttpResolverEpochs
    private let tlsEpochs: ?HttpClientTlsEpochs
    private let policy: Http2PoolPolicy
    private let limits: Http2Limits
    private let connectionLimits: Http2ConnectionLimits
    private let healthPolicy: ?Http2HealthPolicy
    private let outboundLedger: Http2OutboundLedger
    private let gate = Monitor()
    private let entries = ArrayList<PooledHttp2>()
    private let admission = HttpAdmissionQueue<Http2PoolWaiter, Http2PoolPlan>()
    private let lifetime = CancellationSource()
    private var retiring = false
    private var rosterVersion: UInt64 = 0
    private var notifying: ?Thread = None
    private var closed = false
    private var yielding: ?(Http2PoolWaiter, PooledHttp2) = None
    // One-way generation latch. `generationRevoked` is the lock-free cell read
    // by every settled H2 view and by adaptive H1 body reads.
    private var generation = Http2Generation.Accepting
    private let generationRevoked = AtomicBool(false)
    private var generationReceipt: ?HttpPoolRetirement = None
    private var generationRetired = false
    private var generationNotifier: ?Thread = None
    private var generationWakeEpoch: UInt64 = 0
    private let pooledViews = ArrayList<Http2PooledView>()
    // Fixed by offline preparation; None for a route-only pool without TLS.
    private var generationRole: ?HttpClientSecurityRole = None

    public init(route: HttpRoute, policy!: Http2PoolPolicy = Http2PoolPolicy(),
        connectionLimits!: Http2ConnectionLimits = Http2ConnectionLimits(),
        healthPolicy!: ?Http2HealthPolicy = None) {
        clockSource = route.clock
        resolverEpochs = HttpResolverEpochs(route, guardDial: true)
        tlsEpochs = None
        this.policy = policy
        this.connectionLimits = connectionLimits
        this.healthPolicy = healthPolicy
        limits = Http2Limits()
        outboundLedger = Http2OutboundLedger(policy.outboundLimits)
    }

    /** Admits one offline-prepared strict HTTP/2 binding. The same pool, gate
     * and physical roster serve later generations; only its TLS ledger and the
     * accepted role differ. The route must expose managed TCP, not TLS. */
    public init(route: HttpRoute, security: HttpClientSecurityBinding,
        policy!: Http2PoolPolicy = Http2PoolPolicy(),
        connectionLimits!: Http2ConnectionLimits = Http2ConnectionLimits(),
        healthPolicy!: ?Http2HealthPolicy = None) {
        this(route, security, HttpClientSecurityRole.Http2, policy: policy, connectionLimits: connectionLimits,
            healthPolicy: healthPolicy)
    }

    /* Strict H2 or adaptive initial admission. The same pool, gate and
     * physical roster serve the prepared generations; only its TLS ledger and
     * accepted offline role differ. The route must expose managed TCP. */
    init(route: HttpRoute, security: HttpClientSecurityBinding, role: HttpClientSecurityRole,
        policy!: Http2PoolPolicy = Http2PoolPolicy(),
        connectionLimits!: Http2ConnectionLimits = Http2ConnectionLimits(),
        healthPolicy!: ?Http2HealthPolicy = None) {
        if (role == HttpClientSecurityRole.Http1) {
            throw IllegalArgumentException("A strict HTTP/2 pool requires HTTP/2 prepared security")
        }
        route.checkPreparedTlsTransport()
        clockSource = route.clock
        resolverEpochs = HttpResolverEpochs(route, guardDial: true)
        tlsEpochs = Some(HttpClientTlsEpochs.prepared(security, role: role))
        this.policy = policy
        this.connectionLimits = connectionLimits
        this.healthPolicy = healthPolicy
        limits = Http2Limits()
        outboundLedger = Http2OutboundLedger(policy.outboundLimits)
        generationRole = Some(role)
    }

    @When[test]
    internal func awaitWaitersForTest(minimum: Int64): Unit {
        synchronized(gate) { while (admission.queuedCount() < minimum) { gate.wait() } }
    }

    @When[test]
    internal func awaitCloseClaimForTest(): Unit {
        synchronized(gate) { while (!closed) { gate.wait() } }
    }

    public prop clock: Clock { get() { clockSource } }
    public func isClosed(): Bool { synchronized(gate) { closed && entries.isEmpty() } }

    public func openRequest(url: String, method: String, regular!: Array<(String, String)> = [],
        endStreamOnHeaders!: Bool = false, options!: IOOptions = IOOptions()): Http2Stream {
        options.checkActive(clock)
        if (method == "CONNECT") { throw IllegalArgumentException("use Http2Client.connect for a logical tunnel") }
        let origin = HttpOrigin.parse(url)
        let scheme = if (origin.isSecure) { "https" } else { "http" }
        let fields = encodeHttp2RequestFields(method, scheme, origin.authority, origin.requestTarget,
            h2EndToEndFields(regular))
        openPrepared(origin, Http2OutgoingRequest(method, fields, endStreamOnHeaders), options)
    }

    /** Completes one exchange through final response headers before handing off
     * the stream. The optional policy never retries an exposed stream. */
    public func request(url: String, request: Http1ClientRequest, options!: IOOptions = IOOptions(),
        retry!: ?HttpRetryPolicy = None): Http2Stream {
        let origin = HttpOrigin.parse(url)
        options.checkActive(clock)
        checkCompleteRequest(request)
        let prepared = adaptiveH2Request(origin, request)
        withResolverPlan(origin, { epoch => requestOnResolver(origin, epoch, request, prepared, options, retry) })
    }

    private func requestOnResolver(origin: HttpOrigin, epoch: HttpRequestEpoch, request: Http1ClientRequest,
        prepared: Http2OutgoingRequest, options: IOOptions, retry: ?HttpRetryPolicy): Http2Stream {
        let attempts = if (let Some(policy) <- retry && policy.permits(request)) { policy.maximumAttempts } else { 1 }
        var original: ?Exception = None
        for (attempt in 1..=attempts) {
            let opening = if (attempt < attempts) { Some(Http1AttemptEvidence()) } else { None<Http1AttemptEvidence> }
            let stream = try { openOnResolver(origin, epoch, prepared, options, evidence: opening) }
                catch (failure: HttpResolverLegSealed) { throw original.getOrDefault({ => failure }) }
                catch (failure: Exception) {
                    if (let Some(evidence) <- opening && retryableOpeningFailure(failure, evidence) &&
                        canRetryExchange(options, epoch)) {
                        original = Some(failure)
                        continue
                    }
                    throw failure
                }
            match (completeH2Exchange(stream, request.body, options, { => authorizeCompleteDelivery(epoch, options) },
                headersTimeout: request.timeouts.cap(NetworkStage.ResponseHeaders),
                duringWriteWake: { action => duringUploadWake(epoch, action) })) {
                case Http2CompleteAttempt.Response(response) => return response
                case Http2CompleteAttempt.Excluded(error) =>
                    if (attempt == attempts || !canRetryExchange(options, epoch)) { throw error }
                    original = Some(error)
            }
        }
        throw IllegalStateException("unreachable HTTP/2 retry limit")
    }

    func canRetryExchange(options: IOOptions, epoch: HttpRequestEpoch): Bool {
        if (!synchronized(gate) {
            !closed && !retiring && generation == Http2Generation.Accepting && !epoch.sealed && !epoch.revoked
        }) { return false }
        retryBudgetActive(options, clock)
    }

    /* Captures both authorities together before proxy authorization. A plain
     * request has no TLS epoch; strict h2c therefore carries None. */
    internal func withResolverPlan<T>(origin: HttpOrigin, body: (HttpRequestEpoch) -> T): T {
        let thread = Thread.currentThread.id
        let epoch = synchronized(gate) {
            requireResolverPublicationLocked()
            let dns = resolverEpochs.forOrigin(origin)
            // HTTPS over a proxy still authenticates the target through the
            // tunnel; the proxy leg never carries its own TLS generation.
            let security = if (let Some(ledger) <- tlsEpochs && origin.isSecure) {
                ledger.current
            } else { None<HttpClientTlsEpoch> }
            let pair = HttpRequestEpoch(dns, security)
            beginPlanningLocked(pair, thread)
            pair
        }
        try { return body(epoch) }
        finally {
            synchronized(gate) { endPlanningLocked(epoch, thread); gate.notifyAll() }
            if (epoch.tls.isSome()) { releaseReadyTls() }
        }
    }

    private func beginPlanningLocked(epoch: HttpRequestEpoch, thread: Int64): Unit {
        epoch.dns.beginPlanning(thread)
        try {
            if (let Some(security) <- epoch.tls) { security.beginPlanning(thread) }
        } catch (failure: Error) { resolverEpochs.endPlanning(epoch.dns, thread); throw failure }
    }

    private func endPlanningLocked(epoch: HttpRequestEpoch, thread: Int64): Unit {
        resolverEpochs.endPlanning(epoch.dns, thread)
        if (let Some(security) <- epoch.tls) { security.endPlanning(thread) }
    }

    /* A sealed generation keeps its physical charge until the real terminal.
     * Only an already sealed and unpinned TLS ledger entry can be retired. */
    func releaseReadyTls(): Unit {
        let ledger = match (tlsEpochs) {
            case Some(value) => value
            case None => return
        }
        let thread = Thread.currentThread.id
        while (true) {
            let next = synchronized(gate) {
                if (generation == Http2Generation.Draining) { ledger.sealUnpinnedCurrent() }
                ledger.claimReady(thread)
            }
            if (let Some(epoch) <- next) {
                let failure = captureHttpRetirementFailure(epoch.binding.retire)
                synchronized(gate) { ledger.settle(epoch, failure); gate.notifyAll() }
            } else { return }
        }
    }

    /** Opens a tunnel via this connection origin without transferring its TCP owner. */
    public func connect(url: String, target: Http2ConnectTarget, regular!: Array<(String, String)> = [],
        options!: IOOptions = IOOptions()): Http2ConnectResult {
        options.checkActive(clock)
        let origin = HttpOrigin.parse(url)
        let toProxy = if (let Http2ConnectTarget.Authority(_) <- target) { true } else { false }
        let request = http2ConnectRequest(target, h2EndToEndFields(regular, logicalProxy: toProxy), route: Some(origin))
        awaitHttp2Connect(openPrepared(origin, request, options), options)
    }

    func openPrepared(origin: HttpOrigin, request: Http2OutgoingRequest, options: IOOptions): Http2Stream {
        withResolverPlan(origin, { epoch => openOnResolver(origin, epoch, request, options) })
    }

    private func openOnResolver(origin: HttpOrigin, epoch: HttpRequestEpoch, request: Http2OutgoingRequest,
        options: IOOptions, evidence!: ?Http1AttemptEvidence = None): Http2Stream {
        let fence = epochFence(epoch, pool: generationRevoked)
        let proxy = planHttp2Proxy(epoch, origin, fence)
        // Admission is decided on the captured pair, after proxy authorization
        // and before any queue wait: a TLS seal must deny a new start even when
        // the shared DNS stop is still open.
        synchronized(gate) { requireGenerationStartLocked(); requireEpochAdmission(epoch) }
        options.checkActive(clock)
        let fresh = if (let Some(selected) <- proxy) { !selected.allowReuse } else { false }
        while (true) {
            match (acquire(origin, epoch, fresh, options)) {
                case Http2PoolPlan.Dial(entry) =>
                    gateGrantedStart(Http2PoolPlan.Dial(entry), epoch)
                    return openFirst(entry, request, proxy, options, evidence, fence)
                case Http2PoolPlan.Open(entry) =>
                    if (let Some(view) <- openExisting(entry, request, options, fence)) { return view }
                case Http2PoolPlan.Reclaim(old, replacement) =>
                    gateGrantedStart(Http2PoolPlan.Reclaim(old, replacement), epoch)
                    dispose(old, graceful: true, replacement: Some(replacement), options: options)
                    return openFirst(replacement, request, proxy, options, evidence, fence)
            }
        }
        throw IllegalStateException("unreachable HTTP/2 pool acquisition")
    }

    /* A prepared TLS generation owns the tunnel decision: the route carries no
     * preconfigured security assembly, so the plain proxy plan applies and the
     * binding decides the wire. A legacy h2 route keeps its own planner. */
    private func planHttp2Proxy(epoch: HttpRequestEpoch, origin: HttpOrigin, fence: HttpConfigurationFence):
        ?Http1ProxyRequest {
        let route = epoch.openingRoute
        if (epoch.tls.isSome()) {
            // The supplied-wire bridge attaches its own fence to the CONNECT.
            return route.planProxy(origin)
        }
        route.planHttp2Proxy(origin, openingFence: Some(fence))
    }

    private func planAdaptiveProxy(epoch: HttpRequestEpoch, origin: HttpOrigin, options: IOOptions):
        ?Http1ProxyRequest {
        if (epoch.tls.isSome()) { return epoch.openingRoute.planProxy(origin) }
        epoch.openingRoute.planAdaptiveProtocol(origin, options)
    }

    /* A granted plan that lost the generation seal never starts: its owner
     * returns the untouched charge and no dial or HEADERS follows. Both the
     * pool latch and the captured pair are read at the grant itself. */
    private func gateGrantedStart(plan: Http2PoolPlan, epoch: HttpRequestEpoch): Unit {
        try {
            // The observation point is the grant itself: a seal that wins
            // here must deny the start, not merely the later publication.
            observeGrantedStart()
            synchronized(gate) {
                requireGenerationStartLocked()
                requireEpochAdmission(epoch)
                epoch.requireUnrevoked()
            }
        }
        catch (failure: Exception) { returnUnobserved(Some(plan)); throw failure }
        catch (failure: Error) { returnUnobserved(Some(plan)); throw failure }
    }

    func requestAuthenticated(origin: HttpOrigin, epoch: HttpRequestEpoch, request: Http1ClientRequest,
        options: IOOptions, evidence!: ?HttpAdaptiveRetryEvidence = None): HttpAdaptiveResponse {
        let fence = epochFence(epoch, pool: generationRevoked)
        requireResolverStart(epoch.dns, options)
        let proxy = planAdaptiveProxy(epoch, origin, options)
        synchronized(gate) { requireGenerationStartLocked(); requireEpochAdmission(epoch) }
        let fresh = if (let Some(selected) <- proxy) { !selected.allowReuse } else { false }
        while (true) {
            match (acquire(origin, epoch, fresh, options)) {
                case Http2PoolPlan.Dial(entry) =>
                    gateGrantedStart(Http2PoolPlan.Dial(entry), epoch)
                    return openAdaptive(entry, request, proxy, options, evidence, fence)
                case Http2PoolPlan.Reclaim(old, entry) =>
                    gateGrantedStart(Http2PoolPlan.Reclaim(old, entry), epoch)
                    dispose(old, graceful: true, replacement: Some(entry), options: options)
                    return openAdaptive(entry, request, proxy, options, evidence, fence)
                case Http2PoolPlan.Open(entry) =>
                    if (let PooledHttpTransport.Http1(connection) <- entry.transport) {
                        gateGrantedStart(Http2PoolPlan.Open(entry), epoch)
                        return exchangeHttp1(entry, connection, origin, request, options, evidence, fence)
                    }
                    let prepared = try { adaptiveH2Request(origin, request) }
                        catch (failure: Exception) { returnUnobserved(Some(Http2PoolPlan.Open(entry))); throw failure }
                        catch (failure: Error) { returnUnobserved(Some(Http2PoolPlan.Open(entry))); throw failure }
                    if (let Some(view) <- openExisting(entry, prepared, options, fence)) {
                        return completeAdaptiveStream(view, epoch, request, options, evidence)
                    }
            }
        }
        throw IllegalStateException("unreachable adaptive pool acquisition")
    }

    private func acquireAdaptiveWire(entry: PooledHttp2, proxy: ?Http1ProxyRequest, options: IOOptions,
        evidence: ?HttpAdaptiveRetryEvidence, fence: HttpConfigurationFence): HttpAuthenticatedSelection {
        options.withAdditionalCancellation(lifetime.token, { outer => fence.withWake(outer, { active =>
            active.checkActive(clock)
            // A prepared opening keeps its TCP race witness so an unconfirmed
            // losing dial cannot be refunded as if nothing had been charged.
            let receipt = HttpAssemblyRetirement(trackOpeningAbort: true, trackTcp: true)
            synchronized(gate) {
                if (closed || generation == Http2Generation.Revoking) { throw IOException(IOErrorKind.Closed, 0) }
                entry.intermediate = Some(receipt)
            }
            let route = entry.epoch.openingRoute
            let selection = if (let Some(security) <- entry.epoch.tls) {
                let opening = HttpPreparedTlsOpening(security, receipt, fence)
                route.selectPreparedTls(entry.origin, active, proxy, opening, HttpLimits(), 8192)
            } else {
                route.selectPreparedProtocol(entry.origin, proxy, receipt, active,
                    evidence: evidence.map { it => it.http1 })
            }
            receipt.finishOpening()
            selection
        }) })
    }

    private func openAdaptive(entry: PooledHttp2, request: Http1ClientRequest, proxy: ?Http1ProxyRequest,
        options: IOOptions, evidence: ?HttpAdaptiveRetryEvidence, fence: HttpConfigurationFence): HttpAdaptiveResponse {
        let selection = try { acquireAdaptiveWire(entry, proxy, options, evidence, fence) }
            catch (failure: Exception) {
                let retired = abandonOpening(entry)
                if (retired && let Some(attempt) <- evidence) { attempt.settledOpening() }
                throw failure
            }
            catch (failure: Error) { let _ = abandonOpening(entry); throw failure }
        match (selection) {
            case HttpAuthenticatedSelection.Http1(duplex) =>
                let connection = try { HttpClientConnection(entry.origin, duplex) }
                    catch (failure: Exception) { let _ = abandonOpening(entry); throw failure }
                    catch (failure: Error) { let _ = abandonOpening(entry); throw failure }
                synchronized(gate) {
                    entry.transport = PooledHttpTransport.Http1(connection)
                    rosterVersion++
                }
                exchangeHttp1(entry, connection, entry.origin, request, options, evidence, fence)
            case HttpAuthenticatedSelection.Http2(duplex) =>
                let stream = try {
                    let prepared = adaptiveH2Request(entry.origin, request)
                    let opened = options.withAdditionalCancellation(lifetime.token,
                        { outer => fence.withWake(outer, { active =>
                            startFirst(entry, duplex, prepared, active, proxy, options.token, fence) }) })
                    settle(entry, opened, options)
                    opened
                } catch (failure: Exception) { let _ = abandonOpening(entry); throw failure }
                  catch (failure: Error) { let _ = abandonOpening(entry); throw failure }
                completeAdaptiveStream(stream, entry.epoch, request, options, evidence)
        }
    }

    private func completeAdaptiveStream(stream: Http2Stream, epoch: HttpRequestEpoch, request: Http1ClientRequest,
        options: IOOptions, evidence: ?HttpAdaptiveRetryEvidence): HttpAdaptiveResponse {
        finishAdaptiveH2Exchange(stream, request.body, options, { => authorizeCompleteDelivery(epoch, options) },
            evidence: evidence, headersTimeout: request.timeouts.cap(NetworkStage.ResponseHeaders),
            duringWriteWake: { action => duringUploadWake(epoch, action) })
    }

    private func duringUploadWake(epoch: HttpRequestEpoch, action: () -> Unit): Unit {
        // The uploading request retains its plan until this synchronous callback returns.
        let thread = Thread.currentThread.id
        synchronized(gate) { beginPlanningLocked(epoch, thread) }
        try { action() }
        finally { synchronized(gate) { endPlanningLocked(epoch, thread) } }
    }

    private func authorizeCompleteDelivery(epoch: HttpRequestEpoch, options: IOOptions): Unit {
        options.checkActive(clock)
        synchronized(gate) {
            if (options.token.isCancellationRequested) { throw IOException(IOErrorKind.Cancelled, 0) }
            if (closed || generation == Http2Generation.Revoking) { throw IOException(IOErrorKind.Closed, 0) }
            requireEpochDelivery(epoch)
        }
    }

    private func exchangeHttp1(entry: PooledHttp2, connection: HttpClientConnection, target: HttpOrigin,
        request: Http1ClientRequest, options: IOOptions, evidence: ?HttpAdaptiveRetryEvidence,
        fence: HttpConfigurationFence): HttpAdaptiveResponse {
        let checkoutPair = entry.epoch
        let checkout = try {
            HttpAdaptiveH1Checkout(connection, { caller => authorizeHttp1(entry, caller) },
                HttpAdaptiveH1Retirement({ released => returnHttp1(entry, connection, released) },
                    Http2EpochRelease(gate, resolverEpochs, checkoutPair, { => releaseReadyTls() })),
                { => leaveHttp1(entry) }, { => drainHttp1(entry) }, fence)
        } catch (failure: Error) { let _ = abandonOpening(entry); throw failure }
        try {
            let result = options.withAdditionalCancellation(lifetime.token, { outer => fence.withWake(outer, { active =>
                active.checkActive(clock)
                let response = connection.exchange(target, request, active, poolLease: Some(checkout),
                    evidence: evidence.map { it => it.http1 })
                checkout.unpublished = Some(response)
                HttpAdaptiveResponse.Http1(response)
            }) })
            authorizeCompleteDelivery(checkoutPair, options)
            checkout.unpublished = None
            result
        } catch (failure: Exception) {
            if (rollbackHttp1(checkout, checkout.unpublished, options) && let Some(attempt) <- evidence) {
                attempt.settledHttp1()
            }
            throw failure
        } catch (failure: Error) { let _ = rollbackHttp1(checkout, checkout.unpublished, options); throw failure }
        finally { checkout.leaveCheckout() }
    }

    private func rollbackHttp1(checkout: Http1PoolLease, response: ?Http1Response, options: IOOptions): Bool {
        if (let Some(message) <- response) {
            let _ = captureHttpRetirementFailure(message.abort)
            return false
        }
        captureHttpRetirementFailure({ => let _ = checkout.returnToPool(options) }).isNone()
    }

    private func authorizeHttp1(entry: PooledHttp2, options: IOOptions): Unit {
        options.checkActive(clock)
        synchronized(gate) {
            if (options.token.isCancellationRequested) { throw IOException(IOErrorKind.Cancelled, 0) }
            if (closed) { throw IOException(IOErrorKind.Closed, 0) }
            if (generation == Http2Generation.Revoking) { throw IOException(IOErrorKind.Closed, 0) }
            // `exchange` detaches its revocation wake before this callback, so
            // the original pair must be read here, not inferred.
            requireEpochDelivery(entry.epoch)
            entry.streamSlots = Some(0)
            entry.phase = Http2PoolPhase.Serving
            gate.notifyAll()
        }
    }

    private func leaveHttp1(entry: PooledHttp2): Unit {
        let released = synchronized(gate) {
            if (let Some(owner) <- entry.claimant && owner.id == Thread.currentThread.id) {
                entry.claimant = None
                gate.notifyAll()
                true
            } else { false }
        }
        if (released) { settleReturnedClaim(entry) }
    }

    private func drainHttp1(entry: PooledHttp2): Unit {
        synchronized(gate) {
            entry.streamSlots = None
            gate.notifyAll()
        }
    }

    private func returnHttp1(entry: PooledHttp2, connection: HttpClientConnection, options: IOOptions): Bool {
        let (reusable, fate) = connection.poolReturnEvidence()
        var revoking = false
        let (closeHere, keep) = synchronized(gate) {
            returnLeaseLocked(entry)
            revoking = generation == Http2Generation.Revoking
            if (closed) { gate.notifyAll(); (false, false) }
            else if (let Http1TransportEnd.Unconfirmed(_) <- fate) {
                entry.phase = Http2PoolPhase.Quarantined
                gate.notifyAll()
                (false, false)
            }
            else if (reusable && entry.reusable && !retiring && generation == Http2Generation.Accepting &&
                !entry.epoch.sealed) {
                entry.streamSlots = Some(1)
                entry.phase = Http2PoolPhase.Serving
                gate.notifyAll()
                (false, true)
            } else {
                let _ = claimDisposal(entry)
                (true, false)
            }
        }
        // Security replacement discards the active transport; graceful
        // retirement may still close what the caller already started.
        if (closeHere) { disposeIdle(entry, reusable && !revoking, options) }
        keep
    }

    /** Gracefully replaces the DNS input for exactly one routing leg. Existing
     * authorized exchanges keep their transport; the prior receipt includes
     * its original waiters, physical sockets and application leases. */
    public func rotateResolver(resolver: Resolver, side!: HttpDnsRoute,
        options!: IOOptions = IOOptions()): HttpResolverPublication {
        rotateResolver(resolver, side: side, mode: HttpPoolRetirementMode.Graceful, options: options)
    }

    /** A security replacement also publishes the displaced leg's original stop
     * and selects every retained predecessor on that leg. */
    public func rotateResolver(resolver: Resolver, side!: HttpDnsRoute, mode!: HttpPoolRetirementMode,
        options!: IOOptions = IOOptions()): HttpResolverPublication {
        options.checkActive(clock)
        if (TaskScope.current().isNone()) {
            return spawnScoped { rotateResolverOwned(resolver, side, mode, options) }.await()
        }
        rotateResolverOwned(resolver, side, mode, options)
    }

    private func rotateResolverOwned(resolver: Resolver, side: HttpDnsRoute, mode: HttpPoolRetirementMode,
        options: IOOptions): HttpResolverPublication {
        let reservation = synchronized(gate) {
            requireResolverPublicationLocked()
            resolverEpochs.reserve(side)
        }
        try { publishResolver(reservation, resolver, mode, options) }
        finally { synchronized(gate) { resolverEpochs.cancelReservation(reservation); gate.notifyAll() } }
    }

    private func publishResolver(reservation: HttpResolverReservation, resolver: Resolver,
        mode: HttpPoolRetirementMode, options: IOOptions): HttpResolverPublication {
        let previous = reservation.current
        let route = previous.route.withResolver(resolver, side: reservation.side).resolverLeg(reservation.side)
        let security = mode == HttpPoolRetirementMode.SecurityReplacement
        let candidate = resolverEpochs.candidate(reservation, route, security: security)
        let affected = { epoch: HttpResolverEpoch =>
            if (security) { epoch.predates(candidate) } else { refEq(epoch, previous) }
        }
        let pairSelected = { epoch: HttpRequestEpoch => affected(epoch.dns) }
        // A retained generation object counts as retired only once it is
        // sealed and unpinned; a stale list row alone is not a live owner.
        let live = { epoch: HttpResolverEpoch => affected(epoch) && !epoch.retired() }
        let done = { => !resolverEpochs.anyRetired(live) }
        let own = { => resolverEpochs.anyRetired({ epoch =>
            live(epoch) && epoch.hasParticipant(Thread.currentThread.id) }) }
        let receipt = HttpPoolRetirement({ => synchronized(gate) { done() } },
            { wait => awaitConfigurationRetirement(pairSelected, own, done, wait) })
        let publication = HttpResolverPublication(candidate.generation, receipt)
        let thread = Thread.currentThread.id
        let revocation = if (security) {
            Some(Http2ConfigurationRevocation(previous.cohort, "resolver-revoke",
                finishLocked: { => resolverEpochs.endPlanning(previous, thread) }))
        } else { None<Http2ConfigurationRevocation> }
        let install = { =>
            if (security) { previous.beginPlanning(thread) }
            resolverEpochs.publish(reservation, candidate)
            resolverEpochs.cancelReservation(reservation)
        }
        let cutover = Http2ConfigurationCutover(pairSelected, { waiter => affected(waiter.resolverEpoch) },
            install, revocation, security)
        commitConfiguration(cutover, options)
        publication.recordCleanup(finishConfiguration(cutover, options))
        publication
    }

    /** Publishes a prepared TLS generation on this same pool. The candidate is
     * reserved and pinned before the commit; a refusal leaves the incumbent,
     * generation counter, tickets and caller binding untouched. */
    public func rotateTls(binding: HttpClientSecurityBinding, mode!: HttpPoolRetirementMode =
        HttpPoolRetirementMode.Graceful, options!: IOOptions = IOOptions()): HttpTlsPublication {
        options.checkActive(clock)
        if (TaskScope.current().isNone()) {
            return spawnScoped { rotateTlsOwned(binding, mode, options) }.await()
        }
        rotateTlsOwned(binding, mode, options)
    }

    private func rotateTlsOwned(binding: HttpClientSecurityBinding, mode: HttpPoolRetirementMode,
        options: IOOptions): HttpTlsPublication {
        binding.claim()
        var reserved = false
        var committed = false
        try {
            HttpClientTlsEpochs.requireRole(binding, expectedTlsRole())
            let ledger = tlsEpochs.getOrThrow({ => IllegalStateException("The client has no prepared TLS binding") })
            let previous = synchronized(gate) { requireResolverPublicationLocked(); ledger.reserve() }
            reserved = true
            let (cutover, publication, failure) = planTlsConfiguration(ledger, previous, binding, mode)
            commitConfiguration(cutover, options)
            committed = true
            let diagnostic = try { finishConfiguration(cutover, options) }
                finally { releaseReadyTls() }
            publication.recordCleanup(if (diagnostic.isSome()) { diagnostic } else { synchronized(gate) { failure() } })
            publication
        } finally {
            if (!committed) {
                if (reserved && let Some(ledger) <- tlsEpochs) {
                    synchronized(gate) { ledger.cancelReservation(); gate.notifyAll() }
                }
                let _ = captureHttpRetirementFailure(binding.retire)
            }
        }
    }

    private func planTlsConfiguration(ledger: HttpClientTlsEpochs, previous: HttpClientTlsEpoch,
        binding: HttpClientSecurityBinding, mode: HttpPoolRetirementMode):
        (Http2ConfigurationCutover, HttpTlsPublication, () -> ?() -> Nothing) {
        if (binding.contextVersion <= previous.binding.contextVersion) {
            throw IllegalArgumentException("Prepare a newer TLS context before replacing the client binding")
        }
        let security = mode == HttpPoolRetirementMode.SecurityReplacement
        let source = if (security) { HttpConfigurationCohort() } else { previous.cohort }
        let candidate = HttpClientTlsEpoch(previous.generation + 1, binding, source)
        let affected = { epoch: HttpClientTlsEpoch =>
            if (security) { epoch.generation < candidate.generation } else { refEq(epoch, previous) }
        }
        let pairSelected = { epoch: HttpRequestEpoch =>
            if (let Some(securityEpoch) <- epoch.tls) { affected(securityEpoch) } else { false }
        }
        let done = { => !ledger.any(affected) }
        let own = { => ledger.any({ epoch =>
            affected(epoch) && epoch.hasParticipant(Thread.currentThread.id) }) }
        let failure = { => ledger.firstFailure(affected) }
        let settled = { =>
            if (let Some(raise) <- failure()) { raise() }
            done()
        }
        let receipt = HttpPoolRetirement({ => synchronized(gate) { done() } },
            { wait => awaitConfigurationRetirement(pairSelected, own, settled, wait) })
        let publication = HttpTlsPublication(candidate.generation, binding.contextVersion, receipt)
        let revocation = if (security) { Some(Http2ConfigurationRevocation(previous.cohort, "tls-revoke")) }
            else { None<Http2ConfigurationRevocation> }
        (Http2ConfigurationCutover(pairSelected, { waiter =>
            if (let Some(epoch) <- waiter.epoch.tls) { epoch.generation < candidate.generation } else { false }
        }, { => ledger.publish(candidate) }, revocation, security), publication, failure)
    }

    private func expectedTlsRole(): HttpClientSecurityRole {
        let thread = synchronized(gate) { generationRole }
        match (thread) {
            case Some(role) => role
            case None => HttpClientSecurityRole.Http2
        }
    }

    /* Acceptance, install, original-stop publication and waiter sealing happen
     * under the original pool gate. Delivery, view revocation and physical
     * retirement run outside it; a losing ticket is never delivered. */
    private func commitConfiguration(change: Http2ConfigurationCutover, options: IOOptions): Unit {
        while (true) {
            options.checkActive(clock)
            synchronized(gate) {
                requireResolverPublicationLocked()
                if (options.token.isCancellationRequested ||
                    (TaskScope.current().map { scope => scope.isCancellationRequested } ?? false)) {
                    throw IOException(IOErrorKind.Cancelled, 0)
                }
                // Staging the roster can allocate. Do it before installing
                // the candidate, but do not let a failed activation select
                // any incumbent for security disposal.
                for (entry in entries) {
                    if (!change.selects(entry.epoch)) { continue }
                    change.targets.add(entry)
                }
                change.install()
                if (change.security) {
                    for (index in 0..change.targets.size) { change.targets[index].securitySelected = true }
                }
                if (let Some(wave) <- change.revocation) {
                    wave.cohort.notificationOwner = Some(Thread.currentThread.id)
                    let _ = wave.ticket.publish()
                }
                admission.sealMatching(change.seals)
                if (let Some((owner, entry)) <- yielding && change.seals(owner)) {
                    entry.yielding = false
                    yielding = None
                }
                gate.notifyAll()
            }
            return
        }
        throw IllegalStateException("unreachable HTTP/2 configuration commit")
    }

    /* One owner for the post-commit work: the original stop is delivered before
     * any physical retirement, selected views lose their unread body exactly
     * once, and selected slots retire through their ordinary disposer. */
    private func finishConfiguration(change: Http2ConfigurationCutover, options: IOOptions): ?() -> Nothing {
        var failure: ?() -> Nothing = None
        try {
            if (let Some(wave) <- change.revocation) {
                failure = captureHttpRetirementFailure(wave.ticket.deliver)
            }
            // Security replacement revokes unread application bodies first; a
            // graceful publication leaves an already received body readable.
            if (change.security) {
                let views = synchronized(gate) {
                    let selected = ArrayList<Http2PooledView>()
                    for (view in pooledViews) { if (change.selects(view.epoch)) { selected.add(view) } }
                    selected
                }
                for (view in views) {
                    view.stream.wake()
                    let diagnostic = captureHttpRetirementFailure(view.stream.revokeGenerationView)
                    if (failure.isNone()) { failure = diagnostic }
                }
            }
            for (entry in change.targets) {
                let diagnostic = captureHttpRetirementFailure({ => settleSelection(entry, change, options) })
                if (failure.isNone()) { failure = diagnostic }
            }
            failure
        } finally {
            if (let Some(wave) <- change.revocation) {
                synchronized(gate) {
                    wave.cohort.notificationOwner = None
                    wave.finishLocked()
                    gate.notifyAll()
                }
            }
        }
    }

    /* One selected slot, classified under the pool gate.
     *
     * Serving and idle slots are claimed here and retired by this caller: a
     * security selection aborts, a graceful one schedules the ordinary bounded
     * drain. A slot another owner already claimed is left to that owner; if it
     * was selected for security, its marker makes the deferred worker take the
     * escalation path at its own mode sample instead of finishing gracefully.
     * An opening slot is not this publication's start to stop. */
    private func settleSelection(entry: PooledHttp2, change: Http2ConfigurationCutover, options: IOOptions): Unit {
        let action = synchronized(gate) {
            match (entry.phase) {
                case Http2PoolPhase.Serving =>
                    if (entry.claimant.isSome()) {
                        if (change.security) { Http2SelectionAction.Escalate } else { Http2SelectionAction.Skip }
                    } else if (!change.security && entry.leases != 0) {
                        // A live response keeps its connection. Only the
                        // generation seal and the bounded drain are published;
                        // physical finish waits for the last lease.
                        let _ = queueSelectedDrain(entry)
                        Http2SelectionAction.Skip
                    } else {
                        let _ = claimDisposal(entry)
                        Http2SelectionAction.Claim
                    }
                case Http2PoolPhase.Opening =>
                    if (entry.claimant.isNone()) { Http2SelectionAction.Skip }
                    else if (change.security) { Http2SelectionAction.Escalate }
                    else { Http2SelectionAction.Skip }
                case Http2PoolPhase.Disposing =>
                    if (change.security && !entry.abortDispatched) { Http2SelectionAction.Escalate }
                    else { Http2SelectionAction.Skip }
                case Http2PoolPhase.Quarantined => Http2SelectionAction.Skip
            }
        }
        match (action) {
            case Http2SelectionAction.Claim =>
                if (change.security) { dispose(entry, graceful: false, options: options) }
                else { disposeIdle(entry, true, options) }
            case Http2SelectionAction.Escalate =>
                // Interrupt exactly this selected connection once. The worker
                // keeps its own receipt; no second disposer is created.
                let connection = synchronized(gate) {
                    if (entry.abortDispatched) { None<Http2Connection> } else {
                        entry.abortDispatched = true
                        match (entry.transport) {
                            case PooledHttpTransport.Http2(owned) => Some(owned)
                            case _ => None<Http2Connection>
                        }
                    }
                }
                if (let Some(selected) <- connection) {
                    let diagnostic = captureHttpRetirementFailure(selected.abort)
                    if (let Some(raise) <- diagnostic) { raise() }
                }
            case Http2SelectionAction.Skip => ()
        }
    }

    /* A receipt is proof only once the affected generation objects, their
     * originating attempts, physical slots and application views all settle. */
    private func awaitConfigurationRetirement(selected: (HttpRequestEpoch) -> Bool, own: () -> Bool,
        done: () -> Bool, options: IOOptions): Unit {
        if (synchronized(gate) { own() }) {
            throw IllegalStateException("HTTP/2 configuration participant cannot wait for its own retirement")
        }
        options.checkClock(clock)
        // The fast path comes first: an already settled receipt is a normal
        // observation, not a self-join, even from this callback's own thread.
        if (synchronized(gate) { done() }) { return }
        if (synchronized(gate) { notificationOwnedByCallerLocked() }) {
            throw IllegalStateException("HTTP/2 pool stop callback cannot wait for configuration retirement")
        }
        checkConfigurationReentry(selected)
        waitForPoolRetirement(options, { => done() }, afterSnapshot: observeGenerationWait)
    }

    /* A mode notifier or configuration cohort this thread still owns means the
     * wait would join its own unfinished publication, not its result. */
    private func notificationOwnedByCallerLocked(): Bool {
        let thread = Thread.currentThread
        if (let Some(sender) <- notifying && sender.id == thread.id) { return true }
        if (let Some(sender) <- generationNotifier && sender.id == thread.id) { return true }
        if (resolverEpochs.anyRetired({ epoch => epoch.cohort.notificationOwner == Some(thread.id) })) { return true }
        if (let Some(ledger) <- tlsEpochs && ledger.any({ epoch =>
            epoch.cohort.notificationOwner == Some(thread.id) || epoch.cleanupOwner == Some(thread.id)
        })) { return true }
        false
    }

    /* Self-wait is checked on the initiating thread before any join. A selected
     * slot, a reserved plan or a transferred view whose owner is this thread
     * means this publication would wait for itself. */
    private func checkConfigurationReentry(selected: (HttpRequestEpoch) -> Bool): Unit {
        synchronized(gate) {
            let thread = Thread.currentThread.id
            if (let Some(sender) <- notifying && sender.id == thread) {
                throw IllegalStateException("HTTP/2 pool stop callback cannot wait for its own notification")
            }
            if (let Some(sender) <- generationNotifier && sender.id == thread) {
                throw IllegalStateException("HTTP/2 pool retirement callback cannot wait for itself")
            }
            if (resolverEpochs.hasParticipant(thread)) {
                throw IllegalStateException("HTTP/2 route participant cannot wait for its own retirement")
            }
            if (let Some(ledger) <- tlsEpochs && ledger.any({ epoch => epoch.hasParticipant(thread) })) {
                throw IllegalStateException("HTTP/2 TLS participant cannot wait for its own retirement")
            }
            if (admission.currentThreadWaits(Thread.currentThread)) {
                throw IllegalStateException("HTTP/2 pool waiter cannot join its own notification scope")
            }
            for (entry in entries) {
                if (selected(entry.epoch)) {
                    if (let Some(owner) <- entry.claimant && owner.id == thread) {
                        throw IllegalStateException("HTTP/2 pool claimant cannot wait for its own retirement")
                    }
                }
            }
        }
    }

    private func requireResolverPublicationLocked(): Unit {
        requireGenerationStartLocked()
        if (retiring) { throw IOException(IOErrorKind.Closed, 0) }
    }

    private func awaitResolverRetirement(epoch: HttpResolverEpoch, options: IOOptions): Unit {
        let thread = Thread.currentThread.id
        let owned = synchronized(gate) {
            if (epoch.hasParticipant(thread)) {
                throw IllegalStateException("HTTP route participant cannot wait for its own retirement")
            }
            let affected = ArrayList<PooledHttpTransport>()
            for (entry in entries) {
                if (!refEq(entry.resolverEpoch, epoch)) { continue }
                if (let Some(owner) <- entry.claimant && owner.id == thread) {
                    throw IllegalStateException("HTTP route claimant cannot wait for its own retirement")
                }
                affected.add(entry.transport)
            }
            affected
        }
        options.checkClock(clock)
        if (synchronized(gate) { epoch.retired() }) { return }
        for (transport in owned) {
            match (transport) {
                case PooledHttpTransport.Http1(connection) => connection.checkPoolCloseReentry()
                case PooledHttpTransport.Http2(connection) => connection.checkRetirementWaitAllowed()
                case _ => ()
            }
        }
        waitForPoolRetirement(options, { => epoch.retired() })
    }

    /** Stops new claims without resetting streams or rejecting an already
     * reserved opening. `close` is the separate physical retirement path. */
    public func retire(options!: IOOptions = IOOptions()): Unit {
        options.checkClock(clock)
        synchronized(gate) {
            retiring = true
            admission.seal()
            sealTlsLocked()
            gate.notifyAll()
        }
        retireIdle(options)
        releaseReadyTls()
    }

    /** Seals this pool generation and returns the same physical receipt on
     * repeated calls. Graceful retirement queues one local NO_ERROR GOAWAY per
     * serving H2 connection behind already authorized HEADERS and lets started
     * work finish; security replacement additionally tears the generation down
     * and revokes views still owned by it. Neither resets accounting: the
     * receipt holds until charged entries and application views really settle. */
    public func retireGeneration(mode: HttpPoolRetirementMode,
        options!: IOOptions = IOOptions()): HttpPoolRetirement {
        options.checkClock(clock)
        checkGenerationReentry()
        var action = Http2GenerationAction.None
        var receipt: ?HttpPoolRetirement = None
        synchronized(gate) {
            match (mode) {
                case HttpPoolRetirementMode.Graceful =>
                    if (generation == Http2Generation.Accepting) {
                        generation = Http2Generation.Draining
                        retiring = true
                        admission.seal()
                        action = Http2GenerationAction.Drain
                        gate.notifyAll()
                    }
                case HttpPoolRetirementMode.SecurityReplacement =>
                    if (generation != Http2Generation.Revoking) {
                        generation = Http2Generation.Revoking
                        generationRevoked.store(true)
                        retiring = true
                        admission.seal()
                        sealTlsLocked()
                        generationNotifier = Some(Thread.currentThread)
                        action = Http2GenerationAction.Revoke
                        gate.notifyAll()
                    }
            }
            receipt = match (generationReceipt) {
                case Some(current) => current
                case None =>
                    let created = HttpPoolRetirement({ => synchronized(gate) { generationRetiredLocked() } },
                        { wait => awaitGeneration(wait) })
                    generationReceipt = Some(created)
                    created
            }
        }
        match (action) {
            case Http2GenerationAction.Drain => drainGeneration(options)
            case Http2GenerationAction.Revoke => revokeGeneration(options)
            case Http2GenerationAction.None => ()
        }
        match (receipt) {
            case Some(value) => value
            case None => throw IllegalStateException("HTTP/2 generation receipt was not created")
        }
    }

    /* A claimant or admitted waiter cannot drive a retirement that must join
     * their own work; the callback would wait for itself. */
    private func checkGenerationReentry(): Unit { let _ = walkPoolOwners(beginClosing: false) }

    // Test-only arbitration points; production builds compile them away.
    @When[test]
    internal var beforeGrantedStartForTest: ?() -> Unit = None
    @When[test]
    private func observeGrantedStart(): Unit {
        if (let Some(pause) <- beforeGrantedStartForTest) { pause() }
    }
    @When[!test]
    private func observeGrantedStart(): Unit { () }

    @When[test]
    internal var beforeReusedHeadersForTest: ?() -> Unit = None
    @When[test]
    private func observeReusedHeaders(): Unit {
        if (let Some(pause) <- beforeReusedHeadersForTest) { pause() }
    }
    @When[!test]
    private func observeReusedHeaders(): Unit { () }

    @When[test]
    internal var beforeGenerationWaitForTest: ?() -> Unit = None
    @When[test]
    private func observeGenerationWait(): Unit {
        if (let Some(pause) <- beforeGenerationWaitForTest) { pause() }
    }
    @When[!test]
    private func observeGenerationWait(): Unit { () }

    @When[test]
    internal var beforeRevokedWireSweepForTest: ?() -> Unit = None
    @When[test]
    private func observeRevokedViews(): Unit {
        if (let Some(pause) <- beforeRevokedWireSweepForTest) { pause() }
    }
    @When[!test]
    private func observeRevokedViews(): Unit { () }

    @When[test]
    internal var beforeFirstHeadersDetachForTest: ?(Http2Stream) -> Unit = None
    @When[test]
    private func observeFirstHeadersDetach(view: Http2Stream): Unit {
        if (let Some(pause) <- beforeFirstHeadersDetachForTest) { pause(view) }
    }
    @When[!test]
    private func observeFirstHeadersDetach(_: Http2Stream): Unit { () }

    /* The disposal worker's claim is already recorded when it runs, so a test
     * can publish `close` before the worker samples its mode, or hold the
     * worker after it commits to graceful finish. Both points run outside the
     * pool gate so the latch never nests under it. */
    @When[test]
    internal var beforeDisposalModeSampleForTest: ?() -> Unit = None
    @When[test]
    private func observeDisposalModeSample(): Unit {
        if (let Some(pause) <- beforeDisposalModeSampleForTest) { pause() }
    }
    @When[!test]
    private func observeDisposalModeSample(): Unit { () }

    @When[test]
    internal var afterDisposalModeSampleForTest: Option<(Bool) -> Unit> = None<(Bool) -> Unit>
    @When[test]
    private func observeDisposalModeChosen(graceful: Bool): Unit {
        if (let Some(observe) <- afterDisposalModeSampleForTest) { observe(graceful) }
    }
    @When[!test]
    private func observeDisposalModeChosen(_: Bool): Unit { () }

    /** Waiter grants observed by tests; production builds have no waiters here. */
    @When[test]
    internal func pooledViewCountForTest(): Int64 { synchronized(gate) { pooledViews.size } }

    /* The pool claimant spans acceptance through HEADERS admission or
     * unwind. Skipping claimed slots preserves first and reused starts that
     * already won; the releasing owner drives the deferred drain. */
    private func drainGeneration(options: IOOptions): Unit {
        let eligible = synchronized(gate) {
            let selected = ArrayList<PooledHttp2>()
            for (entry in entries) {
                if (claimGenerationDrainLocked(entry)) { selected.add(entry) }
            }
            selected
        }
        try {
            for (entry in eligible) { entry.http2().queueGenerationDrain() }
        } finally { releaseReadyTls() }
        retireIdle(options)
    }

    private func claimGenerationDrainLocked(entry: PooledHttp2): Bool {
        if (closed || generation == Http2Generation.Revoking || entry.drainDispatched ||
            (generation != Http2Generation.Draining && !entry.epoch.sealed)) { return false }
        if (let PooledHttpTransport.Http2(_) <- entry.transport) {
            let ordered = match (entry.phase) {
                case Http2PoolPhase.Serving => entry.claimant.isNone()
                case Http2PoolPhase.Opening => entry.firstHeadersCommitted
                case _ => false
            }
            if (ordered) { entry.drainDispatched = true; return true }
        }
        false
    }

    private func settleReturnedClaim(entry: PooledHttp2): Unit {
        let action = synchronized(gate) {
            if (closed || entry.claimant.isSome()) { Http2GenerationAction.None }
            else if (generation == Http2Generation.Revoking && let Http2PoolPhase.Serving <- entry.phase) {
                let _ = claimDisposal(entry)
                Http2GenerationAction.Revoke
            } else if (claimGenerationDrainLocked(entry)) { Http2GenerationAction.Drain }
            else { Http2GenerationAction.None }
        }
        // A failed cleanup continues to hold its physical entry and is
        // observable by close; never replace an admission's original cause.
        match (action) {
            case Http2GenerationAction.Revoke => let _ = captureHttpRetirementFailure({ => dispose(entry) })
            case Http2GenerationAction.Drain =>
                let _ = captureHttpRetirementFailure({ =>
                    entry.http2().queueGenerationDrain()
                    retireIdle(IOOptions())
                })
            case Http2GenerationAction.None =>
                if (synchronized(gate) { (generation == Http2Generation.Draining || entry.epoch.sealed) &&
                    entry.leases == 0 }) {
                    let _ = captureHttpRetirementFailure({ => retireIdle(IOOptions()) })
                }
        }
    }

    /* Security replacement: the latch already denied new starts and delivery.
     * Revoke every registered application view first, so a fully received
     * unread body cannot survive the wire abort, then abort and join the owned
     * connections. Physical charges stay where they are until their owners
     * close; the receipt therefore completes only after those views return. */
    private func revokeGeneration(options: IOOptions): Unit {
        var primary: ?() -> Nothing = None
        try {
            let views = synchronized(gate) { pooledViews.toArray() }
            for (view in views) { view.stream.wake() }
            primary = captureHttpRetirementFailure(lifetime.cancel)
            for (view in views) {
                let failure = captureHttpRetirementFailure(view.stream.revokeGenerationView)
                if (primary.isNone()) { primary = failure }
            }
            observeRevokedViews()
            // Each still-eligible entry is claimed and aborted exactly once.
            // An entry another owner already claimed is left to that owner; an
            // unconfirmed/quarantined entry stays charged and is never retried,
            // so this loop terminates and the receipt stays withheld instead.
            let interrupting = captureHttpRetirementFailure(interruptGenerationDisposals)
            if (primary.isNone()) { primary = interrupting }
            while (true) {
                let next: ?PooledHttp2 = synchronized(gate) {
                    var selected: ?PooledHttp2 = None
                    for (entry in entries) {
                        match (entry.phase) {
                            case Http2PoolPhase.Serving | Http2PoolPhase.Opening =>
                                if (entry.claimant.isNone()) { selected = Some(claimDisposal(entry)); break }
                            case _ => ()
                        }
                    }
                    selected
                }
                if (let Some(entry) <- next) {
                    let result = captureHttpRetirementFailure({ => dispose(entry) })
                    if (primary.isNone()) { primary = result }
                } else { break }
            }
        } finally {
            synchronized(gate) { generationNotifier = None; gate.notifyAll() }
            releaseReadyTls()
        }
        if (let Some(raise) <- primary) { raise() }
    }

    private func interruptGenerationDisposals(): Unit {
        let connections = synchronized(gate) {
            let pending = ArrayList<Http2Connection>()
            for (entry in entries) {
                if (let Http2PoolPhase.Disposing <- entry.phase &&
                    let PooledHttpTransport.Http2(connection) <- entry.transport && !entry.abortDispatched) {
                    pending.add(connection)
                    entry.abortDispatched = true
                }
            }
            pending
        }
        var primary: ?() -> Nothing = None
        for (connection in connections) {
            let failure = captureHttpRetirementFailure(connection.abort)
            if (primary.isNone()) { primary = failure }
        }
        if (let Some(raise) <- primary) { raise() }
    }
    /* A receipt is proof only after every charged physical entry, application
     * view, and claimed notification/join owner has really settled. An
     * outstanding admission watcher is an owner whose detach has not returned,
     * so it withholds the receipt too. */
    private func generationRetiredLocked(): Bool {
        if (generationRetired) { return true }
        if (generation == Http2Generation.Accepting || !entries.isEmpty() || !pooledViews.isEmpty() ||
            notifying.isSome() || generationNotifier.isSome() || admission.watchedCount() != 0 ||
            resolverEpochs.hasPins() || (tlsEpochs.map { ledger => ledger.current.isSome() ||
                ledger.any({ _ => true }) } ?? false)) {
            return false
        }
        generationRetired = true
        true
    }

    private func awaitGeneration(options: IOOptions): Unit {
        options.checkClock(clock)
        if (synchronized(gate) { generationRetiredLocked() }) { return }
        checkGenerationReentry()
        waitForPoolRetirement(options, { =>
            if (let Some(raise) <- tlsEpochs.flatMap { ledger => ledger.firstFailure({ _ => true }) }) { raise() }
            generationRetiredLocked()
        }, afterSnapshot: observeGenerationWait)
    }

    // `ready` only reads pool-owned state. Sample caller clock and stops
    // outside the pool gate, then revalidate before waiting.
    private func waitForPoolRetirement(options: IOOptions, ready: () -> Bool,
        afterSnapshot!: () -> Unit = { => () }): Unit {
        options.withStopNotifications<Unit>(clock, wakeRetirementObservers, { =>
            while (true) {
                let epoch = synchronized(gate) {
                    if (ready()) { return }
                    generationWakeEpoch
                }
                afterSnapshot()
                options.checkActive(clock)
                synchronized(gate) {
                    if (ready()) { return }
                    if (epoch == generationWakeEpoch) { gate.wait() }
                }
            }
        })
    }

    private func wakeRetirementObservers(): Unit {
        synchronized(gate) { generationWakeEpoch++; gate.notifyAll() }
    }

    /* The start arbitration point. A grant that reaches here only after the
     * seal lost is rolled back by its owner and never starts a dial. */
    private func requireResolverStart(epoch: HttpResolverEpoch, options: IOOptions): Unit {
        options.checkActive(clock)
        synchronized(gate) { requireResolverStartLocked(epoch) }
    }

    private func requireResolverStartLocked(epoch: HttpResolverEpoch): Unit {
        if (epoch.sealed) { throw HttpResolverLegSealed() }
    }

    /* Final delivery authority for pooled CONNECT/WebSocket handoffs. Called
     * outside the stream gate so the pool latch is never nested under it. */
    private func checkGenerationDelivery(): Unit {
        synchronized(gate) {
            if (closed) { throw IOException(IOErrorKind.Closed, 0) }
            if (generation == Http2Generation.Revoking) { throw IOException(IOErrorKind.Closed, 0) }
        }
    }

    /** Drives the configured idle checks; does not open a connection or start
     * a timer. A failed probe removes that connection from reuse eligibility. */
    public func pollHealth(options!: IOOptions = IOOptions()): Array<Http2HealthPoll> {
        options.checkActive(clock)
        if (healthPolicy.isNone()) { return [] }
        let serving = synchronized(gate) {
            let ready = ArrayList<Http2Connection>()
            for (entry in entries) {
                if (let Http2PoolPhase.Serving <- entry.phase && let PooledHttpTransport.Http2(conn) <- entry.transport) {
                    ready.add(conn)
                }
            }
            ready
        }
        Array<Http2HealthPoll>(serving.size, { index => serving[index].pollHealth(options: options).getOrThrow() })
    }

    public func observationSnapshot(): Http2PoolSnapshot {
        synchronized(gate) {
            let now = clock.now()
            var connecting: Int64 = 0
            var reusable: Int64 = 0
            var draining: Int64 = 0
            var quarantined: Int64 = 0
            var leases: Int64 = 0
            var slots: Int64 = 0
            for (entry in entries) {
                leases += entry.leases
                match (entry.phase) {
                    case Http2PoolPhase.Opening => connecting++
                    case Http2PoolPhase.Disposing => draining++
                    case Http2PoolPhase.Quarantined => quarantined++
                    case Http2PoolPhase.Serving =>
                        if (entry.reusable && !entry.epoch.sealed && !closed && !retiring &&
                            !entry.yielding && !entry.expired(now, policy) &&
                            let Some(room) <- entry.streamSlots) {
                            reusable++
                            if (entry.claimant.isNone()) { slots += room }
                        } else { draining++ }
                }
            }
            Http2PoolSnapshot(connecting, reusable, draining, quarantined, leases, slots, admission.queuedCount())
        }
    }

    public func close(options!: IOOptions = IOOptions()): Unit {
        options.checkClock(clock)
        let stopFailure = if (walkPoolOwners(beginClosing: true)) {
            try { captureHttpRetirementFailure(lifetime.cancel) }
            finally { synchronized(gate) { notifying = None; gate.notifyAll() } }
        } else { None<() -> Nothing> }
        let terminalFailure = captureHttpRetirementFailure(
            { => options.withStopNotifications(clock, wakeRetirementObservers, { => closeEntries(options) }) })
        releaseReadyTls()
        let tlsFailure = synchronized(gate) { tlsEpochs.flatMap { ledger => ledger.firstFailure({ _ => true }) } }
        if (let Some(raise) <- terminalFailure) { raise() }
        if (let Some(raise) <- tlsFailure) { raise() }
        if (let Some(raise) <- stopFailure) { raise() }
    }

    // Check H1 exchange/terminal callback ownership without nesting monitors.
    // A new H1 connection or a physical-slot change invalidates the walk.
    private func walkPoolOwners(beginClosing!: Bool): Bool {
        let thread = Thread.currentThread
        var seen = UInt64.Max
        var index: Int64 = 0
        while (true) {
            let transport: PooledHttpTransport = synchronized(gate) {
                if (let Some(sender) <- notifying && sender.id == thread.id) {
                    throw IllegalStateException("HTTP pool stop callback cannot wait for its own notification")
                }
                if (let Some(sender) <- generationNotifier && sender.id == thread.id) {
                    throw IllegalStateException("HTTP pool retirement callback cannot wait for itself")
                }
                if (admission.currentThreadWaits(thread) || resolverEpochs.hasParticipant(thread.id)) {
                    throw IllegalStateException("HTTP pool participant cannot wait for its own retirement")
                }
                if (let Some(ledger) <- tlsEpochs) {
                    if (ledger.any({ epoch => epoch.hasParticipant(thread.id) })) {
                        throw IllegalStateException("HTTP pool TLS participant cannot wait for its own retirement")
                    }
                }
                if (seen != rosterVersion) { seen = rosterVersion; index = 0 }
                if (index == entries.size) {
                    if (!beginClosing) { return false }
                    if (closed) { return false }
                    notifying = Some(thread)
                    closed = true
                    retiring = true
                    admission.seal()
                    sealTlsLocked()
                    gate.notifyAll()
                    return true
                }
                let entry = entries[index]
                index++
                if (let Some(owner) <- entry.claimant && owner.id == thread.id) {
                    throw IllegalStateException("HTTP pool claimant cannot close itself")
                }
                entry.transport
            }
            match (transport) {
                case PooledHttpTransport.Http1(connection) => connection.checkPoolCloseReentry()
                case PooledHttpTransport.Http2(connection) => connection.checkRetirementWaitAllowed()
                case _ => ()
            }
        }
        throw IllegalStateException("unreachable HTTP pool close")
    }

    /* Full close seals the current TLS ledger so its binding can retire once
     * the last real use returns. This is not the security cutover. */
    private func sealTlsLocked(): Unit {
        if (let Some(ledger) <- tlsEpochs) {
            ledger.closing.store(true)
            ledger.seal()
        }
    }

    private func closeEntries(options: IOOptions): Unit {
        var failed: ?ArrayList<PooledHttp2> = None
        var first: ?() -> Nothing = None
        while (let Some(entry) <- nextDisposal(options, failed)) {
            try { dispose(entry) }
            catch (failure: Exception) {
                if (failed.isNone()) { failed = Some(ArrayList<PooledHttp2>()) }
                failed.getOrThrow().add(entry)
                if (first.isNone()) { first = Some({ => throw failure }) }
            } catch (failure: Error) {
                if (failed.isNone()) { failed = Some(ArrayList<PooledHttp2>()) }
                failed.getOrThrow().add(entry)
                if (first.isNone()) { first = Some({ => throw failure }) }
            }
        }
        if (let Some(raise) <- first) { raise() }
    }

    private func nextDisposal(options: IOOptions, failed: ?ArrayList<PooledHttp2>): ?PooledHttp2 {
        while (true) {
            let mark = synchronized(gate) {
                let (pending, next) = claimNextDisposalLocked(failed)
                if (!pending || next.isSome()) { return next }
                generationWakeEpoch
            }
            observeGenerationWait()
            options.checkActive(clock)
            synchronized(gate) {
                let (pending, next) = claimNextDisposalLocked(failed)
                if (!pending || next.isSome()) { return next }
                if (generationWakeEpoch == mark) { gate.wait() }
            }
        }
        throw IllegalStateException("unreachable pool disposal")
    }

    private func claimNextDisposalLocked(failed: ?ArrayList<PooledHttp2>): (Bool, ?PooledHttp2) {
        var pending = false
        for (entry in entries) {
            if (let Some(skipped) <- failed && skipped.any({ candidate => refEq(entry, candidate) })) { continue }
            pending = true
            if (entry.claimant.isNone()) { return (true, Some(claimDisposal(entry))) }
        }
        (pending, None)
    }

    public func abort(): Unit { close() }

    private func acquire(origin: HttpOrigin, epoch: HttpRequestEpoch, fresh: Bool, options: IOOptions): Http2PoolPlan {
        let ready = synchronized(gate) {
            options.checkActive(clock)
            if (retiring) { throw IOException(IOErrorKind.Closed, 0) }
            requireEpochAdmission(epoch)
            if (admission.queuedCount() == 0) {
                let now = clock.now()
                updateYield(now)
                if (let Some(selected) <- plan(origin, epoch, fresh, now)) { Some(admit(selected, origin, epoch, fresh, now)) }
                else { None<Http2PoolPlan> }
            } else { None<Http2PoolPlan> }
        }
        if (let Some(claimed) <- ready) { return claimed }
        let waiter = Http2PoolWaiter(origin, epoch, fresh)
        synchronized(gate) {
            if (retiring) { throw IOException(IOErrorKind.Closed, 0) }
            requireEpochAdmission(epoch)
            if (admission.watchedCount() >= policy.maximumWaiters) { throw IOException(IOErrorKind.Busy, 0) }
            admission.beginWatch(waiter)
        }
        try { options.withStopNotifications(clock, wake, { =>
            synchronized(gate) {
                var queued = false
                try {
                    while (true) {
                        options.checkActive(clock)
                        if (retiring) { throw IOException(IOErrorKind.Closed, 0) }
                        // Re-read the captured pair on every waiter wake.
                        requireEpochAdmission(epoch)
                        let now = clock.now()
                        updateYield(now)
                        let first = admission.firstEligible({ pending =>
                            plan(pending.origin, pending.epoch, pending.fresh, now).isSome() })
                        let ownsTurn = if (let Some(pending) <- first) { refEq(pending, waiter) }
                            else { !queued && !admission.hasQueuedOrigin(origin) }
                        if (ownsTurn && let Some(selected) <- plan(origin, epoch, fresh, now)) {
                            let claimed = admit(selected, origin, epoch, fresh, now)
                            admission.grant(waiter, claimed)
                            return claimed
                        }
                        if (!queued) {
                            admission.enqueue(waiter)
                            queued = true
                            updateYield(now)
                            gate.notifyAll()
                        }
                        gate.wait()
                    }
                    throw IllegalStateException("unreachable HTTP/2 pool wait")
                } finally {
                    if (queued) {
                        admission.leaveQueue(waiter)
                        if (let Some((owner, entry)) <- yielding && refEq(owner, waiter)) {
                            entry.yielding = false
                            yielding = None
                        }
                        updateYield(clock.now())
                        gate.notifyAll()
                    }
                }
            }
        }) } catch (error: Exception) { returnUnobserved(waiter.granted); throw error }
             catch (error: Error) { returnUnobserved(waiter.granted); throw error }
        finally { synchronized(gate) { admission.detach(waiter); gate.notifyAll() } }
    }

    private func returnUnobserved(plan: ?Http2PoolPlan): Unit {
        if (let Some(claim) <- plan) {
            match (claim) {
                case Http2PoolPlan.Dial(entry) => let _ = abandonOpening(entry)
                case Http2PoolPlan.Open(entry) =>
                    synchronized(gate) { entry.claimant = None; returnLeaseLocked(entry); gate.notifyAll() }
                    settleReturnedClaim(entry)
                case Http2PoolPlan.Reclaim(entry, _) =>
                    synchronized(gate) {
                        entry.claimant = None
                        entry.replacement = None
                        entry.phase = Http2PoolPhase.Serving
                        gate.notifyAll()
                    }
                    settleReturnedClaim(entry)
            }
        }
    }

    /* Reuse, reclaim and opening eligibility compare the object identity of
     * both captured authorities, never their generation numbers alone. */
    private func plan(origin: HttpOrigin, epoch: HttpRequestEpoch, fresh: Bool, now: MonotonicInstant):
        ?Http2PoolChoice {
        var count: Int64 = 0
        var opening = false
        var crossOriginIdle: ?PooledHttp2 = None
        var sameOriginStale: ?PooledHttp2 = None
        var sameOriginFresh: ?PooledHttp2 = None
        for (entry in entries) {
            let same = entry.origin.sameOrigin(origin)
            let sameEpoch = entry.epoch.matches(epoch)
            if (same) { count++ }
            if (let Some(replacement) <- entry.replacement && replacement.origin.sameOrigin(origin)) {
                if (!same) { count++ }
                if (replacement.epoch.matches(epoch)) { opening = true }
            }
            match (entry.phase) {
                case Http2PoolPhase.Opening => if (same && sameEpoch) { opening = true }
                case Http2PoolPhase.Serving =>
                    if (entry.claimant.isSome()) { continue }
                    if (entry.yielding && !yieldedTo(entry, origin)) { continue }
                    let available = entry.streamSlots
                    if (same) {
                        if (!sameEpoch || !entry.reusable || entry.expired(now, policy) || available.isNone()) {
                            if (entry.leases == 0 && sameOriginStale.isNone()) { sameOriginStale = Some(entry) }
                        } else if (fresh) {
                            if (entry.leases == 0 && sameOriginFresh.isNone()) { sameOriginFresh = Some(entry) }
                        } else if (available.getOrThrow() > 0) { return Some(Http2PoolChoice.Open(entry)) }
                    } else if (entry.leases == 0 && crossOriginIdle.isNone()) { crossOriginIdle = Some(entry) }
                case _ => ()
            }
        }
        if (opening) { return None<Http2PoolChoice> }
        if (let Some(entry) <- sameOriginStale) { return Some(Http2PoolChoice.Reclaim(entry)) }
        if (entries.size < policy.maximumConnections && count < policy.maximumConnectionsPerOrigin) {
            return Some(Http2PoolChoice.Dial)
        }
        if (let Some(entry) <- sameOriginFresh) { return Some(Http2PoolChoice.Reclaim(entry)) }
        if (count >= policy.maximumConnectionsPerOrigin) { return None<Http2PoolChoice> }
        if (let Some(entry) <- crossOriginIdle) { return Some(Http2PoolChoice.Reclaim(entry)) }
        None<Http2PoolChoice>
    }

    private func admit(selected: Http2PoolChoice, origin: HttpOrigin, epoch: HttpRequestEpoch, fresh: Bool,
        now: MonotonicInstant): Http2PoolPlan {
        match (selected) {
            case Http2PoolChoice.Dial =>
                let entry = PooledHttp2(origin, epoch, now, !fresh)
                entries.add(entry)
                pinOpening(entry)
                rosterVersion++
                Http2PoolPlan.Dial(entry)
            case Http2PoolChoice.Open(entry) =>
                entry.claimant = Some(Thread.currentThread)
                entry.leases++
                pinEpoch(epoch)
                Http2PoolPlan.Open(entry)
            case Http2PoolChoice.Reclaim(entry) =>
                let replacement = PooledHttp2(origin, epoch, now, !fresh)
                entry.replacement = Some(replacement)
                let _ = claimDisposal(entry)
                Http2PoolPlan.Reclaim(entry, replacement)
        }
    }

    // The physical roster and the checkout each hold the pair independently.
    private func pinOpening(entry: PooledHttp2): Unit {
        pinEpoch(entry.epoch) // physical roster
        pinEpoch(entry.epoch) // checkout
    }

    private func pinEpoch(epoch: HttpRequestEpoch): Unit {
        epoch.dns.pin()
        if (let Some(security) <- epoch.tls) { security.pin() }
    }

    private func unpinEpoch(epoch: HttpRequestEpoch): Unit {
        resolverEpochs.unpin(epoch.dns)
        if (let Some(security) <- epoch.tls) { security.unpin() }
    }

    /* Both roster and checkout pins are gone on this slot, so a sealed binding
     * it held may retire now. Deferred disposal uses the same call. */
    private func releaseBindingsFor(entry: PooledHttp2): Unit {
        if (entry.epoch.tls.isSome()) { releaseReadyTls() }
    }

    private func updateYield(now: MonotonicInstant): Unit {
        // Keep a starving origin's claim even as the selected physical slot
        // becomes idle. Clear it only when that waiter detaches.
        if (yielding.isSome()) { return }
        if (entries.size < policy.maximumConnections) { return }
        let blocked = admission.firstEligible({ pending =>
            if (plan(pending.origin, pending.epoch, pending.fresh, now).isSome()) { return false }
            var same: Int64 = 0
            for (entry in entries) {
                if (entry.origin.sameOrigin(pending.origin)) {
                    same++
                    match (entry.phase) { case Http2PoolPhase.Opening => return false; case _ => () }
                } else if (let Some(next) <- entry.replacement && next.origin.sameOrigin(pending.origin)) {
                    return false
                }
            }
            same < policy.maximumConnectionsPerOrigin
        })
        if (let Some(waiter) <- blocked) {
            for (entry in entries) {
                match (entry.phase) {
                    case Http2PoolPhase.Serving =>
                        if (!entry.origin.sameOrigin(waiter.origin)) {
                            entry.yielding = true
                            yielding = Some((waiter, entry))
                            return
                        }
                    case _ => ()
                }
            }
        }
    }

    private func yieldedTo(entry: PooledHttp2, origin: HttpOrigin): Bool {
        if (let Some((owner, target)) <- yielding) { refEq(entry, target) && owner.origin.sameOrigin(origin) }
        else { false }
    }

    private func openFirst(entry: PooledHttp2, request: Http2OutgoingRequest, proxyPlan: ?Http1ProxyRequest,
        options: IOOptions, evidence: ?Http1AttemptEvidence, fence: HttpConfigurationFence): Http2Stream {
        try {
            // Both captured cohort stops wake a dial, DNS wait or TLS handshake
            // already in flight. The original-token checks stay at the commit
            // points; this only ends the wait and keeps the charge until real
            // cleanup completes.
            let view = options.withAdditionalCancellation(lifetime.token, { outer => fence.withWake(outer, { active =>
                active.checkActive(clock)
                let needsReceipt = entry.origin.isSecure || proxyPlan.isSome() || entry.epoch.tls.isSome()
                let intermediate = if (needsReceipt) {
                    Some(HttpAssemblyRetirement(trackOpeningAbort: entry.epoch.tls.isSome(),
                        trackTcp: entry.epoch.tls.isSome()))
                } else { None<HttpAssemblyRetirement> }
                synchronized(gate) { entry.intermediate = intermediate }
                let route = entry.epoch.openingRoute
                let duplex = if (let Some(security) <- entry.epoch.tls) {
                    let opening = HttpPreparedTlsOpening(security, intermediate.getOrThrow(), fence)
                    let selection = route.selectPreparedTls(entry.origin, active, proxyPlan, opening,
                        HttpLimits(), 8192)
                    intermediate.getOrThrow().finishOpening()
                    match (selection) {
                        case HttpAuthenticatedSelection.Http2(authenticated) => authenticated
                        case HttpAuthenticatedSelection.Http1(_) =>
                            throw HttpAssemblyException(HttpAssemblyErrorCode.SecureRouteUnavailable,
                                "The prepared HTTP/2 binding authenticated HTTP/1.1")
                    }
                } else {
                    route.assembleHttp2(entry.origin, proxyPlan, intermediate, active, evidence: evidence)
                }
                startFirst(entry, duplex, request, active, proxyPlan, options.token, fence)
            }) })
            settle(entry, view, options)
            return view
        } catch (error: Exception) {
            let retired = abandonOpening(entry)
            if (retired && let Some(attempt) <- evidence) { attempt.confirmAssemblyRetirement() }
            throw error
        } catch (error: Error) { let _ = abandonOpening(entry); throw error }
    }
    private func startFirst(entry: PooledHttp2, duplex: HttpDuplex, request: Http2OutgoingRequest,
        options: IOOptions, proxy: ?Http1ProxyRequest, caller: CancellationToken,
        fence: HttpConfigurationFence): Http2Stream {
        // Work that already started may finish a graceful drain, but a
        // security replacement never gets a fresh protocol task.
        synchronized(gate) { entry.wire = Some(duplex.resource) }
        requireGenerationCommitment()
        let origin = entry.origin
        let proxyIdentity = proxy.map { plan => plan.selectedProxy.getOrThrow().endpoint.identity }
        let owner = Http2OutboundOwner(origin.host.toAsciiLower(), origin.port, origin.isSecure, proxy: proxyIdentity)
        let connection = Http2Connection(Http2ConnectionRole.Client, duplex, limits, connectionLimits,
            poolWake: Some({ => refreshSlots(entry) }),
            features: Http2ConnectionFeatures.Client(healthPolicy, None, Some((outboundLedger, owner))))
        synchronized(gate) {
            entry.transport = PooledHttpTransport.Http2(connection)
            rosterVersion++
        }
        connection.startPooled(options, fence)
        connection.awaitReady(options: options)
        connection.requirePeerConnectCapability(request)
        awaitFirstStream(entry, connection, request, options, caller, fence)
    }

    private func awaitFirstStream(entry: PooledHttp2, connection: Http2Connection, request: Http2OutgoingRequest,
        options: IOOptions, caller: CancellationToken, fence: HttpConfigurationFence): Http2Stream {
        options.withStopNotifications(clock, wake, { =>
            while (true) {
                synchronized(gate) {
                    while (true) {
                        options.checkActive(clock)
                        if (closed) { throw IOException(IOErrorKind.Closed, 0) }
                        let slots = connection.poolStreamSlots().getOrThrow({ => IOException(IOErrorKind.Closed, 0) })
                        if (slots > 0) { break }
                        gate.wait()
                    }
                }
                if (let Some(view) <- connection.tryOpenPooledRequest(request, options, caller: caller,
                    authority: Some(fence))) {
                    return prepareFirstView(entry, connection, view)
                }
                refreshSlots(entry)
            }
            throw IllegalStateException("unreachable first HTTP/2 stream wait")
        })
    }

    private func prepareFirstView(entry: PooledHttp2, connection: Http2Connection, view: Http2Stream): Http2Stream {
        let drains = synchronized(gate) {
            entry.openingView = Some(view)
            entry.firstHeadersCommitted = true
            claimGenerationDrainLocked(entry)
        }
        if (drains) { connection.queueGenerationDrain() }
        observeFirstHeadersDetach(view)
        view
    }

    private func openExisting(entry: PooledHttp2, request: Http2OutgoingRequest, options: IOOptions,
        fence: HttpConfigurationFence): ?Http2Stream {
        var view: ?Http2Stream = None
        var delivered = false
        try {
            // Last start authority for a reused connection. The pool latch and
            // the captured pair are read under the pool monitor, before any
            // HEADERS is committed; the connection re-reads the same fence at
            // its own queue commit.
            synchronized(gate) {
                requireGenerationStartLocked()
                requireEpochAdmission(entry.epoch)
            }
            observeReusedHeaders()
            let connection = entry.http2()
            let offered = connection.tryOpenPooledRequest(request, options, authority: Some(fence))
            if (let Some(created) <- offered) {
                view = Some(created)
                settle(entry, created, options)
                delivered = true
            } else { refreshSlots(entry) }
            view
        } finally {
            if (!delivered) {
                // A cancelled observer keeps its original cause. If reset
                // also fails, the connection gate no longer admits streams.
                if (let Some(stream) <- view) {
                    try { stream.abort() } catch (_: Exception) {} catch (_: Error) {}
                }
                synchronized(gate) { entry.claimant = None; returnLeaseLocked(entry); gate.notifyAll() }
                settleReturnedClaim(entry)
            }
        }
    }

    /* Last publication gate for a strict pooled stream and for the first
     * stream of the adaptive/opening path. Registers the actual application
     * view, not just a count; the record stays until that view's own close.
     * Security replacement denies publication here. The stream gate is never
     * nested under the pool gate: a waiter that wakes under the stream gate
     * may take the pool wake path. */
    private func settle(entry: PooledHttp2, stream: Http2Stream, options: IOOptions): Unit {
        refreshSlots(entry)
        let view = Http2PooledView(stream, entry.epoch)
        let retirement = Http2EpochRelease(gate, resolverEpochs, entry.epoch, { => releaseReadyTls() })
        stream.trackPooledView(epochFence(entry.epoch, pool: generationRevoked), { close => retirement.run(close) },
            { releaseOptions =>
                let sweep = synchronized(gate) {
                    if (!view.published) { return }
                    view.published = false
                    removePooledView(view)
                    returnLeaseLocked(entry)
                    gate.notifyAll()
                    (retiring || !entry.reusable || entry.epoch.sealed) && !closed && entry.leases == 0
                }
                if (sweep) { retireIdle(releaseOptions) }
            })
        synchronized(gate) {
            if (closed) { throw IOException(IOErrorKind.Closed, 0) }
            if (generation == Http2Generation.Revoking) { throw IOException(IOErrorKind.Closed, 0) }
            // The captured pair is the delivery authority. A security stop
            // that won while this stream sat unregistered denies publication;
            // the caller retires the view and returns its lease.
            requireEpochDelivery(entry.epoch)
            options.checkActive(clock)
            pooledViews.add(view)
            view.published = true
            entry.openingView = None
            entry.phase = Http2PoolPhase.Serving
            entry.idleSince = None
            entry.claimant = None
            gate.notifyAll()
        }
        settleReturnedClaim(entry)
    }

    private func removePooledView(view: Http2PooledView): Unit {
        for (index in 0..pooledViews.size) {
            if (refEq(pooledViews[index], view)) { pooledViews.remove(at: index); return }
        }
    }

    private func requireGenerationStartLocked(): Unit {
        if (closed) { throw IOException(IOErrorKind.Closed, 0) }
        if (generation != Http2Generation.Accepting) { throw IOException(IOErrorKind.Closed, 0) }
    }

    /* Already started work may finish a graceful drain; only a security
     * replacement refuses it new protocol tasks. */
    private func requireGenerationCommitment(): Unit {
        synchronized(gate) {
            if (closed || generation == Http2Generation.Revoking) {
                throw IOException(IOErrorKind.Closed, 0)
            }
        }
    }

    private func returnLeaseLocked(entry: PooledHttp2): Unit {
        entry.leases--
        unpinEpoch(entry.epoch)
        entry.pinsReturned = true
        if (entry.leases == 0) { entry.idleSince = Some(clock.now()) }
    }

    private func abandonOpening(entry: PooledHttp2): Bool {
        let view = synchronized(gate) {
            let provisional = entry.openingView
            entry.openingView = None
            provisional
        }
        // A peer-ended view may already have left the wire registry. It must
        // return its detached DATA before the opening refunds its charge.
        if (let Some(stream) <- view) { let _ = captureHttpRetirementFailure(stream.abort) }
        synchronized(gate) {
            if (entry.leases != 0) { entry.leases = 0; unpinEpoch(entry.epoch); entry.pinsReturned = true }
            entry.phase = Http2PoolPhase.Disposing
        }
        let retired = captureHttpRetirementFailure({ => dispose(entry) }).isNone()
        releaseBindingsFor(entry)
        retired
    }

    private func claimDisposal(entry: PooledHttp2): PooledHttp2 {
        entry.claimant = Some(Thread.currentThread)
        entry.phase = Http2PoolPhase.Disposing
        entry
    }

    private func retireIdle(options: IOOptions): Unit {
        let terminalSweep = synchronized(gate) { generation == Http2Generation.Draining }
        let pending: ?ArrayList<Http2DnsDisposal> = if (terminalSweep) { Some(ArrayList<Http2DnsDisposal>()) } else { None }
        var reentry: ?() -> Nothing = None
        while (true) {
            let candidate = synchronized(gate) {
                if (closed) { return }
                var selected: ?PooledHttp2 = None
                for (entry in entries) {
                    if (entry.leases != 0 || entry.claimant.isSome() ||
                        (!retiring && entry.reusable && !entry.epoch.sealed)) { continue }
                    match (entry.phase) {
                        case Http2PoolPhase.Serving => selected = Some(claimDisposal(entry)); break
                        case _ => ()
                    }
                }
                selected
            }
            if (let Some(entry) <- candidate) {
                if (let Some(tasks) <- pending) {
                    let denied = disposalReentry(entry)
                    if (reentry.isNone()) { reentry = denied }
                    tasks.add(startDnsDisposal(entry))
                } else {
                    let graceful = synchronized(gate) { generation != Http2Generation.Revoking }
                    disposeIdle(entry, graceful, options)
                }
            } else { break }
        }
        if (let Some(raise) <- reentry) { raise() }
        if (let Some(tasks) <- pending) {
            for (task in tasks) { awaitDnsDisposal(task, options) }
        }
    }

    private func disposeIdle(entry: PooledHttp2, graceful: Bool, options: IOOptions): Unit {
        // Never finish a transport under an active application lease.
        if (graceful && synchronized(gate) { entry.leases != 0 }) {
            let _ = queueSelectedDrain(entry)
            return
        }
        if (!graceful || !synchronized(gate) { generation == Http2Generation.Draining || entry.epoch.sealed }) {
            dispose(entry, graceful: graceful, options: options)
            return
        }
        let reentry = disposalReentry(entry)
        let cleanup = startDnsDisposal(entry)
        if (let Some(raise) <- reentry) { raise() }
        awaitDnsDisposal(cleanup, options)
    }

    /* One local NO_ERROR GOAWAY behind already authorized HEADERS. The entry
     * keeps its claim ownership contract: no disposal is claimed here, so the
     * live lease still finishes its own response and returns normally. */
    private func queueSelectedDrain(entry: PooledHttp2): Bool {
        if (entry.drainDispatched) { return false }
        if (let PooledHttpTransport.Http2(connection) <- entry.transport) {
            let ordered = match (entry.phase) {
                case Http2PoolPhase.Serving => entry.claimant.isNone() || entry.firstHeadersCommitted
                case Http2PoolPhase.Opening => entry.firstHeadersCommitted
                case _ => false
            }
            if (ordered) { entry.drainDispatched = true; connection.queueGenerationDrain(); return true }
        }
        false
    }

    private func disposalReentry(entry: PooledHttp2): ?() -> Nothing {
        // Check on the initiating thread, never in the worker it could block.
        captureHttpRetirementFailure({ =>
            match (entry.transport) {
                case PooledHttpTransport.Http2(connection) => connection.checkRetirementWaitAllowed()
                case PooledHttpTransport.Http1(connection) => connection.checkPoolCloseReentry()
                case _ => ()
            }
        })
    }

    private func awaitDnsDisposal(cleanup: Http2DnsDisposal, options: IOOptions): Unit {
        waitForPoolRetirement(options, { => cleanup.finished }, afterSnapshot: observeGenerationWait)
        if (let Some(raise) <- cleanup.failure) { raise() }
    }

    private func startDnsDisposal(entry: PooledHttp2): Http2DnsDisposal {
        var started = false
        try {
            let cleanup = Http2DnsDisposal()
            let _ = spawnScopedAfterDrain<Unit>({ =>
                // The entry is already claimed by the initiating sweep, so this
                // point cannot be taken by an explicit close; the worker takes
                // the claim and samples the mode in one critical section.
                observeDisposalModeSample()
                let graceful = synchronized(gate) {
                    entry.claimant = Some(Thread.currentThread)
                    // A security selection that landed before this sample is
                    // sampled as such; nothing is inferred from a notification.
                    !closed && generation != Http2Generation.Revoking && !entry.securitySelected
                }
                observeDisposalModeChosen(graceful)
                cleanup.failure = captureHttpRetirementFailure({ =>
                    dispose(entry, graceful: graceful, options: IOOptions(token: lifetime.token), owned: Some(cleanup))
                })
            }, { =>
                synchronized(gate) {
                    settleDisposalLocked(entry, cleanup.retired, None, false)
                    cleanup.finished = true
                    gate.notifyAll()
                }
                releaseBindingsFor(entry)
            })
            started = true
            cleanup
        } finally {
            if (!started) {
                synchronized(gate) { settleDisposalLocked(entry, false, None, true); gate.notifyAll() }
            }
        }
    }

    // The caller exclusively owns this entry until the terminal receipt, even
    // when it is no longer a usable connection. Never evict an unretired fd.
    private func dispose(entry: PooledHttp2, graceful!: Bool = false, replacement!: ?PooledHttp2 = None,
        options!: IOOptions = IOOptions(), owned!: ?Http2DnsDisposal = None): Unit {
        var retired = false
        var completed = false
        let attempt = Http2DisposalAttempt()
        try {
            match (entry.transport) {
                case PooledHttpTransport.Http2(connection) =>
                    try { disposeHttp2(entry, connection, graceful, options, owned.isSome(), attempt) }
                    finally {
                        if (connection.retirementConfirmed()) {
                            confirmSelectedTerminal(entry)
                            retired = confirmedIntermediate(entry)
                        }
                    }
                case PooledHttpTransport.Http1(connection) =>
                    if (graceful && owned.isNone()) {
                        attempt.beforeTerminal = true
                        options.checkActive(connection.clock)
                        attempt.beforeTerminal = false
                    }
                    let failure = captureHttpRetirementFailure({ =>
                        if (graceful && !(owned.isSome() && lifetime.token.isCancellationRequested)) {
                            connection.close(options: options)
                        }
                        else { connection.discard(options: options) }
                    })
                    if (let Http1TransportEnd.Retired <- connection.awaitPoolTransportFate()) {
                        confirmSelectedTerminal(entry)
                        if (failure.isSome()) { retired = confirmedIntermediate(entry) }
                    }
                    if (let Some(raise) <- failure) { raise() }
                case _ =>
                    if (let Some(wire) <- entry.wire) {
                        let failure = captureHttpRetirementFailure({ =>
                            wire.abort()
                            requireHttpTransportRetired(wire)
                        })
                        if (let Some(raise) <- failure) {
                            if (confirmedHttpStreamRetirement(wire)) {
                                confirmSelectedTerminal(entry)
                                retired = confirmedIntermediate(entry)
                            }
                            raise()
                        }
                    }
            }
            if (let Some(opening) <- entry.intermediate) { opening.abandon() }
            retired = true
            completed = true
        } finally {
            if (let Some(opening) <- entry.intermediate) { opening.finishOpening() }
            if (let Some(cleanup) <- owned) {
                cleanup.retired = retired
            } else {
                settleDisposal(entry, retired, if (completed) { replacement } else { None }, attempt.beforeTerminal)
            }
            releaseBindingsFor(entry)
        }
    }

    private func disposeHttp2(entry: PooledHttp2, connection: Http2Connection, graceful: Bool,
        options: IOOptions, owned: Bool, attempt: Http2DisposalAttempt): Unit {
        var earlyFailure: ?() -> Nothing = None
        let boundedDrain = synchronized(gate) {
            generation == Http2Generation.Draining || entry.epoch.sealed
        }
        if (graceful) {
            if (boundedDrain || connection.poolStreamSlots().isSome()) {
                if (!owned) {
                    attempt.beforeTerminal = true
                    options.checkActive(connection.clock)
                    attempt.beforeTerminal = false
                }
                if (boundedDrain) { connection.queueGenerationDrain() }
                else {
                    try { connection.queueLocalGoAway() }
                    catch (_: Http2WriteQueueFullException) { earlyFailure = captureHttpRetirementFailure(connection.abort) }
                }
            }
        } else { earlyFailure = captureHttpRetirementFailure(connection.abort) }
        if (let Some(raise) <- earlyFailure && !connection.hasTransportDisposalReceipt()) { raise() }
        let failure = captureHttpRetirementFailure({ =>
            if (owned) { finishDnsConnection(connection, options) }
            else {
                attempt.beforeTerminal = graceful
                connection.finishForPool(options, attempt.beginTerminal)
            }
        })
        if (let Some(raise) <- earlyFailure) { raise() }
        if (let Some(raise) <- failure) { raise() }
    }

    private func finishDnsConnection(connection: Http2Connection, options: IOOptions): Unit {
        let failure = captureHttpRetirementFailure({ => connection.finish(options: options) })
        let recovery = if (lifetime.token.isCancellationRequested && !connection.retirementConfirmed()) {
            captureHttpRetirementFailure({ => abortAndJoinDisposal(connection) })
        } else { None<() -> Nothing> }
        if (let Some(raise) <- failure) { raise() }
        if (let Some(raise) <- recovery) { raise() }
    }

    private func abortAndJoinDisposal(connection: Http2Connection): Unit {
        let abortFailure = captureHttpRetirementFailure(connection.abort)
        let joinFailure = if (abortFailure.isNone() || connection.hasTransportDisposalReceipt()) {
            captureHttpRetirementFailure({ => connection.finish() })
        } else { None<() -> Nothing> }
        if (let Some(raise) <- abortFailure) { raise() }
        if (let Some(raise) <- joinFailure) { raise() }
    }

    private func settleDisposal(entry: PooledHttp2, retired: Bool, replacement: ?PooledHttp2,
        beforeTerminal: Bool): Unit {
        let handoff = synchronized(gate) {
            if (!retired && beforeTerminal && (generation == Http2Generation.Draining || entry.epoch.sealed) &&
                !closed && generation != Http2Generation.Revoking) {
                entry.replacement = None
                true
            } else {
                settleDisposalLocked(entry, retired, replacement, beforeTerminal)
                gate.notifyAll()
                false
            }
        }
        if (handoff) { let _ = startDnsDisposal(entry) }
        else if (!retired && beforeTerminal) { settleReturnedClaim(entry) }
    }

    private func settleDisposalLocked(entry: PooledHttp2, retired: Bool, replacement: ?PooledHttp2,
        beforeTerminal: Bool): Unit {
        if (!retired) {
            entry.replacement = None
            entry.phase = if (beforeTerminal) { Http2PoolPhase.Serving } else { Http2PoolPhase.Quarantined }
            entry.claimant = None
            return
        }
        for (index in 0..entries.size) {
            if (!refEq(entry, entries[index])) { continue }
            if (let Some(next) <- replacement) { entries[index] = next; pinOpening(next) }
            else { entries.remove(at: index) }
            unpinEpoch(entry.epoch)
            entry.pinsReturned = true
            rosterVersion++
            return
        }
    }

    private func confirmSelectedTerminal(entry: PooledHttp2): Unit {
        if (let Some(opening) <- entry.intermediate) { opening.confirmSelectionRetired() }
    }

    private func confirmedIntermediate(entry: PooledHttp2): Bool {
        if (let Some(opening) <- entry.intermediate) {
            return captureHttpRetirementFailure(opening.abandon).isNone()
        }
        true
    }

    private func refreshSlots(entry: PooledHttp2): Unit {
        let (generation, transport) = synchronized(gate) {
            entry.refreshGeneration++
            (entry.refreshGeneration, entry.transport)
        }
        if (let PooledHttpTransport.Http2(connection) <- transport) {
            let slots = connection.poolStreamSlots()
            synchronized(gate) {
                if (generation == entry.refreshGeneration) { entry.streamSlots = slots }
                gate.notifyAll()
            }
        }
    }

    private func wake(): Unit { synchronized(gate) { gate.notifyAll() } }
}

/* The adaptive-selected HTTP/1 leg stays an ordinary response, not a physical
 * transfer. Its head writer, exchange wake, body reads and return path read the
 * same combined fence the H2 views use. */
private class HttpAdaptiveH1Checkout <: Http1PoolLease {
    private let authorize: (IOOptions) -> Unit
    private let retirement: HttpAdaptiveH1Retirement
    private let leave: () -> Unit
    private let drain: () -> Unit
    private let fence: HttpConfigurationFence
    private let returned = AtomicBool(false)
    var unpublished: ?Http1Response = None

    init(connection: HttpClientConnection, authorize: (IOOptions) -> Unit, retirement: HttpAdaptiveH1Retirement,
        leave: () -> Unit, drain: () -> Unit, fence: HttpConfigurationFence) {
        super(connection)
        this.authorize = authorize
        this.retirement = retirement
        this.leave = leave
        this.drain = drain
        this.fence = fence
    }

    public func authorizeDelivery(options: IOOptions): Unit { authorize(options) }
    public override func revocationFence(): ?HttpConfigurationFence { Some(fence) }
    public func returnToPool(options: IOOptions): Bool {
        if (returned.swap(true)) { false } else { retirement.settle(options) }
    }
    public override func withResponseRelease<T>(body: () -> T): T { retirement.owner.run(body) }
    public func leaveCheckout(): Unit { leave() }
    public func markDraining(): Unit { drain() }
}

private struct HttpAdaptiveH1Retirement {
    HttpAdaptiveH1Retirement(let settle: (IOOptions) -> Bool, let owner: Http2EpochRelease) {}
}

/* A held application response keeps both captured authorities pinned, so a
 * configuration receipt cannot turn retired while that body is still owned. */
private class Http2EpochRelease {
    Http2EpochRelease(let gate: Monitor, let epochs: HttpResolverEpochs, let epoch: HttpRequestEpoch,
        let releaseBindings: () -> Unit) {}

    func run<T>(body: () -> T): T {
        let thread = Thread.currentThread.id
        let held: Bool = synchronized(gate) {
            let alreadyReturned = epoch.tls.map { security => security.sealed && !security.hasPins } ?? false
            if (alreadyReturned || epoch.dns.retired()) { false } else {
                epoch.dns.beginPlanning(thread)
                if (let Some(security) <- epoch.tls) { security.beginPlanning(thread) }
                true
            }
        }
        if (!held) { return body() }
        try { body() }
        finally {
            synchronized(gate) {
                epochs.endPlanning(epoch.dns, thread)
                if (let Some(security) <- epoch.tls) { security.endPlanning(thread) }
                gate.notifyAll()
            }
            // The last application owner just released its pin. A sealed
            // generation becomes retirable here, never by a receipt observer.
            if (epoch.tls.isSome()) { releaseBindings() }
        }
    }
}
