/*
 * Live Linux TCP + AWS-LC W4 regressions (part 1):
 * - explicit hosts resolver vs explicit LinuxSystemResolver (no implicit default);
 * - end-to-end relative redirect following & HTTP forward-proxy absolute-form + hook auth;
 * - HTTPS CONNECT proxy separating proxy/origin DNS + ALPN/route/TLS-epoch reuse partitioning;
 * - CookieJar + Respond500 + throwing client/server NetworkObserver + unavailable H2 push;
 * - HttpServer constructor/TLS validation, bounded 80-epoch TLS rotation, connectionLimit=1
 *   accept backpressure, and server.close() fence aborting stalled TLS & cleartext peers.
 *
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0):
 * src/http/{client_extensions,facade,server_rotation}_test.cj,
 * src/internal/connector/route_test.cj, and src/internal/http1/{pool_key,server}_test.cj.
 */
package oros_https_loopback_example

import oros.bytes.ByteView
import oros.concurrent.{ScopeTask, spawnScoped}
import oros.http.{CookieJar, Http1ClientRequest, Http1MessageBody, Http1PoolPolicy, Http1Release,
    Http1ServerRequest, Http1ServerResponse, Http2Client, Http2Connection, HttpAdaptiveClient,
    HttpAdaptiveResponse, HttpAssemblyException, HttpCleartextAssembly, HttpClient, HttpDnsRoute,
    HttpDuplex, HttpHeaders, HttpMethod, HttpOrigin, HttpProxyAuthorizationProvider,
    HttpProxyConfig, HttpProxyEndpoint, HttpRedirectPolicy, HttpRequestPolicy, HttpRoute, pushHttp2}
import oros.http.secure.{Http1HandlerFailure, Http2ServerExchange, HttpServer, HttpServerHandlers,
    HttpTlsRouteProfile}
import oros.io.{DirectReader, DirectStream, IOErrorKind, IOException, IOOptions, writeAllDirect}
import oros.net.{DnsHostsFile, HostsFileResolver, NetworkEvent, NetworkEventSink, NetworkObserver,
    Resolver, TcpListener}
import oros.testing.MemoryDuplex
import oros.time.Clock
import oros.tls.{TlsCertificate, TlsCertificateChain, TlsLocalIdentity, TlsPrivateKey, TlsProvider,
    TlsServerContext, TlsTrustPolicy}
import oros.tls as tls
import oros_awslc.openAwsLcProvider
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import oros_linux.net.resolver.LinuxSystemResolver
import std.env.getVariable
import std.fs.File
import std.net.IPSocketAddress
import std.sync.{AtomicInt64, Monitor}
import std.time.MonoTime
import std.unittest.*
import std.unittest.testmacro.*

class W4Signal {
    private let gate = Monitor()
    private var flag = false

    func signal(): Unit { synchronized(gate) { flag = true; gate.notifyAll() } }

    func wait(timeout!: Duration = 5 * Duration.second): Bool {
        let deadline = MonoTime.now() + timeout
        synchronized(gate) {
            while (!flag) {
                let rem = deadline - MonoTime.now()
                if (rem <= Duration.Zero) { break }
                gate.wait(timeout: rem)
            }
            flag
        }
    }
}

struct W4TlsFixture {
    let provider: TlsProvider
    let srvTls: TlsServerContext
    let cert: String
    let hostsPath: String

    init(provider: TlsProvider, srvTls: TlsServerContext, cert: String, hostsPath: String) {
        this.provider = provider
        this.srvTls = srvTls
        this.cert = cert
        this.hostsPath = hostsPath
    }
}

private class ThrowingLiveSink <: NetworkEventSink {
    let emitted = AtomicInt64(0)
    public func emit(_: NetworkEvent): Unit {
        emitted.fetchAdd(1)
        throw IllegalStateException("observer exception must not disturb HTTP exchange")
    }
}

private class CountingProxyAuth <: HttpProxyAuthorizationProvider {
    let calls = AtomicInt64(0)
    public func authorization(_: HttpProxyEndpoint, _: HttpOrigin): ?String {
        calls.fetchAdd(1)
        Some("Basic cHJveHk6cGFzcw==")
    }
}

