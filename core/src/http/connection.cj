/*
 * HTTP/1.1 message connection assembly: origin routing, one message exchange
 * in each direction, and the reuse decision for the connection.
 *
 * This file is Oros-authored (no upstream source). It composes the pieces that
 * already exist in `oros.http` — the message model, the incremental head
 * parser, the framing decision and the chunked codec — plus the streaming
 * body reader. It owns no listening socket, no DNS policy and no TLS: the
 * accepted duplex and the dialed duplex both arrive through the narrow
 * assembly interfaces below, which is what keeps `oros.http` free of a second
 * TCP host and of any TLS import.
 *
 * Ownership is explicit. A client connection owns the duplex it was handed by
 * its assembly and terminates it once; a server connection borrows the duplex
 * the acceptor transferred unless the caller says otherwise, and never closes
 * what it does not own. A message body is streamed, never accumulated: request
 * payload is copied into one bounded scratch buffer per read only for chunked
 * framing, and response payload is delivered straight from the transport.
 *
 * Reuse is decided once per message and only after the framing was consumed
 * exactly. An aborted, truncated or invalid body leaves the connection
 * unusable, so it is never handed back for another message. Bytes that belong
 * to the next pipelined message are carried forward by this file, never lost.
 *
 * The caller's absolute deadline, cancellation and host scope cover the whole
 * exchange. Optional stage caps only shorten that budget at the wire boundary.
 */

package oros.http

import oros.text.asciiCaseEquals
import oros.bytes.{ByteBuffer, ByteView}
import oros.concurrent.CancellationToken
import oros.io.{ClockedIO, DirectBytesReader, DirectReader, DirectResource, DirectStream, DirectWriteShutdown,
    DirectWriter, IOErrorKind, IOException, IOOptions}
import oros.net.{NetworkBudget, NetworkConnectionPoolSnapshot, NetworkObserver, NetworkStage, NetworkTimeoutPolicy,
    Resolver, TcpDialer, TcpConnector, TcpDialRetirement, TcpRacePolicy}
import oros.time.Clock
import oros.url.{parse as parseUrl, validatePathAndQuery, Url, UrlError}
import std.collection.ArrayList
import std.core.Duration
import std.sync.{AtomicBool, Monitor}

/** A client exchange failed and its owned duplex reported a retirement
 * diagnostic. Catch this separately from IOException: neither the primary
 * failure nor the diagnostic is evidence authorizing a retry. */
public class Http1ExchangeRetirementFailure <: Exception {
    public let primary: Exception
    private let raiseRetirement: () -> Nothing

    internal init(primary: Exception, raiseRetirement: () -> Nothing) {
        super("HTTP/1 exchange failed with a duplex retirement diagnostic")
        this.primary = primary
        this.raiseRetirement = raiseRetirement
    }

    public func rethrowRetirement(): Nothing { raiseRetirement() }
}

/** Origin of a failure in a single HTTP/1 attempt. A stage does not authorize replay. */
public enum Http1RequestFailureStage { | Assembly | RequestHead | ResponseHead }

/** One HTTP attempt, with the original failure and any verified source stage. */
public enum Http1RequestAttempt {
    | Response(Http1Response)
    | Failed(Exception, ?Http1RequestFailureStage)
}

class Http1AttemptEvidence {
    private var failure: ?(Http1RequestFailureStage, Exception) = None
    private var assemblyRetired = false
    private var wireFailure: ?Exception = None
    private var exchangeRetired = false

    func confirmAssemblyRetirement(): Unit { assemblyRetired = true }

    func record(stage: Http1RequestFailureStage, primary: Exception): Unit { failure = Some((stage, primary)) }

    func recordWireFailure(primary: Exception): Unit { wireFailure = Some(primary) }
    func confirmExchangeRetirement(): Unit { exchangeRetired = true }

    func isRetiredWireFailure(primary: Exception): Bool {
        if (exchangeRetired && let Some(error) <- wireFailure) { return refEq(error, primary) }
        false
    }

    func stageFor(primary: Exception): ?Http1RequestFailureStage {
        let recorded = failure
        if (let Some((phase, error)) <- recorded && refEq(error, primary)) {
            if (let Http1RequestFailureStage.Assembly <- phase && !assemblyRetired) { return None }
            return Some(phase)
        }
        None
    }
}

/* ---- origin ---- */

/* The two schemes the HTTP/1.1 core speaks; TLS is somebody else's assembly. */
public enum HttpScheme {
    | Http
    | Https

    public operator func ==(other: HttpScheme): Bool {
        match ((this, other)) {
            case (HttpScheme.Http, HttpScheme.Http) => true
            case (HttpScheme.Https, HttpScheme.Https) => true
            case _ => false
        }
    }
}

/*
 * One request URL reduced to the facts HTTP needs: scheme, authority, effective
 * port and the origin-form request target. `oros.url` supplies the RFC 3986
 * split; the rules on top (only http/https, no userinfo, no fragment, a valid
 * host, a bounded port, an origin-form target) are HTTP's own.
 */
public class HttpOrigin {
    public let scheme: HttpScheme
    /* Host spelling as written; an IPv6 literal keeps its brackets. */
    public let host: String
    public let port: Int64
    public let explicitPort: Bool
    /* Origin-form target: absolute path plus the query when one was written. */
    public let requestTarget: String

    private init(scheme: HttpScheme, host: String, port: Int64, explicitPort: Bool, requestTarget: String) {
        this.scheme = scheme
        this.host = host
        this.port = port
        this.explicitPort = explicitPort
        this.requestTarget = requestTarget
    }

    public static func parse(text: String): HttpOrigin {
        let url = parseOriginUrl(text)
        let scheme = match (url.scheme) {
            case Some(written) => httpScheme(written)
            case None => throw HttpAssemblyException(
                HttpAssemblyErrorCode.InvalidOrigin, "An HTTP request URL needs an explicit scheme")
        }
        fromParsed(text, url, scheme)
    }

    static func parseWebSocket(text: String): HttpOrigin {
        if (text.size == 0 || text.size > 8192) {
            throw HttpAssemblyException(HttpAssemblyErrorCode.InvalidOrigin, "A WebSocket URL must be 1..8192 bytes")
        }
        let url = parseOriginUrl(text)
        let scheme = match (url.scheme) {
            case Some(written) where asciiCaseEquals(written, "ws") => HttpScheme.Http
            case Some(written) where asciiCaseEquals(written, "wss") => HttpScheme.Https
            case _ => throw HttpAssemblyException(HttpAssemblyErrorCode.InvalidOrigin, "A WebSocket URL needs ws or wss")
        }
        fromParsed(text, url, scheme, maximumPortDigits: Some(5))
    }

    private static func fromParsed(text: String, url: Url, scheme: HttpScheme,
        maximumPortDigits!: ?Int64 = None): HttpOrigin {
        if (url.userInfo.isSome()) {
            throw HttpAssemblyException(HttpAssemblyErrorCode.InvalidOrigin, "HTTP request URL must not carry userinfo")
        }
        if (url.fragment.isSome()) {
            throw HttpAssemblyException(
                HttpAssemblyErrorCode.InvalidOrigin, "An HTTP request target never carries a fragment")
        }
        let host = match (url.host) {
            case Some(written) => written
            case None => throw HttpAssemblyException(HttpAssemblyErrorCode.InvalidOrigin, "An HTTP request URL needs a host")
        }
        validateOriginHost(host)
        // parseUrl preserves the written host; any port delimiter follows it.
        let hostEnd = url.scheme.getOrThrow().size + 3 + host.size
        if (hostEnd < text.size && text[hostEnd] == b':') {
            if (url.port.isNone()) {
                throw HttpAssemblyException(HttpAssemblyErrorCode.InvalidOrigin, "An HTTP origin port is empty")
            }
            if (let Some(maximum) <- maximumPortDigits && exceedsPortWidth(text, hostEnd + 1, maximum)) {
                throw HttpAssemblyException(HttpAssemblyErrorCode.InvalidOrigin, "A WebSocket port needs 1..5 digits")
            }
        }
        let port = match (url.port) {
            case Some(written) => if (written == 0) {
                throw HttpAssemblyException(HttpAssemblyErrorCode.InvalidOrigin, "An HTTP origin port must be 1..65535")
            } else {
                written
            }
            case None => defaultPortOf(scheme)
        }
        let path = if (url.path.size == 0) { "/" } else { url.path }
        let target = match (url.query) {
            case Some(query) => "${path}?${query}"
            case None => path
        }
        HttpOrigin(scheme, host, port, url.port.isSome(), target)
    }

    /* True for `https`; the scheme that must never reach a cleartext assembly. */
    public prop isSecure: Bool {
        get() {
            match (scheme) {
                case HttpScheme.Http => false
                case HttpScheme.Https => true
            }
        }
    }

    // Route authorization has already selected TLS; only TCP acquisition sees
    // this projection. Keep the original host and effective port.
    func rawTcpTarget(): HttpOrigin { HttpOrigin(HttpScheme.Http, host, port, true, "/") }

    /* The port implied by the scheme when the URL wrote none. */
    public func defaultPort(): Int64 { defaultPortOf(scheme) }

    /* Host used for resolution: an IPv6 literal loses the brackets the URL kept. */
    public prop endpointHost: String {
        get() {
            if (host.startsWith("[")) { return host[1..host.size - 1] }
            host
        }
    }

    /* Host field value: the spelling, plus the port only when it is not the default. */
    public prop authority: String {
        get() {
            if (port == defaultPort()) { return host }
            "${host}:${port}"
        }
    }

    /* Same origin means same scheme, host spelling (ASCII-insensitive) and port. */
    public func sameOrigin(other: HttpOrigin): Bool {
        sameScheme(scheme, other.scheme) && asciiCaseEquals(host, other.host) && port == other.port
    }

    /* A redirect keeps the origin but replaces the target. */
    public func withTarget(target: String): HttpOrigin {
        validateHttpTarget(target)
        HttpOrigin(scheme, host, port, explicitPort, target)
    }

    // TCP dial parameters only. TLS identity remains the unchanged origin.
    func tcpEndpoint(): HttpOrigin { HttpOrigin(HttpScheme.Http, host, port, true, "/") }
}

private func httpScheme(written: String): HttpScheme {
    if (asciiCaseEquals(written, "http")) { return HttpScheme.Http }
    if (asciiCaseEquals(written, "https")) { return HttpScheme.Https }
    throw HttpAssemblyException(
        HttpAssemblyErrorCode.InvalidOrigin, "HTTP/1.1 core speaks only http and https: ${written}")
}

private func defaultPortOf(scheme: HttpScheme): Int64 {
    match (scheme) {
        case HttpScheme.Http => 80
        case HttpScheme.Https => 443
    }
}

private func sameScheme(left: HttpScheme, right: HttpScheme): Bool {
    match ((left, right)) {
        case (HttpScheme.Http, HttpScheme.Http) => true
        case (HttpScheme.Https, HttpScheme.Https) => true
        case _ => false
    }
}

/* A bracketed IPv6 literal or a DNS name; numeric hosts must be real addresses. */
private func validateOriginHost(host: String): Unit {
    try { validateHostTextOr(host, false) } catch (error: Http1ParseException) {
        throw HttpAssemblyException(HttpAssemblyErrorCode.InvalidOrigin, error.message)
    }
}


private func parseOriginUrl(text: String): Url {
    try { parseUrl(text) }
    catch (error: UrlError) { throw HttpAssemblyException(HttpAssemblyErrorCode.InvalidOrigin, error.message) }
}

private func exceedsPortWidth(text: String, firstDigit: Int64, maximum: Int64): Bool {
    if (maximum >= text.size - firstDigit) { return false }
    let next = text[firstDigit + maximum]
    b'0' <= next && next <= b'9'
}

/* HTTP selects origin-form. RFC 3986 component bytes belong to oros.url. */
private func validateHttpTarget(target: String): Unit {
    if (target.size == 0 || target[0] != 0x2F) {
        throw HttpAssemblyException(HttpAssemblyErrorCode.InvalidOrigin, "An HTTP request target must be an absolute path")
    }
    try { validatePathAndQuery(target) } catch (error: UrlError) {
        throw HttpAssemblyException(HttpAssemblyErrorCode.InvalidOrigin, error.message)
    }
}


/* ---- owned duplex and assembly ---- */

/*
 * The duplex one message exchange runs on. It carries the two directions plus
 * the terminal handle. `DirectStream` implements `DirectResource`, so an
 * accepted or dialed stream is carried as-is without a downcast; keeping the
 * three capabilities separate is what lets a secure assembly supply its own
 * resource instead of a stream.
 */
public struct HttpDuplex {
    public let reader: DirectReader
    public let writer: DirectWriter
    public let resource: DirectResource

    public init(reader: DirectReader, writer: DirectWriter, resource: DirectResource) {
        this.reader = reader
        this.writer = writer
        this.resource = resource
    }

    /*
     * The accepted/dialed form. `DirectStream` already implements
     * `DirectResource`, so a real stream becomes a duplex with no downcast and
     * no second capability object. A missing direction is refused here, before
     * any message runs, and the stream is terminated because this call took it.
     */
    public static func of(stream: DirectStream): HttpDuplex {
        let reader = if (let Some(value) <- stream.reader) {
            value
        } else {
            terminateUnused(stream)
            throw HttpAssemblyException(HttpAssemblyErrorCode.DuplexUnavailable, "HTTP/1 duplex has no read direction")
        }
        let writer = if (let Some(value) <- stream.writer) {
            value
        } else {
            terminateUnused(stream)
            throw HttpAssemblyException(HttpAssemblyErrorCode.DuplexUnavailable, "HTTP/1 duplex has no write direction")
        }
        HttpDuplex(reader, writer, stream)
    }

    public prop clock: Clock {
        get() { reader.clock }
    }

    /*
     * Half-close is optional: a stream that also implements the shutdown
     * capability offers it, anything else refuses instead of pretending.
     */
    public func shutdownWrite(options!: IOOptions = IOOptions()): Unit {
        if (let Some(half) <- (writer as DirectWriteShutdown)) {
            half.shutdownWrite(options: options)
            return
        }
        throw HttpAssemblyException(
            HttpAssemblyErrorCode.DuplexUnavailable, "This duplex writer cannot half-close")
    }
}

/*
 * The narrow client assembly: a validated origin plus the caller's original
 * budget in, an owned duplex out. A cleartext adapter resolves and dials; a
 * secure one (outside `oros.http`) completes certificate and hostname checks
 * before returning the same duplex shape.
 */
public interface HttpConnectionAssembly <: ClockedIO {
    func assemble(origin: HttpOrigin, options!: IOOptions): HttpDuplex
}

/* What the scheme check decided, before any I/O happens. */
public enum HttpRouteSelection {
    | Cleartext
    | Secure
    | Refused

    public operator func ==(other: HttpRouteSelection): Bool {
        match ((this, other)) {
            case (HttpRouteSelection.Cleartext, HttpRouteSelection.Cleartext) => true
            case (HttpRouteSelection.Secure, HttpRouteSelection.Secure) => true
            case (HttpRouteSelection.Refused, HttpRouteSelection.Refused) => true
            case _ => false
        }
    }
}

