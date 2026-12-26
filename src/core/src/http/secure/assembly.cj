package oros.http.secure

import oros.bytes.ByteView
import oros.http.{Http1ConnectionOwnership, Http2Connection, Http2ConnectionLimits, HttpAdaptiveSecuringAssembly,
    HttpAssemblyErrorCode, HttpAssemblyException, HttpAuthenticatedSelection, HttpClientConnection, HttpDuplex,
    HttpLimits, HttpOrigin, HttpPhysicalRetirementEvidence,
    HttpPhysicalRetirementRecovery, HttpTcpRetirementGuardedDirectSecuringAssembly, HttpTunnelSecuringAssembly}
import oros.io.{DirectReader, DirectResource, DirectWriter, IOOptions}
import oros.net.{NetworkBudget, NetworkObserver, NetworkStage, NetworkTimeoutPolicy, Resolver, TcpConnector, TcpDialer,
    TcpDialRetirement, TcpRacePolicy}
import oros.time.Clock
import oros.tls.{TlsClientContext, TlsConnectRetirement, TlsErrorCode, TlsException, TlsHandshakeInfo, TlsProvider,
    TlsReferenceIdentity, TlsSession}
import std.deriving.Derive
import std.net.IPAddress
import std.sync.Monitor

/**
 * The application protocol an authenticated TLS connection was selected for.
 *
 * Adapted from Wirestack `src/internal/http1/http2_connection_pool.cj`
 * (`HttpNegotiatedProtocol`, `selectHttpNegotiatedProtocol`) at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md). Changed for Oros: the value is the outcome of one
 * opt-in handshake instead of a pool-cache key, and there is no wire-number
 * mapping here because nothing serialises it.
 */
@Derive[Equatable, ToString]
public enum HttpTlsProtocol {
    | Http11
    | Http2
}

/**
 * RFC 7301 selection over one completed authenticated handshake.
 *
 * Adapted from Wirestack `selectHttpNegotiatedProtocol` at d496a242
 * (Apache-2.0): an absent selection leaves the protocol unchanged, which for
 * this h2-first profile is HTTP/1.1, and a selection the client did not offer
 * fails closed with `NoSharedAlpn`. It is never mapped to HTTP/1.1, so a peer
 * cannot make its chosen protocol look like the fallback one.
 */
func selectedHttpProtocol(negotiated: ?String): HttpTlsProtocol {
    match (negotiated) {
        case Some("h2") => HttpTlsProtocol.Http2
        case Some("http/1.1") => HttpTlsProtocol.Http11
        case None => HttpTlsProtocol.Http11
        case Some(_) => throw TlsException(TlsErrorCode.NoSharedAlpn,
            "TLS selected an ALPN protocol this client cannot route")
    }
}

/**
 * One authenticated TLS connection together with the protocol TLS selected for
 * it. The duplex belongs to this value until exactly one `intoHttp1` or
 * `intoHttp2` call transfers it to an existing Oros protocol owner; a caller
 * that keeps the result instead must `close` or `abort` it, which retires the
 * TLS engine and the TCP stream once.
 *
 * This type never performs an HTTP exchange and never returns a cleartext
 * duplex: it is the handshake outcome, not a fallback.
 */
public class HttpTlsProtocolSelection <: DirectResource {
    public let origin: HttpOrigin
    public let protocol: HttpTlsProtocol
    /* Negotiated version, cipher, ALPN, resumption and the verified reference
     * identity the provider actually enforced. */
    public let handshake: TlsHandshakeInfo

    private let wire: HttpDuplex
    /* Native engine retirement, recorded by the session that owned it. It does
     * not certify the TCP or other Direct transport. */
    private let retirement: TlsConnectRetirement
    private let gate = Monitor()
    private var transferred = false

    init(origin: HttpOrigin, protocol: HttpTlsProtocol, handshake: TlsHandshakeInfo, wire: HttpDuplex,
        retirement: TlsConnectRetirement) {
        this.origin = origin
        this.protocol = protocol
        this.handshake = handshake
        this.wire = wire
        this.retirement = retirement
    }

    public prop clock: Clock {
        get() {
            wire.clock
        }
    }

    /** Proves the native engine really was released. Raises the exact cleanup
     * failure, or `IllegalStateException` while release is still in flight. */
    public func requireNativeRetirement(): Unit {
        retirement.requireNativeRetirement()
    }

    /** Transfers the authenticated duplex to a new owned HTTP/1.1 connection.
     * Refused unless TLS selected HTTP/1.1 and the duplex is still unclaimed. */
    public func intoHttp1(limits!: HttpLimits = HttpLimits(), readSize!: Int64 = 8192): HttpClientConnection {
        claimFor(HttpTlsProtocol.Http11)
        try {
            HttpClientConnection(origin, wire, ownership: Http1ConnectionOwnership.Owned, limits: limits,
                readSize: readSize)
        } catch (error: Exception) {
            releaseClaim()
            throw error
        } catch (error: Error) {
            releaseClaim()
            throw error
        }
    }

