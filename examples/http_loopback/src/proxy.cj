package oros_http_loopback_example

import oros.http.{Http1ClientRequest, Http1PoolPolicy, HttpAssemblyErrorCode, HttpAssemblyException,
    HttpCleartextAssembly, HttpClient, HttpHeaders, HttpMethod, HttpOrigin, HttpProxyAuthorizationProvider,
    HttpDnsRoute, HttpProxyConfig, HttpProxyEndpoint, HttpRedirectPolicy, HttpRoute, NoProxyPolicy}
import oros.io.IOOptions
import oros.net.{Resolver, TcpConnector}
import oros.time.Clock
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.net.IPSocketAddress

private class ForwardPeerResolver <: Resolver {
    private let expectedHost: String
    private let expectedPort: UInt16
    var calls: Int64 = 0
    private let time: Clock

    init(host: String, port: UInt16, time: Clock) {
        expectedHost = host
        expectedPort = port
        this.time = time
    }
    public prop clock: Clock { get() { time } }
    public func resolve(host: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        options.checkActive(time)
        calls++
        requireFixture("the wrong HTTP leg reached the resolver", host == expectedHost && port == expectedPort)
        [IPSocketAddress("127.0.0.1", expectedPort)]
    }
}

private class ForwardPeerAuth <: HttpProxyAuthorizationProvider {
    let failure = IllegalStateException("proxy credential test fault")
    var calls: Int64 = 0
    public func authorization(proxy: HttpProxyEndpoint, target: HttpOrigin): ?String {
        calls++
        requireFixture("credential callback got the wrong authority", proxy.hostName == Some("proxy.example.test"))
        match (target.requestTarget) {
            case "/first?q=%2F" => Some("Basic test-only")
            case "/callback-fault" => throw failure
            case "/bad-field" => Some("Basic wrong\r\nX-Injected: wrong")
            case "/no-credential" => None<String>
            case "/opaque" => Some("Negotiate fixture-only")
            case "/ipv6" => Some("Bearer field-only")
            case "/redirect" => Some("Digest fixture")
            case "/from-bypass" => Some("Basic fresh-hop")
            case _ => throw IllegalStateException("unexpected credential request")
        }
    }
}