/** The DNS input to replace without changing the other routing leg. */
public enum HttpDnsRoute {
    | Origin
    | Proxy
}

/*
 * Cleartext assembly over an injected dialer and an optional injected resolver.
 * `oros.net` owns address policy; this adapter only turns a validated origin
 * into endpoints and one owned duplex. Numeric hosts never reach the resolver.
 */
public class HttpCleartextAssembly <: HttpConnectionAssembly {
    private let connector: TcpConnector

    public init(connector: TcpConnector) { this.connector = connector }

    public init(dialer: TcpDialer, resolver!: Option<Resolver> = None, race!: ?TcpRacePolicy = None) {
        this(dialer, NetworkTimeoutPolicy(), resolver: resolver, race: race)
    }

    public init(dialer: TcpDialer, timeouts: NetworkTimeoutPolicy, resolver!: Option<Resolver> = None,
        observer!: ?NetworkObserver = None, race!: ?TcpRacePolicy = None) {
        this(TcpConnector(dialer, resolver: resolver, timeouts: timeouts, observer: observer, race: race))
    }

    public prop clock: Clock {
        get() { connector.clock }
    }

    func replacingResolver(resolver: Resolver): HttpCleartextAssembly {
        if (!refEq(clock.now().domain, resolver.clock.now().domain)) {
            throw IllegalArgumentException("HTTP route resolver belongs to another clock domain")
        }
        HttpCleartextAssembly(connector.withResolver(resolver))
    }

    func guardDial(stop: CancellationToken): HttpCleartextAssembly {
        HttpCleartextAssembly(connector.withDialCancellation(stop))
    }

    public func assemble(origin: HttpOrigin, options!: IOOptions = IOOptions()): HttpDuplex {
        openWire(origin, options, None)
    }

    func openWire(origin: HttpOrigin, options: IOOptions, retirement: ?TcpDialRetirement): HttpDuplex {
        match (origin.scheme) {
            case HttpScheme.Https => throw HttpAssemblyException(
                HttpAssemblyErrorCode.SecureRouteUnavailable,
                "https cannot be assembled by the cleartext adapter")
            case HttpScheme.Http => ()
        }
        let port = UInt16(origin.port)
        let connection = if (let Some(witness) <- retirement) {
            connector.connect(origin.endpointHost, port, witness, options: options)
        } else { connector.connect(origin.endpointHost, port, options: options) }
        HttpDuplex.of(connection.views.direct)
    }
}

private func terminateUnused(direct: DirectResource): Unit {
    try {
        direct.abort()
    } catch (_: Exception) {
        /* The assembly failure is authoritative; this handle is already unusable. */
    } catch (_: Error) {
        ()
    }
}

/*
 * Scheme routing. `https` without an explicit secure assembly is refused here,
 * before the cleartext adapter can resolve or dial; the same decision is
 * re-made for every URL, so a redirect cannot smuggle https into cleartext.
 */
public class HttpRoute <: ClockedIO {
    private let cleartext: HttpConnectionAssembly
    private let secure: Option<HttpConnectionAssembly>
    private let tunnelSecurity: ?HttpTunnelSecuringAssembly
    private let secureHttp2: ?HttpTunnelSecuringAssembly
    /* One-opening adaptive security: core keeps the single raw/CONNECT dial and
     * the assembly only authenticates the duplex it is handed. */
    private let adaptive: ?HttpAdaptiveSecuringAssembly
    private let proxy: ?HttpProxyConfig
    private let proxyWire: HttpConnectionAssembly
    private let proxyTarget: ?HttpOrigin
    private let authenticateDirectWire: Bool
    private let projectedClock: ?Clock
    private let openingStop: ?CancellationToken

    public init(cleartext: HttpConnectionAssembly, secure!: Option<HttpConnectionAssembly> = None,
        proxy!: ?HttpProxyConfig = None, secureHttp2!: ?HttpTunnelSecuringAssembly = None,
        adaptive!: ?HttpAdaptiveSecuringAssembly = None, proxyTransport!: ?HttpCleartextAssembly = None) {
        this.cleartext = cleartext
        this.secure = secure
        this.adaptive = adaptive
        tunnelSecurity = if (let Some(adapter) <- secure) { adapter as HttpTunnelSecuringAssembly }
            else { None<HttpTunnelSecuringAssembly> }
        if (let Some(adapter) <- tunnelSecurity && adapter.negotiatedProtocol != "http/1.1") {
            throw IllegalArgumentException("The HTTP/1.1 route requires HTTP/1.1 security")
        }
        if (let Some(adapter) <- secureHttp2 && adapter.negotiatedProtocol != "h2") {
            throw IllegalArgumentException("The HTTP/2 route requires h2 security")
        }
        this.secureHttp2 = secureHttp2
        this.proxy = proxy
        if (let Some(transport) <- proxyTransport) {
            if (proxy.isNone()) { throw IllegalArgumentException("A proxy transport requires a configured HTTP proxy") }
            if (!refEq(cleartext.clock.now().domain, transport.clock.now().domain)) {
                throw IllegalArgumentException("The direct and proxy route transports must share a clock domain")
            }
            proxyWire = transport
        } else { proxyWire = cleartext }
        proxyTarget = if (let Some(config) <- proxy) {
            Some(HttpOrigin.parse("http://${config.endpoint.identity}/"))
        } else { None<HttpOrigin> }
        authenticateDirectWire = false
        projectedClock = None
        openingStop = None
    }

    private init(previous: HttpRoute, direct: HttpConnectionAssembly, proxied: HttpConnectionAssembly,
        authenticateDirectWire: Bool, projectedClock!: ?Clock = None, openingStop!: ?CancellationToken = None) {
        cleartext = direct
        secure = previous.secure
        tunnelSecurity = previous.tunnelSecurity
        secureHttp2 = previous.secureHttp2
        adaptive = previous.adaptive
        proxy = previous.proxy
        proxyWire = proxied
        proxyTarget = previous.proxyTarget
        this.authenticateDirectWire = authenticateDirectWire
        this.projectedClock = if (projectedClock.isSome()) { projectedClock } else { previous.projectedClock }
        this.openingStop = openingStop
    }

    /** Creates a new route while retaining the other leg, proxy policy and
     * security context. The selected leg must use Oros's TCP connector. */
    public func withResolver(resolver: Resolver, side!: HttpDnsRoute): HttpRoute {
        match (side) {
            case HttpDnsRoute.Origin =>
                if (secure.isSome() && tunnelSecurity.isNone()) {
                    throw IllegalStateException("The direct security assembly cannot authenticate a supplied wire")
                }
                let assembly = resolveUsing(cleartext, resolver)
                HttpRoute(this, assembly, proxyWire, secure.isSome())
            case HttpDnsRoute.Proxy =>
                if (proxy.isNone()) { throw IllegalStateException("The HTTP route has no proxy") }
                let assembly = resolveUsing(proxyWire, resolver)
                HttpRoute(this, cleartext, assembly, authenticateDirectWire)
        }
    }

    private static func resolveUsing(assembly: HttpConnectionAssembly, resolver: Resolver): HttpCleartextAssembly {
        if (let Some(tcp) <- (assembly as HttpCleartextAssembly)) { return tcp.replacingResolver(resolver) }
        throw IllegalStateException("The HTTP transport does not expose an Oros TCP connector")
    }

    /* A pool lease can only reach its selected leg, so do not hold the other
     * resolver alive through each retired generation. */
    func resolverLeg(side: HttpDnsRoute): HttpRoute {
        let wire = match (side) {
            case HttpDnsRoute.Origin => cleartext
            case HttpDnsRoute.Proxy => proxyWire
        }
        HttpRoute(this, wire, wire, authenticateDirectWire, projectedClock: Some(clock))
    }

    // A DNS epoch projects just one wire; successors derive from the unguarded configuration.
    func guardSelectedDial(stop: CancellationToken): HttpRoute {
        let wire: HttpConnectionAssembly = if (let Some(tcp) <- (cleartext as HttpCleartextAssembly)) {
            tcp.guardDial(stop)
        } else { cleartext }
        HttpRoute(this, wire, wire, authenticateDirectWire, openingStop: Some(stop))
    }

    prop proxyPolicy: ?HttpProxyConfig { get() { proxy } }

    public prop clock: Clock {
        get() { if (let Some(time) <- projectedClock) { time } else { cleartext.clock } }
    }

    /** Pure protocol selection. Cleartext includes forward proxy routing;
     * it does not by itself authorize a raw connection through assemble(). */
    public func selection(origin: HttpOrigin): HttpRouteSelection {
        if (origin.isSecure && selectProxy(origin).isSome() && tunnelSecurity.isNone()) { return HttpRouteSelection.Refused }
        match (origin.scheme) {
            case HttpScheme.Http => HttpRouteSelection.Cleartext
            case HttpScheme.Https => if (secure.isSome()) {
                HttpRouteSelection.Secure
            } else {
                HttpRouteSelection.Refused
            }
        }
    }

    func selectProxy(origin: HttpOrigin): ?HttpProxyConfig { matchingProxy(proxy, origin) }

    static func matchingProxy(policy: ?HttpProxyConfig, origin: HttpOrigin): ?HttpProxyConfig {
        if (let Some(config) <- policy && !config.noProxy.matches(origin)) { Some(config) } else { None<HttpProxyConfig> }
    }

    func planProxy(origin: HttpOrigin): ?Http1ProxyRequest {
        if (let Some(config) <- selectProxy(origin)) {
            Some(Http1ProxyRequest(!origin.isSecure, config.authorization(origin), selectedProxy: Some(config),
                openingFence: openingStop.map { stop => HttpConfigurationFence(None, Some(stop)) }))
        } else { None<Http1ProxyRequest> }
    }

    func planHttp2Proxy(origin: HttpOrigin, openingFence!: ?HttpConfigurationFence = None): ?Http1ProxyRequest {
        if (origin.isSecure && secureHttp2.isNone()) {
            throw HttpAssemblyException(HttpAssemblyErrorCode.SecureRouteUnavailable,
                "HTTPS HTTP/2 requires an explicit h2 security assembly")
        }
        if (let Some(config) <- selectProxy(origin)) {
            // HTTP/2 prior knowledge never sends absolute-form to an HTTP/1.1
            // proxy; CONNECT first establishes the selected Direct channel.
            Some(Http1ProxyRequest(false, config.authorization(origin), selectedProxy: Some(config),
                openingFence: openingFence))
        } else { None<Http1ProxyRequest> }
    }

    func assembleHttp2(origin: HttpOrigin, plan: ?Http1ProxyRequest, charged: ?HttpAssemblyRetirement,
        options: IOOptions, evidence!: ?Http1AttemptEvidence = None): HttpDuplex {
        if (!origin.isSecure && plan.isNone()) { return observeRawOpening(cleartext, origin, options, evidence) }
        let retirement = charged.getOrThrow()
        let wire = if (let Some(request) <- plan) {
            let config = request.selectedProxy.getOrThrow()
            let guarded = openProxyWire(retirement, options, evidence: evidence)
            assembleHttpProxyTunnel(guarded, config, request, origin, HttpLimits(), 8192, options)
        } else {
            let connected = observeRawOpening(cleartext, origin.tcpEndpoint(), options, evidence)
            retirement.bind(connected.resource)
            HttpDuplex(connected.reader, connected.writer, retirement)
        }
        if (origin.isSecure) {
            return secureHttp2.getOrThrow().authenticateTunnel(origin, wire, retirement.trackSecurity, options)
        }
        wire
    }

    func refuse(origin: HttpOrigin): Nothing {
        if (origin.isSecure && selectProxy(origin).isSome()) {
            throw HttpAssemblyException(HttpAssemblyErrorCode.TunnelNotSupported,
                "The selected proxy does not have an explicit HTTPS tunnel assembly")
        }
        throw HttpAssemblyException(HttpAssemblyErrorCode.SecureRouteUnavailable,
            "https requires an explicit secure assembly; refusing before any resolution or dial")
    }

    /** Assembles a direct route. Protocol-owned proxy serialization is only
     * available through HttpClient and the routed WebSocket handshake. */
    public func assemble(origin: HttpOrigin, options!: IOOptions = IOOptions()): HttpDuplex {
        if (selection(origin) == HttpRouteSelection.Refused) { refuse(origin) }
        if (selectProxy(origin).isSome()) {
            throw HttpAssemblyException(HttpAssemblyErrorCode.MessageFailed,
                "The selected proxy requires a routed HTTP request")
        }
        assembleDirect(origin, options)
    }

    func needsHttp1OpeningReceipt(origin: HttpOrigin, proxyPlan: ?Http1ProxyRequest): Bool {
        if (let Some(plan) <- proxyPlan) {
            return !plan.absoluteForm || (proxyWire as HttpCleartextAssembly).isSome()
        }
        if (!origin.isSecure) { return (cleartext as HttpCleartextAssembly).isSome() }
        if (authenticateDirectWire) { return true }
        if (let Some(adapter) <- secure) { return (adapter as HttpGuardedDirectSecuringAssembly).isSome() }
        false
    }

    func checkPreparedTlsTransport(): Unit {
        if ((cleartext as HttpCleartextAssembly).isNone() || (proxyWire as HttpCleartextAssembly).isNone()) {
            throw IllegalArgumentException("Prepared TLS requires managed raw TCP transports")
        }
        if (secure.isSome() || secureHttp2.isSome() || adaptive.isSome()) {
            throw IllegalArgumentException("Prepared TLS requires a raw route without a preconfigured security assembly")
        }
    }

    func assemblePreparedHttp1(origin: HttpOrigin, options: IOOptions, plan: ?Http1ProxyRequest,
        opening: HttpPreparedTlsOpening, limits: HttpLimits, readSize: Int64): HttpDuplex {
        match (selectPreparedTls(origin, options, plan, opening, limits, readSize)) {
            case HttpAuthenticatedSelection.Http1(authenticated) => authenticated
            case HttpAuthenticatedSelection.Http2(_) =>
                throw HttpAssemblyException(HttpAssemblyErrorCode.SecureRouteUnavailable,
                    "The prepared HTTP/1.1 binding authenticated HTTP/2")
        }
    }

    func selectPreparedTls(origin: HttpOrigin, options: IOOptions, plan: ?Http1ProxyRequest,
        opening: HttpPreparedTlsOpening, limits: HttpLimits, readSize: Int64): HttpAuthenticatedSelection {
        let target = if (plan.isSome()) { proxyTarget.getOrThrow() } else { origin.tcpEndpoint() }
        let tcp = (cleartext as HttpCleartextAssembly).getOrThrow()
        let guarded = tcp.guardDial(opening.epoch.cohort.token)
        let raw = guarded.openWire(target, options, opening.retirement.tcpDial)
        let supplied = opening.retirement.guardWire(raw)
        let wire = if (let Some(proxy) <- plan) {
            let config = proxy.selectedProxy.getOrThrow()
            let fenced = Http1ProxyRequest(false, proxy.authorization, selectedProxy: Some(config),
                openingFence: Some(opening.authority))
            assembleHttpProxyTunnel(supplied, config, fenced, origin, limits, readSize, options)
        } else { supplied }
        opening.authority.requireOpen()
        let selected = opening.epoch.binding.onWire(origin, wire, opening.retirement, opening.authority, options)
        let terminal = match (selected) {
            case HttpAuthenticatedSelection.Http1(duplex) => duplex.resource
            case HttpAuthenticatedSelection.Http2(duplex) => duplex.resource
        }
        opening.retirement.trackSelection(terminal)
        selected
    }

