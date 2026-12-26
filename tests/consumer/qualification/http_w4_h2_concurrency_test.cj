/*
 * Live Linux TCP + AWS-LC W4 regressions (part 2):
 * - request/connection/HTTP2-stream cancellation & abort scopes leaving pools reusable;
 * - TLS HTTP/2 stalled slow-stream fairness across 100 sibling requests;
 * - peer maxConcurrentStreams enforcement across concurrent public requests;
 * - adaptive TLS HTTP/2 request body + trailers echo and shared metadata snapshot;
 * - HTTP/2 redirect closing unclaimed server push before client teardown;
 * - 1 and 1,000 overlapping HTTP/2 barrier batches on Oros HttpServer + HttpAdaptiveClient;
 * - 100-round concurrent HTTP/2 lifecycle sequence termination without leaks.
 *
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0):
 * src/http/facade_test.cj.
 */
package oros_https_loopback_example

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, ScopeTask, spawnScoped}
import oros.http.{Http1ClientRequest, Http1MessageBody, Http1PoolPolicy, Http1ServerResponse,
    Http2Client, Http2Connection, Http2ConnectionLimits, Http2PoolPolicy, Http2PushReception,
    Http2ServerConfiguration, HttpAdaptiveClient, HttpAdaptiveResponse, HttpAdmissionGroup,
    HttpCleartextAssembly, HttpClient, HttpDuplex, HttpMethod, HttpOrigin, HttpPoolRetirementMode,
    HttpRequestPolicy, HttpResourceCaps, HttpResourcePolicy, HttpRoute, pushHttp2}
import oros.http.secure.{Http2ServerExchange, Http2TlsConnector, HttpServer, HttpServerHandlers,
    HttpTlsRouteProfile, acceptHttp2Tls}
import oros.tls.TlsClientContext
import oros.io.{DirectBytesReader, IOException, IOOptions, readExactDirect, writeAllDirect}
import oros.net.{DnsHostsFile, HostsFileResolver, TcpListener}
import oros_linux.net.LinuxNetworkEngine
import std.collection.ArrayList
import std.net.IPSocketAddress
import std.sync.{AtomicInt64, Monitor}
import std.unittest.*
import std.unittest.testmacro.*

private class BarrierTracker {
    private let gate = Monitor()
    private var waiting = 0
    private var generation = 0
    var active = 0
    var maximumActive = 0
    var arrivals = 0

    func enterPair(): Unit {
        synchronized(gate) {
            arrivals++
            active++
            if (active > maximumActive) { maximumActive = active }
            let myGen = generation
            waiting++
            if (waiting == 2) {
                waiting = 0
                generation++
                gate.notifyAll()
            } else {
                while (generation == myGen) { gate.wait() }
            }
        }
    }

    func leavePair(): Unit { synchronized(gate) { active-- } }
}

private class FairnessServerState {
    let releaseSlow = W4Signal()
    let windowFull = W4Signal()
    let sibCount = AtomicInt64(0)
    let activeConcurrent = AtomicInt64(0)
    let peakConcurrent = AtomicInt64(0)

    func handle(ex: Http2ServerExchange, opt: IOOptions): Unit {
        let cur = activeConcurrent.fetchAdd(1) + 1
        while (true) {
            let prev = peakConcurrent.load()
            if (cur <= prev || peakConcurrent.compareAndSwap(prev, cur)) { break }
        }
        try { dispatch(ex, opt) } finally { activeConcurrent.fetchSub(1) }
    }

    private func dispatch(ex: Http2ServerExchange, opt: IOOptions): Unit {
        let path = ex.stream.request.getOrThrow().path
        if (path == "/large-stall") {
            ex.sendHead(200, options: opt)
            let blk = Array<Byte>(16384, repeat: b's')
            writeAllDirect(ex.stream.output(), ByteView(blk), options: opt)
            writeAllDirect(ex.stream.output(), ByteView(blk), options: opt)
            writeAllDirect(ex.stream.output(), ByteView(blk), options: opt)
            writeAllDirect(ex.stream.output(), ByteView(Array<Byte>(16383, repeat: b's')), options: opt)
            windowFull.signal()
            let _ = releaseSlow.wait()
            return
        }
        if (path == "/echo-stream") {
            let body = readAllAscii(ex.stream.reader(), opt)
            ex.sendHead(200, headers: [("x-echo", body)], options: opt)
            let _ = ex.stream.output().write(ByteView("echoed:" + body), options: opt)
            ex.stream.endLocalStream(options: opt)
            return
        }
        sibCount.fetchAdd(1)
        ex.sendHead(200, options: opt)
        let _ = ex.stream.output().write(ByteView("ok"), options: opt)
        ex.stream.endLocalStream(options: opt)
    }
}

