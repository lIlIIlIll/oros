package oros_https_loopback_example

import oros.http.{Http1ClientRequest, Http1PoolPolicy, Http1Release,
    HttpCleartextAssembly, HttpClient, HttpHeaders, HttpMethod, HttpOrigin, HttpProxyAuthorizationProvider,
    HttpProxyConfig, HttpProxyConnectException, HttpProxyEndpoint, HttpRoute, WebSocketUrl}
import oros.http.{Http2Client, Http2ManagedDataLimits, Http2OutboundLimits, Http2PoolPolicy, Http2Stream,
    Http2StreamEnding, Http2WriteQueueFullException, NoProxyPolicy}
import oros.bytes.ByteView
import oros.http.secure.Http2TlsConnector
import oros.http.secure.HttpsAssembly
import oros.io.{IOException, IOOptions, readExactDirect}
import oros.net.Resolver
import oros.time.Clock
import oros.tls.{TlsClientContext, TlsErrorCode, TlsException, TlsProvider}
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.net.IPSocketAddress

private class HttpsProxyResolver <: Resolver {
    private let time: Clock
    private let port: UInt16
    private let expectedHost: String
    var resolutions: Int64 = 0
    init(time: Clock, port: UInt16, expectedHost!: String = "proxy.example.test") {
        this.time = time
        this.port = port
        this.expectedHost = expectedHost
    }
    public prop clock: Clock { get() { time } }
    public func resolve(host: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        options.checkActive(time)
        requireProxyFixture(host == expectedHost && port == this.port, "the client resolved a different endpoint")
        resolutions++
        [IPSocketAddress("127.0.0.1", port)]
    }
}

private class HttpsProxyAuth <: HttpProxyAuthorizationProvider {
    public func authorization(proxy: HttpProxyEndpoint, origin: HttpOrigin): ?String {
        requireProxyFixture(proxy.hostName == Some("proxy.example.test"), "wrong proxy used for credentials")
        match (origin.requestTarget) {
            case "/auth-one" => Some("Basic tunnel-one")
            case "/auth-two" => Some("Basic tunnel-two")
            case "/refused" => Some("Basic refused-fixture")
            case "/chat?secure=1" => Some("Basic wss-fixture")
            case _ => None<String>
        }
    }
}

private func requireProxyFixture(condition: Bool, diagnostic: String): Unit {
    if (!condition) { throw IllegalStateException(diagnostic) }
}

func runWssProxy(provider: TlsProvider, context: TlsClientContext, base: String, proxyPort: UInt16): Unit {
    withProxyRoute(provider, context, proxyPort, { route, resolver, options =>
        try { fetchWebSocket(route, WebSocketUrl.parse(base), options, "wss") }
        catch (error: HttpProxyConnectException) {
            error.checkCleanup()
            requireProxyFixture(error.status == 407, "unexpected WSS proxy refusal status")
            println("PASS wss-proxy refused before TLS")
        } catch (error: TlsException) {
            requireProxyFixture(error.tlsCode == TlsErrorCode.IdentityMismatch, "unexpected WSS TLS rejection")
            println("PASS wss-proxy wrong SAN")
        }
        requireProxyFixture(resolver.resolutions == 1, "WSS proxy attempt did not own exactly one DNS resolution")
    })
}

private func withProxyRoute(provider: TlsProvider, context: TlsClientContext, proxyPort: UInt16,
    run: (HttpRoute, HttpsProxyResolver, IOOptions) -> Unit): Unit {
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            let resolver = HttpsProxyResolver(net.clock, proxyPort)
            let secure = HttpsAssembly(provider, context, net, resolver: Some(resolver))
            let proxy = HttpProxyConfig(HttpProxyEndpoint.hostname("proxy.example.test", proxyPort),
                authorizationProvider: Some(HttpsProxyAuth()), connectTimeout: Some(4 * Duration.second))
            let route = HttpRoute(HttpCleartextAssembly(net, resolver: Some(resolver)), secure: Some(secure), proxy: Some(proxy))
            run(route, resolver, IOOptions().withTimeout(12 * Duration.second, net.clock))
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
}