    /** Transfers the authenticated duplex to a new unstarted HTTP/2 connection.
     * Refused unless TLS selected `h2` and the duplex is still unclaimed. */
    public func intoHttp2(connectionLimits!: Http2ConnectionLimits = Http2ConnectionLimits()): Http2Connection {
        claimFor(HttpTlsProtocol.Http2)
        try {
            Http2Connection.client(wire, connectionLimits: connectionLimits)
        } catch (error: Exception) {
            releaseClaim()
            throw error
        } catch (error: Error) {
            releaseClaim()
            throw error
        }
    }

    /* One decision, one transfer: a second owner would run a second protocol
     * engine over the same handshake. */
    private func claimFor(expected: HttpTlsProtocol): Unit {
        synchronized(gate) {
            if (protocol != expected) {
                throw IllegalStateException("TLS selected ${protocol}; this result cannot be read as ${expected}")
            }
            if (transferred) {
                throw IllegalStateException("the authenticated TLS duplex was already transferred")
            }
            transferred = true
        }
    }

    private func releaseClaim(): Unit {
        synchronized(gate) {
            transferred = false
        }
    }

    /* After a transfer the new owner and this value name the same stream, so
     * both terminals are idempotent at the TLS layer rather than refusable. */
    public func close(options!: IOOptions = IOOptions()): Unit {
        wire.resource.close(options: options)
    }
    public func abort(): Unit {
        wire.resource.abort()
    }
    public func isClosed(): Bool {
        wire.resource.isClosed()
    }
}

/**
 * A rejected protocol selection whose retirement could not be proven.
 *
 * The selection failure stays authoritative and is never replaced: it is
 * retained as `primary`, and the unperformed retirement is raised only by an
 * explicit `rethrowRetirement`. This mirrors `Http1ExchangeRetirementFailure`
 * in `oros.http`, where a cleanup refusal must not read as the original cause.
 */
public class HttpTlsSelectionRetirementFailure <: Exception {
    public let primary: Exception
    private let raiseRetirement: () -> Nothing

    init(primary: Exception, raiseRetirement: () -> Nothing) {
        super("TLS selection was rejected and its retirement could not be proven")
        this.primary = primary
        this.raiseRetirement = raiseRetirement
    }

    public func rethrowRetirement(): Nothing {
        raiseRetirement()
    }
}

/**
 * Opt-in HTTP/2-first ALPN selection over authenticated TLS.
 *
 * The context must offer exactly `["h2", "http/1.1"]`, in that preference
 * order, and must be built with `optionalAlpnSelection()`; both are validated
 * when the selector is built, so a caller cannot negotiate a protocol no branch
 * below consumes. Optionality is what makes an absent selection reachable: the
 * provider otherwise refuses it, and no TLS rule requires that refusal.
 * Explicit HTTP/1.1 keeps `HttpsAssembly` and explicit HTTP/2 keeps
 * `Http2TlsConnector`, both of which stay strict.
 *
 * Neither the provider nor the dialer is owned, the context is never mutated or
 * retained beyond the handshake, and no trust or identity failure ever retries
 * the other protocol.
 */
public class HttpTlsProtocolSelector {
    private let channel: AuthenticatedHttpChannel

    public init(provider: TlsProvider, context: TlsClientContext, dialer: TcpDialer, resolver!: ?Resolver = None,
        timeouts!: NetworkTimeoutPolicy = NetworkTimeoutPolicy(), observer!: ?NetworkObserver = None,
        race!: ?TcpRacePolicy = None) {
        let connector = TcpConnector(dialer, resolver: resolver, timeouts: timeouts, observer: observer, race: race)
        channel = AuthenticatedHttpChannel(provider, context, connector, timeouts, TlsHttpProfile.Selected)
    }

    public prop clock: Clock {
        get() {
            channel.clock
        }
    }

    /** Resolves, dials and authenticates the origin once, then reports which
     * protocol TLS selected. A rejected handshake retires the engine and the
     * TCP stream before the exception is raised. */
    public func select(origin: HttpOrigin, options!: IOOptions = IOOptions()): HttpTlsProtocolSelection {
        channel.select(origin, options)
    }
}

/**
 * Adaptive authenticated TLS over a duplex core already acquired.
 *
 * This type has no dialer and implements no `HttpConnectionAssembly`: the single
 * raw or CONNECT dial belongs to `HttpRoute`, which hands the guarded duplex and
 * the native-retirement registration here. The ordered h2-first ALPN profile and
 * its optionality are validated in construction, so the returned two-way choice
 * is the whole result — there is no encoded ALPN string to compare again.
 *
 * Strict behaviour is unchanged: `selectedHttpProtocol` maps an absent selection
 * to HTTP/1.1 and an unknown one to `NoSharedAlpn`, and a trust or identity
 * failure retires both halves without retrying the other protocol.
 */
