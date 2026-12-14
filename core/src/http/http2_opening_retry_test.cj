package oros.http

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.io.{DirectReader, DirectResource, DirectWriter, IOErrorKind, IOOptions}
@When[test]
import oros.net.{NetworkErrorCode, NetworkIOException, NetworkPhase}
@When[test]
import oros.testing.ManualClock
@When[test]
import oros.time.Clock
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private class H2OpeningFault <: HttpConnectionAssembly & HttpTunnelSecuringAssembly & HttpProxyAuthorizationProvider {
    let time = ManualClock()
    let failure = NetworkIOException(NetworkPhase.TcpConnect, NetworkErrorCode.ConnectRefused, IOErrorKind.Other, 0)
    let target: String
    let wire: H2OpeningWire
    var opens = 0
    var authentications = 0
    var credentials = 0

    init(target: String) { this.target = target; wire = H2OpeningWire(time, failure) }
    public prop clock: Clock { get() { time } }
    public prop negotiatedProtocol: String { get() { "h2" } }
    public func assemble(_: HttpOrigin, options!: IOOptions): HttpDuplex {
        options.checkActive(clock)
        opens++
        if (target == "root") { time.advance(Duration.second); throw failure }
        HttpDuplex(wire, wire, wire)
    }
    public func authenticateTunnel(_: HttpOrigin, _: HttpDuplex, _: (() -> Unit) -> Unit,
        _: IOOptions): HttpDuplex {
        authentications++
        throw failure
    }
    public func authorization(_: HttpProxyEndpoint, _: HttpOrigin): ?String {
        credentials++
        throw failure
    }
}

@When[test]
private class H2OpeningWire <: DirectReader & DirectWriter & DirectResource {
    private let source: Clock
    private let failure: NetworkIOException
    private var ended = false
    init(clock: Clock, failure: NetworkIOException) { source = clock; this.failure = failure }
    public prop clock: Clock { get() { source } }
    public func isClosed(): Bool { ended }
    public func abort(): Unit { ended = true }
    public func close(options!: IOOptions): Unit { abort() }
    public func read(_: Array<Byte>, options!: IOOptions): Int64 { throw failure }
    public func write(_: ByteView, options!: IOOptions): Int64 { throw failure }
}

@When[test]
@Test
func apparentDialFailuresCannotReplayAfterScopeStopOrOutsideRawAcquisition(): Unit {
    for (stage in ["root", "proxy-authorization", "authenticate", "h2-startup"]) {
        let endpoint = H2OpeningFault(stage)
        let proxy = if (stage == "proxy-authorization") {
            Some(HttpProxyConfig(HttpProxyEndpoint.hostname("proxy.example.test", 8080u16),
                authorizationProvider: Some(endpoint)))
        } else { None<HttpProxyConfig> }
        let route = HttpRoute(endpoint, proxy: proxy, secureHttp2: Some(endpoint))
        let client = Http2Client(route, policy: Http2PoolPolicy(maximumConnections: 2, maximumConnectionsPerOrigin: 2))
        let scheme = if (stage == "authenticate") { "https" } else { "http" }
        let options = IOOptions(deadline: Some(endpoint.time.now() + Duration.second))
        try {
            let error = @AssertThrows[NetworkIOException](client.request("${scheme}://example.test/retry",
                Http1ClientRequest(HttpMethod("GET")), options: options, retry: Some(HttpRetryPolicy())))
            @Expect(refEq(error, endpoint.failure))
            @Expect(endpoint.credentials, if (stage == "proxy-authorization") { 1 } else { 0 })
            @Expect(endpoint.opens, if (stage == "proxy-authorization") { 0 } else { 1 })
            @Expect(endpoint.authentications, if (stage == "authenticate") { 1 } else { 0 })
            @Expect(endpoint.wire.isClosed(), stage == "authenticate" || stage == "h2-startup")
        } finally { client.close() }
    }
}

@When[test]
@Test
func strictHttpsProxyRequiresItsSecurityAdapterBeforeAuthorization(): Unit {
    let endpoint = H2OpeningFault("proxy-authorization")
    let proxy = HttpProxyConfig(HttpProxyEndpoint.hostname("proxy.example.test", 8080u16),
        authorizationProvider: Some(endpoint))
    let client = Http2Client(HttpRoute(endpoint, proxy: Some(proxy)))
    try {
        let refusal = @AssertThrows[HttpAssemblyException](client.openRequest("https://example.test/", "GET"))
        @Expect(refusal.code == HttpAssemblyErrorCode.SecureRouteUnavailable)
        @Expect(endpoint.credentials == 0 && endpoint.opens == 0 && endpoint.authentications == 0)
    } finally { client.close() }
}
