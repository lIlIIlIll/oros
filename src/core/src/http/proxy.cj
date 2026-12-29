/*
 * Explicit HTTP proxy policy: endpoint identity, NO_PROXY matching and the
 * per-URL direct-or-proxy decision.
 *
 * Adapted from Wirestack `src/http/proxy.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-http1.md).
 *
 * Changed for Oros:
 *   - the package is `oros.http` and every URL is the existing `HttpOrigin`;
 *   - the endpoint keeps a host spelling or a parsed `std.net.IPAddress`, so a
 *     typed address never re-enters DNS;
 *   - `HttpProxyConfig` no longer carries a resolver: resolution is the
 *     network assembly's decision, and this file makes none;
 *   - `authorization` drops Wirestack's unused `OperationContext`, which this
 *     local policy never observed, and propagates provider failures and
 *     invalid fields before any connection is acquired (only `None` means
 *     "no credentials").
 *
 * Scope: no environment variable, PAC or WPAD lookup occurs. In addition to
 * proxy policy, this file hosts the CONNECT tunnel handshake helper and
 * securing/retirement interfaces over an already-acquired `HttpDuplex`;
 * connection dialing remains owned by the client assembly.
 */

package oros.http

import oros.text.asciiCaseEquals
import oros.io.{DirectResource, IOOptions}
import oros.net.{NetworkBudget, NetworkStage, NetworkTimeoutPolicy, TcpDialRetirement}
import oros.time.Clock
import std.collection.ArrayList
import std.net.IPAddress
import std.sync.Monitor

/* Provider-neutral proxy endpoint. A typed IP never enters DNS. */
public class HttpProxyEndpoint {
    /* Host spelling when the endpoint was configured by name. */
    public let hostName: ?String
    /* Parsed address when the endpoint was configured by literal. */
    public let ipAddress: ?IPAddress
    /* TCP port of the proxy, never zero. */
    public let port: UInt16
    /* Stable `host:port` or `[address]:port` identity used in diagnostics. */
    public let identity: String

    private init(hostName: ?String, ipAddress: ?IPAddress, port: UInt16, identity: String) {
        if (port == 0) { throw IllegalArgumentException("HTTP proxy port must be non-zero") }
        this.hostName = hostName
        this.ipAddress = ipAddress
        this.port = port
        this.identity = identity
    }

    /* Builds a name-based endpoint; the spelling is lowercased and validated as a DNS name. */
    public static func hostname(value: String, port: UInt16): HttpProxyEndpoint {
        let host = normalizeProxyHostName(value)
        HttpProxyEndpoint(Some(host), None<IPAddress>, port, "${host}:${port}")
    }

    /* Builds a literal endpoint; no name is retained and no resolver is involved. */
    public static func address(value: IPAddress, port: UInt16): HttpProxyEndpoint {
        let encoded = proxyAddressIdentity(value)
        HttpProxyEndpoint(None<String>, Some(value), port, "${encoded}:${port}")
    }
}

/*
 * Supplies a proxy `Proxy-Authorization` field value for one target. Called
 * only when a request is actually constructed for the configured proxy, never
 * for a direct request.
 */
public interface HttpProxyAuthorizationProvider {
    func authorization(proxy: HttpProxyEndpoint, target: HttpOrigin): ?String
}

/*
 * NO_PROXY rules: `*`, a name, an optional leading dot or `*.`, and an optional
 * explicit port. Matching is case-insensitive on the host and exact on the port
 * when the rule names one.
 */
public class NoProxyPolicy {
    private let ownedRules: Array<NoProxyRule>

    public init() {
        ownedRules = Array<NoProxyRule>()
    }

    public init(patterns: Array<String>) {
        if (patterns.size > 256) { throw IllegalArgumentException("NO_PROXY has too many patterns") }
        let rules = ArrayList<NoProxyRule>()
        for (pattern in patterns) { rules.add(parseNoProxyRule(pattern)) }
        ownedRules = rules.toArray()
    }

    public func matches(origin: HttpOrigin): Bool {
        for (rule in ownedRules) {
            if (rule.matches(origin.host, origin.port)) { return true }
        }
        false
    }
}

/* The decision for one URL, made before any connection is acquired. */
public enum HttpProxyRoute {
    | Direct
    | Proxy(HttpProxyConfig)
}

/* Explicit proxy configuration; no environment, PAC, or WPAD lookup occurs. */
public class HttpProxyConfig {
    public let endpoint: HttpProxyEndpoint
    public let noProxy: NoProxyPolicy
    public let authorizationProvider: ?HttpProxyAuthorizationProvider
    let timeouts: NetworkTimeoutPolicy