public class HttpAdaptiveTlsAssembly <: HttpAdaptiveSecuringAssembly {
    private let handshaker: HttpTlsHandshaker
    private var admission: ?HttpTlsRouteLease = None

    public init(provider: TlsProvider, context: TlsClientContext,
        timeouts!: NetworkTimeoutPolicy = NetworkTimeoutPolicy()) {
        handshaker = HttpTlsHandshaker(provider, context, timeouts, TlsHttpProfile.Selected)
    }

    /* The profile and the exact lease that published this assembly are bound
     * here. The plain constructors stay usable without either, as before. */
    func bindAdmission(lease: HttpTlsRouteLease): Unit {
        admission = Some(lease)
    }

    public func authenticateAdaptive(origin: HttpOrigin, wire: HttpDuplex,
        registerRetirementCheck: (() -> Unit) -> Unit, options: IOOptions): HttpAuthenticatedSelection {
        handshaker.authenticateSupplied(origin, wire, registerRetirementCheck, options, admission)
    }
}

/** HTTP/1.1 over an explicitly selected TLS provider. Neither the provider nor the dialer is owned. */
public class HttpsAssembly <: HttpTcpRetirementGuardedDirectSecuringAssembly & HttpTunnelSecuringAssembly {
    private let channel: AuthenticatedHttpChannel
    private var admission: ?HttpTlsRouteLease = None

    public init(provider: TlsProvider, context: TlsClientContext, dialer: TcpDialer, resolver!: ?Resolver = None,
        timeouts!: NetworkTimeoutPolicy = NetworkTimeoutPolicy(), observer!: ?NetworkObserver = None,
        race!: ?TcpRacePolicy = None) {
        let connector = TcpConnector(dialer, resolver: resolver, timeouts: timeouts, observer: observer, race: race)
        channel = AuthenticatedHttpChannel(provider, context, connector, timeouts, TlsHttpProfile.ExplicitHttp11)
    }

    public prop clock: Clock {
        get() {
            channel.clock
        }
    }

    /** The only protocol this assembly can hand out. It is checked against the
     * negotiated ALPN on every call; it is never a fallback claim. */
    public prop negotiatedProtocol: String {
        get() {
            "http/1.1"
        }
    }

    func bindAdmission(lease: HttpTlsRouteLease): Unit {
        admission = Some(lease)
    }

    /* Gate 1: before this assembly's own resolution or dial. An unbound
     * assembly keeps the previous behaviour. */
    public func assemble(origin: HttpOrigin, options!: IOOptions = IOOptions()): HttpDuplex {
        if (admission.isNone()) {
            return channel.openHttp11(origin, options)
        }
        assembleCharged(origin, options, HttpTlsOpening(), tlsClientRetirement(admission))
    }

    public func assembleGuarded(origin: HttpOrigin, guardWire: (HttpDuplex) -> HttpDuplex,
        registerRetirementCheck: (() -> Unit) -> Unit, options: IOOptions): HttpDuplex {
        let retirement = tlsClientRetirement(admission)
        registerRetirementCheck(retirement.requireNativeRetirement)
        assembleCharged(origin, options, HttpTlsOpening(guardWire: Some(guardWire)), retirement)
    }

    protected func assembleGuardedWithTcpRetirement(origin: HttpOrigin, tcpRetirement: TcpDialRetirement,
        guardWire: (HttpDuplex) -> HttpDuplex, registerRetirementCheck: (() -> Unit) -> Unit,
        options: IOOptions): HttpDuplex {
        let retirement = tlsClientRetirement(admission)
        registerRetirementCheck(retirement.requireNativeRetirement)
        assembleCharged(origin, options,
            HttpTlsOpening(guardWire: Some(guardWire), tcpRetirement: Some(tcpRetirement)), retirement)
    }

    private func assembleCharged(origin: HttpOrigin, options: IOOptions, opening: HttpTlsOpening,
        retirement: TlsConnectRetirement): HttpDuplex {
        let use = admission.map {lease => lease.openUse()}
        let wire = try {
            channel.openHttp11(origin, options, retirement, opening)
        } catch (failure: Exception) {
            opening.fail(use, retirement);
            throw failure
        } catch (failure: Error) {
            opening.fail(use, retirement);
            throw failure
        }
        handOffAdmission(use, Some(retirement), wire)
    }

    public func authenticateTunnel(origin: HttpOrigin, wire: HttpDuplex, registerRetirementCheck: (() -> Unit) -> Unit,
        options: IOOptions): HttpDuplex {
        channel.authenticateSupplied(origin, wire, registerRetirementCheck, options, admission).duplex
    }
}

/** Explicit HTTP/2 over authenticated TLS. No HTTP/1 or prior-knowledge fallback.
 *
 * `assemble` and `authenticateTunnel` expose the same authenticated duplex the
 * HTTP/1.1 assembly returns, but only after `h2` was negotiated; an HTTP/2
 * connection pool binds one raw charge through them and builds its own
 * `Http2Connection` over the result. `connect` remains the one-call form for a
 * caller that wants the unstarted connection directly. */