private class RejectingOriginResolver <: Resolver {
    let calls = AtomicInt64(0)
    private let clockVal: Clock
    init(clock: Clock) { clockVal = clock }
    public prop clock: Clock { get() { clockVal } }
    public func resolve(host: String, _: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        options.checkActive(clockVal)
        calls.fetchAdd(1)
        throw IllegalStateException("Origin DNS must not run locally: ${host}")
    }
}

private class CountingLoopbackResolver <: Resolver {
    let calls = AtomicInt64(0)
    private let clockVal: Clock
    private let expected: String
    init(clock: Clock, expected: String) { clockVal = clock; this.expected = expected }
    public prop clock: Clock { get() { clockVal } }
    public func resolve(host: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        options.checkActive(clockVal)
        calls.fetchAdd(1)
        if (host != expected) { throw IllegalStateException("Unexpected host ${host}") }
        [IPSocketAddress("127.0.0.1", port)]
    }
}

func w4MaterialDir(): String {
    getVariable("OROS_TLS_TEST_MATERIAL") ?? throw IllegalStateException("Missing OROS_TLS_TEST_MATERIAL")
}

func w4Trust(certPath: String): TlsTrustPolicy {
    TlsTrustPolicy.customRoots(TlsCertificateChain([TlsCertificate(materialBytes(certPath))]))
}

func w4ServerTls(provider: TlsProvider, certPath: String, keyPath: String,
    alpn!: Array<String> = ["h2", "http/1.1"]): TlsServerContext {
    let raw = materialBytes(keyPath)
    let key = try { TlsPrivateKey.pkcs8(raw) } finally { for (i in 0..raw.size) { raw[i] = 0 } }
    try {
        let chain = TlsCertificateChain([TlsCertificate(materialBytes(certPath))])
        TlsServerContext.builder(provider.capabilities())
            .identity(TlsLocalIdentity(chain, key))
            .alpn(alpn)
            .clientAuthentication(tls.ClientAuthentication.None)
            .build()
    } finally { key.close() }
}

func withW4Network(timeoutSeconds!: Int64 = 10, body!: (LinuxNetworkEngine, IOOptions) -> Unit): Unit {
    spawnScoped {
        let streams = LinuxStreamEngine()
        try {
            let net = LinuxNetworkEngine(streams: streams)
            try {
                body(net, IOOptions().withTimeout(timeoutSeconds * Duration.second, net.clock))
            } finally { net.shutdown() }
        } finally { streams.shutdown() }
    }.await()
}

func withW4TlsFixture(timeoutSeconds!: Int64 = 10,
    body!: (W4TlsFixture, LinuxNetworkEngine, IOOptions) -> Unit): Unit {
    let dir = w4MaterialDir()
    let cert = dir + "/leaf.der"
    let hostsPath = dir + "/w4-hosts-tls"
    File.writeTo(hostsPath, "127.0.0.1 example.com\n".toArray())
    let provider = openAwsLcProvider()
    let srvTls = w4ServerTls(provider, cert, dir + "/leaf.pk8")
    try {
        withW4Network(timeoutSeconds: timeoutSeconds, body: { net, options =>
            body(W4TlsFixture(provider, srvTls, cert, hostsPath), net, options)
        })
    } finally { srvTls.identity.privateKey.close(); provider.close() }
}

func stopW4Server(server: HttpServer, serving: ScopeTask<Unit>): Unit {
    try { server.close() } finally {
        try { serving.await() }
        catch (failure: IOException) { if (failure.kind != IOErrorKind.Closed) { throw failure } }
    }
}

func readAllAscii(reader: DirectReader, options: IOOptions): String {
    let acc = StringBuilder()
    let buf = Array<Byte>(256, repeat: 0)
    while (true) {
        let n = reader.read(buf, options: options)
        if (n == 0) { break }
        acc.append(String.fromUtf8(buf[0..n]))
    }
    acc.toString()
}

private func emptyH2Handler(_: Http2ServerExchange, _: IOOptions): Unit {}