    public init(endpoint: HttpProxyEndpoint,
        noProxy!: NoProxyPolicy = NoProxyPolicy(),
        authorizationProvider!: ?HttpProxyAuthorizationProvider = None<HttpProxyAuthorizationProvider>,
        connectTimeout!: ?Duration = None) {
        this.endpoint = endpoint
        this.noProxy = noProxy
        this.authorizationProvider = authorizationProvider
        timeouts = NetworkTimeoutPolicy(proxyConnect: connectTimeout)
    }

    public func routeFor(origin: HttpOrigin): HttpProxyRoute {
        if (noProxy.matches(origin)) { HttpProxyRoute.Direct } else { HttpProxyRoute.Proxy(this) }
    }

    /** Only None means "send no credential". A failed provider or invalid
     * field stops the request before any connection is acquired. */
    public func authorization(target: HttpOrigin): ?String {
        match (authorizationProvider) {
            case Some(value) =>
                match (value.authorization(endpoint, target)) {
                    case Some(header) =>
                        requireHttp1ProxyAuthorization(header)
                        Some(header)
                    case None => None<String>
                }
            case None => None<String>
        }
    }
}

/* Per-message routing, never a pool key or a stored credential. */
struct Http1ProxyRequest {
    let absoluteForm: Bool
    let authorization: ?String
    let allowReuse: Bool
    let selectedProxy: ?HttpProxyConfig
    let openingFence: ?HttpConfigurationFence

    init(absoluteForm: Bool, authorization: ?String, selectedProxy!: ?HttpProxyConfig = None,
        openingFence!: ?HttpConfigurationFence = None) {
        this.openingFence = openingFence
        this.selectedProxy = selectedProxy
        this.absoluteForm = absoluteForm
        this.authorization = authorization
        allowReuse = if (!absoluteForm) { authorization.isNone() } else if (let Some(value) <- authorization) {
            var end: Int64 = 0
            while (end < value.size && value[end] != 0x20) { end++ }
            if (end < value.size) {
                let scheme = value[0..end]
                asciiCaseEquals(scheme, "Basic") || asciiCaseEquals(scheme, "Bearer") || asciiCaseEquals(scheme, "Digest")
            } else { false }
        } else { true }
    }
}

func appendHttp1RequestTarget(builder: StringBuilder, origin: HttpOrigin, authority: String, forward: Bool): Unit {
    if (forward) { builder.append("http://"); builder.append(authority) }
    builder.append(origin.requestTarget)
}

func http1ProxyOwnedHeader(name: String): Bool {
    name.size >= 6 && asciiCaseEquals(name, 0, 6, "proxy-")
}

func appendHttp1ProxyAuthorization(builder: StringBuilder, forwarding: ?Http1ProxyRequest): Unit {
    if (let Some(proxy) <- forwarding && proxy.absoluteForm && let Some(value) <- proxy.authorization) {
        builder.append("Proxy-Authorization: ")
        builder.append(value)
        builder.append("\r\n")
    }
}

/** Authenticates an already connected Direct duplex for an HTTPS proxy
 * route. Before acquiring a security engine, the adapter registers its
 * retirement check. Registration is synchronous and must not escape this
 * call. This does not supply a resolver, dialer or transport. */
public interface HttpTunnelSecuringAssembly <: HttpConnectionAssembly {
    /** Exact application protocol of every authenticated duplex. */
    prop negotiatedProtocol: String
    func authenticateTunnel(origin: HttpOrigin, wire: HttpDuplex,
        registerRetirementCheck: (() -> Unit) -> Unit, options: IOOptions): HttpDuplex
}

/** A direct HTTPS assembly that retains its own dial policy. It hands each
 * acquired raw duplex to `guardWire` before TLS starts; thereafter it must
 * use the returned terminal. Both callbacks are synchronous and attempt-local. */
public interface HttpGuardedDirectSecuringAssembly <: HttpConnectionAssembly {
    func assembleGuarded(origin: HttpOrigin, guardWire: (HttpDuplex) -> HttpDuplex,
        registerRetirementCheck: (() -> Unit) -> Unit, options: IOOptions): HttpDuplex
}

/** A direct security assembly whose own TCP connector accepts the opening's
 * retirement witness, including any racing loser disposal. */