    func assembleForRequest(origin: HttpOrigin, options: IOOptions, proxyPlan: ?Http1ProxyRequest,
        limits!: HttpLimits = HttpLimits(), readSize!: Int64 = 8192,
        charged!: ?HttpAssemblyRetirement = None): HttpDuplex {
        if (let Some(config) <- selectProxy(origin)) {
            let plan = proxyPlan.getOrThrow({ => IllegalStateException("Missing selected HTTP proxy plan") })
            if (plan.absoluteForm) { return assembleHttp1Wire(proxyWire, proxyTarget.getOrThrow(), options, charged) }
            return authenticateHttp1Wire(origin, options, charged,
                { receipt => openTunnel(origin, config, plan, receipt, options, limits, readSize) })
        }
        assembleDirect(origin, options, charged: charged)
    }

    private func authenticateHttp1Wire(origin: HttpOrigin, options: IOOptions, charged: ?HttpAssemblyRetirement,
        openWire: (HttpAssemblyRetirement) -> HttpDuplex): HttpDuplex {
        let adapter = tunnelSecurity.getOrThrow()
        let retirement = if (let Some(owner) <- charged) { owner } else { HttpAssemblyRetirement() }
        // A charged opening keeps its original raw and security receipts.
        try {
            let wire = openWire(retirement)
            if (let Some(stop) <- openingStop && stop.isCancellationRequested) { throw IOException(IOErrorKind.Closed, 0) }
            return adapter.authenticateTunnel(origin, wire, retirement.trackSecurity, options)
        } catch (failure: Exception) {
            if (charged.isNone()) {
                try { retirement.abandon() }
                catch (cleanup: Exception) { throw Http1ExchangeRetirementFailure(failure, { => throw cleanup }) }
                catch (cleanup: Error) { throw Http1ExchangeRetirementFailure(failure, { => throw cleanup }) }
            }
            throw failure
        } catch (failure: Error) {
            if (charged.isNone()) {
                try { retirement.abandon() } catch (_: Exception) {} catch (_: Error) {}
            }
            throw failure
        }
    }

    /**
     * Authenticates exactly one HTTPS connection, directly or after CONNECT.
     * The returned protocol variant owns the duplex; transfer it once to that
     * HTTP implementation or close it. Failure never dials another protocol.
     */
    public func selectProtocol(url: String, options!: IOOptions = IOOptions()): HttpAuthenticatedSelection {
        let origin = HttpOrigin.parse(url)
        options.checkActive(clock)
        let plan = planAdaptiveProtocol(origin, options)
        let retirement = HttpAssemblyRetirement(trackOpeningAbort: true)
        try { selectPreparedProtocol(origin, plan, retirement, options) }
        finally { retirement.finishOpening() }
    }

    func planAdaptiveProtocol(origin: HttpOrigin, options: IOOptions): ?Http1ProxyRequest {
        if (!origin.isSecure) {
            throw HttpAssemblyException(HttpAssemblyErrorCode.InvalidOrigin, "adaptive selection requires https")
        }
        if (adaptive.isNone()) {
            throw HttpAssemblyException(HttpAssemblyErrorCode.SecureRouteUnavailable,
                "https requires an explicit adaptive security assembly")
        }
        let plan = planProxy(origin)
        options.checkActive(clock)
        plan
    }

    func selectPreparedProtocol(origin: HttpOrigin, plan: ?Http1ProxyRequest, retirement: HttpAssemblyRetirement,
        options: IOOptions, evidence!: ?Http1AttemptEvidence = None): HttpAuthenticatedSelection {
        let adapter = adaptive.getOrThrow()
        try {
            let wire = try { openAdaptiveWire(origin, plan, retirement, options) }
                catch (failure: Exception) {
                    if (let Some(attempt) <- evidence) { attempt.record(Http1RequestFailureStage.Assembly, failure) }
                    throw failure
                }
            options.checkActive(clock)
            let choice = adapter.authenticateAdaptive(origin, wire, retirement.trackSecurity, options)
            retirement.trackSelection(choice.duplex.resource)
            options.checkActive(clock)
            retirement.finishOpening()
            choice
        } catch (failure: HttpProxyConnectException) {
            // The rejection remains an HTTP proxy result, not a TLS failure.
            if (retirement.hasBoundWire()) {
                failure.recordTransportRetirement(captureHttpRetirementFailure(retirement.retireRaw))
            }
            throw failure
        } catch (failure: Exception) {
            let (raw, secure) = retireAdaptive(retirement)
            if (raw.isSome() || secure.isSome()) { throw HttpProtocolAcquisitionFailure(failure, raw, secure) }
            throw failure
        } catch (failure: Error) {
            let _ = retireAdaptive(retirement)
            throw failure
        }
    }

    private func openAdaptiveWire(origin: HttpOrigin, plan: ?Http1ProxyRequest, retirement: HttpAssemblyRetirement,
        options: IOOptions): HttpDuplex {
        if (let Some(request) <- plan) {
            let config = request.selectedProxy.getOrThrow()
            try { return openTunnel(origin, config, request, retirement, options, HttpLimits(), 8192) }
            catch (failure: Http1ExchangeRetirementFailure) {
                // Unwrap only the exchange over our bound wire. An assembly
                // that failed before binding still owns its own receipt.
                if (retirement.hasBoundWire()) { throw failure.primary }
                throw failure
            }
        }
        acquireGuardedWire(origin.rawTcpTarget(), retirement, options)
    }

    private func retireAdaptive(retirement: HttpAssemblyRetirement): (?() -> Nothing, ?() -> Nothing) {
        let selectionFailure = captureHttpRetirementFailure(retirement.retireSelection)
        let raw = captureHttpRetirementFailure(retirement.retireRaw)
        let secure = captureHttpRetirementFailure(retirement.requireSecurityRetired)
        (raw, if (secure.isSome() || raw.isSome()) { secure } else { selectionFailure })
    }

    private func openTunnel(origin: HttpOrigin, config: HttpProxyConfig, plan: Http1ProxyRequest,
        charged: HttpAssemblyRetirement, options: IOOptions, limits: HttpLimits, readSize: Int64): HttpDuplex {
        let guarded = openProxyWire(charged, options)
        assembleHttpProxyTunnel(guarded, config, plan, origin, limits, readSize, options)
    }

    private func openProxyWire(charged: HttpAssemblyRetirement, options: IOOptions,
        evidence!: ?Http1AttemptEvidence = None): HttpDuplex {
        let connected = observeRawOpening(proxyWire, proxyTarget.getOrThrow(), options, evidence, charged: Some(charged))
        charged.guardWire(connected)
    }

    private func acquireGuardedWire(origin: HttpOrigin, retirement: HttpAssemblyRetirement,
        options: IOOptions): HttpDuplex {
        retirement.guardWire(assembleHttp1Wire(cleartext, origin, options, Some(retirement)))
    }

    private func assembleDirect(origin: HttpOrigin, options: IOOptions,
        charged!: ?HttpAssemblyRetirement = None): HttpDuplex {
        match (selection(origin)) {
            case HttpRouteSelection.Cleartext => assembleHttp1Wire(cleartext, origin, options, charged)
            case HttpRouteSelection.Secure =>
                if (authenticateDirectWire) {
                    return authenticateHttp1Wire(origin, options, charged,
                        { receipt => acquireGuardedWire(origin.tcpEndpoint(), receipt, options) })
                }
                let adapter = secure.getOrThrow()
                if (let Some(retirement) <- charged && let Some(guarded) <- (adapter as HttpGuardedDirectSecuringAssembly)) {
                    return guarded.assembleGuarded(origin, retirement.guardWire, retirement.trackSecurity, options)
                }
                adapter.assemble(origin, options: options)
            case HttpRouteSelection.Refused => refuse(origin)
        }
    }
}

private func assembleHttp1Wire(assembly: HttpConnectionAssembly, target: HttpOrigin, options: IOOptions,
    charged: ?HttpAssemblyRetirement): HttpDuplex {
    if (let Some(owner) <- charged && let Some(tcp) <- (assembly as HttpCleartextAssembly)) {
        return tcp.openWire(target, options, owner.tcpDial)
    }
    assembly.assemble(target, options: options)
}

private func observeRawOpening(assembly: HttpConnectionAssembly, target: HttpOrigin, options: IOOptions,
    evidence: ?Http1AttemptEvidence, charged!: ?HttpAssemblyRetirement = None): HttpDuplex {
    try { assembleHttp1Wire(assembly, target, options, charged) }
    catch (failure: Exception) {
        if (let Some(attempt) <- evidence) { attempt.record(Http1RequestFailureStage.Assembly, failure) }
        throw failure
    }
}

/* ---- message bodies ---- */

/* Who may hand a body to a connection more than once. */
public enum HttpBodyOwnership {
    /* A stream that was handed over is gone: a second open is a violation. */
    | OneShot
    /* A body that can be opened again, for a retry the caller explicitly asks for. */
    | Replayable
}

/*
 * One streamable message body. `length` is what the head will declare: a known
 * count uses `Content-Length`, `None` uses chunked coding. Opening is the
 * ownership transfer, so a one-shot body cannot be reused by a second attempt.
 */
public class Http1MessageBody {
    public let ownership: HttpBodyOwnership
    public let length: Option<Int64>

    private let replayable: Bool
    private let opener: () -> DirectReader
    private let gate = Monitor()
    private var opened = false

    public init(length: Option<Int64>, open: () -> DirectReader,
        ownership!: HttpBodyOwnership = HttpBodyOwnership.OneShot) {
        if (let Some(value) <- length) {
            if (value < 0) { throw IllegalArgumentException("HTTP/1 body length cannot be negative") }
        }
        this.length = length
        this.ownership = ownership
        this.replayable = match (ownership) {
            case HttpBodyOwnership.OneShot => false
            case HttpBodyOwnership.Replayable => true
        }
        this.opener = open
    }

    /* Borrows the view's bytes; the default one-shot policy matches a buffered payload. */
    public static func bytes(source: ByteView,
        ownership!: HttpBodyOwnership = HttpBodyOwnership.OneShot): Http1MessageBody {
        Http1MessageBody(Some(source.size), { => DirectBytesReader(source) }, ownership: ownership)
    }

    /**
     * Takes a private snapshot of the selected bytes. Later mutations through
     * another alias do not affect the body. The caller must not mutate the
     * source during construction. Each open has an independent cursor.
     */
    public static func snapshot(source: ByteView): Http1MessageBody {
        let stable = if (source.size == 0) { ByteView.empty } else { ByteView(source.toArray()) }
        bytes(stable, ownership: HttpBodyOwnership.Replayable)
    }

    /*
     * Whether this body was already handed to a message. A one-shot body is
     * unusable after that; asking never opens or spends anything, so a caller
     * can refuse a spent body before it dials.
     */
    prop isSpent: Bool {
        get() { synchronized(gate) { opened } }
    }

    /*
     * Transfers the body to one message attempt. The reader it returns is
     * borrowed from this body and never closed here.
     */
    public func open(): DirectReader {
        synchronized(gate) {
            if (!replayable && opened) {
                throw HttpAssemblyException(HttpAssemblyErrorCode.OneShotBodyReused,
                    "A one-shot HTTP/1 body was already handed to a connection")
            }
            opened = true
        }
        opener()
    }
}

/* ---- client request and connection ---- */

/* The parts of a client request the assembly does not derive from the URL. */
public class Http1ClientRequest {
    public let method: HttpMethod
    public let headers: HttpHeaders
    public let body: Option<Http1MessageBody>
    public let continueWait: Duration
    public let timeouts: NetworkTimeoutPolicy

    public init(method: HttpMethod, headers!: HttpHeaders = HttpHeaders(), body!: Option<Http1MessageBody> = None) {
        this(method, NetworkTimeoutPolicy(), headers: headers, body: body)
    }

    public init(method: HttpMethod, continueWait: Duration, headers!: HttpHeaders = HttpHeaders(),
        body!: Option<Http1MessageBody> = None) {
        this(method, NetworkTimeoutPolicy(), continueWait: continueWait, headers: headers, body: body)
    }

    /** RequestWrite and ResponseHeaders apply to HTTP/1 and managed HTTP/2 requests.
     * continueWait affects HTTP/1 Expect handling only. */
    public init(method: HttpMethod, timeouts: NetworkTimeoutPolicy, continueWait!: Duration = Duration.second,
        headers!: HttpHeaders = HttpHeaders(), body!: Option<Http1MessageBody> = None) {
        if (continueWait <= Duration.Zero) { throw IllegalArgumentException("HTTP/1 continue wait must be positive") }
        this.continueWait = continueWait
        this.method = method
        this.headers = headers
        this.body = body
        this.timeouts = timeouts
    }
}

/*
 * Whether one message left the connection usable for the next one. The value is
 * decided by the release point, after the framing was validated.
 */
public enum Http1Release {
    | Reusable
    | Discarded

    public operator func ==(other: Http1Release): Bool {
        match ((this, other)) {
            case (Http1Release.Reusable, Http1Release.Reusable) => true
            case (Http1Release.Discarded, Http1Release.Discarded) => true
            case _ => false
        }
    }
}

/* Who terminates the duplex when the connection stops being used. */
public enum Http1ConnectionOwnership {
    /* The caller (acceptor, listener, tunnel) terminates it; HTTP only stops. */
    | Borrowed
    /* The connection terminates it once, on the terminal path. */
    | Owned

    public operator func ==(other: Http1ConnectionOwnership): Bool {
        match ((this, other)) {
            case (Http1ConnectionOwnership.Borrowed, Http1ConnectionOwnership.Borrowed) => true
            case (Http1ConnectionOwnership.Owned, Http1ConnectionOwnership.Owned) => true
            case _ => false
        }
    }
}

func isOwned(ownership: Http1ConnectionOwnership): Bool {
    match (ownership) {
        case Http1ConnectionOwnership.Borrowed => false
        case Http1ConnectionOwnership.Owned => true
    }
}

/*
 * One HTTP/1.1 connection's framing state: the borrowed duplex directions, the
 * bytes carried over from an earlier message, one bounded scratch buffer, and
 * the terminal latch. Head parsing, head writing and body writing live here so
 * both the client and the server share exactly one implementation of the
 * message order.
 */
class Http1MessageChannel {
    let reader: DirectReader
    let writer: DirectWriter
    let limits: HttpLimits
    let readSize: Int64

