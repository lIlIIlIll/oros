package oros.http

@When[test]
import oros.concurrent.CancellationSource
@When[test]
import oros.io.{IOErrorKind, IOException, IOOptions}
@When[test]
import oros.net.{Resolver, TcpConnection, TcpDialer}
@When[test]
import oros.testing.ManualClock
@When[test]
import oros.time.Clock
@When[test]
import std.net.IPSocketAddress
@When[test]
import std.unittest.testmacro.*

@When[test]
private class UndialedRoute <: Resolver & TcpDialer {
    private let time = ManualClock()
    public prop clock: Clock { get() { time } }

    public func resolve(_: String, _: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        throw IllegalStateException("cancelled proxy route started DNS")
    }

    public func connect(_: IPSocketAddress, options!: IOOptions): TcpConnection {
        throw IllegalStateException("cancelled proxy route started dialing")
    }
}

@When[test]
@Test
func resolverReplacementRejectsForeignClockWithoutResolvingOrDialing(): Unit {
    let original = UndialedRoute()
    let otherDomain = UndialedRoute()
    let config = HttpProxyConfig(HttpProxyEndpoint.hostname("proxy.example.test", 8080))
    let route = HttpRoute(HttpCleartextAssembly(original, resolver: Some<Resolver>(original)), proxy: Some(config))
    for (side in [HttpDnsRoute.Origin, HttpDnsRoute.Proxy]) {
        let _ = @AssertThrows[IllegalArgumentException](route.withResolver(otherDomain, side: side))
    }
}

@When[test]
private class RotatingProxyAuthorization <: HttpProxyAuthorizationProvider {
    let stop = CancellationSource()
    var publish: () -> Unit = { => () }
    var cancelFirst = true

    public func authorization(_: HttpProxyEndpoint, _: HttpOrigin): ?String {
        if (cancelFirst) { stop.cancel() }
        publish()
        Some("Basic test-only")
    }
}

@When[test]
@Test
func proxyCredentialStopBeatsItsOwnResolverRotationForEveryHttp1Entry(): Unit {
    for (configured in [false, true]) {
        for (operation in ["request", "upgrade", "connect"]) { checkProxyCredentialStop(configured, operation) }
    }
}

@When[test]
private func checkProxyCredentialStop(configured: Bool, operation: String): Unit {
    let dialer = UndialedRoute()
    let auth = RotatingProxyAuthorization()
    let route = HttpRoute(HttpCleartextAssembly(dialer), proxy: Some(HttpProxyConfig(
        HttpProxyEndpoint.hostname("proxy.example.test", 8080), authorizationProvider: Some(auth))))
    let pool = if (configured) { Some(Http1PoolPolicy()) } else { None<Http1PoolPolicy> }
    let client = HttpClient(route, poolPolicy: pool)
    auth.publish = { => client.rotateResolver(dialer, side: HttpDnsRoute.Proxy).checkCleanup() }
    try {
        let stopped = @AssertThrows[IOException](invokeProxied(client, operation, IOOptions(token: auth.stop.token)))
        @Expect(stopped.kind == IOErrorKind.Cancelled && stopped.transferred == 0)
        let snapshot = client.observationSnapshot()
        @Expect(snapshot.connectingConnections + snapshot.leasedConnections + snapshot.drainingConnections, 0)
    } finally { client.close() }
}

@When[test]
private func invokeProxied(client: HttpClient, operation: String, options: IOOptions): Unit {
    let url = "http://proxy-target.example.test/path"
    match (operation) {
        case "connect" => let _ = client.connect(url, options: options)
        case "upgrade" =>
            let headers = HttpHeaders.builder().add("Connection", "upgrade").add("Upgrade", "test-wire").build()
            let _ = client.upgrade(url, Http1ClientRequest(HttpMethod("GET"), headers: headers), options: options)
        case _ => let _ = client.request(url, Http1ClientRequest(HttpMethod("GET")), options: options)
    }
}

@When[test]
@Test
func h2ProxyPlanningPinsTheOldLegBeforeCallingAuthorization(): Unit {
    let resolver = UndialedRoute()
    let auth = RotatingProxyAuthorization()
    auth.cancelFirst = false
    let route = HttpRoute(HttpCleartextAssembly(resolver), proxy: Some(HttpProxyConfig(
        HttpProxyEndpoint.hostname("proxy.example.test", 8080), authorizationProvider: Some(auth))))
    let client = Http2Client(route)
    let replacing = [None<HttpResolverPublication>]
    auth.publish = { =>
        let update = client.rotateResolver(resolver, side: HttpDnsRoute.Proxy)
        replacing[0] = Some(update)
        update.checkCleanup()
        @Expect(!update.previous.isRetired)
        let _ = @AssertThrows[IllegalStateException](update.previous.awaitRetired())
    }
    try {
        let failure = @AssertThrows[IOException](client.openRequest("http://target.example.test/path", "GET"))
        @Expect(failure.kind == IOErrorKind.Closed && failure.transferred == 0)
        let update = replacing[0].getOrThrow()
        @Expect(update.generation == 2u64 && update.previous.isRetired)
        @Expect(client.observationSnapshot().connecting, 0)
    } finally { client.close() }
}

@When[test]
@Test
func h2DnsSealThatWinsAfterGrantRetainsReceiptUntilOriginalClaimReturns(): Unit {
    let resolver = UndialedRoute()
    let route = HttpRoute(HttpCleartextAssembly(resolver))
    let client = Http2Client(route)
    let replacement = [None<HttpResolverPublication>]
    client.beforeGrantedStartForTest = Some({ =>
        let update = client.rotateResolver(resolver, side: HttpDnsRoute.Origin)
        replacement[0] = Some(update)
        update.checkCleanup()
        @Expect(!update.previous.isRetired)
        @Expect(client.observationSnapshot().connecting, 1)
    })
    try {
        let failure = @AssertThrows[IOException](client.openRequest("http://target.example.test/path", "GET"))
        @Expect(failure.kind == IOErrorKind.Closed && failure.transferred == 0)
        @Expect(replacement[0].getOrThrow().previous.isRetired)
        @Expect(client.observationSnapshot().connecting, 0)
    } finally { client.close() }
}