func runTlsProxy(provider: TlsProvider, context: TlsClientContext, base: String, proxyPort: UInt16): Unit {
    let origin = HttpOrigin.parse(base)
    withProxyRoute(provider, context, proxyPort, { route, resolver, options =>
        let client = HttpClient(route, poolPolicy: Some(Http1PoolPolicy()))
        let fields = HttpHeaders.builder()
        fields.add("Proxy-Authorization", "Basic must-not-leak")
        fields.add("Authorization", "Bearer origin-fixture")
        let request = Http1ClientRequest(HttpMethod("GET"), headers: fields.build())
        try {
            for (suffix in ["/unauthenticated-a", "/unauthenticated-b", "/auth-one", "/auth-two"]) {
                let response = client.request(base + suffix, request, options: options)
                let body = Array<Byte>(4, repeat: 0u8)
                var text = ""
                while (true) {
                    let n = response.read(body, options: options)
                    if (n == 0) { break }
                    text += String.fromUtf8(body[..n])
                }
                requireProxyFixture(response.head.status == 200 && text == "peer", "wrong origin response")
                let kept = response.release(options: options) == Http1Release.Reusable
                requireProxyFixture(kept == suffix.startsWith("/unauthenticated"), "authenticated tunnel entered reusable pool")
            }
            let refused = try { client.request(base + "/refused", request, options: options); false }
                catch (error: HttpProxyConnectException) {
                    error.checkCleanup()
                    error.status == 407 && error.reason == "Proxy Authentication Required"
                }
            requireProxyFixture(refused, "proxy rejection became an origin response")
            let invalid = try {
                client.request("https://wrong.example.test:${origin.port}/never", request, options: options)
                false
            } catch (error: TlsException) { error.tlsCode == TlsErrorCode.IdentityMismatch }
            requireProxyFixture(invalid, "a mismatched origin certificate was accepted")
            let counts = client.observationSnapshot()
            requireProxyFixture(resolver.resolutions == 5 && counts.idleConnections == 1 &&
                counts.drainingConnections + counts.leasedConnections + counts.connectingConnections == 0,
                "unexpected CONNECT dials or stranded assembly charges")
        } finally { client.close(options: options) }
    })
    println("PASS https-proxy AWS-LC")
}

func runH2TlsPool(provider: TlsProvider, context: TlsClientContext, base: String, proxyPort: ?UInt16): Unit {
    let origin = HttpOrigin.parse(base)
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            let resolver = if (let Some(port) <- proxyPort) { HttpsProxyResolver(net.clock, port) }
                else { HttpsProxyResolver(net.clock, UInt16(origin.port), expectedHost: origin.endpointHost) }
            let secure = Http2TlsConnector(provider, context, net, resolver: Some(resolver))
            let proxy = if (let Some(port) <- proxyPort) {
                Some(HttpProxyConfig(HttpProxyEndpoint.hostname("proxy.example.test", port),
                    authorizationProvider: Some(HttpsProxyAuth()), connectTimeout: Some(4 * Duration.second)))
            } else { None<HttpProxyConfig> }
            let route = HttpRoute(HttpCleartextAssembly(net, resolver: Some(resolver)), proxy: proxy, secureHttp2: Some(secure))
            let client = Http2Client(route, policy: Http2PoolPolicy(maximumConnections: 2, maximumConnectionsPerOrigin: 2))
            let options = IOOptions().withTimeout(12 * Duration.second, net.clock)
            let fields = [("proxy-authorization", "Basic must-not-leak"), ("authorization", "Bearer origin-h2")]
            try {
                let one = client.openRequest(base + "/h2-one", "GET", regular: fields, endStreamOnHeaders: true, options: options)
                let two = client.openRequest(base + "/h2-two", "GET", regular: fields, endStreamOnHeaders: true, options: options)
                requireProxyFixture(one.id.value == 1u32 && two.id.value == 3u32, "anonymous H2 did not share a TLS connection")
                requireH2Reply(one, b'1', options)
                requireH2Reply(two, b'2', options)
                if (proxyPort.isSome()) {
                    for ((path, content) in [("/auth-one", b'A'), ("/auth-two", b'B')]) {
                        let isolated = client.openRequest(base + path, "GET", regular: fields, endStreamOnHeaders: true, options: options)
                        requireProxyFixture(isolated.id.value == 1u32, "authenticated H2 tunnel was reused")
                        requireH2Reply(isolated, content, options)
                    }
                    let denied = try { client.openRequest(base + "/refused", "GET", options: options); false }
                        catch (error: HttpProxyConnectException) { error.checkCleanup(); error.status == 407 }
                    requireProxyFixture(denied, "rejected H2 CONNECT started TLS")
                }
                let original = client.openRequest(base + "/h2-last", "GET", endStreamOnHeaders: true, options: options)
                requireProxyFixture(original.id.value == 5u32, "authenticated tunnel displaced the healthy anonymous connection")
                requireH2Reply(original, b'3', options)
                requireProxyFixture(resolver.resolutions == (if (proxyPort.isSome()) { 4 } else { 1 }), "wrong TLS pool dial count")
                requireProxyFixture(client.observationSnapshot().reusable == 1, "stranded secure pool charge")
                client.retire(options: options)
            } finally { client.close(options: options) }
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
    println("PASS h2 TLS pool AWS-LC")
}

