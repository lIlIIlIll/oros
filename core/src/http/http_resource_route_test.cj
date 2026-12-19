package oros.http

@When[test]
import oros.io.{IOErrorKind, IOException, IOOptions}
@When[test]
import oros.net.{TcpConnection, TcpDialer, TcpDialRetirement}
@When[test]
import oros.testing.ManualClock
@When[test]
import oros.time.Clock
@When[test]
import std.net.IPSocketAddress
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private class ResourceRouteDialer <: TcpDialer {
    private let time = ManualClock()
    public prop clock: Clock { get() { time } }

    public func connect(_: IPSocketAddress, options!: IOOptions): TcpConnection {
        throw IllegalStateException("route-construction test unexpectedly dialed TCP")
    }
}

@When[test]
private class OpaqueResourceRouteAssembly <: HttpConnectionAssembly {
    private let time: Clock
    init(time: Clock) { this.time = time }
    public prop clock: Clock { get() { time } }
    public func assemble(_: HttpOrigin, options!: IOOptions = IOOptions()): HttpDuplex {
        throw IllegalStateException("route-construction test unexpectedly assembled a wire")
    }
}

@When[test]
private class ResourceRouteTlsAssembly <: HttpTcpRetirementGuardedDirectSecuringAssembly {
    private let time: Clock
    var tcpRetirement: ?TcpDialRetirement = None

    init(time: Clock) { this.time = time }
    public prop clock: Clock { get() { time } }
    public func assemble(_: HttpOrigin, options!: IOOptions = IOOptions()): HttpDuplex {
        throw IllegalStateException("test TLS assembly must receive a guarded opening")
    }
    public func assembleGuarded(_: HttpOrigin, _: (HttpDuplex) -> HttpDuplex,
        _: (() -> Unit) -> Unit, _: IOOptions): HttpDuplex {
        throw IllegalStateException("test TLS assembly requires the TCP retirement witness")
    }
    protected func assembleGuardedWithTcpRetirement(_: HttpOrigin, tcpRetirement: TcpDialRetirement,
        _: (HttpDuplex) -> HttpDuplex, registerRetirementCheck: (() -> Unit) -> Unit,
        _: IOOptions): HttpDuplex {
        this.tcpRetirement = Some(tcpRetirement)
        registerRetirementCheck({ => () })
        throw IOException(IOErrorKind.Other, 0)
    }
}

@When[test]
private class ResourceRouteH2TlsAssembly <: HttpTunnelSecuringAssembly {
    private let time: Clock
    init(time: Clock) { this.time = time }
    public prop clock: Clock { get() { time } }
    public prop negotiatedProtocol: String { get() { "h2" } }
    public func assemble(_: HttpOrigin, options!: IOOptions = IOOptions()): HttpDuplex {
        throw IllegalStateException("strict H2 route must authenticate the supplied TCP wire")
    }
    public func authenticateTunnel(_: HttpOrigin, wire: HttpDuplex,
        registerRetirementCheck: (() -> Unit) -> Unit, _: IOOptions): HttpDuplex {
        registerRetirementCheck({ => () })
        wire
    }
}

@When[test]
private class ResourceRouteAdaptiveAssembly <: HttpAdaptiveSecuringAssembly {
    public func authenticateAdaptive(_: HttpOrigin, wire: HttpDuplex,
        registerRetirementCheck: (() -> Unit) -> Unit, _: IOOptions): HttpAuthenticatedSelection {
        registerRetirementCheck({ => () })
        HttpAuthenticatedSelection.Http1(wire)
    }
}

@When[test]
private func resourceRouteGroup(): HttpAdmissionGroup {
    let caps = HttpResourceCaps(4, 2, 1)
    HttpAdmissionGroup(HttpResourcePolicy(caps, caps, caps, 4), 0)
}

@When[test]
private func resourceRouteHttp1Policy(group: HttpAdmissionGroup): Http1PoolPolicy {
    Http1PoolPolicy(group, base: Http1PoolPolicy(HttpRequestPolicy(maximumRequests: 4,
        maximumRequestsPerOrigin: 4, maximumOwners: 4)))
}

@When[test]
private func resourceRouteHttp2Policy(group: HttpAdmissionGroup): Http2PoolPolicy {
    Http2PoolPolicy(group, base: Http2PoolPolicy(HttpRequestPolicy(maximumRequests: 4,
        maximumRequestsPerOrigin: 4, maximumOwners: 4)))
}