func qualifyHttpProxy(proxyPort: String, bypass: String): Int64 {
    let authority = HttpOrigin.parse("http://proxy.example.test:" + proxyPort + "/")
    let port = UInt16(authority.port)
    let auth = ForwardPeerAuth()
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        let proxyResolver = ForwardPeerResolver("proxy.example.test", port, net.clock)
        let target = HttpOrigin.parse(bypass)
        let directResolver = ForwardPeerResolver(target.host, UInt16(target.port), net.clock)
        try {
            let connector = TcpConnector(net)
            let cleartext = HttpCleartextAssembly(connector.withResolver(directResolver))
            let config = HttpProxyConfig(HttpProxyEndpoint.hostname("proxy.example.test", port),
                noProxy: NoProxyPolicy([target.host]), authorizationProvider: Some(auth))
            // Supplying even a secure adapter must not make a matching HTTPS proxy rule bypass the proxy.
            let route = HttpRoute(cleartext, secure: Some(cleartext), proxy: Some(config))
                .withResolver(proxyResolver, side: HttpDnsRoute.Proxy)
            let client = HttpClient(route, poolPolicy: Some(Http1PoolPolicy()))
            let options = boundedOptions(net.clock, budget: 10 * Duration.second)
            let headers = HttpHeaders.builder()
            headers.add("pRoXy-AuThOrIzAtIoN", "Basic must-not-reach-any-peer")
            headers.add("Proxy-Connection", "keep-alive")
            headers.add("Proxy-Authentication-Info", "must-not-reach-any-peer")
            headers.add("X-Application", "visible")
            let request = Http1ClientRequest(HttpMethod("GET"), headers: headers.build())
            let viaProxy = "http://unresolvable.example.test:80"
            try {
                let withheld = try { route.assemble(HttpOrigin.parse(viaProxy), options: options); false }
                    catch (failure: HttpAssemblyException) { failure.code == HttpAssemblyErrorCode.MessageFailed }
                let nominatedHeaders = HttpHeaders.builder()
                nominatedHeaders.add("Connection", "close, PrOxY-AuThOrIzAtIoN")
                let nominated = try {
                    client.request(viaProxy + "/no-credential",
                        Http1ClientRequest(HttpMethod("GET"), headers: nominatedHeaders.build()), options: options)
                    false
                } catch (failure: HttpAssemblyException) { failure.code == HttpAssemblyErrorCode.ReservedHeader }
                requireFixture("proxy-control preflight reached a dial or callback",
                    withheld && nominated && proxyResolver.calls == 0 && directResolver.calls == 0 && auth.calls == 0)
                let first = client.request(viaProxy + "/first?q=%2F", request, options: options)
                requireFixture("proxy request did not succeed", first.head.status == 200)
                requireFixture("proxy response did not retain framing", String.fromUtf8(readAll(first.body, options)) == "first")
                requireFixture("stateless auth made a healthy connection unavailable", isReusableRelease(first.release(options: options)))
                let originalFault = try { client.request(viaProxy + "/callback-fault", request, options: options); false }
                    catch (failure: IllegalStateException) { refEq(failure, auth.failure) }
                let invalidRejected = try { client.request(viaProxy + "/bad-field", request, options: options); false }
                    catch (_: IllegalArgumentException) { true }
                requireFixture("credential error was not fail-closed",
                    originalFault && invalidRejected && proxyResolver.calls == 1 && directResolver.calls == 0)
                let rejected = client.request(viaProxy + "/no-credential", request, options: options)
                requireFixture("407 was not delivered with the original body", rejected.head.status == 407 &&
                    String.fromUtf8(readAll(rejected.body, options)) == "denied")
                requireFixture("407 was replayed or poisoned the connection", isReusableRelease(rejected.release(options: options)))
                let opaque = client.request(viaProxy + "/opaque", request, options: options)
                requireFixture("proxy auth with opaque connection state was cached", opaque.head.status == 204 &&
                    !isReusableRelease(opaque.release(options: options)))
                let ipv6 = client.request("http://[2001:db8::7]:8081/ipv6", request, options: options)
                requireFixture("IPv6 origin failed to route via proxy", ipv6.head.status == 204)
                ipv6.release(options: options)
                let redirected = client.requestFollowingRedirects(viaProxy + "/redirect", request,
                    policy: HttpRedirectPolicy(), options: options)
                requireFixture("redirect did not reach its NO_PROXY target", redirected.head.status == 204)
                redirected.release(options: options)
                let direct = client.request(bypass + "/direct", request, options: options)
                requireFixture("NO_PROXY did not reach its direct target", direct.head.status == 204)
                direct.release(options: options)
                let bounced = client.requestFollowingRedirects(bypass + "/to-proxy", request, options: options)
                requireFixture("direct-to-proxy redirect did not reselect its route and credential", bounced.head.status == 204)
                bounced.release(options: options)
                let secureHopRequired = try {
                    client.requestFollowingRedirects(bypass + "/secure-hop", request, options: options)
                    false
                } catch (failure: HttpAssemblyException) { failure.code == HttpAssemblyErrorCode.TunnelNotSupported }
                requireFixture("redirect bypassed the proxy for HTTPS", secureHopRequired)
                let tunnelRequired = try { client.request("https://unresolvable.example.test/denied", request, options: options); false }
                    catch (failure: HttpAssemblyException) { failure.code == HttpAssemblyErrorCode.TunnelNotSupported }
                requireFixture("HTTPS silently bypassed its selected proxy", tunnelRequired)
                requireFixture("unwanted resolution or authorization callback",
                    proxyResolver.calls == 3 && directResolver.calls == 1 && auth.calls == 8)
            } finally { client.close(options: options) }
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
    println("PASS http1-forward-proxy")
    0
}