private func verifyCancellationIdempotence(): CancellationSource {
    let raceStop = CancellationSource()
    let winners = AtomicInt64(0)
    spawnScoped {
        for (_ in 0..64) {
            let _ = spawnScoped {
                let before = raceStop.token.isCancellationRequested
                raceStop.cancel()
                if (!before) { winners.fetchAdd(1) }
            }
        }
    }.await()
    @Expect(raceStop.token.isCancellationRequested && winners.load() >= 1)
    raceStop
}

private func h1AbortHandlers(calls: AtomicInt64): HttpServerHandlers {
    HttpServerHandlers({ req, _ =>
        calls.fetchAdd(1)
        if (req.head.target == "/large") {
            let body = Http1MessageBody(None, { => DirectBytesReader(ByteView(Array<Byte>(8192, repeat: b'x'))) })
            return Http1ServerResponse(200, reason: "OK", body: Some(body))
        }
        Http1ServerResponse(200, reason: "OK", body: Some(Http1MessageBody.bytes(ByteView("ok"))))
    }, { _, _ => () })
}

private func verifyHttp1AbortLeavesMeteredClientReusable(): Unit {
    withW4Network(body: { net, options =>
        let calls = AtomicInt64(0)
        let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
        let port = listener.localAddress.port
        let server = HttpServer(listener, h1AbortHandlers(calls))
        let group = HttpAdmissionGroup(HttpResourcePolicy(HttpResourceCaps(2, 2, 2),
            HttpResourceCaps(2, 2, 2), HttpResourceCaps(2, 2, 2), 4), 2)
        let policy = Http1PoolPolicy(group, base: Http1PoolPolicy(HttpRequestPolicy()))
        let client = HttpClient(HttpRoute(HttpCleartextAssembly(net)), poolPolicy: Some(policy))
        let serving = spawnScoped { server.serve(options: options) }
        try {
            let raceStop = verifyCancellationIdempotence()
            let _ = @AssertThrows[IOException](client.request("http://127.0.0.1:${port}/small",
                Http1ClientRequest(HttpMethod("GET")), options: IOOptions(token: raceStop.token)))
            @Expect(calls.load(), 0)
            let large = client.request("http://127.0.0.1:${port}/large",
                Http1ClientRequest(HttpMethod("GET")), options: options)
            let chunk = Array<Byte>(4096, repeat: 0)
            readExactDirect(large, chunk, options: options)
            let snap = group.resourceSnapshot().getOrThrow()
            @Expect(snap.total.activeConnections == 1 && snap.total.activeRequests == 1)
            @Expect(snap.total.highWaterConnections == 1 && snap.total.highWaterRequests == 1)
            large.abort()
            @Expect(group.resourceSnapshot().getOrThrow().total.activeRequests, 0)
            let next = client.request("http://127.0.0.1:${port}/small",
                Http1ClientRequest(HttpMethod("GET")), options: options)
            @Expect(readAllAscii(next, options), "ok")
            next.close(options: options)
        } finally {
            client.close(options: options)
            stopW4Server(server, serving)
            @Expect(server.resourceSnapshot().connections, 0)
        }
    })
}

private func h2StallOrOkHandlers(releaseStall: W4Signal): HttpServerHandlers {
    HttpServerHandlers({ _, _ => Http1ServerResponse(200) }, { ex, opt =>
        ex.sendHead(200, options: opt)
        if (ex.stream.request.getOrThrow().path == "/stall") { let _ = releaseStall.wait() }
        else {
            let _ = ex.stream.output().write(ByteView("ok"), options: opt)
            ex.stream.endLocalStream(options: opt)
        }
    })
}