private func handleResolverRedirectAndProxy(req: Http1ServerRequest, calls: AtomicInt64,
    proxyValid: AtomicInt64): Http1ServerResponse {
    calls.fetchAdd(1)
    if (req.head.target == "/ready") {
        return Http1ServerResponse(200, reason: "OK", body: Some(Http1MessageBody.bytes(ByteView.empty)))
    }
    if (req.head.target == "/start") {
        let hdr = HttpHeaders.builder().add("Location", "/final").build()
        return Http1ServerResponse(302, reason: "Found", headers: hdr,
            body: Some(Http1MessageBody.bytes(ByteView.empty)))
    }
    if (req.head.target == "http://origin.test:8081/path?q=1" &&
        req.head.headers.getFirst("host") == Some("origin.test:8081") &&
        req.head.headers.getFirst("proxy-authorization") == Some("Basic cHJveHk6cGFzcw==")) {
        proxyValid.fetchAdd(1)
    }
    Http1ServerResponse(200, reason: "OK", body: Some(Http1MessageBody.bytes(ByteView("ok"))))
}

private func verifyHostsAndRedirectClients(net: LinuxNetworkEngine, hostsPath: String,
    port: UInt16, options: IOOptions): Unit {
    let noDns = HttpClient(HttpRoute(HttpCleartextAssembly(net)))
    try {
        let _ = @AssertThrows[IllegalStateException](noDns.request("http://localhost:${port}/ready",
            Http1ClientRequest(HttpMethod("GET")), options: options))
        let _ = @AssertThrows[HttpAssemblyException](noDns.request("https://localhost:${port}/ready",
            Http1ClientRequest(HttpMethod("GET")), options: options))
    } finally { noDns.close(options: options) }
    let hosts = HostsFileResolver(DnsHostsFile.load(path: hostsPath), clock: net.clock)
    let hostsClient = HttpClient(HttpRoute(HttpCleartextAssembly(net, resolver: Some(hosts))))
    try {
        let r1 = hostsClient.request("http://loopback.test:${port}/ready",
            Http1ClientRequest(HttpMethod("GET")), options: options)
        @Expect(r1.head.status == 200u16 && r1.head.headers.getFirst("content-length") == Some("0"))
        @Expect(r1.read([0u8], options: options) == 0 && r1.release(options: options) == Http1Release.Reusable)
        let redir = hostsClient.requestFollowingRedirects("http://redirect.test:${port}/start",
            Http1ClientRequest(HttpMethod("GET")), policy: HttpRedirectPolicy(), options: options)
        @Expect(redir.head.status == 200u16 && readAllAscii(redir, options) == "ok")
        redir.close(options: options)
    } finally { hostsClient.close(options: options) }
}

private func verifySystemResolverAndForwardProxy(net: LinuxNetworkEngine, port: UInt16,
    proxyValid: AtomicInt64, options: IOOptions): Unit {
    let sysResolver = LinuxSystemResolver(requestCapacity: 4, workerCount: 1)
    let sysClient = HttpClient(HttpRoute(HttpCleartextAssembly(net, resolver: Some(sysResolver))))
    try {
        let resp = sysClient.request("http://localhost:${port}/ready", Http1ClientRequest(HttpMethod("GET")), options: options)
        @Expect(resp.head.status == 200u16 && resp.read([0u8], options: options) == 0)
        resp.close(options: options)
    } finally { sysClient.close(options: options); sysResolver.shutdown() }
    let proxyDns = CountingLoopbackResolver(net.clock, "proxy.test")
    let originDns = RejectingOriginResolver(net.clock)
    let auth = CountingProxyAuth()
    let proxyCfg = HttpProxyConfig(HttpProxyEndpoint.hostname("proxy.test", port), authorizationProvider: Some(auth))
    let proxyRoute = HttpRoute(HttpCleartextAssembly(net, resolver: Some(originDns)),
        proxy: Some(proxyCfg)).withResolver(proxyDns, side: HttpDnsRoute.Proxy)
    let proxyClient = HttpClient(proxyRoute)
    try {
        let pr = proxyClient.request("http://origin.test:8081/path?q=1",
            Http1ClientRequest(HttpMethod("GET")), options: options)
        @Expect(pr.head.status == 200u16 && proxyValid.load() == 1 && proxyDns.calls.load() == 1)
        @Expect(originDns.calls.load() == 0 && auth.calls.load() == 1)
        pr.close(options: options)
    } finally { proxyClient.close(options: options) }
}