public class Http2TlsConnector <: HttpTunnelSecuringAssembly {
    private let channel: AuthenticatedHttpChannel
    private var admission: ?HttpTlsRouteLease = None

    public init(provider: TlsProvider, context: TlsClientContext, dialer: TcpDialer, resolver!: ?Resolver = None,
        timeouts!: NetworkTimeoutPolicy = NetworkTimeoutPolicy(), observer!: ?NetworkObserver = None,
        race!: ?TcpRacePolicy = None) {
        let connector = TcpConnector(dialer, resolver: resolver, timeouts: timeouts, observer: observer, race: race)
        channel = AuthenticatedHttpChannel(provider, context, connector, timeouts, TlsHttpProfile.ExplicitHttp2)
    }

    public prop clock: Clock {
        get() {
            channel.clock
        }
    }

    /** The only protocol this connector can hand out. It is checked against the
     * negotiated ALPN on every call; it is never a fallback claim. */
    public prop negotiatedProtocol: String {
        get() {
            "h2"
        }
    }

    func bindAdmission(lease: HttpTlsRouteLease): Unit {
        admission = Some(lease)
    }

    /** Returns an owned, unstarted connection. The caller starts and finishes it in a scope. */
    public func connect(
        origin: HttpOrigin,
        options!: IOOptions = IOOptions(),
        connectionLimits!: Http2ConnectionLimits = Http2ConnectionLimits()
    ): Http2Connection {
        let wire = assemble(origin, options: options)
        checkedH2(wire, options, {=> Http2Connection.client(wire, connectionLimits: connectionLimits)})
    }

    /** The authenticated `h2` duplex, for a pool that constructs its own
     * connection. Absence is refused exactly as `connect` refuses it. */
    public func assemble(origin: HttpOrigin, options!: IOOptions = IOOptions()): HttpDuplex {
        match (admission) {
            case Some(lease) =>
                let retirement = TlsConnectRetirement(lease.claimEngine)
                let opening = HttpTlsOpening()
                let use = Some(lease.openUse())
                let wire = try {
                    channel.openHttp2(origin, options, retirement, opening)
                } catch (failure: Exception) {
                    opening.fail(use, retirement);
                    throw failure
                } catch (failure: Error) {
                    opening.fail(use, retirement);
                    throw failure
                }
                handOffAdmission(use, Some(retirement), wire)
            case None => channel.openHttp2(origin, options)
        }
    }

    /** Authenticates an already-connected tunnel duplex as `h2`, registering
     * the native retirement check before the engine exists, exactly as the
     * HTTP/1.1 assembly does. This adds no second transport SPI. */
    public func authenticateTunnel(origin: HttpOrigin, wire: HttpDuplex, registerRetirementCheck: (() -> Unit) -> Unit,
        options: IOOptions): HttpDuplex {
        channel.authenticateSupplied(origin, wire, registerRetirementCheck, options, admission).duplex
    }
}

// The use keeps the credential alive during a dial. It is not permission to
// enter the native factory if the issuing lease was sealed in the meantime.
private func tlsClientRetirement(admission: ?HttpTlsRouteLease): TlsConnectRetirement {
    if (let Some(lease) <- admission) {
        return TlsConnectRetirement(lease.claimEngine)
    }
    TlsConnectRetirement()
}

private func checkedH2(wire: HttpDuplex, options: IOOptions, create: () -> Http2Connection): Http2Connection {
    try {
        options.checkActive(wire.clock)
        create()
    } catch (error: Exception) {
        discard(wire.resource);
        throw error
    } catch (error: Error) {
        discard(wire.resource);
        throw error
    }
}

/*
 * The three ALPN profiles Oros can build. `ExplicitHttp11` and `ExplicitHttp2`
 * keep one required protocol each; `Selected` is the h2-first pair whose
 * outcome may be either implementation. A profile is checked against the
 * context before any I/O, so a context can never negotiate a protocol no branch
 * consumes.
 */
enum TlsHttpProfile {
    | ExplicitHttp11
    | ExplicitHttp2
    | Selected

    /* Value equality so the channel can key on the profile without matching twice. */
    operator func ==(other: TlsHttpProfile): Bool {
        match ((this, other)) {
            case (ExplicitHttp11, ExplicitHttp11) => true
            case (ExplicitHttp2, ExplicitHttp2) => true
            case (Selected, Selected) => true
            case _ => false
        }
    }
}

private func validateHttpProfile(profile: TlsHttpProfile, offered: Array<String>): Unit {
    match (profile) {
        case TlsHttpProfile.ExplicitHttp11 =>
            if (!(offered.isEmpty() || (offered.size == 1 && offered[0] == "http/1.1"))) {
                throw IllegalArgumentException("TLS assembly requires ALPN http/1.1")
            }
        case TlsHttpProfile.ExplicitHttp2 =>
            if (offered.size != 1 || offered[0] != "h2") {
                throw IllegalArgumentException("TLS assembly requires ALPN h2")
            }
        case TlsHttpProfile.Selected =>
            if (offered.size != 2 || offered[0] != "h2" || offered[1] != "http/1.1") {
                throw IllegalArgumentException(
                    "TLS protocol selection requires the h2-first ALPN profile [\"h2\", \"http/1.1\"]")
            }
    }
}

