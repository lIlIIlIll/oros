package oros.http

@When[test]
import oros.concurrent.CancellationSource
@When[test]
import oros.io.{IOErrorKind, IOException, IOOptions}
@When[test]
import oros.net.{NetworkTimeoutPolicy, Resolver, TcpConnection, TcpDialer}
@When[test]
import oros.testing.ManualClock
@When[test]
import oros.time.{Clock, MonotonicInstant}
@When[test]
import std.net.{IPAddress, IPSocketAddress}
@When[test]
import std.unittest.testmacro.*

@When[test]
private class BudgetEndpoints <: Resolver & TcpDialer {
    let time = ManualClock()
    var dnsDue: ?MonotonicInstant = None
    var tcpDue: ?MonotonicInstant = None
    var dials: Int64 = 0

    let refusal = IOException(IOErrorKind.Other, 0)
    public prop clock: Clock { get() { time } }

    public func resolve(host: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        dnsDue = options.deadline
        time.advance(Duration.second)
        [IPSocketAddress("192.0.2.1", port), IPSocketAddress("192.0.2.2", port)]
    }

    public func connect(peer: IPSocketAddress, options!: IOOptions): TcpConnection {
        dials++
        tcpDue = options.deadline
        time.advance(2 * Duration.second)
        throw refusal
    }
}

@When[test]
@Test
func failedDialCannotRestartTcpStageBudget(): Unit {
    let endpoints = BudgetEndpoints()
    let start = endpoints.time.now()
    let assembly = HttpCleartextAssembly(endpoints,
        NetworkTimeoutPolicy(dns: Some(4 * Duration.second), tcpConnect: Some(2 * Duration.second)),
        resolver: Some<Resolver>(endpoints))
    let error = @AssertThrows[IOException](assembly.assemble(HttpOrigin.parse("http://budget.example.test/"),
        options: IOOptions(deadline: Some(start + 10 * Duration.second))))
    @Expect(error.kind == IOErrorKind.TimedOut)
    @Expect(error.transferred, 0)
    let causes = error.causes
    @Assert(causes.size, 2)
    @Expect(refEq(causes[1], endpoints.refusal))
    @Expect(endpoints.dnsDue == Some(start + 4 * Duration.second))
    @Expect(endpoints.tcpDue == Some(start + 3 * Duration.second))
    @Expect(endpoints.dials, 1)
}

@When[test]
private class ProxyBudgetEndpoints <: Resolver & TcpDialer {
    let time = ManualClock()
    var resolveCalls: Int64 = 0
    var dials: Int64 = 0
    var tcpDue: ?MonotonicInstant = None
    var lastPeer: ?IPSocketAddress = None
    public prop clock: Clock { get() { time } }

    public func resolve(host: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        resolveCalls++
        throw IllegalStateException("literal proxy or origin unexpectedly reached the resolver")
    }

    public func connect(peer: IPSocketAddress, options!: IOOptions): TcpConnection {
        dials++
        tcpDue = options.deadline
        lastPeer = Some(peer)
        time.advance(2 * Duration.second)
        options.checkActive(time)
        throw IllegalStateException("late proxy dial was not stopped")
    }
}

// Wirestack error_test.cj and client_pipeline_test.cj (d496a242, Apache-2.0).
@When[test]
@Test
func invalidOriginAndUnavailableSecureRouteNeverReachDnsOrThePool(): Unit {
    let endpoints = ProxyBudgetEndpoints()
    let client = HttpClient(HttpRoute(HttpCleartextAssembly(endpoints, resolver: Some<Resolver>(endpoints))))
    try {
        for ((url, code) in [("https://user@example.test/", HttpAssemblyErrorCode.InvalidOrigin),
            ("https://example.test/", HttpAssemblyErrorCode.SecureRouteUnavailable)]) {
            let failure = @AssertThrows[HttpAssemblyException](client.request(url, Http1ClientRequest(HttpMethod("GET"))))
            @Expect(failure.code == code)
            @Expect(endpoints.resolveCalls == 0 && endpoints.dials == 0)
            let pool = client.observationSnapshot()
            @Expect(pool.idleConnections + pool.connectingConnections + pool.leasedConnections, 0)
            @Expect(pool.queuedRequests + pool.drainingConnections, 0)
        }
    } finally { client.close() }
}

@When[test]
@Test
func literalForwardProxyUsesTcpStageCapWithoutCallerDeadlineOrOriginDns(): Unit {
    for (bounded in [false, true]) {
        let endpoints = ProxyBudgetEndpoints()
        let start = endpoints.time.now()
        let endpoint = HttpProxyEndpoint.address(IPAddress.parse("192.0.2.1"), 8080)
        let assembly = HttpCleartextAssembly(endpoints, NetworkTimeoutPolicy(tcpConnect: Some(2 * Duration.second)),
            resolver: Some<Resolver>(endpoints))
        let client = HttpClient(HttpRoute(assembly, proxy: Some(HttpProxyConfig(endpoint))))
        let opts = if (bounded) { IOOptions(deadline: Some(start + 9 * Duration.second)) } else { IOOptions() }
        try {
            let exhausted = @AssertThrows[IOException](client.request("http://unresolvable.example.test/test",
                Http1ClientRequest(HttpMethod("GET")), options: opts))
            @Expect(exhausted.kind == IOErrorKind.TimedOut && exhausted.transferred == 0)
            @Expect(endpoints.dials, 1)
            @Expect(endpoints.resolveCalls, 0)
            @Expect(endpoints.lastPeer.getOrThrow().toString(), IPSocketAddress("192.0.2.1", 8080).toString())
            @Expect(endpoints.tcpDue == Some(start + 2 * Duration.second))
            let pool = client.observationSnapshot()
            @Expect(pool.connectingConnections + pool.leasedConnections + pool.drainingConnections, 0)
        } finally { client.close() }
    }
}

@When[test]
private class StopInProxyAuthorization <: HttpProxyAuthorizationProvider {
    let stop = CancellationSource()
    public func authorization(proxy: HttpProxyEndpoint, target: HttpOrigin): ?String {
        stop.cancel()
        Some("Basic test-only")
    }
}

@When[test]
@Test
func proxyAuthorizationCancellationPreventsAnyDialOrAssemblyReservation(): Unit {
    let endpoints = ProxyBudgetEndpoints()
    let auth = StopInProxyAuthorization()
    let route = HttpRoute(HttpCleartextAssembly(endpoints), proxy: Some(HttpProxyConfig(
        HttpProxyEndpoint.address(IPAddress.parse("192.0.2.1"), 8080), authorizationProvider: Some(auth))))
    let client = HttpClient(route)
    try {
        let before = @AssertThrows[IOException](client.request("http://proxy-target.example.test/path",
            Http1ClientRequest(HttpMethod("GET")), options: IOOptions(token: auth.stop.token)))
        @Expect(before.kind == IOErrorKind.Cancelled && before.transferred == 0)
        let sample = client.observationSnapshot()
        @Expect(sample.connectingConnections + sample.leasedConnections + sample.drainingConnections, 0)
        @Expect(endpoints.resolveCalls, 0)
        @Expect(endpoints.dials, 0)
    } finally { client.close() }
}