    private let storage = ByteBuffer()
    private let scratch: Array<Byte>
    private let failed = AtomicBool(false)
    var headFailureWithoutReplayEvidence = false
    private var bodyTransportFailure: ?IOException = None
    private var continueTransportFailure: ?IOException = None

    init(reader: DirectReader, writer: DirectWriter, limits: HttpLimits, readSize: Int64) {
        if (readSize <= 0) { throw IllegalArgumentException("HTTP/1 message read size must be positive") }
        this.reader = reader
        this.writer = writer
        this.limits = limits
        this.readSize = readSize
        this.scratch = Array<Byte>(readSize, repeat: 0)
    }

    prop clock: Clock {
        get() { reader.clock }
    }

    prop isFailed: Bool {
        get() { failed.load() }
    }

    @When[test]
    var afterFailureLatched: ?() -> Unit = None

    @When[test]
    func markFailed(): Unit {
        failed.store(true)
        if (let Some(observe) <- afterFailureLatched) { observe() }
    }

    @When[!test]
    func markFailed(): Unit { failed.store(true) }

    /*
     * Buffered bytes of the next pipelined message. The view keeps the storage
     * alive; it is consumed immediately by a body reader, which copies it,
     * before anything else appends here.
     */
    func takePending(): ByteView {
        let view = storage.view()
        storage.clear()
        view
    }

    func appendPending(bytes: ByteView): Unit {
        if (bytes.size == 0) { return }
        storage.append(bytes)
    }

    private func failedState(): IOException {
        IOException(IOErrorKind.Faulted, "HTTP/1 message connection already failed", transferred: 0)
    }

    /* ---- reading ---- */

    func readRequestHead(options: IOOptions): Option<Http1RequestHead> {
        checkEntry(options, clock)
        if (isFailed) { throw failedState() }
        let parser = Http1RequestHeadParser(limits: limits)
        let produced = Array<Option<Http1RequestHead>>(1, repeat: None<Http1RequestHead>)
        let completed = pumpHead(options, { chunk =>
            let parsed = parser.feed(chunk)
            if (let Some(value) <- parsed) {
                adoptRemainder(value.remaining)
                produced[0] = Some(value.head)
                return true
            }
            false
        })
        if (!completed) {
            if (!parser.hasInput) { return None<Http1RequestHead> }
            markFailed()
            parser.validateLinesAtEof()
            throw Http1TruncatedMessage("HTTP/1 connection ended inside a message head")
        }
        produced[0]
    }

    func readResponseHead(requestMethod: HttpMethod, options: IOOptions, checkFailedPrefix!: Bool = false): Http1ResponseHead {
        checkEntry(options, clock)
        if (isFailed) { throw failedState() }
        let parser = Http1ResponseHeadParser(requestMethod, limits: limits)
        let produced = Array<Option<Http1ResponseHead>>(1, repeat: None<Http1ResponseHead>)
        let validateFailure: ?() -> Bool = if (checkFailedPrefix) { Some(parser.validatedReplayPrefix) } else { None }
        let completed = pumpHead(options, { chunk =>
            let parsed = parser.feed(chunk)
            if (let Some(value) <- parsed) {
                adoptRemainder(value.remaining)
                produced[0] = Some(value.head)
                return true
            }
            false
        }, validateFailure: validateFailure)
        if (!completed) {
            markFailed()
            parser.validateLinesAtEof()
            throw Http1TruncatedMessage("HTTP/1 connection ended inside a message head")
        }
        produced[0].getOrThrow()
    }

    /*
     * One interim loop serves both lanes: an ordinary exchange rejects a 101
     * (`acceptSwitch` false), while a generic Upgrade exchange asks for that
     * switch to be returned as its final head. The 16-interim cap, the 101
     * exclusion from that count and the 100-continue notification are shared,
     * so neither lane can drift from the other.
     */
    func readFinalResponseHead(method: HttpMethod, options: IOOptions,
        checkFailedPrefix!: Bool = false, onContinue!: ?() -> Unit = None,
        acceptSwitch!: Bool = false): (Http1ResponseHead, ?Array<Http1ResponseHead>) {
        var interim: ?ArrayList<Http1ResponseHead> = None
        while (true) {
            let head = readResponseHead(method, options, checkFailedPrefix: checkFailedPrefix)
            if (head.status >= 200 || (acceptSwitch && head.status == 101)) {
                let prior: ?Array<Http1ResponseHead> = if (let Some(seen) <- interim) { Some(seen.toArray()) }
                    else { None<Array<Http1ResponseHead>> }
                return (head, prior)
            }
            if (head.status == 101) {
                throw HttpAssemblyException(HttpAssemblyErrorCode.UnsupportedUpgrade,
                    "Unexpected HTTP/1 protocol switch; an Upgrade exchange must own it")
            }
            if (interim.isNone()) { interim = Some(ArrayList<Http1ResponseHead>()) }
            let seen = interim.getOrThrow()
            if (seen.size == 16) {
                throw Http1ParseException(Http1ParseErrorCode.HeaderTooLarge, "Too many HTTP/1 interim responses")
            }
            seen.add(head)
            if (head.status == 100 && let Some(notify) <- onContinue) { notify() }
        }
        throw IllegalStateException("Unreachable HTTP/1 head sequence")
    }

    /* The parser already accumulated the head, so only its tail is still ours. */
    private func adoptRemainder(tail: Array<Byte>): Unit {
        storage.clear()
        if (tail.size > 0) { storage.append(ByteView(tail)) }
    }

    /*
     * Feeds the head accumulator from buffered bytes first, then from the
     * transport. Returns false only on transport EOF before a complete head.
     */
    private func pumpHead(options: IOOptions, onChunk: (Array<Byte>) -> Bool,
        validateFailure!: ?() -> Bool = None): Bool {
        while (true) {
            if (storage.length > 0) {
                let chunk = storage.view().toArray()
                let complete = feedHeadChunk(onChunk, chunk)
                if (complete) { return true }
                storage.clear()
                continue
            }
            let count = readSource(options, onChunk, validateFailure)
            if (count == 0) { return false }
            let complete = feedHeadChunk(onChunk, scratch.slice(0, count))
            if (complete) { return true }
        }
        throw IllegalStateException("HTTP/1 head pump exited without a decision")
    }

    private func feedHeadChunk(onChunk: (Array<Byte>) -> Bool, chunk: Array<Byte>): Bool {
        try {
            return onChunk(chunk)
        } catch (error: Exception) {
            markFailed()
            throw error
        } catch (error: Error) {
            markFailed()
            throw error
        }
    }

    private func readSource(options: IOOptions, onChunk: (Array<Byte>) -> Bool, validateFailure: ?() -> Bool): Int64 {
        let count = try {
            reader.read(scratch, options: options)
        } catch (error: IOException) {
            markFailed()
            if (error.transferred < 0 || error.transferred > readSize) {
                throw IllegalStateException("HTTP/1 head reader reported invalid progress")
            }
            if (let Some(validate) <- validateFailure) {
                checkHeadAtFailure(error.transferred, onChunk, validate)
            }
            throw httpPayloadFailure(error, 0)
        }
        if (count < 0 || count > readSize) {
            markFailed()
            throw IllegalStateException("HTTP/1 reader reported an invalid byte count")
        }
        count
    }

    /* A failed transport read does not deliver a head. Still inspect its
     * verified bytes and any earlier complete lines before certifying a
     * retry candidate. Keep the original I/O failure authoritative. */
    private func checkHeadAtFailure(carried: Int64, onChunk: (Array<Byte>) -> Bool, validate: () -> Bool): Unit {
        headFailureWithoutReplayEvidence = true
        try {
            if (carried > 0 && onChunk(scratch.slice(0, carried))) { return }
            headFailureWithoutReplayEvidence = !validate()
        } catch (_: Http1ParseException) {
            ()
        } catch (_: Http1FramingException) {
            ()
        } catch (_: IllegalArgumentException) {
            ()
        }
    }

    /* ---- writing ---- */

    /* At the message boundary, head bytes never count as body progress. */
    func writeHead(text: String, options: IOOptions, fence!: ?HttpConfigurationFence = None): Unit {
        writeHeadOn(text, options, clock, fence: fence)
    }

    /*
     * The same write, entered on the clock of the direction that carries it.
     * A duplex may join independently clocked capabilities, so a stage budget
     * derived on the writer's clock must be validated there, not on the
     * reader's. One implementation, two entry clocks.
     */
    func writeHeadOn(text: String, options: IOOptions, on: Clock, fence!: ?HttpConfigurationFence = None): Unit {
        checkEntry(options, on)
        try { writeAdmittedHead(text, options, fence: fence) }
        catch (error: IOException) { throw httpPayloadFailure(error, 0) }
    }

    func writeAdmittedHead(text: String, options: IOOptions, fence!: ?HttpConfigurationFence = None): Unit {
        if (isFailed) { throw failedState() }
        let view = ByteView(text)
        if (let Some(authority) <- fence) { authority.requireOpen() }
        var done: Int64 = 0
        while (done < view.size) {
            let piece = view.slice(done, view.size - done)
            let accepted = try {
                writer.write(piece, options: options)
            } catch (error: IOException) {
                if (error.transferred < 0 || error.transferred > piece.size) {
                    markFailed()
                    throw IllegalStateException("HTTP/1 writer reported an invalid transferred count")
                }
                markFailed()
                // Keep the complete head prefix, not just the last transport call.
                throw httpPayloadFailure(error, done + error.transferred)
            }
            if (accepted < 0 || accepted > piece.size) {
                markFailed()
                throw IllegalStateException("HTTP/1 writer reported an invalid byte count")
            }
            if (accepted == 0) {
                markFailed()
                throw IOException(IOErrorKind.WriteZero, "HTTP/1 writer accepted no bytes", transferred: done)
            }
            done += accepted
        }
    }

    /*
     * Streams one body with the framing its head declared. The count reported
     * on failure is payload only: chunk size lines, extensions and terminators
     * are framing and never inflate the body's progress.
     */
    func writeBody(source: DirectReader, framing: Http1BodyFraming, options: IOOptions): Unit {
        if (isFailed) { throw failedState() }
        writeStagedBody(source, framing, options, scratch)
    }

    /* False means a concurrent response failure prevented write admission;
     * the caller must join the parser to recover the original failure. */
    func writeConcurrentBody(source: DirectReader, framing: Http1BodyFraming, options: IOOptions): Bool {
        if (isFailed) { return false }
        writeStagedBody(source, framing, options, Array<Byte>(readSize, repeat: 0))
        true
    }

    private func writeStagedBody(source: DirectReader, framing: Http1BodyFraming, options: IOOptions,
        staging: Array<Byte>): Unit {
        match (framing) {
            case Http1BodyFraming.Empty => ()
            case Http1BodyFraming.ContentLength(length) => writeFixedBody(source, length, staging, options)
            case Http1BodyFraming.Chunked => writeChunkedBody(source, staging, options)
            case Http1BodyFraming.Tunnel => throw HttpAssemblyException(
                HttpAssemblyErrorCode.TunnelNotSupported,
                "Bytes after a successful CONNECT are not an HTTP/1 message body")
            case Http1BodyFraming.CloseDelimited => throw HttpAssemblyException(
                HttpAssemblyErrorCode.BodyNotAllowed,
                "A body with no declared length must use chunked coding on HTTP/1.1")
        }
    }

    private func writeFixedBody(source: DirectReader, length: Int64, scratch: Array<Byte>, options: IOOptions): Unit {
        var remaining = length
        var written: Int64 = 0
        while (remaining > 0) {
            let want = min(remaining, readSize)
            let target = if (want == scratch.size) { scratch } else { scratch.slice(0, want) }
            let count = readPayload(source, target, written, options)
            if (count == 0) {
                markFailed()
                throw IOException(IOErrorKind.UnexpectedEof,
                    "HTTP/1 message body ended before its declared length", transferred: written)
            }
            pushPayload(ByteView(scratch).slice(0, count), written, options)
            written += count
            remaining -= count
        }
    }

    private func writeChunkedBody(source: DirectReader, scratch: Array<Byte>, options: IOOptions): Unit {
        var written: Int64 = 0
        while (true) {
            let count = readPayload(source, scratch, written, options)
            if (count == 0) { break }
            let payload = ByteView(scratch).slice(0, count)
            let encoded = try {
                encodeHttp1Chunk(payload, limits: limits)
            } catch (error: Exception) {
                markFailed()
                throw error
            }
            /* [size line][payload][CRLF] — only the middle span is body progress. */
            pushChunk(encoded, count, encoded.size - count - 2, written, options)
            written += count
        }
        pushFrame(encodeHttp1FinalChunk(limits: limits), written, options)
    }

    private func readPayload(source: DirectReader, target: Array<Byte>, written: Int64,
        options: IOOptions): Int64 {
        let count = try {
            source.read(target, options: options)
        } catch (error: IOException) {
            if (error.transferred < 0 || error.transferred > target.size) {
                markFailed()
                throw IllegalStateException("HTTP/1 body reader reported an invalid transferred count")
            }
            markFailed()
            throw httpPayloadFailure(error, written)
        }
        if (count < 0 || count > target.size) {
            markFailed()
            throw IllegalStateException("HTTP/1 body reader reported an invalid byte count")
        }
        count
    }

    /* Payload bytes already delivered to the writer stay counted on failure. */
    private func pushPayload(piece: ByteView, written: Int64, options: IOOptions): Unit {
        var done: Int64 = 0
        while (done < piece.size) {
            let view = piece.slice(done, piece.size - done)
            let accepted = try {
                writer.write(view, options: options)
            } catch (error: IOException) {
                if (error.transferred < 0 || error.transferred > view.size) {
                    markFailed()
                    throw IllegalStateException("HTTP/1 writer reported an invalid transferred count")
                }
                throw failedBodyWrite(error, written + done + error.transferred)
            }
            if (accepted < 0 || accepted > view.size) {
                markFailed()
                throw IllegalStateException("HTTP/1 writer reported an invalid byte count")
            }
            if (accepted == 0) {
                markFailed()
                throw IOException(IOErrorKind.WriteZero, "HTTP/1 writer accepted no bytes",
                    transferred: written + done)
            }
            done += accepted
        }
    }

    private func pushChunk(encoded: Array<Byte>, payloadSize: Int64, dataOffset: Int64, written: Int64,
        options: IOOptions): Unit {
        var done: Int64 = 0
        while (done < encoded.size) {
            let view = ByteView(encoded).slice(done, encoded.size - done)
            let accepted = try {
                writer.write(view, options: options)
            } catch (error: IOException) {
                if (error.transferred < 0 || error.transferred > view.size) {
                    markFailed()
                    throw IllegalStateException("HTTP/1 writer reported an invalid transferred count")
                }
                throw failedBodyWrite(error, written + chunkPayloadAccepted(done + error.transferred,
                    dataOffset, payloadSize))
            }
            if (accepted < 0 || accepted > view.size) {
                markFailed()
                throw IllegalStateException("HTTP/1 writer reported an invalid byte count")
            }
            if (accepted == 0) {
                markFailed()
                throw IOException(IOErrorKind.WriteZero, "HTTP/1 writer accepted no bytes",
                    transferred: written + chunkPayloadAccepted(done, dataOffset, payloadSize))
            }
            done += accepted
        }
    }