private func checkedHttpAlpn(profile: TlsHttpProfile, context: TlsClientContext): Array<String> {
    let offered = context.alpnProtocols()
    validateHttpProfile(profile, offered)
    if (profile == TlsHttpProfile.Selected && !context.alpnOptional) {
        throw IllegalArgumentException("TLS protocol selection requires a context built with optionalAlpnSelection()")
    }
    if (!(profile == TlsHttpProfile.Selected) && context.alpnOptional) {
        throw IllegalArgumentException("explicit ALPN assemblies require a strict ALPN context")
    }
    offered
}

private func referenceFor(origin: HttpOrigin): TlsReferenceIdentity {
    if (!origin.isSecure) {
        throw HttpAssemblyException(HttpAssemblyErrorCode.InvalidOrigin, "TLS assembly requires an https origin")
    }
    let host = origin.endpointHost
    match (IPAddress.tryParse(host)) {
        case Some(address) => TlsReferenceIdentity.ip(address)
        case None => TlsReferenceIdentity.dns(host)
    }
}

/* One completed handshake and the stage budget still in force. */
class SecureHandshake {
    let session: TlsSession
    let expectedIdentity: ?String
    let options: IOOptions
    init(session: TlsSession, expectedIdentity: ?String, options: IOOptions) {
        this.session = session
        this.expectedIdentity = expectedIdentity
        this.options = options
    }
}

private class AuthenticatedHttpChannel {
    private let handshaker: HttpTlsHandshaker
    private let connector: TcpConnector

    init(provider: TlsProvider, context: TlsClientContext, connector: TcpConnector, timeouts: NetworkTimeoutPolicy,
        profile: TlsHttpProfile) {
        handshaker = HttpTlsHandshaker(provider, context, timeouts, profile)
        this.connector = connector
    }

    public prop clock: Clock {
        get() {
            connector.clock
        }
    }

    /* Explicit HTTP/1.1: one required protocol, with the documented empty-offer
     * tolerance. Never yields an `h2` duplex. */
    func openHttp11(origin: HttpOrigin, options: IOOptions): HttpDuplex {
        let handshake = openSession(origin, options)
        authenticatedDuplex(handshake.session, handshake.expectedIdentity, "http/1.1", handshaker.tolerateAbsentAlpn,
            handshake.options)
    }

    /* The same opening with retirement evidence. The receipt registers before
     * any engine exists and is completed by the session's real release, so an
     * admitted caller can settle on proof instead of guessing. */
    func openHttp11(origin: HttpOrigin, options: IOOptions, retirement: TlsConnectRetirement,
        opening: HttpTlsOpening): HttpDuplex {
        let handshake = openSession(origin, options, retirement: retirement, ownedOpening: opening)
        authenticatedDuplex(handshake.session, handshake.expectedIdentity, "http/1.1", handshaker.tolerateAbsentAlpn,
            handshake.options, retirement: retirement)
    }

    /* Explicit HTTP/2: absence is not accepted, because a peer that selects
     * nothing did not agree to speak `h2`. */
    func openHttp2(origin: HttpOrigin, options: IOOptions): HttpDuplex {
        let handshake = openSession(origin, options)
        authenticatedDuplex(handshake.session, handshake.expectedIdentity, "h2", false, handshake.options)
    }

    func openHttp2(origin: HttpOrigin, options: IOOptions, retirement: TlsConnectRetirement,
        opening: HttpTlsOpening): HttpDuplex {
        let handshake = openSession(origin, options, retirement: retirement, ownedOpening: opening)
        authenticatedDuplex(handshake.session, handshake.expectedIdentity, "h2", false, handshake.options,
            retirement: retirement)
    }

    /* H2-first selection: the handshake decides, and only a selection this
     * client offered is routed. */
    func select(origin: HttpOrigin, options: IOOptions): HttpTlsProtocolSelection {
        /* One receipt per selector call: it is the native-half evidence the
         * caller can query after a refusal, and it never stands in for the
         * Direct/TCP stop below. */
        let retirement = TlsConnectRetirement()
        let handshake = openSession(origin, options, retirement: retirement)
        let session = handshake.session
        try {
            let info = verifiedHandshake(session, handshake.expectedIdentity)
            let protocol = selectedHttpProtocol(info.negotiatedAlpn)
            handshake.options.checkActive(session.clock)
            HttpTlsProtocolSelection(origin, protocol, info, secureDuplex(session), retirement)
        } catch (error: Exception) {
            retireSelection(session, retirement, error)
        } catch (error: Error) {
            failSelection(session, retirement, error)
        }
    }