// Both origins select the same listener, one directly by IP and one through CONNECT.
func runRouteBudget(provider: TlsProvider, context: TlsClientContext, first: String, second: String,
    proxyAddress: String): Unit {
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            let endpoint = HttpOrigin.parse(proxyAddress)
            let proxy = HttpProxyConfig(HttpProxyEndpoint.address(IPSocketAddress(endpoint.endpointHost,
                UInt16(endpoint.port)).address, UInt16(endpoint.port)), noProxy: NoProxyPolicy([endpoint.endpointHost]))
            let route = HttpRoute(HttpCleartextAssembly(net), proxy: Some(proxy),
                secureHttp2: Some(Http2TlsConnector(provider, context, net)))
            let caps = Http2ManagedDataLimits(receiveBytes: 7u64, bytesPerRoute: 14u64, bytesPerOrigin: 20u64)
            let policy = Http2PoolPolicy(maximumConnections: 2, maximumConnectionsPerOrigin: 1,
                outboundLimits: Http2OutboundLimits(managedData: Some(caps)))
            let pool = Http2Client(route, policy: policy)
            let options = IOOptions().withTimeout(12 * Duration.second, net.clock)
            try {
                contendOnRoutes(pool, first, second, options)
                requireProxyFixture(pool.observationSnapshot().streamLeases == 0, "leaked route lease")
                pool.retire(options: options)
            } finally { pool.close(options: options) }
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
    println("PASS h2 route budget")
}

private func contendOnRoutes(pool: Http2Client, first: String, second: String, options: IOOptions): Unit {
    let held = pool.openRequest(first + "/held", "GET", endStreamOnHeaders: true, options: options)
    try {
        let prefix = [0u8]
        requireProxyFixture(held.awaitResponse(options: options).status == 200 &&
            held.reader().read(prefix, options: options) == 1 && prefix[0] == b'a' &&
            held.isPeerEnded && held.bufferedBytes == 2, "missing retained padded frame")
        let stalled = pool.openRequest(first + "/resume", "PUT", options: options)
        try {
            // All five receive bytes remain charged. Even a one-byte DATA needs ten bytes.
            try {
                let _ = stalled.output().write(ByteView("x"), options: options)
                throw IllegalStateException("outbound DATA overran the route")
            } catch (_: Http2WriteQueueFullException) { () }
            let other = pool.openRequest(second + "/denied", "PUT", options: options)
            try { verifyRouteRefusal(other, options) } finally { other.close(options: options) }
            let tail = [0u8, 0u8]
            readExactDirect(held.reader(), tail, options: options)
            requireProxyFixture(tail == [b'b', b'c'] && held.reader().read(prefix, options: options) == 0,
                "retained prefix changed")
            writeRouteByte(stalled, options)
            requireH2Reply(stalled, b'r', options)
        } finally { stalled.close(options: options) }
    } finally { held.close(options: options) }
    let recovered = pool.openRequest(second + "/recovered", "GET", endStreamOnHeaders: true, options: options)
    requireH2Reply(recovered, b'z', options)
}

private func writeRouteByte(stream: Http2Stream, options: IOOptions): Unit {
    requireProxyFixture(stream.output().write(ByteView("y"), options: options) == 1, "lost upload")
    stream.endLocalStream(options: options)
}

private func verifyRouteRefusal(stream: Http2Stream, options: IOOptions): Unit {
    writeRouteByte(stream, options)
    requireProxyFixture(stream.awaitResponse(options: options).status == 200, "expected a response head")
    try {
        let _ = stream.reader().read([0u8], options: options)
        throw IllegalStateException("second route bypassed the shared receive cap")
    } catch (failure: IOException) {
        requireProxyFixture(failure.transferred == 0 && stream.bufferedBytes == 0, "delivered refused DATA")
        if (let Some(Http2StreamEnding.Reset(_)) <- stream.endpoint) { return }
        throw failure
    }
}

private func requireH2Reply(stream: Http2Stream, expected: Byte, options: IOOptions): Unit {
    try {
        let body = Array<Byte>(1, repeat: 0u8)
        let reader = stream.reader()
        requireProxyFixture(stream.awaitResponse(options: options).status == 200 &&
            reader.read(body, options: options) == 1 && body[0] == expected &&
            reader.read(body, options: options) == 0, "wrong authenticated HTTP/2 response")
    } finally { stream.close(options: options) }
}