@Test
func cancellationTokensAndAbortRespectRequestConnectionAndHttp2StreamScopes(): Unit {
    verifyHttp1AbortLeavesMeteredClientReusable()
    withW4TlsFixture(body: { fx, net, options =>
        let releaseStall = W4Signal()
        let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
        let port = listener.localAddress.port
        let h2Cfg = Http2ServerConfiguration(connectionLimits: Http2ConnectionLimits(maxConcurrentStreams: 2u32))
        let server = HttpServer(listener, h2StallOrOkHandlers(releaseStall), tls: Some((fx.provider, fx.srvTls)),
            http2Configuration: h2Cfg)
        let hosts = HostsFileResolver(DnsHostsFile.load(path: fx.hostsPath), clock: net.clock)
        let profile = HttpTlsRouteProfile.prepareHttp2(fx.provider, w4Trust(fx.cert))
        let client = Http2Client(HttpRoute(HttpCleartextAssembly(net, resolver: Some(hosts))),
            profile.prepareBinding(), policy: Http2PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1))
        let serving = spawnScoped { server.serve(options: options) }
        try {
            let stalled = client.openRequest("https://example.com:${port}/stall", "GET", endStreamOnHeaders: true, options: options)
            @Expect(stalled.awaitResponse(options: options).status, 200)
            let sib = client.openRequest("https://example.com:${port}/ok", "GET", endStreamOnHeaders: true, options: options)
            @Expect(sib.awaitResponse(options: options).status == 200 && readAllAscii(sib.reader(), options) == "ok")
            sib.close(options: options)
            stalled.abort()
            let next = client.openRequest("https://example.com:${port}/ok2", "GET", endStreamOnHeaders: true, options: options)
            @Expect(readAllAscii(next.reader(), options) == "ok" && client.observationSnapshot().reusable == 1)
            next.close(options: options)
            let onConn = client.openRequest("https://example.com:${port}/stall", "GET", endStreamOnHeaders: true, options: options)
            @Expect(onConn.awaitResponse(options: options).status, 200)
            let _ = client.retireGeneration(HttpPoolRetirementMode.SecurityReplacement, options: options)
            let _ = @AssertThrows[IOException](onConn.reader().read([0u8], options: options))
            onConn.abort()
        } finally {
            releaseStall.signal()
            client.close(options: options)
            @Expect(profile.retire())
            stopW4Server(server, serving)
            @Expect(server.resourceSnapshot().connections, 0)
        }
    })
}

private func serveRedirectWithUnclaimedPush(fx: W4TlsFixture, listener: TcpListener,
    pushResetObserved: W4Signal, options: IOOptions): Unit {
    let port = listener.localAddress.port
    let h2SrvTls = w4ServerTls(fx.provider, fx.cert, w4MaterialDir() + "/leaf.pk8", alpn: ["h2"])
    let h2Cfg = Http2ServerConfiguration(
        connectionLimits: Http2ConnectionLimits(maxConcurrentPushes: 1u32, maxPushesPerRequest: 1u32), allowPush: true)
    let accepted = listener.accept(options: options)
    let raw = accepted.views.direct
    let conn = try {
        acceptHttp2Tls(fx.provider, h2SrvTls, HttpDuplex.of(raw), configuration: h2Cfg, options: options)
    } finally { h2SrvTls.identity.privateKey.close() }
    conn.start(options: options)
    try {
        let first = conn.acceptRequest(options: options)
        let pushed = pushHttp2(conn, first, "https://example.com:${port}/pushed", options: options)
        pushed.sendHead(200, options: options)
        conn.sendResponseHead(first, 302, regular: [("location", "/final")], endStreamOnHeaders: true, options: options)
        first.endLocalStream(options: options)
        let second = conn.acceptRequest(options: options)
        try {
            while (true) { let _ = pushed.output().write(ByteView(Array<Byte>(16384, repeat: b'p')), options: options) }
        } catch (_: IOException) { pushResetObserved.signal() }
        pushed.abort()
        conn.sendResponseHead(second, 200, options: options)
        let _ = second.output().write(ByteView("done"), options: options)
        second.endLocalStream(options: options)
        conn.shutdown(options: options)
    } finally { conn.abort(); try { conn.finish() } catch (_: Exception) {}; raw.abort() }
}