    private func pushFrame(encoded: Array<Byte>, written: Int64, options: IOOptions): Unit {
        var done: Int64 = 0
        while (done < encoded.size) {
            let view = ByteView(encoded).slice(done, encoded.size - done)
            let accepted = try {
                writer.write(view, options: options)
            } catch (error: IOException) {
                if (error.transferred < 0 || error.transferred > view.size) {
                    markFailed()
                    throw IllegalStateException("HTTP/1 writer reported an invalid transferred count")
                }
                throw failedBodyWrite(error, written)
            }
            if (accepted < 0 || accepted > view.size) {
                markFailed()
                throw IllegalStateException("HTTP/1 writer reported an invalid byte count")
            }
            if (accepted == 0) {
                markFailed()
                throw IOException(IOErrorKind.WriteZero, "HTTP/1 writer accepted no bytes", transferred: written)
            }
            done += accepted
        }
    }

    private func failedBodyWrite(error: IOException, transferred: Int64): IOException {
        markFailed()
        let failure = httpPayloadFailure(error, transferred)
        bodyTransportFailure = Some(failure)
        failure
    }

    func isBodyTransportFailure(primary: IOException): Bool {
        if (let Some(error) <- bodyTransportFailure) { return refEq(error, primary) }
        false
    }

    func recordContinueTransportFailure(primary: IOException): Unit { continueTransportFailure = Some(primary) }

    func isContinueTransportFailure(primary: Exception): Bool {
        if (let Some(error) <- continueTransportFailure) { return refEq(error, primary) }
        false
    }
}

/* Payload bytes inside a partially accepted chunk frame; framing is excluded. */
private func chunkPayloadAccepted(accepted: Int64, dataOffset: Int64, payloadSize: Int64): Int64 {
    if (accepted <= dataOffset) { return 0 }
    let inside = accepted - dataOffset
    if (inside >= payloadSize) { return payloadSize }
    inside
}


/*
 * One invocation's stop sources. A deadline in another clock domain is an
 * argument error; a cancelled token or drained scope stops the exchange before
 * any buffered byte is handed over.
 */
func checkEntry(options: IOOptions, clock: Clock): Unit { options.checkActive(clock) }

/* Preserve an ancestor's authoritative class before considering local intent. */
func httpStopKind(options: IOOptions, clock: Clock): Int32 { options.entryStopStatus(clock) }

/* A deadline from another clock domain is an argument error at every entry. */
func checkDomain(options: IOOptions, clock: Clock): Unit { options.checkClock(clock) }

/* ---- head serialization ---- */

/* What the request head will declare and what the body writer must apply. */
struct RequestWire {
    let framing: Http1BodyFraming
    let declaredLength: Option<Int64>
    let chunked: Bool

    init(framing: Http1BodyFraming, declaredLength: Option<Int64>, chunked: Bool) {
        this.framing = framing
        this.declaredLength = declaredLength
        this.chunked = chunked
    }
}

func requestWire(body: Option<Http1MessageBody>): RequestWire {
    if (let Some(descriptor) <- body) {
        if (let Some(length) <- descriptor.length) {
            if (length == 0) {
                return RequestWire(Http1BodyFraming.Empty, Some(0), false)
            }
            return RequestWire(Http1BodyFraming.ContentLength(length), Some(length), false)
        }
        return RequestWire(Http1BodyFraming.Chunked, None, true)
    }
    RequestWire(Http1BodyFraming.Empty, None, false)
}

/* What the response head will declare, and whether body bytes follow it. */
struct ResponseWire {
    let framing: Http1BodyFraming
    let declaredLength: Option<Int64>
    let chunked: Bool
    let sendBody: Bool

    init(framing: Http1BodyFraming, declaredLength: Option<Int64>, chunked: Bool, sendBody: Bool) {
        this.framing = framing
        this.declaredLength = declaredLength
        this.chunked = chunked
        this.sendBody = sendBody
    }
}

/*
 * A response that cannot carry a body never declares one: 1xx and 204 forbid
 * framing fields, HEAD and 304 keep the description but send no bytes, and a
 * successful CONNECT is a tunnel the HTTP/1.1 core does not assemble.
 */
func responseWire(status: UInt16, method: HttpMethod, body: Option<Http1MessageBody>): ResponseWire {
    let connect = method.value == "CONNECT"
    if (connect && status >= 200 && status < 300) {
        throw HttpAssemblyException(
            HttpAssemblyErrorCode.TunnelNotSupported, "A successful CONNECT response is a tunnel")
    }
    if (status == 204 || status == 304) {
        if (body.isSome()) {
            throw HttpAssemblyException(
                HttpAssemblyErrorCode.BodyNotAllowed, "This HTTP/1 status cannot carry a response body")
        }
        return ResponseWire(Http1BodyFraming.Empty, None, false, false)
    }
    let headOnly = method.value == "HEAD"
    if (let Some(descriptor) <- body) {
        if (let Some(length) <- descriptor.length) {
            let framing = if (headOnly || length == 0) { Http1BodyFraming.Empty } else {
                Http1BodyFraming.ContentLength(length)
            }
            return ResponseWire(framing, Some(length), false, !headOnly)
        }
        /* Unknown length describes chunked coding even for HEAD; no bytes follow there. */
        return ResponseWire(if (headOnly) { Http1BodyFraming.Empty } else { Http1BodyFraming.Chunked },
            None, true, !headOnly)
    }
    ResponseWire(Http1BodyFraming.Empty, Some(0), false, false)
}

/* The assembly owns framing and routing fields; a caller's copy would be ambiguous. */
func validateReservedHeaders(entries: Array<HttpHeader>, request: Bool): Unit {
    validateReservedFields(entries, request, false)
}

/*
 * The same rule set for a generic switch request, which is the one lane that
 * may name `Upgrade` itself. The default path can never reach this permission
 * because it calls `validateReservedHeaders`, which hardcodes the refusal.
 */
private func validateUpgradeReservedHeaders(entries: Array<HttpHeader>): Unit {
    validateReservedFields(entries, true, true)
}

private func validateReservedFields(entries: Array<HttpHeader>, request: Bool, allowUpgrade: Bool): Unit {
    for (entry in entries) {
        let framingOwned = asciiCaseEquals(entry.name, "content-length") ||
            asciiCaseEquals(entry.name, "transfer-encoding") || asciiCaseEquals(entry.name, "trailer")
        if (framingOwned || (!allowUpgrade && asciiCaseEquals(entry.name, "upgrade"))) {
            throw HttpAssemblyException(HttpAssemblyErrorCode.ReservedHeader,
                "HTTP/1 assembly writes the ${entry.name} field from the message body")
        }
        if (request && asciiCaseEquals(entry.name, "host")) {
            throw HttpAssemblyException(HttpAssemblyErrorCode.ReservedHeader,
                "HTTP/1 assembly writes the Host field from the request URL")
        }
        if (request && asciiCaseEquals(entry.name, "connection") && listHasToken(entry.value, "proxy-authorization")) {
            throw HttpAssemblyException(HttpAssemblyErrorCode.ReservedHeader,
                "Connection must not nominate Proxy-Authorization")
        }
    }
}

/* True when a `Connection` field lists `close` as its own token. */
func connectionHasClose(entries: Array<HttpHeader>): Bool {
    for (entry in entries) {
        if (asciiCaseEquals(entry.name, "connection") && listHasToken(entry.value, "close")) { return true }
    }
    false
}

func requestsContinue(headers: HttpHeaders, framing: Http1BodyFraming): Bool {
    if (let Http1BodyFraming.ContentLength(length) <- framing && length > 0) {
        return headers.hasListToken("expect", "100-continue")
    }
    if (let Http1BodyFraming.Chunked <- framing) { return headers.hasListToken("expect", "100-continue") }
    false
}

func listHasToken(value: String, token: String): Bool {
    var start: Int64 = 0
    while (start <= value.size) {
        var end = start
        while (end < value.size && value[end] != 0x2C) { end++ }
        let left = trimTokenStart(value, start, end)
        let right = trimTokenEnd(value, left, end)
        if (asciiCaseEquals(value, left, right, token)) { return true }
        if (end == value.size) { return false }
        start = end + 1
    }
    false
}

private func trimTokenStart(text: String, start: Int64, end: Int64): Int64 {
    var result = start
    while (result < end && (text[result] == 0x20 || text[result] == 0x09)) { result++ }
    result
}

private func trimTokenEnd(text: String, start: Int64, end: Int64): Int64 {
    var result = end
    while (result > start && (text[result - 1] == 0x20 || text[result - 1] == 0x09)) { result-- }
    result
}

private func buildRequestHead(origin: HttpOrigin, method: HttpMethod, entries: Array<HttpHeader>,
    wire: RequestWire, forwarding: ?Http1ProxyRequest): String {
    let builder = StringBuilder()
    builder.append(method.value)
    builder.append(" ")
    let authority = origin.authority
    let absolute = if (let Some(proxy) <- forwarding) { proxy.absoluteForm } else { false }
    appendHttp1RequestTarget(builder, origin, authority, absolute)
    builder.append(" HTTP/1.1\r\nHost: ")
    builder.append(authority)
    builder.append("\r\n")
    for (entry in entries) {
        /* Neither a caller's proxy credential nor its legacy hop-by-hop
         * field can enter an origin request, a redirect or another proxy. */
        if (http1ProxyOwnedHeader(entry.name)) { continue }
        builder.append(entry.name)
        builder.append(": ")
        builder.append(entry.value)
        builder.append("\r\n")
    }
    appendHttp1ProxyAuthorization(builder, forwarding)
    if (wire.chunked) { builder.append("Transfer-Encoding: chunked\r\n") }
    if (let Some(length) <- wire.declaredLength) {
        builder.append("Content-Length: ")
        builder.append(length.toString())
        builder.append("\r\n")
    }
    builder.append("\r\n")
    builder.toString()
}

func buildResponseHead(status: UInt16, reason: String, entries: Array<HttpHeader>,
    wire: ResponseWire, addClose: Bool): String {
    let builder = StringBuilder()
    builder.append("HTTP/1.1 ")
    builder.append(status.toString())
    builder.append(" ")
    builder.append(reason)
    builder.append("\r\n")
    for (entry in entries) {
        builder.append(entry.name)
        builder.append(": ")
        builder.append(entry.value)
        builder.append("\r\n")
    }
    if (wire.chunked) { builder.append("Transfer-Encoding: chunked\r\n") }
    if (let Some(length) <- wire.declaredLength) {
        builder.append("Content-Length: ")
        builder.append(length.toString())
        builder.append("\r\n")
    }
    if (addClose) { builder.append("Connection: close\r\n") }
    builder.append("\r\n")
    builder.toString()
}

/*
 * Everything about a client request that is decidable without a connection:
 * reserved fields, a body the framing cannot carry, CONNECT and a spent
 * one-shot body. It opens nothing, so refusing a request here cannot consume a
 * valid body or leave a transport behind.
 */
private func preflightClientRequest(request: Http1ClientRequest): RequestWire {
    if (request.method.value == "CONNECT") {
        throw HttpAssemblyException(HttpAssemblyErrorCode.TunnelNotSupported,
            "CONNECT establishes a tunnel the HTTP/1.1 core does not assemble")
    }
    let entries = request.headers.entries
    validateReservedHeaders(entries, true)
    let wire = requestWire(request.body)
    if (let Some(descriptor) <- request.body) {
        if (descriptor.isSpent && !isReplayableBody(descriptor)) {
            throw HttpAssemblyException(
                HttpAssemblyErrorCode.OneShotBodyReused,
                "A one-shot HTTP/1 body was already handed to a connection")
        }
    }
    wire
}

private func isReplayableBody(body: Http1MessageBody): Bool {
    match (body.ownership) {
        case HttpBodyOwnership.OneShot => false
        case HttpBodyOwnership.Replayable => true
    }
}

/*
 * The request side of a generic protocol switch, decided before the pool or a
 * dial is touched: a non-CONNECT method, a known-empty body, `Connection:
 * upgrade` and at least one well-formed offered protocol. Readiness checks
 * that `Connection` names `upgrade` so a caller cannot offer a protocol and
 * then send the request as an ordinary exchange.
 */
/* One validated switch request: the offers to match and the head to write.
 * Computed once per attempt, so no lane parses or opens the body twice. */
struct Http1UpgradePlan {
    let offers: Array<String>
    let wire: RequestWire

    init(offers: Array<String>, wire: RequestWire) {
        this.offers = offers
        this.wire = wire
    }
}

func planHttp1Upgrade(request: Http1ClientRequest): Http1UpgradePlan {
    let (offers, wire) = preflightUpgradeRequest(request)
    Http1UpgradePlan(offers, wire)
}

private func preflightUpgradeRequest(request: Http1ClientRequest): (Array<String>, RequestWire) {
    if (request.method.value == "CONNECT") {
        throw HttpAssemblyException(HttpAssemblyErrorCode.UnsupportedUpgrade,
            "CONNECT is a tunnel handoff, not a generic protocol switch")
    }
    let entries = request.headers.entries
    validateUpgradeReservedHeaders(entries)
    if (!request.headers.hasListToken("connection", "upgrade")) {
        throw HttpAssemblyException(HttpAssemblyErrorCode.UnsupportedUpgrade,
            "An HTTP/1 protocol switch requires Connection: upgrade")
    }
    let offers = upgradeOffers(request.headers)
    if (offers.size == 0) {
        throw HttpAssemblyException(HttpAssemblyErrorCode.UnsupportedUpgrade,
            "An HTTP/1 protocol switch requires at least one offered protocol")
    }
    let wire = requestWire(request.body)
    let empty = match (wire.framing) {
        case Http1BodyFraming.Empty => true
        case _ => false
    }
    if (!empty) {
        throw HttpAssemblyException(HttpAssemblyErrorCode.UnsupportedUpgrade,
            "An HTTP/1 protocol switch request must have a known empty body")
    }
    if (let Some(descriptor) <- request.body) {
        if (descriptor.isSpent && !isReplayableBody(descriptor)) {
            throw HttpAssemblyException(HttpAssemblyErrorCode.OneShotBodyReused,
                "A one-shot HTTP/1 body was already handed to a connection")
        }
    }
    (offers, wire)
}

/*
 * The declared-empty body must actually be at EOF before the switch head is
 * written. This is the only point that opens it, and it runs after the wire's
 * clock domains were validated and under the caller's own options, so a stop or
 * deadline still ends a body that opens empty but never returns. The head
 * promises no body bytes, so any private failure reports zero payload progress
 * regardless of what the body source itself reported.
 */