    /* Resolve, dial and authenticate once; the caller owns the session. */
    func openSession(origin: HttpOrigin, options: IOOptions, retirement!: ?TlsConnectRetirement = None,
        ownedOpening!: ?HttpTlsOpening = None): SecureHandshake {
        let opening = if (let Some(existing) <- ownedOpening) {
            existing
        } else {
            HttpTlsOpening()
        }
        try {
            let reference = referenceFor(origin)
            let connection = if (let Some(witness) <- opening.tcpRetirement) {
                connector.connect(origin.endpointHost, UInt16(origin.port), witness, options: options)
            } else {
                connector.connect(origin.endpointHost, UInt16(origin.port), options: options)
            }
            let direct = connection.views.direct
            opening.unconsumed = Some(direct)
            let raw = HttpDuplex.of(direct)
            let wire = opening.guardWire(raw)
            let budget = handshaker.budget(options, wire.clock)
            handshaker.onWire(origin, reference, wire, budget, retirement: retirement, opening: opening)
        } catch (failure: Exception) {
            if (ownedOpening.isNone()) {
                opening.fail(None, retirement)
            }
            throw failure
        } catch (failure: Error) {
            if (ownedOpening.isNone()) {
                opening.fail(None, retirement)
            }
            throw failure
        }
    }

    func authenticateSupplied(origin: HttpOrigin, wire: HttpDuplex, register: (() -> Unit) -> Unit, options: IOOptions,
        admission: ?HttpTlsRouteLease): HttpAuthenticatedSelection {
        handshaker.authenticateSupplied(origin, wire, register, options, admission)
    }
}

// All TLS profiles share the same configured handshake over a guarded wire.
// This owner has no resolver or dialer, including when used through CONNECT.
class HttpTlsHandshaker {
    private let provider: TlsProvider
    private let context: TlsClientContext
    let policy: NetworkTimeoutPolicy
    private let role: TlsHttpProfile
    let tolerateAbsentAlpn: Bool

    init(provider: TlsProvider, context: TlsClientContext, policy: NetworkTimeoutPolicy, role: TlsHttpProfile) {
        let offered = checkedHttpAlpn(role, context)
        this.role = role
        tolerateAbsentAlpn = role == TlsHttpProfile.ExplicitHttp11 && offered.isEmpty()
        this.provider = provider
        this.context = context
        this.policy = policy
    }

    // The caller owns the one raw acquisition and registers its independent native receipt.
    func authenticateSupplied(origin: HttpOrigin, wire: HttpDuplex, register: (() -> Unit) -> Unit, options: IOOptions,
        admission: ?HttpTlsRouteLease): HttpAuthenticatedSelection {
        let retirement = tlsClientRetirement(admission)
        let use = admission.map {lease => lease.openUse()}
        authenticateWire(origin, wire, register, options, use, retirement, retirement.requireNativeRetirement)
    }

    /* The prepared path: the pool already activated this generation's pin and
     * supplies the opening's original authority. Both are read by the claim
     * this receipt carries, immediately before the provider's factory.
     *
     * The registered check is this exact attempt's, not a native-only half:
     * the pool's rollback must not report the generation retired while this
     * attempt's counted use is still outstanding. */
    func authenticatePrepared(origin: HttpOrigin, wire: HttpDuplex, register: (() -> Unit) -> Unit, options: IOOptions,
        use: HttpTlsUse, retirement: TlsConnectRetirement,
        check: () -> Unit): HttpAuthenticatedSelection {
        authenticateWire(origin, wire, register, options, Some(use), retirement, check)
    }

    private func authenticateWire(origin: HttpOrigin, wire: HttpDuplex, register: (() -> Unit) -> Unit,
        options: IOOptions, use: ?HttpTlsUse, retirement: TlsConnectRetirement,
        registered: () -> Unit): HttpAuthenticatedSelection {
        let opening = HttpTlsOpening(unconsumed: Some(wire.resource))
        let handshake = try {
            if (role == TlsHttpProfile.Selected) {
                let stage = budget(options, wire.clock)
                register(registered)
                onWire(origin, referenceFor(origin), wire, stage, retirement: Some(retirement), opening: opening)
            } else {
                register(registered)
                let reference = referenceFor(origin)
                onWire(origin, reference, wire, budget(options, wire.clock), retirement: Some(retirement),
                    opening: opening)
            }
        } catch (failure: Exception) {
            opening.fail(use, retirement);
            throw failure
        } catch (failure: Error) {
            opening.fail(use, retirement);
            throw failure
        }
        try {
            finishSupplied(handshake, use, retirement)
        } catch (failure: Exception) {
            retireRejectedHandshake(handshake.session, use, retirement);
            throw failure
        } catch (failure: Error) {
            retireRejectedHandshake(handshake.session, use, retirement);
            throw failure
        }
    }