private func verifyRedirectClosesUnclaimedServerPush(fx: W4TlsFixture, net: LinuxNetworkEngine,
    options: IOOptions): Unit {
    let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
    let port = listener.localAddress.port
    let pushResetObserved = W4Signal()
    let srvTask = spawnScoped { serveRedirectWithUnclaimedPush(fx, listener, pushResetObserved, options) }
    let hosts = HostsFileResolver(DnsHostsFile.load(path: fx.hostsPath), clock: net.clock)
    let cliCtx = TlsClientContext.builder(fx.provider.capabilities()).trust(w4Trust(fx.cert)).alpn(["h2"]).build()
    let https = Http2TlsConnector(fx.provider, cliCtx, net, resolver: Some(hosts))
    let wire = https.assemble(HttpOrigin.parse("https://example.com:${port}/"), options: options)
    let pushLimits = Http2ConnectionLimits(maxConcurrentPushes: 1u32, maxPushesPerRequest: 1u32)
    let pushCfg = Http2PushReception({ _, _ => true }, maxPendingPerRequest: 1u32)
    let client = Http2Connection.client(wire, connectionLimits: pushLimits, pushReception: Some(pushCfg))
    client.start(options: options)
    try {
        client.awaitReady(options: options)
        let startStream = client.openRequest("GET", "https", "example.com:${port}", "/start",
            endStreamOnHeaders: true, options: options)
        let head = startStream.awaitResponse(options: options)
        @Expect(head.status == 302 && head.fields.first("location") == Some("/final"))
        startStream.pushes.getOrThrow().close(options: options)
        startStream.close(options: options)
        let finalStream = client.openRequest("GET", "https", "example.com:${port}", "/final",
            endStreamOnHeaders: true, options: options)
        @Expect(finalStream.awaitResponse(options: options).status == 200 && readAllAscii(finalStream.reader(), options) == "done")
        @Assert(pushResetObserved.wait())
        finalStream.close(options: options)
        client.shutdown(options: options)
    } finally {
        client.abort()
        try { client.finish() } catch (_: Exception) {}
        wire.resource.abort()
        listener.close()
        srvTask.await()
    }
}

private func verifyAdaptiveFairnessAndStreamLimit(client: HttpAdaptiveClient, baseUrl: String,
    state: FairnessServerState, options: IOOptions): Unit {
    let slow = match (client.request("${baseUrl}/large-stall", Http1ClientRequest(HttpMethod("GET")), options: options)) {
        case HttpAdaptiveResponse.Http2(s) => s
        case _ => throw IllegalStateException("Expected HTTP/2")
    }
    try {
        @Assert(state.windowFull.wait())
        let halfWin = Array<Byte>(32768, repeat: 0)
        readExactDirect(slow.reader(), halfWin, options: options)
        for (_ in 0..100) {
            match (client.request("${baseUrl}/small", Http1ClientRequest(HttpMethod("GET")), options: options)) {
                case HttpAdaptiveResponse.Http2(s) =>
                    @Expect(readAllAscii(s.reader(), options), "ok")
                    s.close(options: options)
                case _ => @Fail("Expected HTTP/2 sibling")
            }
        }
        @Expect(state.sibCount.load(), 100)
    } finally { slow.abort() }
    state.releaseSlow.signal()
    let tasks = ArrayList<ScopeTask<Unit>>()
    for (_ in 0..8) {
        tasks.add(spawnScoped {
            match (client.request("${baseUrl}/small", Http1ClientRequest(HttpMethod("GET")), options: options)) {
                case HttpAdaptiveResponse.Http2(s) => @Expect(readAllAscii(s.reader(), options), "ok"); s.close(options: options)
                case _ => @Fail("Expected H2")
            }
        })
    }
    for (t in tasks) { t.await() }
    @Expect(state.peakConcurrent.load() <= 4)
}

private func verifyTrailersAndMetadata(fx: W4TlsFixture, net: LinuxNetworkEngine,
    baseUrl: String, options: IOOptions): Unit {
    let hosts = HostsFileResolver(DnsHostsFile.load(path: fx.hostsPath), clock: net.clock)
    let h2Profile = HttpTlsRouteProfile.prepareHttp2(fx.provider, w4Trust(fx.cert))
    let h2Client = Http2Client(HttpRoute(HttpCleartextAssembly(net, resolver: Some(hosts))), h2Profile.prepareBinding())
    try {
        let trStream = h2Client.openRequest("${baseUrl}/echo-stream", "POST", options: options)
        writeAllDirect(trStream.output(), ByteView("payload"), options: options)
        trStream.endLocalStream(options: options)
        let head = trStream.awaitResponse(options: options)
        @Expect(head.status == 200 && head.fields.first("x-echo") == Some("payload"))
        @Expect(readAllAscii(trStream.reader(), options), "echoed:payload")
        let meta = HttpAdaptiveResponse.Http2(trStream).metadata().getOrThrow()
        @Expect(meta.head.status == 200u16 && meta.head.headers.getFirst("x-echo") == Some("payload") && meta.trailer.isNone())
        trStream.close(options: options)
    } finally {
        let drainOpts = IOOptions().withTimeout(5 * Duration.second, net.clock)
        h2Client.retire(options: drainOpts)
        h2Client.close(options: drainOpts)
        @Expect(h2Profile.retire())
    }
}