private func probeEmptyUpgradeBody(request: Http1ClientRequest, options: IOOptions): Unit {
    let descriptor = match (request.body) {
        case Some(value) => value
        case None => return
    }
    let probe = Array<Byte>(1, repeat: 0u8)
    let count = try { descriptor.open().read(probe, options: options) }
    catch (error: IOException) { throw httpPayloadFailure(error, 0) }
    if (count != 0) {
        throw HttpAssemblyException(HttpAssemblyErrorCode.UnsupportedUpgrade,
            "HTTP/1 protocol switch request body is not empty")
    }
}

/*
 * The response side of a switch, all four conditions independent and
 * required: `Connection: upgrade`, exactly one `Upgrade` field, a well-formed
 * protocol name, and that name offered by the request (case-insensitive). Any
 * failure is a protocol failure of this attempt, never a retryable parse.
 */
private func confirmUpgradeResponse(head: Http1ResponseHead, offered: Array<String>): String {
    let named = head.headers.getAll("upgrade")
    if (!head.headers.hasListToken("connection", "upgrade") || named.size != 1 ||
        !isUpgradeProtocol(named[0])) {
        throw HttpAssemblyException(HttpAssemblyErrorCode.UnsupportedUpgrade,
            "HTTP/1 101 does not confirm a single well-formed Upgrade protocol")
    }
    let protocol = named[0]
    var matched = false
    for (offer in offered) {
        if (asciiCaseEquals(offer, protocol)) { matched = true }
    }
    if (!matched) {
        throw HttpAssemblyException(HttpAssemblyErrorCode.UnsupportedUpgrade,
            "HTTP/1 101 names a protocol the request did not offer")
    }
    protocol
}

/* ---- client connection ---- */

enum Http1TransportEnd {
    | Open
    | Retiring(Thread)
    | Retired
    | BorrowReturned
    | Unconfirmed(?() -> Nothing)

    func isRetiring(): Bool { if (let Retiring(_) <- this) { true } else { false } }
    func isRetired(): Bool { if (let Retired <- this) { true } else { false } }
}

func abortHttp1Transport(resource: DirectResource): (Http1TransportEnd, ?() -> Nothing) {
    let failure = captureHttpRetirementFailure(resource.abort)
    let end = http1RetirementAfterTerminal(resource, failure)
    if (let Http1TransportEnd.Unconfirmed(raise) <- end) { return (end, raise) }
    (end, failure)
}

func http1RetirementAfterTerminal(resource: DirectResource, failure: ?() -> Nothing): Http1TransportEnd {
    if (failure.isNone()) {
        if (let Some(unconfirmed) <- missingHttpTransportReceipt(resource)) {
            return Http1TransportEnd.Unconfirmed(Some({ => throw unconfirmed }))
        }
        return Http1TransportEnd.Retired
    }
    /* A failure after a proven endpoint retirement is still a retirement; a
     * TLS or other wrapper exposes its own physical proof through the evidence
     * interface, and that proof is what decides — not the wrapper's close. */
    if (confirmedHttpStreamRetirement(resource)) { return Http1TransportEnd.Retired }
    Http1TransportEnd.Unconfirmed(failure)
}

/*
 * One client-side HTTP/1.1 connection. Messages run one at a time: a response
 * must be released before the next request, which is what makes the reuse
 * decision unambiguous. The release point validates the whole message and is
 * the only place buffered pipelined bytes are carried forward.
 */
public class HttpClientConnection {
    public let origin: HttpOrigin

    private let duplex: HttpDuplex
    private let ownership: Http1ConnectionOwnership
    private let channel: Http1MessageChannel
    private let limits: HttpLimits
    private let readSize: Int64

    private let gate = Monitor()
    private let exchangeLease = HttpMessageLease()
    private var activeBody: Option<Http1BodyReader> = None
    private var reusable = true
    private var inFlight = false
    private var closed = false
    private var upgraded = false
    private var transportEnd = Http1TransportEnd.Open
    private var terminalEpoch: Int64 = 0

    prop transportRetirement: Http1TransportEnd { get() { synchronized(gate) { transportEnd } } }

    public init(origin: HttpOrigin, duplex: HttpDuplex,
        ownership!: Http1ConnectionOwnership = Http1ConnectionOwnership.Owned,
        limits!: HttpLimits = HttpLimits(), readSize!: Int64 = 8192) {
        this.origin = origin
        this.duplex = duplex
        this.ownership = ownership
        this.limits = limits
        this.readSize = readSize
        this.channel = Http1MessageChannel(duplex.reader, duplex.writer, limits, readSize)
    }

    /* True only between a successful release and the next request. */
    public prop isReusable: Bool {
        get() { synchronized(gate) { reusableLocked() } }
    }

    func poolReturnEvidence(): (Bool, Http1TransportEnd) {
        synchronized(gate) { (reusableLocked(), transportEnd) }
    }

    private func reusableLocked(): Bool { reusable && !inFlight && !closed && !channel.isFailed }

    @When[test]
    prop isBusy: Bool { get() { synchronized(gate) { inFlight } } }

    @When[test]
    func observeHeadFailureForTest(observe: () -> Unit): Unit { channel.afterFailureLatched = Some(observe) }

    /* Terminal for pooling: either it failed or it was closed. */
    prop isUnusable: Bool {
        get() { synchronized(gate) { closed || channel.isFailed } }
    }

    /* True permanently once a 101 switch transferred the duplex. */
    prop isUpgraded: Bool {
        get() { synchronized(gate) { upgraded } }
    }

    private func requireAttachedLocked(): Unit {
        if (upgraded) {
            throw IllegalStateException("HTTP/1 connection was handed to another protocol")
        }
    }

    prop clock: Clock {
        get() { channel.clock }
    }

    public func sendRequest(request: Http1ClientRequest,
        options!: IOOptions = IOOptions()): Http1Response {
        exchange(origin, request, options)
    }

    /* A standalone CONNECT owns its supplied wire even on local refusal. */
    func connectOwned(headers: HttpHeaders, authorization: ?String, options: IOOptions,
        openingFence!: ?HttpConfigurationFence = None): Http1ConnectResult {
        let requestHead = try {
            checkEntry(options, channel.clock)
            let entries = headers.entries
            validateReservedHeaders(entries, true)
            buildConnectHead(origin, entries, authorization)
        } catch (failure: Exception) { let _ = retireFailedExchange(failure, options); throw failure }
          catch (failure: Error) { abandon(options); throw failure }
        connectExchange(requestHead, options, None, None, openingFence: openingFence)
    }

    func connectExchange(requestHead: String, options: IOOptions, transfer: ?Http1UpgradeTransfer,
        poolLease: ?Http1PoolLease, openingFence!: ?HttpConfigurationFence = None): Http1ConnectResult {
        let fence = if (openingFence.isSome()) { openingFence } else { poolLease.flatMap { lease => lease.revocationFence() } }
        runTransferExchange<Http1ConnectResult>(options, transfer, poolLease,
            { child => runConnectExchange(requestHead, child, transfer, poolLease, fence) },
            { result =>
                match (result) {
                    case Http1ConnectResult.Connected(_, tunnel, _) => Some(tunnel)
                    case Http1ConnectResult.Refused(_) => None<HttpUpgradedDuplex>
                }
            })
    }

    private func runConnectExchange(requestHead: String, options: IOOptions, transfer: ?Http1UpgradeTransfer,
        poolLease: ?Http1PoolLease, fence: ?HttpConfigurationFence): Http1ConnectResult {
        checkEntry(options, channel.clock)
        options.checkClock(duplex.writer.clock)
        channel.writeHead(requestHead, options, fence: fence)
        let (head, interim) = channel.readFinalResponseHead(HttpMethod("CONNECT"), options)
        checkEntry(options, channel.clock)
        if (head.framing == Http1BodyFraming.Tunnel) {
            let prior = interim ?? Array<Http1ResponseHead>()
            return Http1ConnectResult.Connected(head, transferCandidate(transfer), prior)
        }
        Http1ConnectResult.Refused(makeResponse(head, interim, false, poolLease))
    }

    /*
     * Only the fresh, owned connection created by `upgradeHttp1` can call this:
     * the switch duplex or the refusal response becomes the sole resource
     * owner. Validation runs before the head is written, and the wrapper is
     * built before `upgraded` is flipped, so a failure leaves this connection
     * the one owner and it retains its abort-once retirement.
     */
    func upgradeOwned(origin: HttpOrigin, request: Http1ClientRequest,
        options: IOOptions): Http1UpgradeResult {
        upgradeExchange(origin, request, options, None, None, None, None)
    }

    /*
     * The one switch exchange, shared by the owned and pooled entries: the
     * plan is computed before any admission, and `transfer` is the pooled
     * ledger handle (absent on the standalone lane). A pooled refusal keeps the
     * existing response lease so its release returns the transport normally.
     */
    func upgradeExchange(origin: HttpOrigin, request: Http1ClientRequest, options: IOOptions,
        validated: ?Http1UpgradePlan, transfer: ?Http1UpgradeTransfer,
        poolLease: ?Http1PoolLease, forwarding: ?Http1ProxyRequest): Http1UpgradeResult {
        runTransferExchange<Http1UpgradeResult>(options, transfer, poolLease,
            { child => runUpgradeExchange(origin, request, child, validated, transfer, poolLease, forwarding) },
            { result =>
                match (result) {
                    case Http1UpgradeResult.Upgraded(_, _, tunnel, _) => Some(tunnel)
                    case Http1UpgradeResult.Refused(_) => None<HttpUpgradedDuplex>
                }
            })
    }

    private func runTransferExchange<T>(options: IOOptions, transfer: ?Http1UpgradeTransfer,
        lease: ?Http1PoolLease, run: (IOOptions) -> T, connected: (T) -> ?HttpUpgradedDuplex): T {
        synchronized(gate) {
            /* A handed-off connection is reported as such before any other
             * closed/failed verdict, so the caller sees the real cause. */
            requireAttachedLocked()
            if (closed || channel.isFailed || inFlight) {
                throw HttpAssemblyException(HttpAssemblyErrorCode.MessageFailed,
                    "HTTP/1 client connection is closed, failed or already in flight")
            }
            exchangeLease.enter()
            inFlight = true
        }
        try {
            let result = if (let Some(owner) <- lease) {
                owner.withRevocationWake(options, { active => exchangeLease.withOptions(active, run) })
            } else { exchangeLease.withOptions(options, run) }
            // The detached exchange still owns the wire. A caller stop or a
            // pool seal can win until the final transfer decision.
            if (let Some(tunnel) <- connected(result)) {
                if (let Some(handle) <- transfer) { handle.authorize(tunnel, options) }
                else { checkEntry(options, channel.clock) }
                synchronized(gate) {
                    if (transfer.isNone() && options.token.isCancellationRequested) {
                        throw IOException(IOErrorKind.Cancelled, 0)
                    }
                    upgraded = true
                    reusable = false
                }
            } else {
                if (let Some(owner) <- lease) { owner.authorizeDelivery(options) }
                else { checkEntry(options, channel.clock) }
            }
            result
        } catch (failure: Exception) {
            let _ = retireFailedExchange(failure, options)
            throw failure
        } catch (failure: Error) {
            abandon(options)
            throw failure
        } finally { exchangeLease.leave() }
    }

    private func runUpgradeExchange(origin: HttpOrigin, request: Http1ClientRequest, options: IOOptions,
        validated: ?Http1UpgradePlan, transfer: ?Http1UpgradeTransfer,
        poolLease: ?Http1PoolLease, forwarding: ?Http1ProxyRequest): Http1UpgradeResult {
        let plan = if (let Some(value) <- validated) { value } else { planHttp1Upgrade(request) }
        let headBytes = buildRequestHead(origin, request.method, request.headers.entries, plan.wire, forwarding)
        // Reader and writer can use different clocks. Check both domains
        // before probing the body; derive each stage cap on its own clock.
        options.checkClock(duplex.writer.clock)
        options.checkActive(channel.clock)
        probeEmptyUpgradeBody(request, options)
        let writing = Http1StageBudget(NetworkStage.RequestWrite, options, duplex.writer.clock, request.timeouts)
        try { channel.writeHeadOn(headBytes, writing.options, duplex.writer.clock,
            fence: poolLease.flatMap { lease => lease.revocationFence() }) }
        catch (error: IOException) { throw writing.failure(error) }
        let reading = Http1StageBudget(NetworkStage.ResponseHeaders, options, channel.clock, request.timeouts)
        let (head, interim) = try {
            channel.readFinalResponseHead(request.method, reading.options, acceptSwitch: true)
        } catch (error: IOException) { throw reading.failure(error) }
        checkEntry(options, channel.clock)
        if (head.status == 101) {
            let protocol = confirmUpgradeResponse(head, plan.offers)
            return Http1UpgradeResult.Upgraded(head, protocol, transferCandidate(transfer),
                interim ?? Array<Http1ResponseHead>())
        }
        Http1UpgradeResult.Refused(makeResponse(head, interim, false, poolLease))
    }

    private func transferCandidate(transfer: ?Http1UpgradeTransfer): HttpUpgradedDuplex {
        let settle = transfer.map { handle => { fate: Http1TransportEnd => handle.settle(fate) } }
        HttpUpgradedDuplex(duplex, channel.takePending(), settle: settle)
    }

    /* A pooled transport keeps its origin; the request target belongs to the
     * current message. Only HttpClient chooses reuse across request URLs. */
    func exchange(target: HttpOrigin, request: Http1ClientRequest, options: IOOptions,
        evidence!: ?Http1AttemptEvidence = None, poolLease!: ?Http1PoolLease = None,
        forwarding!: ?Http1ProxyRequest = None): Http1Response {
        synchronized(gate) {
            /* A handed-off connection is reported as such before any other
             * closed/failed verdict, so the caller sees the real cause. */
            requireAttachedLocked()
            if (closed || channel.isFailed || inFlight) {
                throw HttpAssemblyException(HttpAssemblyErrorCode.MessageFailed,
                    "HTTP/1 client connection is closed, failed or already in flight")
            }
            exchangeLease.enter()
            inFlight = true
        }
        var delivered = false
        try {
            let run = { child: IOOptions => runExchange(target, request, child, evidence, poolLease, forwarding) }
            let response = if (let Some(lease) <- poolLease) {
                lease.withRevocationWake(options, { active => exchangeLease.withOptions(active, run) })
            } else { exchangeLease.withOptions(options, run) }
            if (let Some(lease) <- poolLease) { lease.authorizeDelivery(options) }
            delivered = true
            response
        } finally {
            try {
                if (!delivered) {
                    try {
                        if (synchronized(gate) { activeBody.isSome() && !closed }) { abandon(options) }
                    } catch (_: Exception) {} catch (_: Error) {}
                    synchronized(gate) { inFlight = false }
                }
            } finally { exchangeLease.leave() }
        }
    }