@Test
func explicitHostsAndSystemResolversConnectAndFollowRedirectAndForwardProxy(): Unit {
    let dir = w4MaterialDir()
    let hostsPath = dir + "/w4-hosts"
    File.writeTo(hostsPath, "127.0.0.1 loopback.test\n127.0.0.1 redirect.test\n".toArray())
    withW4Network(body: { net, options =>
        let calls = AtomicInt64(0)
        let proxyValid = AtomicInt64(0)
        let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
        let port = listener.localAddress.port
        let handlers = HttpServerHandlers({ req, _ => handleResolverRedirectAndProxy(req, calls, proxyValid) }, emptyH2Handler)
        let server = HttpServer(listener, handlers, maximumConnections: 8)
        let serving = spawnScoped { server.serve(options: options) }
        try {
            verifyHostsAndRedirectClients(net, hostsPath, port, options)
            @Expect(calls.load() >= 3)
            verifySystemResolverAndForwardProxy(net, port, proxyValid, options)
        } finally { stopW4Server(server, serving) }
    })
}

private func pumpDirectHalf(from: DirectStream, to: DirectStream, options: IOOptions): Unit {
    let buf = Array<Byte>(2048, repeat: 0)
    try {
        while (true) {
            let n = from.reader.getOrThrow().read(buf, options: options)
            if (n == 0) { break }
            writeAllDirect(to.writer.getOrThrow(), ByteView(buf).slice(0, n), options: options)
        }
    } catch (_: Exception) { () }
    try { to.writer.getOrThrow().shutdownWrite(options: options) } catch (_: Exception) { () }
}

private func serveOneConnectTunnel(net: LinuxNetworkEngine, proxyListener: TcpListener,
    originPort: UInt16, options: IOOptions): Int64 {
    let accepted = proxyListener.accept(options: options)
    let clientStream = accepted.views.direct
    let reqBuf = Array<Byte>(512, repeat: 0)
    var n = 0
    while (n < reqBuf.size) {
        let got = clientStream.reader.getOrThrow().read(reqBuf[n..reqBuf.size], options: options)
        if (got == 0) { break }
        n += got
        if (String.fromUtf8(reqBuf[0..n]).contains("\r\n\r\n")) { break }
    }
    let upstream = net.connect(IPSocketAddress("127.0.0.1", originPort), options: options)
    let upStream = upstream.views.direct
    try {
        writeAllDirect(clientStream.writer.getOrThrow(), ByteView("HTTP/1.1 200 Connection Established\r\n\r\n"), options: options)
        let forward = spawnScoped { pumpDirectHalf(clientStream, upStream, options) }
        pumpDirectHalf(upStream, clientStream, options)
        forward.await()
        1
    } finally { upStream.abort(); clientStream.abort() }
}

private func h2ConnectOriginHandlers(): HttpServerHandlers {
    HttpServerHandlers(
        { _, _ => Http1ServerResponse(200, reason: "OK", body: Some(Http1MessageBody.bytes(ByteView("h1")))) },
        { ex, opt =>
            ex.sendHead(200, options: opt)
            let _ = ex.stream.output().write(ByteView("h2"), options: opt)
            ex.stream.endLocalStream(options: opt)
        })
}