    private func retireRejectedHandshake(session: TlsSession, use: ?HttpTlsUse,
        retirement: TlsConnectRetirement): Unit {
        discardSession(session)
        if (!(role == TlsHttpProfile.Selected)) {
            recordFailure(Some(retirement))
        }
        admissionAfterFailure(use, Some(retirement))
    }

    private func finishSupplied(handshake: SecureHandshake, use: ?HttpTlsUse,
        retirement: TlsConnectRetirement): HttpAuthenticatedSelection {
        let session = handshake.session
        let info = verifiedHandshake(session, handshake.expectedIdentity)
        let protocol = match (role) {
            case TlsHttpProfile.Selected => selectedHttpProtocol(info.negotiatedAlpn)
            case TlsHttpProfile.ExplicitHttp11 =>
                requireHttpAlpn(info.negotiatedAlpn, "http/1.1", tolerateAbsentAlpn)
                HttpTlsProtocol.Http11
            case TlsHttpProfile.ExplicitHttp2 =>
                requireHttpAlpn(info.negotiatedAlpn, "h2", false)
                HttpTlsProtocol.Http2
        }
        handshake.options.checkActive(session.clock)
        let wire = admittedDuplex(use, Some(retirement), secureDuplex(session, retirement: Some(retirement)))
        match (protocol) {
            case HttpTlsProtocol.Http11 => HttpAuthenticatedSelection.Http1(wire)
            case HttpTlsProtocol.Http2 => HttpAuthenticatedSelection.Http2(wire)
        }
    }

    /* The handshake stage budget for a wire that already exists. */
    func budget(options: IOOptions, clock: Clock): IOOptions {
        let stage = NetworkBudget(clock, options: options, policy: policy).forStage(NetworkStage.TlsHandshake)
        stage.options.checkActive(clock)
        stage.options
    }

    // Passing the precomputed arguments to connect transfers the raw owner.
    func onWire(origin: HttpOrigin, reference: TlsReferenceIdentity, wire: HttpDuplex, options: IOOptions,
        retirement!: ?TlsConnectRetirement = None, opening!: HttpTlsOpening): SecureHandshake {
        let sni = match (reference) {
            case TlsReferenceIdentity.Dns(name) => Some(name)
            case TlsReferenceIdentity.Ip(_) => None<String>
        }
        let peerPort = Some(UInt16(origin.port))
        let terminal = checkedCiphertextTerminal(wire.resource)
        let expected = Some(reference.text)
        options.checkActive(wire.clock)
        opening.transfer()
        let session = TlsSession
            .connect(provider, context, reference, wire.reader, wire.writer, terminal, serverName: sni,
                peerPort: peerPort, options: options, retirement: retirement)
        try {
            SecureHandshake(session, expected, options)
        } catch (failure: Exception) {
            discardSession(session);
            throw failure
        } catch (failure: Error) {
            discardSession(session);
            throw failure
        }
    }
}

// A successful stop passed to TLS includes any HTTP wrapper's physical
// verdict, without a reverse dependency from oros.tls to HTTP.
private func checkedCiphertextTerminal(resource: DirectResource): DirectResource {
    if (let Some(evidence) <- (resource as HttpPhysicalRetirementEvidence)) {
        return VerifiedCiphertextTerminal(resource, evidence)
    }
    resource
}

private class VerifiedCiphertextTerminal <: DirectResource {
    private let terminal: DirectResource
    private let evidence: HttpPhysicalRetirementEvidence

    init(terminal: DirectResource, evidence: HttpPhysicalRetirementEvidence) {
        this.terminal = terminal
        this.evidence = evidence
    }

    public prop clock: Clock {
        get() {
            terminal.clock
        }
    }
    public func isClosed(): Bool {
        evidence.physicalRetirementConfirmed()
    }

    public func close(options!: IOOptions): Unit {
        terminal.close(options: options)
        requirePhysicalStop()
    }

    public func abort(): Unit {
        terminal.abort()
        requirePhysicalStop()
    }

    private func requirePhysicalStop(): Unit {
        if (!evidence.physicalRetirementConfirmed()) {
            throw IllegalStateException("TLS ciphertext transport retirement was not confirmed")
        }
    }
}

/*
 * A refused selection must retire both halves and must not report either as
 * the other. `TlsSession.abort` releases the engine once (proven through the
 * receipt) and stops the Direct transport once; a refused stop is recorded in
 * `transportStopFailure` and surfaced here instead of being folded into the
 * selection failure.
 *
 * Wirestack kept these apart too: its handshaker aborted the transport with
 * `AbortReason.ProtocolFailure` and rethrew the original error.
 */