protected abstract class HttpTcpRetirementGuardedDirectSecuringAssembly <: HttpGuardedDirectSecuringAssembly {
    protected func assembleGuardedWithTcpRetirement(origin: HttpOrigin, tcpRetirement: TcpDialRetirement,
        guardWire: (HttpDuplex) -> HttpDuplex, registerRetirementCheck: (() -> Unit) -> Unit,
        options: IOOptions): HttpDuplex
}

/* The checkout's intermediate raw owner. Forwarding of actual I/O stays on
 * the original Direct capabilities. No allocator, queue or worker lives here. */
class HttpAssemblyRetirement <: DirectResource & HttpPhysicalRetirementEvidence {
    private let rawGate = Monitor()
    private var rawAbortOwner: ?Thread = None
    private var raw: ?DirectResource = None
    private var retired = false
    private var checkSecurity: ?() -> Unit = None
    private var opening: Bool
    let tcpDial: ?TcpDialRetirement
    private var openingAbortFailure: ?() -> Nothing = None
    private let trackRetiredDiagnostic: Bool
    private var rawDiagnostic: ?() -> Nothing = None
    private var selected: ?DirectResource = None
    private var selectionAbortFailure: ?() -> Nothing = None

    init(trackOpeningAbort!: Bool = false, trackTcp!: Bool = false, trackRetiredDiagnostic!: Bool = false) {
        opening = trackOpeningAbort
        tcpDial = if (trackTcp) { Some(TcpDialRetirement()) } else { None<TcpDialRetirement> }
        this.trackRetiredDiagnostic = trackRetiredDiagnostic
    }
    func finishOpening(): Unit { synchronized(rawGate) { opening = false; rawGate.notifyAll() } }
    func trackSelection(terminal: DirectResource): Unit { selected = Some(terminal) }
    func confirmSelectionRetired(): Unit { selected = None; selectionAbortFailure = None }

    private func recoverSelection(terminal: DirectResource): Bool {
        if (!synchronized(rawGate) { opening } &&
            let Some(recovery) <- (terminal as HttpPhysicalRetirementRecovery)) {
            return recovery.retryPhysicalRetirement()
        }
        false
    }

    func retireSelection(): Unit {
        if (opening && let Some(raise) <- selectionAbortFailure) { raise() }
        if (let Some(terminal) <- selected) {
            if (recoverSelection(terminal)) { confirmSelectionRetired(); return }
            try {
                terminal.abort()
                requireHttpTransportRetired(terminal)
                confirmSelectionRetired()
            }
            catch (failure: Exception) {
                if (opening) { selectionAbortFailure = Some({ => throw failure }) }
                throw failure
            } catch (failure: Error) {
                if (opening) { selectionAbortFailure = Some({ => throw failure }) }
                throw failure
            }
        }
    }
    func bind(resource: DirectResource): Unit { synchronized(rawGate) { raw = Some(resource) } }
    func guardWire(wire: HttpDuplex): HttpDuplex {
        bind(wire.resource)
        HttpDuplex(wire.reader, wire.writer, this)
    }
    func hasBoundWire(): Bool { synchronized(rawGate) { raw.isSome() } }
    public prop clock: Clock { get() { let terminal = synchronized(rawGate) { raw.getOrThrow() }; terminal.clock } }
    public func isClosed(): Bool {
        let terminal = synchronized(rawGate) { raw.getOrThrow() }
        terminal.isClosed()
    }
    public func physicalRetirementConfirmed(): Bool { synchronized(rawGate) { retired } }

    public func close(options!: IOOptions = IOOptions()): Unit {
        let terminal = synchronized(rawGate) {
            if (retired) { return }
            raw.getOrThrow()
        }
        let failure = captureHttpRetirementFailure({ => terminal.close(options: options) })
        let fate = http1RetirementAfterTerminal(terminal, failure)
        if (fate.isRetired()) { synchronized(rawGate) { retired = true; rawGate.notifyAll() } }
        if (let Http1TransportEnd.Unconfirmed(raise) <- fate && let Some(report) <- raise) { report() }
        if (let Some(report) <- failure) { report() }
    }
    public func abort(): Unit {
        // Route rollback and TLS's retained receipt share this raw arbiter.
        // Abort can still interrupt a lower graceful close.
        let current = Thread.currentThread
        let terminal = synchronized(rawGate) {
            while (let Some(owner) <- rawAbortOwner) {
                if (owner.id == current.id) { throw IllegalStateException("HTTP wire abort cannot join itself") }
                rawGate.wait()
            }
            if (retired) { return }
            if (opening && let Some(failed) <- openingAbortFailure) { failed() }
            let resource = raw.getOrThrow()
            rawAbortOwner = Some(current)
            resource
        }
        let (fate, failure) = abortHttp1Transport(terminal)
        synchronized(rawGate) {
            if (fate.isRetired()) {
                retired = true
                if (opening && trackRetiredDiagnostic) { rawDiagnostic = failure }
            } else if (opening) { openingAbortFailure = failure }
            rawAbortOwner = None
            rawGate.notifyAll()
        }
        if (let Some(raise) <- failure) { raise() }
    }