@Test
func httpsConnectProxySeparatesOriginDnsAndPartitionsRoutesAndRoles(): Unit {
    withW4TlsFixture(body: { fx, net, options =>
        let originListener = net.listen(IPSocketAddress("127.0.0.1", 0))
        let originPort = originListener.localAddress.port
        let server = HttpServer(originListener, h2ConnectOriginHandlers(), tls: Some((fx.provider, fx.srvTls)))
        let proxyListener = net.listen(IPSocketAddress("127.0.0.1", 0))
        let serving = spawnScoped { server.serve(options: options) }
        let proxyTask = spawnScoped { serveOneConnectTunnel(net, proxyListener, originPort, options) }
        let proxyDns = CountingLoopbackResolver(net.clock, "proxy.test")
        let originDns = RejectingOriginResolver(net.clock)
        let proxyCfg = HttpProxyConfig(HttpProxyEndpoint.hostname("proxy.test", proxyListener.localAddress.port))
        let route = HttpRoute(HttpCleartextAssembly(net, resolver: Some(originDns)),
            proxy: Some(proxyCfg)).withResolver(proxyDns, side: HttpDnsRoute.Proxy)
        let h2Profile = HttpTlsRouteProfile.prepareHttp2(fx.provider, w4Trust(fx.cert))
        let h1Profile = HttpTlsRouteProfile.prepareHttp11(fx.provider, w4Trust(fx.cert))
        let client = Http2Client(route, h2Profile.prepareBinding())
        try {
            let _ = @AssertThrows[IllegalArgumentException](Http2Client(route, h1Profile.prepareBinding()))
            let s1 = client.request("https://example.com:${originPort}/via-proxy",
                Http1ClientRequest(HttpMethod("GET")), options: options)
            @Expect(s1.awaitResponse(options: options).status == 200 && readAllAscii(s1.reader(), options) == "h2")
            s1.close(options: options)
            let s2 = client.request("https://example.com:${originPort}/reused",
                Http1ClientRequest(HttpMethod("GET")), options: options)
            @Expect(readAllAscii(s2.reader(), options), "h2")
            s2.close(options: options)
            @Expect(proxyDns.calls.load() == 1 && originDns.calls.load() == 0)
        } finally {
            client.retire(options: options)
            client.close(options: options)
            @Expect(h2Profile.retire() && h1Profile.retire())
            proxyListener.close()
            @Expect(proxyTask.await(), 1)
            stopW4Server(server, serving)
        }
    })
}

private func handleCookieExtensionRequest(req: Http1ServerRequest): Http1ServerResponse {
    if (req.head.target == "/denied") { throw IllegalStateException("denied by handler") }
    let cookie = req.head.headers.getFirst("cookie") ?? "none"
    let builder = HttpHeaders.builder()
    if (req.head.target == "/seed") { builder.add("Set-Cookie", "session=stored; Path=/; HttpOnly") }
    let status: UInt16 = if (req.head.target == "/after-fail") { 202u16 } else { 200u16 }
    Http1ServerResponse(status, reason: "OK", headers: builder.build(),
        body: Some(Http1MessageBody.bytes(ByteView(cookie))))
}

private func verifyUnavailableHttp2PushFailsClosed(): Unit {
    let (cWire, sWire) = MemoryDuplex.pair(capacity: 32768)
    let srvH2 = Http2Connection.server(HttpDuplex(sWire, sWire, sWire))
    let cliH2 = Http2Connection.client(HttpDuplex(cWire, cWire, cWire))
    srvH2.start()
    cliH2.start()
    try {
        cliH2.awaitReady()
        let sTask = spawnScoped {
            let parent = srvH2.acceptRequest()
            var rejected = false
            try { let _ = pushHttp2(srvH2, parent, "https://example.com/pushed") }
            catch (_: Exception) { rejected = true }
            srvH2.sendResponseHead(parent, 200)
            let _ = parent.output().write(ByteView(if (rejected) { "closed" } else { "open" }), options: IOOptions())
            parent.endLocalStream()
        }
        let req = cliH2.openRequest("GET", "https", "example.com", "/push-unavailable", endStreamOnHeaders: true)
        @Expect(req.awaitResponse().status == 200 && readAllAscii(req.reader(), IOOptions()) == "closed")
        req.close()
        sTask.await()
    } finally { cliH2.abort(); srvH2.abort(); cliH2.finish(); srvH2.finish(); cWire.abort(); sWire.abort() }
}