@Test
func tlsHttp2SlowStreamFairnessStreamLimitTrailersAndRedirectPushCleanup(): Unit {
    withW4TlsFixture(body: { fx, net, options =>
        verifyRedirectClosesUnclaimedServerPush(fx, net, options)
        let state = FairnessServerState()
        let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
        let baseUrl = "https://example.com:${listener.localAddress.port}"
        let h2Cfg = Http2ServerConfiguration(connectionLimits: Http2ConnectionLimits(maxConcurrentStreams: 4u32))
        let handlers = HttpServerHandlers({ _, _ => Http1ServerResponse(200) }, { ex, opt => state.handle(ex, opt) })
        let server = HttpServer(listener, handlers, tls: Some((fx.provider, fx.srvTls)), http2Configuration: h2Cfg)
        let hosts = HostsFileResolver(DnsHostsFile.load(path: fx.hostsPath), clock: net.clock)
        let profile = HttpTlsRouteProfile.prepareAdaptive(fx.provider, w4Trust(fx.cert))
        let client = HttpAdaptiveClient(HttpRoute(HttpCleartextAssembly(net, resolver: Some(hosts))),
            profile.prepareBinding(), policy: Http2PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1))
        let serving = spawnScoped { server.serve(options: options) }
        try {
            verifyAdaptiveFairnessAndStreamLimit(client, baseUrl, state, options)
            verifyTrailersAndMetadata(fx, net, baseUrl, options)
        } finally {
            state.releaseSlow.signal()
            let drainOpts = IOOptions().withTimeout(5 * Duration.second, net.clock)
            client.retire(options: drainOpts)
            client.close(options: drainOpts)
            @Expect(profile.retire())
            stopW4Server(server, serving)
        }
    })
}

private func fetchAdaptiveH2Ok(client: HttpAdaptiveClient, url: String, options: IOOptions): Bool {
    match (client.request(url, Http1ClientRequest(HttpMethod("GET")), options: options)) {
        case HttpAdaptiveResponse.Http2(s) =>
            let ok = readAllAscii(s.reader(), options) == "ok"
            s.close(options: options)
            ok
        case _ => false
    }
}

private func h2BarrierHandlers(tracker: BarrierTracker): HttpServerHandlers {
    HttpServerHandlers({ _, _ => Http1ServerResponse(200) }, { ex, opt =>
        if (ex.stream.request.getOrThrow().path == "/barrier") {
            tracker.enterPair()
            try {
                ex.sendHead(200, options: opt)
                let _ = ex.stream.output().write(ByteView("ok"), options: opt)
                ex.stream.endLocalStream(options: opt)
            } finally { tracker.leavePair() }
        } else {
            ex.sendHead(200, options: opt)
            let _ = ex.stream.output().write(ByteView("ok"), options: opt)
            ex.stream.endLocalStream(options: opt)
        }
    })
}