    private func runExchange(target: HttpOrigin, request: Http1ClientRequest, options: IOOptions,
        evidence: ?Http1AttemptEvidence, poolLease: ?Http1PoolLease, forwarding: ?Http1ProxyRequest): Http1Response {
        checkEntry(options, channel.clock)
        let wire = preflightClientRequest(request)
        let entries = request.headers.entries
        let proxyReuse = match (forwarding) {
            case Some(proxy) => proxy.allowReuse
            case None => true
        }
        let requestKeepAlive = !connectionHasClose(entries) && proxyReuse
        let expect = requestsContinue(request.headers, wire.framing)
        let payload = if (expect) { None<DirectReader> } else { request.body.map { descriptor => descriptor.open() } }
        channel.headFailureWithoutReplayEvidence = false
        var phase: ?Http1RequestFailureStage = None
        try {
            if (isUnusable) { throw HttpAssemblyException(HttpAssemblyErrorCode.MessageFailed, "HTTP/1 connection closed while opening body") }
            let headBytes = buildRequestHead(target, request.method, entries, wire, forwarding)
            phase = Some(Http1RequestFailureStage.RequestHead)
            let writing = Http1StageBudget(NetworkStage.RequestWrite, options, channel.clock, request.timeouts)
            try { channel.writeHead(headBytes, writing.options, fence: poolLease.flatMap { lease => lease.revocationFence() }) }
            catch (error: IOException) { throw writing.failure(error) }
            phase = None
            let (head, interim, completeUpload) = if (expect) {
                exchangeHttp1Continue(channel, request, wire.framing, writing, options, exchangeLease)
            } else {
                if (let Some(source) <- payload) {
                    writeClientBody(source, wire.framing, writing, options, evidence)
                }
                phase = Some(Http1RequestFailureStage.ResponseHead)
                let reading = Http1StageBudget(NetworkStage.ResponseHeaders, options, channel.clock, request.timeouts)
                let (head, interim) = try {
                    channel.readFinalResponseHead(request.method, reading.options, checkFailedPrefix: evidence.isSome())
                } catch (error: IOException) { throw reading.failure(error) }
                (head, interim, true)
            }
            phase = None
            checkEntry(options, channel.clock)
            makeResponse(head, interim, completeUpload && requestKeepAlive && !connectionHasClose(head.headers.entries), poolLease)
        } catch (error: Exception) {
            if (retireFailedExchange(error, options) && !channel.headFailureWithoutReplayEvidence) {
                if (let Some(record) <- evidence) {
                    record.confirmExchangeRetirement()
                    if (let Some(at) <- phase) { record.record(at, error) }
                    if (expect && channel.isContinueTransportFailure(error)) { record.recordWireFailure(error) }
                }
            }
            throw error
        } catch (error: Error) {
            abandon(options)
            throw error
        }
    }

    private func writeClientBody(source: DirectReader, framing: Http1BodyFraming, writing: Http1StageBudget,
        options: IOOptions, evidence: ?Http1AttemptEvidence): Unit {
        let adapted = writing.bodySource(source, options, channel.clock, exchangeLease)
        try { channel.writeBody(adapted, framing, writing.options) }
        catch (error: IOException) {
            let failure = writing.failure(error)
            if (let Some(record) <- evidence && channel.isBodyTransportFailure(error)) { record.recordWireFailure(failure) }
            throw failure
        }
    }

    private func makeResponse(head: Http1ResponseHead, interim: ?Array<Http1ResponseHead>, keepAlive: Bool,
        poolLease: ?Http1PoolLease): Http1Response {
        let body = Http1BodyReader(head.framing, channel.reader, prefetched: channel.takePending(), limits: limits,
            readSize: readSize, streamingResponse: true)
        body.startLease(revocation: poolLease.flatMap { lease => lease.revocationFence() })
        let response = Http1Response(head, interim, body, this, keepAlive, poolLease)
        synchronized(gate) {
            if (closed) { throw HttpAssemblyException(HttpAssemblyErrorCode.MessageFailed, "HTTP/1 connection closed before response delivery") }
            activeBody = Some(body)
        }
        response
    }

    private func retireFailedExchange(primary: Exception, options: IOOptions): Bool {
        try {
            if (!claimTerminal()) { return false }
            terminate(options, true)
            transportRetirement.isRetired()
        } catch (retirement: Exception) {
            throw Http1ExchangeRetirementFailure(primary, { => throw retirement })
        } catch (retirement: Error) {
            throw Http1ExchangeRetirementFailure(primary, { => throw retirement })
        }
    }

    /*
     * A failed exchange can never be completed, so the connection is finished.
     * The original failure is authoritative: cleanup cannot replace it, and the
     * owned duplex is terminated once here rather than again by the terminator.
     */
    func abandon(options: IOOptions): Unit {
        if (claimTerminal()) {
            try { terminate(options, true) } catch (_: Exception) {} catch (_: Error) {}
        }
    }

    /* The release point: validate the message, then keep or finish the connection. */
    func completeMessage(remainder: ByteView, reusableNow: Bool, complete: Bool, options: IOOptions,
        revocation: ?HttpConfigurationFence): Bool {
        var aborting = !complete
        try {
            synchronized(gate) {
                activeBody = None
                if (closed) { return false }
                if (let Some(fence) <- revocation && fence.revoked()) { aborting = true }
                if (reusableNow && !aborting) {
                    channel.appendPending(remainder)
                    reusable = true
                    inFlight = false
                    return true
                }
                beginTerminalLocked()
            }
        } catch (error: Exception) { abandon(options); throw error }
          catch (error: Error) { abandon(options); throw error }
        terminate(options, aborting)
        false
    }

    func checkTerminalDomain(options: IOOptions): Unit {
        checkDomain(options, channel.clock)
        if (isOwned(ownership)) { checkDomain(options, duplex.resource.clock) }
    }

    /* Do not hold the connection lock while a read returns its borrow. A
     * self-reentrant source is refused before the terminal latch is changed. */
    private func claimTerminal(): Bool {
        while (true) {
            let body = synchronized(gate) {
                if (closed) { return false }
                if (activeBody.isNone()) {
                    beginTerminalLocked()
                    return true
                }
                activeBody.getOrThrow()
            }
            body.endLease()
            synchronized(gate) {
                if (let Some(current) <- activeBody) {
                    if (refEq(current, body)) { activeBody = None }
                }
            }
        }
        throw IllegalStateException("Unreachable HTTP/1 close state")
    }

    private func beginTerminalLocked(): Unit {
        transportEnd = Http1TransportEnd.Retiring(Thread.currentThread)
        closed = true
        inFlight = false
        reusable = false
        channel.markFailed()
    }

    private func retireExchange(): Unit {
        let pending = synchronized(gate) { activeBody }
        if (let Some(body) <- pending) { body.endWithExchange(exchangeLease) } else { exchangeLease.end() }
    }

    /* Pool preflight only: no caller clocks, stops or user callbacks. */
    func checkPoolCloseReentry(): Unit {
        rejectTerminalReentry()
        exchangeLease.checkEndAllowed()
        let body = synchronized(gate) { activeBody }
        if (let Some(active) <- body) { active.checkReleaseAllowed() }
    }

    func awaitPoolTransportFate(): Http1TransportEnd {
        rejectTerminalReentry()
        synchronized(gate) {
            while (transportEnd.isRetiring()) { gate.wait() }
            transportEnd
        }
    }

    /* Stops using the duplex; an owned one is terminated exactly once. */
    public func discard(options!: IOOptions = IOOptions()): Unit {
        rejectTerminalReentry()
        retireExchange()
        if (claimTerminal()) { terminate(options, true) } else { joinTerminal(options) }
    }

    public func close(options!: IOOptions = IOOptions()): Unit {
        rejectTerminalReentry()
        checkTerminalDomain(options)
        retireExchange()
        if (claimTerminal()) { terminate(options, false) } else { joinTerminal(options) }
    }

    private func terminate(options: IOOptions, aborting: Bool): Unit {
        var fate = Http1TransportEnd.Unconfirmed(None)
        try {
            if (!isOwned(ownership)) { fate = Http1TransportEnd.BorrowReturned; return }
            /* A switched duplex belongs to its new protocol owner; HTTP must
             * not terminate it here, and no retirement is claimed. */
            if (synchronized(gate) { upgraded }) { fate = Http1TransportEnd.BorrowReturned; return }
            if (aborting) {
                let (end, diagnostic) = abortHttp1Transport(duplex.resource)
                fate = end
                if (let Some(raise) <- diagnostic) { raise() }
            } else {
                try {
                    duplex.resource.close(options: options)
                    fate = http1RetirementAfterTerminal(duplex.resource, None)
                } catch (error: Exception) {
                    fate = fateAfterCloseFailure({ => throw error })
                    throw error
                } catch (error: Error) {
                    fate = fateAfterCloseFailure({ => throw error })
                    throw error
                }
                if (let Http1TransportEnd.Unconfirmed(Some(raise)) <- fate) { raise() }
            }
        } finally {
            synchronized(gate) {
                transportEnd = fate
                signalTerminalLocked()
            }
        }
    }

    private func fateAfterCloseFailure(primary: () -> Nothing): Http1TransportEnd {
        if (let Some(stream) <- (duplex.resource as DirectStream) && stream.isClosed()) {
            // A subsequent abort on this host state is a no-op, not proof.
            return http1RetirementAfterTerminal(duplex.resource, Some(primary))
        }
        abortHttp1Transport(duplex.resource)[0]
    }

    private func signalTerminalLocked(): Unit {
        terminalEpoch++
        gate.notifyAll()
    }

    private func rejectTerminalReentry(): Unit {
        synchronized(gate) {
            if (let Http1TransportEnd.Retiring(owner) <- transportEnd && owner.id == Thread.currentThread.id) {
                throw IllegalStateException("HTTP/1 terminal callback cannot join its own transport")
            }
        }
    }

    /* Observes a concurrent terminal owner, not another provider action.
     * Late duplicate close/discard remains idempotent; the pool's physical
     * witness separately records an unconfirmed provider failure. */
    private func joinTerminal(options: IOOptions): Unit {
        if (!transportRetirement.isRetiring()) { return }
        options.withStopNotifications<Unit>(clock, { => synchronized(gate) { signalTerminalLocked() } }, { =>
            while (true) {
                let epoch = synchronized(gate) {
                    if (!transportEnd.isRetiring()) { return }
                    terminalEpoch
                }
                options.checkActive(clock)
                synchronized(gate) {
                    if (terminalEpoch == epoch) { gate.wait() }
                }
            }
        })
    }
}

/*
 * One response whose body is still streaming. Releasing is mandatory before
 * the connection can carry another message: the body reader is asked whether
 * the framing was consumed exactly, and anything less finishes the connection.
 */
public class Http1Response <: DirectReader & DirectResource {
    public let head: Http1ResponseHead
    public let body: Http1BodyReader
    private let informational: ?Array<Http1ResponseHead>

    /** Ordered informational responses preceding the final head. */
    public prop interim: Array<Http1ResponseHead> {
        get() {
            if (let Some(prior) <- informational) { prior.clone() } else { Array<Http1ResponseHead>() }
        }
    }

    private let connection: HttpClientConnection
    private let keepAlive: Bool
    private let poolLease: ?Http1PoolLease
    private var released = false

    init(head: Http1ResponseHead, interim: ?Array<Http1ResponseHead>, body: Http1BodyReader,
        connection: HttpClientConnection, keepAlive: Bool, poolLease: ?Http1PoolLease) {
        this.head = head
        informational = interim
        this.body = body
        this.connection = connection
        this.keepAlive = keepAlive
        this.poolLease = poolLease
    }

    private let gate = Monitor()
    private var releasing: ?Thread = None
    private var outcome = Http1Release.Discarded
    private var terminalFailure: ?() -> Unit = None
    private var releaseEpoch: Int64 = 0

    public prop clock: Clock { get() { body.clock } }
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        body.read(destination, options: options)
    }
    public func isClosed(): Bool { synchronized(gate) { released && releasing.isNone() } }

    /* What a release would decide right now, without consuming anything. */
    public prop isReusable: Bool {
        get() { synchronized(gate) { !released && releasing.isNone() } && keepAlive && body.isReusable &&
            !connection.isUnusable && httpStopKind(IOOptions(), connection.clock) == 0 }
    }

    /* The redirect driver alone holds this unexposed response. The failure
     * that caused abandonment is authoritative over terminal cleanup. */
    func abandonRedirect(options: IOOptions): Unit {
        try { connection.abandon(options) } catch (_: Exception) {} catch (_: Error) {}
        if (let Some(lease) <- poolLease) { lease.returnAfterFailure(options) }
    }

    public func release(options!: IOOptions = IOOptions()): Http1Release {
        finish(options, false, false)
    }

    /* Codecs can own the message as a DirectResource, never the shared client. */
    public func close(options!: IOOptions = IOOptions()): Unit { let _ = finish(options, true, false) }
    public func abort(): Unit { let _ = finish(IOOptions(), true, true) }

    private func finish(options: IOOptions, join: Bool, discard: Bool): Http1Release {
        if (let Some(lease) <- poolLease) {
            return lease.withResponseRelease({ => finishResponse(options, join, discard) })
        }
        finishResponse(options, join, discard)
    }

    private func finishResponse(options: IOOptions, join: Bool, discard: Bool): Http1Release {
        connection.checkTerminalDomain(options)
        // An active reader must not join a concurrent closer waiting for that same read.
        body.checkReleaseAllowed()
        while (true) {
            let claimed = synchronized(gate) {
                if (let Some(owner) <- releasing) {
                    if (!join || owner.id == Thread.currentThread.id) {
                        throw IllegalStateException("HTTP/1 response release already in progress")
                    }
                    false
                } else if (released) {
                    if (!join) { throw IllegalStateException("HTTP/1 response was already released") }
                    if (let Some(raise) <- terminalFailure) { raise() }
                    return outcome
                } else {
                    releasing = Some(Thread.currentThread)
                    true
                }
            }
            if (claimed) { break }
            awaitRelease(options)
        }
        var bodyRetired = false
        var returned = false
        try {
            body.endLease()
            bodyRetired = true
            synchronized(gate) { released = true }
            try {
                let reusableNow = !discard && keepAlive && body.isReusable && !connection.isUnusable &&
                    httpStopKind(options, connection.clock) == 0
                if (!reusableNow && let Some(lease) <- poolLease) { lease.markDraining() }
                let revoked = poolLease.flatMap { lease => lease.revocationFence() }
                let kept = if (let Some(fence) <- revoked) {
                    fence.withWake(options, { active => connection.completeMessage(body.messageRemainder, reusableNow,
                        !discard && body.isComplete, active, revoked) })
                } else {
                    connection.completeMessage(body.messageRemainder, reusableNow, !discard && body.isComplete, options, None)
                }
                let reissued = if (let Some(lease) <- poolLease) { lease.returnToPool(options) } else { kept }
                returned = true
                synchronized(gate) {
                    outcome = if (kept && reissued) { Http1Release.Reusable } else { Http1Release.Discarded }
                    outcome
                }
            } catch (error: Exception) {
                synchronized(gate) { terminalFailure = Some({ => throw error }) }
                connection.abandon(options); throw error
            } catch (error: Error) {
                synchronized(gate) { terminalFailure = Some({ => throw error }) }
                connection.abandon(options); throw error
            }
        } finally {
            try {
                if (!returned && bodyRetired && let Some(lease) <- poolLease) { lease.returnAfterFailure(options) }
            } finally { synchronized(gate) { releasing = None; signalReleaseLocked() } }
        }
    }

    private func awaitRelease(options: IOOptions): Unit {
        options.withStopNotifications(clock, { => synchronized(gate) { signalReleaseLocked() } }, { =>
            while (true) {
                let version = synchronized(gate) {
                    if (releasing.isNone()) { return }
                    releaseEpoch
                }
                options.checkActive(clock)
                synchronized(gate) { if (version == releaseEpoch) { gate.wait() } }
            }
        })
    }

    private func signalReleaseLocked(): Unit {
        releaseEpoch++
        gate.notifyAll()
    }
}