    func trackSecurity(check: () -> Unit): Unit {
        if (checkSecurity.isSome()) { throw IllegalStateException("HTTP tunnel retirement check was already registered") }
        checkSecurity = Some(check)
    }
    func abandon(): Unit {
        let (_, failure) = settleOpening()
        if (let Some(raise) <- failure) { raise() }
    }

    func settleOpening(): (Http1TransportEnd, ?() -> Nothing) {
        let selection = captureHttpRetirementFailure(retireSelection)
        let rawResult = captureHttpRetirementFailure(retireRaw)
        let transport = if (trackRetiredDiagnostic) {
            synchronized(rawGate) {
                let first = if (rawDiagnostic.isSome()) { rawDiagnostic } else { rawResult }
                rawDiagnostic = None
                first
            }
        } else { rawResult }
        let security = captureHttpRetirementFailure(requireSecurityRetired)
        let failure = if (transport.isSome()) { transport } else if (security.isSome()) { security } else { selection }
        let proven = (transport.isNone() || rawOpeningRetired()) && security.isNone() && selection.isNone()
        (if (proven) { Http1TransportEnd.Retired } else { Http1TransportEnd.Unconfirmed(failure) }, failure)
    }

    private func rawOpeningRetired(): Bool {
        if (let Some(dial) <- tcpDial && dial.hasUnconfirmedDisposal) { return false }
        synchronized(rawGate) { raw.isNone() || retired }
    }

    func retireRaw(): Unit {
        if (hasBoundWire()) { abort() }
        if (let Some(dial) <- tcpDial && dial.hasUnconfirmedDisposal) {
            throw IllegalStateException("TCP race disposal has no retirement receipt")
        }
    }
    func requireSecurityRetired(): Unit { if (let Some(check) <- checkSecurity) { check() } }
}

/** A proxy's final refusal is not an origin response or retry evidence.
 * Status and reason survive a separate failure while draining or closing. */
public class HttpProxyConnectException <: Exception {
    public let status: UInt16
    public let reason: String
    private let cleanup: ?() -> Nothing
    private var transportRetirement: ?() -> Nothing = None

    init(head: Http1ResponseHead, cleanup: ?() -> Nothing) {
        super("HTTP proxy refused CONNECT with status ${head.status}")
        status = head.status
        reason = head.reason
        this.cleanup = cleanup
    }

    /** Drain or close failure of the rejected HTTP message. */
    public func checkCleanup(): Unit { if (let Some(raise) <- cleanup) { raise() }; checkTransportRetirement() }

    /** Independently checks rollback of the physical connection, if attempted. */
    public func checkTransportRetirement(): Unit { if (let Some(raise) <- transportRetirement) { raise() } }

    func recordTransportRetirement(fault: ?() -> Nothing): Unit { transportRetirement = fault }
}

func assembleHttpProxyTunnel(duplex: HttpDuplex, config: HttpProxyConfig, plan: Http1ProxyRequest,
    origin: HttpOrigin, limits: HttpLimits, readSize: Int64, options: IOOptions): HttpDuplex {
    let deadline = NetworkBudget(duplex.clock, options: options, policy: config.timeouts)
        .forStage(NetworkStage.ProxyConnect).options
    let wire = ownedHttp1Connection(duplex, origin, limits, readSize)
    match (wire.connectOwned(HttpHeaders(), plan.authorization, deadline, openingFence: plan.openingFence)) {
        case Http1ConnectResult.Connected(_, tunnel, _) => HttpDuplex(tunnel.reader, tunnel.writer, tunnel)
        case Http1ConnectResult.Refused(response) =>
            var cleanup: ?() -> Nothing = None
            try { drainHttp1Body(response.body, 64 * 1024, deadline) }
            catch (failure: Exception) { cleanup = Some({ => throw failure }) }
            catch (failure: Error) { cleanup = Some({ => throw failure }) }
            try { response.close(options: deadline) }
            catch (failure: Exception) { if (cleanup.isNone()) { cleanup = Some({ => throw failure }) } }
            catch (failure: Error) { if (cleanup.isNone()) { cleanup = Some({ => throw failure }) } }
            throw HttpProxyConnectException(response.head, cleanup)
    }
}