@When[test]
private func resourceRouteTlsBinding(pins: HttpClientSecurityPins): HttpClientSecurityBinding {
    let pin = pins.reserve()
    HttpClientSecurityBinding(HttpClientSecurityRole.Http1, 1u64, pin, pin.release,
        { _, wire, _, _, _ => HttpAuthenticatedSelection.Http1(wire) })
}

@When[test]
@Test
func meteredRouteValidationRejectsMissingLogicalAdmissionAndOpaqueDialers(): Unit {
    let dialer = ResourceRouteDialer()
    let raw = HttpCleartextAssembly(dialer)
    let pins = HttpClientSecurityPins()
    let binding = resourceRouteTlsBinding(pins)
    let _ = @AssertThrows[IllegalArgumentException](HttpClient(HttpRoute(raw), binding,
        poolPolicy: Some(Http1PoolPolicy(resourceRouteGroup()))))
    pins.seal()
    @Expect(!pins.retirementReady())
    binding.discard()
    @Expect(pins.retirementReady())

    let opaque = OpaqueResourceRouteAssembly(raw.clock)
    @AssertThrows[IllegalArgumentException](HttpClient(HttpRoute(opaque),
        poolPolicy: Some(resourceRouteHttp1Policy(resourceRouteGroup()))))
    let opaqueTls = OpaqueResourceRouteAssembly(raw.clock)
    @AssertThrows[IllegalArgumentException](HttpClient(
        HttpRoute(raw, secure: Some<HttpConnectionAssembly>(opaqueTls)),
        poolPolicy: Some(resourceRouteHttp1Policy(resourceRouteGroup()))))
    /* The same opaque assembly remains legal on the unchanged, unmetered path. */
    HttpClient(HttpRoute(opaque)).close()

    @AssertThrows[IllegalArgumentException](Http2Client(HttpRoute(raw),
        policy: Http2PoolPolicy(resourceRouteGroup())))
    @AssertThrows[IllegalArgumentException](HttpAdaptiveClient(
        HttpRoute(raw, adaptive: Some(ResourceRouteAdaptiveAssembly())),
        policy: Http2PoolPolicy(resourceRouteGroup())))
}

@When[test]
@Test
func cleartextProxyStrictH2AdaptiveAndTlsRoutesHaveRetirementEvidence(): Unit {
    let raw = HttpCleartextAssembly(ResourceRouteDialer())
    let route = HttpRoute(raw)
    let pins = HttpClientSecurityPins()
    let prepared = HttpClient(route, resourceRouteTlsBinding(pins),
        poolPolicy: Some(resourceRouteHttp1Policy(resourceRouteGroup())))
    prepared.close()
    pins.seal()
    @Expect(pins.retirementReady())

    let proxy = HttpProxyConfig(HttpProxyEndpoint.hostname("proxy.example.test", 8080))
    let proxyRoute = HttpRoute(raw, proxy: Some(proxy), proxyTransport: Some(raw))
    HttpClient(proxyRoute, poolPolicy: Some(resourceRouteHttp1Policy(resourceRouteGroup()))).close()

    let strictH2Route = HttpRoute(raw, secureHttp2: Some(ResourceRouteH2TlsAssembly(raw.clock)))
    Http2Client(strictH2Route, policy: resourceRouteHttp2Policy(resourceRouteGroup())).close()

    let adaptiveRoute = HttpRoute(raw, adaptive: Some(ResourceRouteAdaptiveAssembly()))
    HttpAdaptiveClient(adaptiveRoute, policy: resourceRouteHttp2Policy(resourceRouteGroup())).close()

    let secure = ResourceRouteTlsAssembly(raw.clock)
    let tlsRoute = HttpRoute(raw, secure: Some<HttpConnectionAssembly>(secure))
    let group = resourceRouteGroup()
    let client = HttpClient(tlsRoute, poolPolicy: Some(resourceRouteHttp1Policy(group)))
    try {
        let failure = @AssertThrows[IOException](client.request("https://origin.example.test/",
            Http1ClientRequest(HttpMethod("GET"))))
        @Expect(failure.kind == IOErrorKind.Other && secure.tcpRetirement.isSome())
        @Expect(group.resourceSnapshot().getOrThrow().routes.isEmpty())
    } finally { client.close() }
}