/* One route, with a bounded ledger of owned HTTP/1.1 connections. */
public class HttpClient <: ClockedIO {
    private let clientClock: Clock
    public let limits: HttpLimits
    public prop clock: Clock { get() { clientClock } }
    private let pool: Http1ClientPool

    public init(route: HttpRoute, limits!: HttpLimits = HttpLimits(), readSize!: Int64 = 8192,
        poolPolicy!: ?Http1PoolPolicy = None) {
        if (readSize <= 0) { throw IllegalArgumentException("HTTP/1 message read size must be positive") }
        clientClock = route.clock
        this.limits = limits
        pool = Http1ClientPool(route, limits, readSize, poolPolicy)
    }

    /** Uses an offline prepared HTTP/1.1 TLS binding in this same pool.
     * The route supplies managed TCP (direct or through CONNECT), not TLS. */
    public init(route: HttpRoute, security: HttpClientSecurityBinding, limits!: HttpLimits = HttpLimits(),
        readSize!: Int64 = 8192, poolPolicy!: ?Http1PoolPolicy = None) {
        if (readSize <= 0) { throw IllegalArgumentException("HTTP/1 message read size must be positive") }
        route.checkPreparedTlsTransport()
        clientClock = route.clock
        this.limits = limits
        pool = Http1ClientPool(route, limits, readSize, poolPolicy, security: Some(security))
    }

    @When[test]
    func testPoolBoundary(action: (String) -> Unit): Unit { pool.boundary = action }

    public func request(url: String, request: Http1ClientRequest,
        options!: IOOptions = IOOptions(), retry!: ?HttpRetryPolicy = None): Http1Response {
        requestWithPolicy(HttpOrigin.parse(url), request, options, retry)
    }

    /**
     * Attempts one generic HTTP/1.1 protocol switch through this client's
     * ordinary connection ledger.
     *
     * Only the structural preflight — method, headers, offered protocols and a
     * declared-empty body — runs before a connection is acquired, so a bad
     * pairing never dials or disturbs a healthy pooled transport. The body's
     * actual EOF is proved after checkout but before the switch head is
     * written, under the caller's own options; a declared-empty source that
     * yields a byte retires the checked-out transport instead of being sent.
     *
     * On a switch the admitted connection is transferred: it stays charged and
     * draining, is never reused, retired or awaited by this client, and its
     * single charge returns only through the new owner's confirmed terminal,
     * reached via `HttpUpgradedDuplex.close`/`abort` or its restricted
     * `duplex.resource`. A non-101 answer is the existing readable response
     * with the connection's ordinary release decision, so it is not reused.
     */
    public func upgrade(url: String, request: Http1ClientRequest,
        options!: IOOptions = IOOptions()): Http1UpgradeResult {
        let target = HttpOrigin.parse(url)
        checkEntry(options, clock)
        let plan = planHttp1Upgrade(request)
        pool.withResolverEpoch(target, { epoch => upgradeOnRoute(target, request, plan, epoch, options) })
    }

    private func upgradeOnRoute(target: HttpOrigin, request: Http1ClientRequest, plan: Http1UpgradePlan,
        epoch: HttpRequestEpoch, options: IOOptions): Http1UpgradeResult {
        let route = epoch.openingRoute
        if (epoch.tls.isNone() && route.selection(target) == HttpRouteSelection.Refused) { route.refuse(target) }
        let forwarding = route.planProxy(target)
        if (forwarding.isSome()) { checkEntry(options, route.clock) }
        let lease = pool.acquire(target, epoch, options, None, forwarding)
        try {
            let transfer = lease.transferUpgraded()
            if (transfer.isNone()) {
                throw HttpAssemblyException(HttpAssemblyErrorCode.UnsupportedUpgrade,
                    "This connection cannot be transferred to another protocol")
            }
            /* The selected proxy plan must reach the serializer, exactly as an
             * ordinary request's does, or the proxy would see origin-form. */
            let result = lease.connection.upgradeExchange(target, request, options, Some(plan), transfer,
                Some(lease), forwarding)
            /* Only a confirmed switch leaves the ledger; a refusal is a normal
             * response whose release returns or retires the transport. */
            match (result) {
                case Http1UpgradeResult.Upgraded(_, _, _, _) => ()
                case Http1UpgradeResult.Refused(_) => lease.leaveCheckout()
            }
            result
        } catch (failure: Exception) {
            lease.returnAfterFailure(options)
            throw failure
        } catch (failure: Error) {
            lease.returnAfterFailure(options)
            throw failure
        } finally { lease.leaveCheckout() }
    }

    /** Opens a fresh HTTP/1.1 CONNECT exchange to the selected origin or
     * configured forward proxy. A success transfers the charged transport;
     * neither client close nor generation retirement owns it after handoff.
     * A refusal retains a readable response on the same non-reusable lease. */
    public func connect(url: String, headers!: HttpHeaders = HttpHeaders(),
        options!: IOOptions = IOOptions()): Http1ConnectResult {
        let target = HttpOrigin.parse(url)
        checkEntry(options, clock)
        let entries = headers.entries
        validateReservedHeaders(entries, true)
        pool.withResolverEpoch(target, { epoch => connectOnRoute(target, entries, epoch, options) }, rawProxy: true)
    }

    private func connectOnRoute(target: HttpOrigin, entries: Array<HttpHeader>, epoch: HttpRequestEpoch,
        options: IOOptions): Http1ConnectResult {
        let route = epoch.openingRoute
        let proxy = route.selectProxy(target)
        if (proxy.isNone() && epoch.tls.isNone() && route.selection(target) == HttpRouteSelection.Refused) {
            route.refuse(target)
        }
        let forwarding: ?Http1ProxyRequest = proxy.map { config => Http1ProxyRequest(true, config.authorization(target)) }
        let proxyAuthorization = if (let Some(plan) <- forwarding) { plan.authorization } else { None<String> }
        let requestHead = buildConnectHead(target, entries, proxyAuthorization)
        if (forwarding.isSome()) { checkEntry(options, route.clock) }
        let lease = pool.acquire(target, epoch, options, None, forwarding, fresh: true)
        try {
            let transfer = lease.transferUpgraded()
            let exchange = if (let Some(config) <- proxy) {
                NetworkBudget(clock, options: options, policy: config.timeouts).forStage(NetworkStage.ProxyConnect).options
            } else { options }
            return lease.connection.connectExchange(requestHead, exchange, transfer, Some(lease))
        } catch (failure: Exception) { lease.returnAfterFailure(options); throw failure }
          catch (failure: Error) { lease.returnAfterFailure(options); throw failure }
        finally { lease.leaveCheckout() }
    }

    /** Makes exactly one request; failures are returned as values, except that
     * Error propagates. A reported stage certifies original checkout
     * retirement. A missing stage grants no such evidence. */
    public func requestAttempt(origin: HttpOrigin, request: Http1ClientRequest,
        options!: IOOptions = IOOptions()): Http1RequestAttempt {
        let evidence = Http1AttemptEvidence()
        try { Http1RequestAttempt.Response(requestTo(origin, request, options, evidence: Some(evidence))) }
        catch (error: Exception) { Http1RequestAttempt.Failed(error, evidence.stageFor(error)) }
    }

    /* Explicit opt-in; request() itself still returns readable redirects. */
    public func requestFollowingRedirects(url: String, request: Http1ClientRequest,
        policy!: HttpRedirectPolicy = HttpRedirectPolicy(), options!: IOOptions = IOOptions(),
        retry!: ?HttpRetryPolicy = None): Http1Response {
        var target = HttpOrigin.parse(url)
        var current = request
        for (followed in 0..=policy.maximumRedirects) {
            let response = requestWithPolicy(target, current, options, retry)
            try {
                match (policy.nextRequest(target, current, response.head, redirectsFollowed: followed, limits: limits)) {
                    case None => return response
                    case Some((nextTarget, nextRequest)) =>
                        drainHttp1Body(response.body, policy.maximumDrainBytes, options)
                        let _ = response.release(options: options)
                        target = nextTarget
                        current = nextRequest
                }
            } catch (error: Exception) { response.abandonRedirect(options); throw error }
              catch (error: Error) { response.abandonRedirect(options); throw error }
        }
        throw IllegalStateException("Redirect limit did not stop iteration")
    }

    private func requestWithPolicy(target: HttpOrigin, request: Http1ClientRequest, options: IOOptions,
        retry: ?HttpRetryPolicy): Http1Response {
        if (let Some(policy) <- retry && policy.maximumAttempts > 1 && policy.permits(request)) {
            checkEntry(options, clock)
            return pool.withResolverEpoch(target,
                { epoch => requestWithRetries(target, request, options, epoch, policy.maximumAttempts) })
        }
        requestTo(target, request, options)
    }

    private func requestWithRetries(target: HttpOrigin, request: Http1ClientRequest, options: IOOptions,
        epoch: HttpRequestEpoch, maximumAttempts: Int64): Http1Response {
        var original: ?Exception = None
        for (_ in 1..maximumAttempts) {
            let evidence = Http1AttemptEvidence()
            try { return requestOnRoute(target, request, options, Some(evidence), epoch) }
            catch (sealed: HttpResolverLegSealed) { throw original.getOrDefault({ => sealed }) }
            catch (error: Exception) {
                if (!retryableHttp1Failure(error, evidence) || !retryBudgetActive(options, clock) || !pool.canRetry(epoch)) {
                    throw error
                }
                original = Some(error)
            }
        }
        try { requestOnRoute(target, request, options, None, epoch) }
        catch (sealed: HttpResolverLegSealed) { throw original.getOrDefault({ => sealed }) }
    }

    private func requestTo(target: HttpOrigin, request: Http1ClientRequest, options: IOOptions,
        evidence!: ?Http1AttemptEvidence = None): Http1Response {
        /*
         * The caller's own budget is checked before the pool or a dial is
         * touched, so a pre-cancelled, elapsed or foreign-domain request leaves
         * a healthy pooled connection exactly as it was.
         */
        checkEntry(options, clock)
        pool.withResolverEpoch(target, { epoch => requestOnRoute(target, request, options, evidence, epoch) })
    }

    private func requestOnRoute(target: HttpOrigin, request: Http1ClientRequest, options: IOOptions,
        evidence: ?Http1AttemptEvidence, epoch: HttpRequestEpoch): Http1Response {
        let route = epoch.openingRoute
        /* The scheme decision is pure: a refused origin cannot evict the pool. */
        if (epoch.tls.isNone() && route.selection(target) == HttpRouteSelection.Refused) { route.refuse(target) }
        /*
         * A request that is invalid on its own terms is refused before the pool
         * is consulted, so a failed dial can never stand in for the real
         * diagnostic and a healthy pooled connection is never disturbed by a
         * request that could not have been sent anyway.
         */
        let _ = preflightClientRequest(request)
        let forwarding = route.planProxy(target)
        if (forwarding.isSome()) { checkEntry(options, route.clock) }
        let lease = pool.acquire(target, epoch, options, evidence, forwarding)
        try { lease.connection.exchange(target, request, options, evidence: evidence, poolLease: Some(lease),
            forwarding: forwarding) }
        catch (failure: Exception) { lease.returnAfterFailure(options); throw failure }
        catch (failure: Error) { lease.returnAfterFailure(options); throw failure }
        finally { lease.leaveCheckout() }
    }

    /** Snapshots this client's actual ledger, without exposing connections,
     * credentials, or peer addresses. HTTP/1 reports no multiplexed streams. */
    public func observationSnapshot(): NetworkConnectionPoolSnapshot { pool.observationSnapshot() }

    /** Gracefully replaces one DNS leg; started requests keep their original
     * DNS and transport, but cannot return that connection to the idle pool. */
    public func rotateResolver(resolver: Resolver, side!: HttpDnsRoute,
        options!: IOOptions = IOOptions()): HttpResolverPublication {
        rotateResolver(resolver, side: side, mode: HttpPoolRetirementMode.Graceful, options: options)
    }

    /** Security replacement stops earlier pool-owned work on this DNS leg.
     * The receipt includes older still-retained epochs and transferred
     * connections; only the transferred caller can retire its own duplex.
     * For an opaque assembly, the pool can deny late delivery but cannot
     * intercept its private dial or TLS factory. */
    public func rotateResolver(resolver: Resolver, side!: HttpDnsRoute, mode!: HttpPoolRetirementMode,
        options!: IOOptions = IOOptions()): HttpResolverPublication {
        pool.rotateResolver(resolver, side, mode, options)
    }

    /** Publishes a newly prepared TLS context in this HTTP/1.1 pool. Cleartext
     * traffic and both resolver configurations keep their existing owners. */
    public func rotateTls(binding: HttpClientSecurityBinding, mode!: HttpPoolRetirementMode = HttpPoolRetirementMode.Graceful,
        options!: IOOptions = IOOptions()): HttpTlsPublication {
        pool.rotateTls(binding, mode, options)
    }

    /** Stop new requests, discard idle connections and let authorized
     * requests finish. Only close joins other owners' terminal work. */
    public func retire(options!: IOOptions = IOOptions()): Unit { pool.retire(options) }

    /** Seal this generation; repeated calls return the same physical receipt.
     * Security replacement never takes back a completed 101 handoff. */
    public func retireGeneration(mode: HttpPoolRetirementMode, options!: IOOptions = IOOptions()): HttpPoolRetirement {
        pool.retireGeneration(mode, options)
    }

    public func close(options!: IOOptions = IOOptions()): Unit {
        pool.close(options)
    }
}

private func buildConnectHead(origin: HttpOrigin, entries: Array<HttpHeader>, authorization: ?String): String {
    if (let Some(value) <- authorization) { requireHttp1ProxyAuthorization(value) }
    let authority = "${origin.host}:${origin.port}"
    let builder = StringBuilder()
    builder.append("CONNECT ${authority} HTTP/1.1\r\nHost: ${authority}\r\n")
    for (entry in entries) {
        if (!http1ProxyOwnedHeader(entry.name)) { builder.append("${entry.name}: ${entry.value}\r\n") }
    }
    if (let Some(value) <- authorization) { builder.append("Proxy-Authorization: ${value}\r\n") }
    builder.append("\r\n")
    builder.toString()
}