@Test
func cookiesRespond500AndUnavailablePushBehaveDeterministically(): Unit {
    withW4Network(body: { net, options =>
        let srvSink = ThrowingLiveSink()
        let cliSink = ThrowingLiveSink()
        let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
        let port = listener.localAddress.port
        let handlers = HttpServerHandlers({ req, _ => handleCookieExtensionRequest(req) }, emptyH2Handler,
            http1Failure: Http1HandlerFailure.Respond500)
        let server = HttpServer(listener, handlers, observer: Some(NetworkObserver(srvSink)))
        let jar = CookieJar()
        let policy = Http1PoolPolicy(HttpRequestPolicy(observer: Some(NetworkObserver(cliSink))))
        let client = HttpClient(HttpRoute(HttpCleartextAssembly(net)), poolPolicy: Some(policy))
        let baseUrl = "http://127.0.0.1:${port}"
        let origin = HttpOrigin.parse(baseUrl + "/")
        let serving = spawnScoped { server.serve(options: options) }
        try {
            let seed = client.request("${baseUrl}/seed", Http1ClientRequest(HttpMethod("GET")), options: options)
            if (let Some(sc) <- seed.head.headers.getFirst("set-cookie")) { @Expect(jar.acceptSetCookie(sc, origin)) }
            @Expect(readAllAscii(seed, options) == "none" && seed.release(options: options) == Http1Release.Reusable)
            let storedHdr = HttpHeaders.builder().add("Cookie", jar.headerFor(HttpOrigin.parse("${baseUrl}/echo"))).build()
            let stored = client.request("${baseUrl}/echo", Http1ClientRequest(HttpMethod("GET"), headers: storedHdr), options: options)
            @Expect(readAllAscii(stored, options) == "session=stored" && stored.release(options: options) == Http1Release.Reusable)
            let explicitHdr = HttpHeaders.builder().add("Cookie", "session=explicit").build()
            let explicit = client.request("${baseUrl}/echo", Http1ClientRequest(HttpMethod("GET"), headers: explicitHdr), options: options)
            @Expect(readAllAscii(explicit, options) == "session=explicit" && explicit.release(options: options) == Http1Release.Reusable)
            let denied = client.request("${baseUrl}/denied", Http1ClientRequest(HttpMethod("GET")), options: options)
            @Expect(denied.head.status, 500u16)
            denied.close(options: options)
            let after = client.request("${baseUrl}/after-fail", Http1ClientRequest(HttpMethod("GET")), options: options)
            @Expect(after.head.status == 202u16 && readAllAscii(after, options) == "none")
            @Expect(after.release(options: options) == Http1Release.Reusable)
            @Expect(srvSink.emitted.load() > 0 && cliSink.emitted.load() > 0)
            verifyUnavailableHttp2PushFailsClosed()
        } finally { client.close(options: options); stopW4Server(server, serving) }
    })
}

private func verifyServerInvalidConfigsAndCleartextRotation(fx: W4TlsFixture, net: LinuxNetworkEngine,
    handlers: HttpServerHandlers, badAlpnTls: TlsServerContext): Unit {
    let dir = w4MaterialDir()
    let badLimListener = net.listen(IPSocketAddress("127.0.0.1", 0))
    try {
        let _ = @AssertThrows[IllegalArgumentException](HttpServer(badLimListener, handlers, maximumConnections: 0))
        let _ = @AssertThrows[Exception](HttpServer(badLimListener, handlers, tls: Some((fx.provider, badAlpnTls))))
        let mismatched = w4ServerTls(fx.provider, fx.cert, dir + "/other.pk8")
        try {
            let _ = @AssertThrows[Exception](HttpServer(badLimListener, handlers, tls: Some((fx.provider, mismatched))))
        } finally { mismatched.identity.privateKey.close() }
    } finally { badLimListener.close() }
    let clearListener = net.listen(IPSocketAddress("127.0.0.1", 0))
    let cleartext = HttpServer(clearListener, handlers)
    try {
        @Expect(cleartext.tlsGeneration(), 0u64)
        let _ = @AssertThrows[IllegalStateException](cleartext.rotateTls(fx.srvTls))
    } finally { cleartext.close() }
}