private func retireSelection(session: TlsSession, retirement: TlsConnectRetirement, primary: Exception): Nothing {
    // Check native evidence even if abort already reported a Direct failure.
    var refusal: ?() -> Nothing = None
    try {
        session.abort()
    } catch (failure: Exception) {
        refusal = Some({=> throw failure})
    } catch (failure: Error) {
        refusal = Some({=> throw failure})
    }
    try {
        retirement.requireNativeRetirement()
    } catch (failure: Exception) {
        if (refusal.isNone()) {
            refusal = Some({=> throw failure})
        }
    } catch (failure: Error) {
        if (refusal.isNone()) {
            refusal = Some({=> throw failure})
        }
    }
    if (refusal.isNone() && let Some(error) <- session.transportStopFailure) {
        refusal = Some({=> throw error})
    }
    if (let Some(raise) <- refusal) {
        throw HttpTlsSelectionRetirementFailure(primary, raise)
    }
    throw primary
}

/* An Error is not an Exception: it keeps its own identity and is rethrown after
 * the same one-shot retirement attempt. */
private func failSelection(session: TlsSession, retirement: TlsConnectRetirement, primary: Error): Nothing {
    try {
        try {
            session.abort()
        } catch (_: Exception) {} catch (_: Error) {}
        retirement.requireNativeRetirement()
    } catch (_: Exception) {} catch (_: Error) {}
    throw primary
}

func verifiedHandshake(session: TlsSession, expected: ?String): TlsHandshakeInfo {
    let info = session
        .handshakeInfo()
        .getOrThrow({
            => TlsException(TlsErrorCode.UnsupportedCapability, "provider does not attest its handshake")
        })
    if (expected.isSome() && info.verifiedReferenceIdentity != expected) {
        throw TlsException(TlsErrorCode.IdentityMismatch, "provider did not authenticate this origin")
    }
    info
}

/* The validated post-handshake step for one explicitly pinned protocol. */
private func authenticatedDuplex(session: TlsSession, expected: ?String, protocol: String, allowAbsent: Bool,
    options: IOOptions, retirement!: ?TlsConnectRetirement = None): HttpDuplex {
    try {
        let info = verifiedHandshake(session, expected)
        requireHttpAlpn(info.negotiatedAlpn, protocol, allowAbsent)
        options.checkActive(session.clock)
        secureDuplex(session, retirement: retirement)
    } catch (error: Exception) {
        discardSession(session);
        recordFailure(retirement);
        throw error
    } catch (error: Error) {
        discardSession(session);
        recordFailure(retirement);
        throw error
    }
}

private func requireHttpAlpn(negotiated: ?String, protocol: String, allowAbsent: Bool): Unit {
    if (negotiated != Some(protocol) && !(allowAbsent && negotiated.isNone())) {
        throw TlsException(TlsErrorCode.NoSharedAlpn, "TLS peer did not negotiate ${protocol}")
    }
}

/* A refused post-handshake step still leaves a release to prove; the next
 * `requireNativeRetirement` reports whatever the session could not finish. */
private func recordFailure(retirement: ?TlsConnectRetirement): Unit {
    match (retirement) {
        case Some(receipt) => try {
            receipt.requireNativeRetirement()
        } catch (_: Exception) {} catch (_: Error) {}
        case None => ()
    }
}

/* One stream, three capabilities: the session is the reader, the writer and the
 * terminal, so no second transport object is introduced. */
func secureDuplex(session: TlsSession, retirement!: ?TlsConnectRetirement = None): HttpDuplex {
    let stream = SecureStream(session, retirement)
    HttpDuplex(stream, stream, stream)
}

private class SecureStream <: DirectReader & DirectWriter & DirectResource & HttpPhysicalRetirementRecovery {
    private let session: TlsSession
    private let retirement: ?TlsConnectRetirement
    init(session: TlsSession, retirement: ?TlsConnectRetirement) {
        this.session = session
        this.retirement = retirement
    }
    public prop clock: Clock {
        get() {
            session.clock
        }
    }
    public func read(destination: Array<Byte>, options!: IOOptions): Int64 {
        session.read(destination, options: options)
    }
    public func write(source: ByteView, options!: IOOptions): Int64 {
        session.write(source, options: options)
    }
    public func close(options!: IOOptions): Unit {
        session.close(options: options)
    }
    public func abort(): Unit {
        session.abort()
    }
    public func isClosed(): Bool {
        session.isClosed()
    }
    /* The TLS session's own record: engine released *and* the underlying
     * duplex really stopped. A wrapper close alone is not this proof. */
    public func physicalRetirementConfirmed(): Bool {
        if (let Some(receipt) <- retirement) {
            return receipt.combinedRetirementConfirmed()
        }
        session.physicalRetirementConfirmed()
    }

    public func retryPhysicalRetirement(): Bool {
        if (let Some(receipt) <- retirement) {
            return receipt.retryCombinedRetirement()
        }
        session.physicalRetirementConfirmed()
    }
}

// A secondary cleanup failure cannot replace the validation/acquisition exception.
func discard(resource: DirectResource): Unit {
    try {
        resource.abort()
    } catch (_: Exception) {} catch (_: Error) {}
}

func discardSession(session: TlsSession): Unit {
    try {
        session.abort()
    } catch (_: Exception) {} catch (_: Error) {}
}