private func runOverlappingBatches(rounds: Int64): Unit {
    let tracker = BarrierTracker()
    withW4TlsFixture(timeoutSeconds: 90, body: { fx, net, options =>
        let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
        let baseUrl = "https://example.com:${listener.localAddress.port}"
        let h2Cfg = Http2ServerConfiguration(connectionLimits: Http2ConnectionLimits(maxConcurrentStreams: 8u32))
        let server = HttpServer(listener, h2BarrierHandlers(tracker), tls: Some((fx.provider, fx.srvTls)),
            http2Configuration: h2Cfg)
        let hosts = HostsFileResolver(DnsHostsFile.load(path: fx.hostsPath), clock: net.clock)
        let profile = HttpTlsRouteProfile.prepareAdaptive(fx.provider, w4Trust(fx.cert))
        let client = HttpAdaptiveClient(HttpRoute(HttpCleartextAssembly(net, resolver: Some(hosts))),
            profile.prepareBinding(), policy: Http2PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1))
        let serving = spawnScoped { server.serve(options: options) }
        try {
            @Assert(fetchAdaptiveH2Ok(client, "${baseUrl}/warm", options))
            for (_ in 0..rounds) {
                let a = spawnScoped { fetchAdaptiveH2Ok(client, "${baseUrl}/barrier", options) }
                let b = spawnScoped { fetchAdaptiveH2Ok(client, "${baseUrl}/barrier", options) }
                @Assert(a.await() && b.await())
            }
            @Expect(tracker.arrivals == rounds * 2 && tracker.maximumActive >= 2 && tracker.active == 0)
        } finally {
            let drainOpts = IOOptions().withTimeout(10 * Duration.second, net.clock)
            client.retire(options: drainOpts)
            client.close(options: drainOpts)
            @Expect(profile.retire())
            stopW4Server(server, serving)
            @Expect(server.resourceSnapshot().activeHandlers == 0 && server.resourceSnapshot().connections == 0)
        }
    })
}

@Test
func overlappingHttp2ServerBodiesCompleteAcrossOneAndOneThousandBatches(): Unit {
    runOverlappingBatches(1)
    runOverlappingBatches(1000)
}

private func runTwoStrictH2Siblings(client: Http2Client, baseUrl: String, options: IOOptions): Unit {
    let s1 = spawnScoped {
        let x = client.openRequest("${baseUrl}/ok", "GET", endStreamOnHeaders: true, options: options)
        let ok = readAllAscii(x.reader(), options) == "ok"
        x.close(options: options)
        ok
    }
    let s2 = spawnScoped {
        let x = client.openRequest("${baseUrl}/ok", "GET", endStreamOnHeaders: true, options: options)
        let ok = readAllAscii(x.reader(), options) == "ok"
        x.close(options: options)
        ok
    }
    @Assert(s1.await() && s2.await())
}

@Test
func concurrentHttp2LifecycleSequenceRunsOneHundredRoundsAndTerminates(): Unit {
    withW4TlsFixture(timeoutSeconds: 45, body: { fx, net, options =>
        let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
        let baseUrl = "https://example.com:${listener.localAddress.port}"
        let h2Cfg = Http2ServerConfiguration(connectionLimits: Http2ConnectionLimits(maxConcurrentStreams: 2u32))
        let releaseStalls = AtomicInt64(0)
        let handlers = HttpServerHandlers({ _, _ => Http1ServerResponse(200) }, { ex, opt =>
            ex.sendHead(200, options: opt)
            if (ex.stream.request.getOrThrow().path == "/stall") {
                try { let _ = ex.stream.reader().read([0u8], options: opt) }
                catch (_: IOException) { let _ = releaseStalls.fetchAdd(1) }
            } else {
                let _ = ex.stream.output().write(ByteView("ok"), options: opt)
                ex.stream.endLocalStream(options: opt)
            }
        })
        let server = HttpServer(listener, handlers, tls: Some((fx.provider, fx.srvTls)), http2Configuration: h2Cfg)
        let hosts = HostsFileResolver(DnsHostsFile.load(path: fx.hostsPath), clock: net.clock)
        let profile = HttpTlsRouteProfile.prepareHttp2(fx.provider, w4Trust(fx.cert))
        let client = Http2Client(HttpRoute(HttpCleartextAssembly(net, resolver: Some(hosts))),
            profile.prepareBinding(), policy: Http2PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1))
        let serving = spawnScoped { server.serve(options: options) }
        try {
            for (_ in 0..100) {
                let stalled = client.openRequest("${baseUrl}/stall", "POST", options: options)
                @Expect(stalled.awaitResponse(options: options).status, 200)
                runTwoStrictH2Siblings(client, baseUrl, options)
                stalled.abort()
            }
            @Expect(client.observationSnapshot().reusable, 1)
        } finally {
            client.retire(options: options)
            client.close(options: options)
            @Expect(profile.retire())
            stopW4Server(server, serving)
            @Expect(server.resourceSnapshot().connections == 0 && server.resourceSnapshot().activeHandlers == 0)
        }
    })
}