@Test
func serverConstructorBoundsTlsValidationAndBoundedRotation(): Unit {
    withW4TlsFixture(body: { fx, net, options =>
        let dir = w4MaterialDir()
        let badAlpnTls = w4ServerTls(fx.provider, fx.cert, dir + "/leaf.pk8", alpn: ["spdy/3.1"])
        try {
            let handlers = HttpServerHandlers(
                { _, _ => Http1ServerResponse(204, reason: "No Content") },
                { ex, opt => ex.sendHead(204, endStream: true, options: opt) })
            verifyServerInvalidConfigsAndCleartextRotation(fx, net, handlers, badAlpnTls)
            let tlsListener = net.listen(IPSocketAddress("127.0.0.1", 0))
            let port = tlsListener.localAddress.port
            let server = HttpServer(tlsListener, handlers, tls: Some((fx.provider, fx.srvTls)))
            let hosts = HostsFileResolver(DnsHostsFile.load(path: fx.hostsPath), clock: net.clock)
            let profile = HttpTlsRouteProfile.prepareAdaptive(fx.provider, w4Trust(fx.cert))
            let serving = spawnScoped { server.serve(options: options) }
            let client = HttpAdaptiveClient(HttpRoute(HttpCleartextAssembly(net, resolver: Some(hosts))),
                profile.prepareBinding())
            try {
                @Expect(server.tlsGeneration(), 1u64)
                let _ = @AssertThrows[Exception](server.rotateTls(badAlpnTls))
                @Expect(server.tlsGeneration(), 1u64)
                match (client.request("https://example.com:${port}/ready", Http1ClientRequest(HttpMethod("GET")), options: options)) {
                    case HttpAdaptiveResponse.Http2(s) => @Expect(s.response.getOrThrow().status, 204); s.close(options: options)
                    case HttpAdaptiveResponse.Http1(r) => @Expect(r.head.status, 204u16); r.close(options: options)
                }
                client.retire(options: options)
                client.close(options: options)
                while (server.resourceSnapshot().connections != 0) { let _ = spawnScoped { () }.await() }
                for (index in 0..80) { @Expect(server.rotateTls(fx.srvTls), UInt64(index + 2)) }
                @Expect(server.tlsGeneration() == 81u64 && server.resourceSnapshot().retainedGenerations <= 1)
            } finally {
                client.close(options: options)
                @Expect(profile.retire())
                stopW4Server(server, serving)
            }
            let _ = @AssertThrows[IllegalStateException](server.rotateTls(fx.srvTls))
        } finally { badAlpnTls.identity.privateKey.close() }
    })
}

private func verifyCloseAbortsStalledTlsHandshake(fx: W4TlsFixture, net: LinuxNetworkEngine, options: IOOptions): Unit {
    let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
    let port = listener.localAddress.port
    let handlers = HttpServerHandlers({ _, _ => Http1ServerResponse(200) }, emptyH2Handler)
    let server = HttpServer(listener, handlers, tls: Some((fx.provider, fx.srvTls)), maximumConnections: 1)
    let serving = spawnScoped { server.serve(options: options) }
    let stalled = net.connect(IPSocketAddress("127.0.0.1", port), options: options)
    try {
        while (server.resourceSnapshot().connections < 1) { let _ = spawnScoped { () }.await() }
        stopW4Server(server, serving)
        @Expect(server.resourceSnapshot().connections, 0)
    } finally { stalled.views.direct.abort(); server.close() }
}

@Test
func serverConnectionLimitAndCloseFenceAbortBlockedTlsAndCleartextPeers(): Unit {
    withW4TlsFixture(body: { fx, net, options =>
        verifyCloseAbortsStalledTlsHandshake(fx, net, options)
        let secondEntered = W4Signal()
        let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
        let port = listener.localAddress.port
        let handlers = HttpServerHandlers({ req, _ =>
            if (req.head.target == "/second") { secondEntered.signal() }
            Http1ServerResponse(200, reason: "OK", body: Some(Http1MessageBody.bytes(ByteView("ok"))))
        }, emptyH2Handler)
        let server = HttpServer(listener, handlers, maximumConnections: 1)
        let serving = spawnScoped { server.serve(options: options) }
        let firstPeer = net.connect(IPSocketAddress("127.0.0.1", port), options: options)
        let secondPeer = net.connect(IPSocketAddress("127.0.0.1", port), options: options)
        try {
            while (server.resourceSnapshot().connections < 1) { let _ = spawnScoped { () }.await() }
            writeAllDirect(secondPeer.views.direct.writer.getOrThrow(),
                ByteView("GET /second HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n"), options: options)
            @Expect(server.resourceSnapshot().connections == 1 && !secondEntered.wait(timeout: 30 * Duration.millisecond))
            firstPeer.views.direct.close(options: options)
            @Assert(secondEntered.wait())
            let reply = readAllAscii(secondPeer.views.direct.reader.getOrThrow(), options)
            @Expect(reply.contains("200 OK"))
        } finally {
            firstPeer.views.direct.abort()
            secondPeer.views.direct.abort()
            stopW4Server(server, serving)
            @Expect(server.resourceSnapshot().connections, 0)
        }
    })
}