private class NoProxyRule {
    private let any: Bool
    private let host: String
    private let port: ?UInt16
    private let addressLiteral: Bool

    init(any: Bool, host: String, port: ?UInt16, addressLiteral: Bool) {
        this.any = any
        this.host = host
        this.port = port
        this.addressLiteral = addressLiteral
    }

    func matches(candidateHost: String, candidatePort: Int64): Bool {
        if (any) { return true }
        if (let Some(required) <- port) {
            if (Int64(required) != candidatePort) { return false }
        }
        let candidate = candidateHost.toAsciiLower()
        if (addressLiteral) { return candidate == host }
        candidate == host || candidate.endsWith(".${host}")
    }
}

private func parseNoProxyRule(value: String): NoProxyRule {
    if (value.isEmpty() || value.toArray().size > 512) {
        throw IllegalArgumentException("NO_PROXY pattern length is invalid")
    }
    if (value == "*") { return NoProxyRule(true, "", None<UInt16>, false) }
    var authority = value
    if (authority.startsWith("*.")) {
        authority = dropAsciiPrefix(authority, 2)
    } else if (authority.startsWith(".")) {
        authority = dropAsciiPrefix(authority, 1)
    }
    if (authority.isEmpty() || authority.contains("*") || authority.contains("/") ||
        authority.contains("?") || authority.contains("#") || authority.contains("@")) {
        throw IllegalArgumentException("NO_PROXY pattern is invalid")
    }
    /* The HTTP authority grammar splits host and port; the scheme is never sent. */
    let parsed = try {
        HttpOrigin.parse("http://${authority}/")
    } catch (_: Exception) {
        throw IllegalArgumentException("NO_PROXY pattern is invalid")
    }
    let explicit = if (parsed.explicitPort) { Some(UInt16(parsed.port)) } else { None<UInt16> }
    NoProxyRule(false, parsed.host.toAsciiLower(), explicit, isIpLiteralHost(parsed.host))
}

private func isIpLiteralHost(host: String): Bool {
    if (host.contains(":")) { return true }
    for (byte in host.toArray()) {
        if ((byte < b'0' || byte > b'9') && byte != b'.') { return false }
    }
    true
}

/* A proxy endpoint name must be an ASCII DNS name, never an address literal. */
private func normalizeProxyHostName(value: String): String {
    if (value.contains(":") || value.startsWith("[")) {
        throw IllegalArgumentException("HTTP proxy hostname must not be an address literal")
    }
    let parsed = try {
        HttpOrigin.parse("http://${value}/")
    } catch (_: Exception) {
        throw IllegalArgumentException("HTTP proxy hostname is invalid")
    }
    if (parsed.explicitPort || parsed.host.isEmpty()) {
        throw IllegalArgumentException("HTTP proxy hostname is invalid")
    }
    let host = parsed.host.toAsciiLower()
    if (isIpLiteralHost(host)) {
        throw IllegalArgumentException("HTTP proxy hostname must not be an address literal")
    }
    host
}

func requireHttp1ProxyAuthorization(value: String): Unit {
    if (!validProxyAuthorization(value)) { throw IllegalArgumentException("Invalid HTTP proxy authorization field") }
}

/* A token auth scheme, at least one SP, and a nonempty single-line payload.
 * The proxy validates credentials for the specific scheme. */
private func validProxyAuthorization(value: String): Bool {
    if (value.isEmpty() || value.size > 4096) { return false }
    var end: Int64 = 0
    while (end < value.size && value[end] != 0x20u8) {
        if (!isHttpTokenByte(value[end])) { return false }
        end++
    }
    if (end == 0) { return false }
    while (end < value.size && value[end] == 0x20u8) { end++ }
    if (end == value.size) { return false }
    for (index in end..value.size) {
        let byte = value[index]
        if (byte < 0x20u8 || byte >= 0x7Fu8) { return false }
    }
    true
}

private func proxyAddressIdentity(value: IPAddress): String {
    if (value.isIPv4()) { return "${value}" }
    "[${value}]"
}

private func dropAsciiPrefix(value: String, count: Int64): String {
    let bytes = value.toArray()
    let result = Array<Byte>(bytes.size - count, repeat: 0)
    for (index in count..bytes.size) { result[index - count] = bytes[index] }
    String.fromUtf8(result)
}
