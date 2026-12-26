/*
 * Pure-library W4 HTTP/1 client pool, routing/origin partition, retry policy,
 * typed failure identity, metered resource admission, and HTTP/2 per-stream
 * read deadline isolation regressions.
 *
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0):
 * src/http/{client_extensions,error,facade,retry}_test.cj,
 * src/internal/connector/route_test.cj, src/internal/http_resource_budget_test.cj,
 * and src/internal/http1/{client_connection,client_pipeline,connection_pool,
 * pool_key,proxy_client_pipeline}_test.cj.
 */
package oros.http

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.http.h2.{Http2ErrorCode, Http2GoAwayRequestDisposition, Http2GoAwayRetryEvidence, Http2StreamId}
import oros.io.{AdmittedRequest, AttachedProvider, CapabilitySet, Completion, DirectMemoryStream, EngineLimits,
    IOErrorKind, IOException, IOFailureReason, IOOptions, ProviderBinding, ProviderEngine, ProviderHost,
    ProviderStreamRetirement, readExactDirect, writeAllDirect}
import oros.net.{NetworkErrorCode, NetworkEvent, NetworkEventBuffer, NetworkEventKind, NetworkEventOutcome,
    NetworkEventSink, NetworkIOException, NetworkObserver, NetworkPhase, NetworkTraceContext, Resolver,
    TcpConnection, TcpDialer}
import oros.testing.{ManualClock, MemoryDuplex}
import oros.time.Clock
import std.collection.ArrayList
import std.net.IPSocketAddress
import std.sync.{AtomicBool, AtomicInt64, Monitor}
import std.time.MonoTime
import std.unittest.*
import std.unittest.testmacro.*

private class W4Gate {
    private let gate = Monitor()
    private var opened = false

    func signal(): Unit {
        synchronized(gate) { opened = true; gate.notifyAll() }
    }

    func wait(timeout!: Duration = 5 * Duration.second): Bool {
        let deadline = MonoTime.now() + timeout
        synchronized(gate) {
            while (!opened) {
                let rem = deadline - MonoTime.now()
                if (rem <= Duration.Zero) { break }
                gate.wait(timeout: rem)
            }
            opened
        }
    }
}

private class W4ScriptedWire <: ProviderBinding & AttachedProvider {
    private var host: ?ProviderHost = None
    private var offset: Int64 = 0
    private let inbound: Array<Byte>
    let sent = DirectMemoryStream()
    let closes = AtomicInt64(0)

    init(replies: Array<String>) {
        let joined = StringBuilder()
        for (item in replies) { joined.append(item) }
        inbound = joined.toString().toArray()
    }

    public func attach(owner: ProviderHost): AttachedProvider { host = Some(owner); this }

    public func invoke(call: AdmittedRequest): Unit {
        let result = match (call.request) {
            case ReadSeq(buffer, capacity) =>
                let avail = inbound.size - offset
                let n = if (capacity < avail) { capacity } else { avail }
                for (i in 0..n) { buffer[i] = inbound[offset + i] }
                offset += n
                Completion(0, transferred: n, value: n)
            case WriteSeq(bytes) =>
                let n = sent.write(bytes)
                Completion(0, transferred: n, value: n)
            case Close => closes.fetchAdd(1); Completion(0)
            case _ => throw IllegalStateException("Unsupported test operation")
        }
        host.getOrThrow().publish(call.admission, result, true)
    }

    public func shutdown(): Unit {
        let owner = (host.getOrThrow() as ProviderStreamRetirement) ?? throw IllegalStateException("No retirement")
        owner.confirmStreamEndpointReleased()
    }
}

private class W4PoolDialer <: TcpDialer {
    let time = ManualClock()
    let engine = ProviderEngine(EngineLimits(32768, 16, 8), time)
    let dials = AtomicInt64(0)
    let wires = ArrayList<W4ScriptedWire>()
    var replies: Array<String> = ["HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\none",
        "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\ntwo"]
    var stallOnDial: ?(W4Gate, W4Gate) = None

    public prop clock: Clock { get() { time } }

    public func connect(peer: IPSocketAddress, options!: IOOptions): TcpConnection {
        options.checkActive(clock)
        dials.fetchAdd(1)
        if (let Some((entered, unblock)) <- stallOnDial) {
            entered.signal()
            let _ = unblock.wait()
            options.checkActive(clock)
        }
        let wire = W4ScriptedWire(replies)
        wires.add(wire)
        let caps = CapabilitySet(CapabilitySet.StreamDuplexOperations, 64, 4096)
        TcpConnection(peer, peer, engine.bindStream(wire, caps))
    }
}

private class W4StaticResolver <: Resolver {
    let calls = AtomicInt64(0)
    private let time: Clock
    private let expected: String
    private let ip: String

    init(time: Clock, expected: String, ip!: String = "192.0.2.10") {
        this.time = time
        this.expected = expected
        this.ip = ip
    }

    public prop clock: Clock { get() { time } }

    public func resolve(host: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        options.checkActive(clock)
        calls.fetchAdd(1)
        if (host != expected) { throw IllegalStateException("Unexpected host ${host}") }
        [IPSocketAddress(ip, port)]
    }
}

private class ThrowingReentrantSink <: NetworkEventSink {
    let calls = AtomicInt64(0)
    var client: ?HttpClient = None
    let snapshotSamples = AtomicInt64(0)

    public func emit(_: NetworkEvent): Unit {
        calls.fetchAdd(1)
        if (let Some(owner) <- client) {
            let _ = owner.observationSnapshot()
            snapshotSamples.fetchAdd(1)
        }
        throw IllegalStateException("observer failure must remain isolated")
    }
}

@Test
func domainFailuresRetainTypedErrorCodesWithoutFacadeClassifier(): Unit {
    let framing = Http1FramingException(Http1FramingErrorCode.ConflictingContentLength, "conflict")
    @Expect(match (framing.code) { case ConflictingContentLength => true; case _ => false })
    let chunk = Http1ChunkException(Http1ChunkErrorCode.BodyTooLarge, "oversized")
    @Expect(match (chunk.code) { case BodyTooLarge => true; case _ => false })
    let busy = IOException(IOErrorKind.Busy, 0)
    @Expect(busy.kind == IOErrorKind.Busy && busy.transferred == 0)
    let redirect = HttpRedirectException(HttpRedirectErrorCode.TooManyRedirects, "redirect cap")
    @Expect(match (redirect.code) { case TooManyRedirects => true; case _ => false })
    let goaway = Http2GoAwayRetryEvidence(
        Http2StreamId(5u32), Http2StreamId(3u32), Http2ErrorCode.NoError,
        Http2GoAwayRequestDisposition.DefinitelyNotProcessed)
    @Expect(match (goaway.disposition) { case DefinitelyNotProcessed => true; case _ => false })
}

@Test
func retryPolicyRejectsStoppedCallerAndPostHeadFailures(): Unit {
    let policy = HttpRetryPolicy()
    let getReq = Http1ClientRequest(HttpMethod("GET"))
    let postReq = Http1ClientRequest(HttpMethod("POST"), body: Some(Http1MessageBody.bytes(ByteView("x"))))
    @Expect(policy.permits(getReq) && !policy.permits(postReq))
    let clock = ManualClock()
    let cancelled = CancellationSource()
    cancelled.cancel()
    @Expect(!retryBudgetActive(IOOptions(token: cancelled.token), clock))
    @Expect(!retryBudgetActive(IOOptions(deadline: Some(clock.now())), clock))
    let openingEvidence = Http1AttemptEvidence()
    let refusedDial = NetworkIOException(NetworkPhase.TcpConnect, NetworkErrorCode.ConnectRefused, IOErrorKind.Other, 0)
    openingEvidence.record(Http1RequestFailureStage.Assembly, refusedDial)
    @Expect(!retryableHttp1Failure(refusedDial, openingEvidence))
    openingEvidence.confirmAssemblyRetirement()
    @Expect(retryableHttp1Failure(refusedDial, openingEvidence))
    @Expect(!retryableHttp1Failure(Exception("generic"), openingEvidence))
    let postHeadEvidence = Http1AttemptEvidence()
    let headerEof = IOException(IOErrorKind.UnexpectedEof, 0)
    postHeadEvidence.record(Http1RequestFailureStage.ResponseHead, headerEof)
    @Expect(!retryableHttp1Failure(headerEof, postHeadEvidence))
    let resetAfterHead = IOException(IOErrorKind.Other, 0, IOFailureReason.SocketReset)
    let retiredEvidence = Http1AttemptEvidence()
    retiredEvidence.recordWireFailure(resetAfterHead)
    retiredEvidence.confirmExchangeRetirement()
    @Expect(retryableHttp1Failure(resetAfterHead, retiredEvidence))
}

private func canonicalOriginKey(authority: String, secure: Bool): HttpOriginKey {
    let scheme = if (secure) { "https" } else { "http" }
    let parsed = parseHostAuthority(authority, scheme)
    HttpOriginKey(parsed.host, parsed.port, secure)
}

@Test
func routeAndOriginPartitionsIsolateProxyDnsAndRejectInvalidTargets(): Unit {
    @Expect(canonicalOriginKey("Example.COM", true) == canonicalOriginKey("Example.COM:443", true))
    @Expect(canonicalOriginKey("Example.COM", true).hashCode(), canonicalOriginKey("Example.COM:443", true).hashCode())
    @Expect(canonicalOriginKey("Example.COM:8443", true) != canonicalOriginKey("Example.COM:443", true))
    @Expect(canonicalOriginKey("Example.COM", false) == canonicalOriginKey("Example.COM:80", false))
    @Expect(canonicalOriginKey("[2001:DB8::1]", true) == canonicalOriginKey("[2001:DB8::1]:443", true))
    @Expect(canonicalOriginKey("[2001:DB8::1]:8443", true) != canonicalOriginKey("[2001:DB8::1]:443", true))
    let upper = HttpOrigin.parse("HTTPS://EXAMPLE.COM:443/a")
    let lower = HttpOrigin.parse("https://example.com/b")
    @Expect(upper.sameOrigin(lower))
    let _ = @AssertThrows[IllegalArgumentException](HttpProxyEndpoint.hostname("proxy.test", 0u16))
    spawnScoped {
        let dialer = W4PoolDialer()
        let noResolverRoute = HttpRoute(HttpCleartextAssembly(dialer))
        let _ = @AssertThrows[IllegalStateException](noResolverRoute.assemble(HttpOrigin.parse("http://origin.test/")))
        let _ = @AssertThrows[HttpAssemblyException](noResolverRoute.assemble(HttpOrigin.parse("https://origin.test/")))
        @Expect(noResolverRoute.selection(HttpOrigin.parse("https://origin.test/")) == HttpRouteSelection.Refused)
        let originDns = W4StaticResolver(dialer.clock, "unused.test")
        let numericProxy = HttpProxyConfig(HttpProxyEndpoint.address(IPSocketAddress("198.51.100.2", 8080).address, 8080u16))
        dialer.replies = ["HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 6\r\nConnection: close\r\n\r\ndenied"]
        let proxyRoute = HttpRoute(HttpCleartextAssembly(dialer, resolver: Some(originDns)), proxy: Some(numericProxy))
        let client = HttpClient(proxyRoute)
        try {
            match (client.connect("https://origin.test:443/")) {
                case Http1ConnectResult.Refused(resp) =>
                    @Expect(resp.head.status == 407u16 && !resp.isReusable && originDns.calls.load() == 0)
                    resp.close()
                case _ => @Fail("407 CONNECT refusal must stay a non-reusable HTTP response")
            }
            @Expect(client.observationSnapshot().idleConnections, 0)
        } finally { try { client.close() } finally { dialer.engine.shutdown() } }
    }.await()
}

private func verifyObservedReuseExpiryAndPhysicalClose(): Unit {
    let dialer = W4PoolDialer()
    let resolver = W4StaticResolver(dialer.clock, "example.test")
    let sink = NetworkEventBuffer(capacity: 64)
    let trace = NetworkTraceContext("pool-trace")
    let observer = NetworkObserver(sink, trace: Some(trace))
    let reqPolicy = HttpRequestPolicy(observer: Some(observer))
    let poolPolicy = Http1PoolPolicy(reqPolicy, base: Http1PoolPolicy(maximumConnections: 1,
        maximumConnectionsPerOrigin: 1, maximumIdleConnections: 1, idleTimeout: Duration.second))
    let client = HttpClient(HttpRoute(HttpCleartextAssembly(dialer, resolver: Some(resolver))),
        poolPolicy: Some(poolPolicy))
    let _ = @AssertThrows[HttpAssemblyException](
        client.request("http://user@example.test/one", Http1ClientRequest(HttpMethod("GET"))))
    try {
        let authHdr = HttpHeaders.builder().add("Authorization", "Bearer top-secret").build()
        let first = client.request("http://example.test/one", Http1ClientRequest(HttpMethod("GET"), headers: authHdr))
        @Expect(client.observationSnapshot().leasedConnections == 1 && client.observationSnapshot().idleConnections == 0)
        let b1 = Array<Byte>(3, repeat: 0)
        readExactDirect(first, b1)
        @Expect(b1 == "one".toArray() && first.read([0u8]) == 0)
        @Expect(first.release() == Http1Release.Reusable && client.observationSnapshot().idleConnections == 1)
        let second = client.request("http://example.test/two",
            Http1ClientRequest(HttpMethod("GET"), headers: HttpHeaders.builder().add("Connection", "close").build()))
        let b2 = Array<Byte>(3, repeat: 0)
        readExactDirect(second, b2)
        @Expect(b2 == "two".toArray() && second.release() == Http1Release.Discarded)
        @Expect(dialer.dials.load() == 1 && client.observationSnapshot().idleConnections == 0)
        let third = client.request("http://example.test/three", Http1ClientRequest(HttpMethod("GET")))
        let b3 = Array<Byte>(3, repeat: 0)
        readExactDirect(third, b3)
        @Expect(b3 == "one".toArray() && third.release() == Http1Release.Reusable && dialer.dials.load() == 2)
        dialer.time.advance(2 * Duration.second)
        let fourth = client.request("http://example.test/four", Http1ClientRequest(HttpMethod("GET")))
        @Expect(dialer.dials.load(), 3)
        client.close()
        fourth.close()
        let events = sink.drain()
        @Expect(!events.isEmpty())
        for (ev in events) { @Expect(ev.trace.map { t => t.traceId }, Some("pool-trace")) }
    } finally { try { client.close() } finally { dialer.engine.shutdown() } }
}

private func verifyThrowingAndBoundedEventSinks(): Unit {
    let dialer = W4PoolDialer()
    let resolver = W4StaticResolver(dialer.clock, "example.test")
    let throwing = ThrowingReentrantSink()
    let obsA = NetworkObserver(throwing)
    let obsB = NetworkObserver(NetworkEventBuffer(capacity: 1))
    let id1 = obsA.nextProtocolId()
    @Expect(id1 != obsA.nextProtocolId() && obsB.nextProtocolId() == id1)
    let policyA = Http1PoolPolicy(HttpRequestPolicy(observer: Some(obsA)))
    let clientA = HttpClient(HttpRoute(HttpCleartextAssembly(dialer, resolver: Some(resolver))), poolPolicy: Some(policyA))
    throwing.client = Some(clientA)
    let fullBuf = NetworkEventBuffer(capacity: 1)
    let policyB = Http1PoolPolicy(HttpRequestPolicy(maximumRequests: 1, maximumRequestsPerOrigin: 1,
        maximumWaiters: 1, observer: Some(NetworkObserver(fullBuf))),
        base: Http1PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1, maximumIdleConnections: 1))
    let clientB = HttpClient(HttpRoute(HttpCleartextAssembly(dialer, resolver: Some(resolver))), poolPolicy: Some(policyB))
    try {
        let rA = clientA.request("http://example.test/one", Http1ClientRequest(HttpMethod("GET")))
        readExactDirect(rA, Array<Byte>(3, repeat: 0))
        @Expect(rA.release() == Http1Release.Reusable && clientA.observationSnapshot().idleConnections == 1)
        clientA.retire()
        @Expect(clientA.observationSnapshot().idleConnections == 0 && throwing.calls.load() > 0 && throwing.snapshotSamples.load() > 0)
        let held = clientB.request("http://example.test/one", Http1ClientRequest(HttpMethod("GET")))
        let stop = CancellationSource()
        let waiter = spawnScoped {
            @AssertThrows[IOException](clientB.request("http://example.test/two",
                Http1ClientRequest(HttpMethod("GET")), options: IOOptions(token: stop.token))).kind
        }
        while (clientB.requestSnapshot().getOrThrow().queuedRequests == 0) { let _ = spawnScoped { () }.await() }
        stop.cancel()
        @Expect(waiter.await() == IOErrorKind.Cancelled && clientB.requestSnapshot().getOrThrow().queuedRequests == 0)
        @Expect(fullBuf.snapshot().queuedEvents == 1 && fullBuf.snapshot().droppedEvents > 0)
        held.close()
    } finally { try { clientA.close(); clientB.close() } finally { dialer.engine.shutdown() } }
}

@Test
func poolLifecycleSurvivesThrowingReentrantAndFullObservers(): Unit {
    spawnScoped {
        verifyObservedReuseExpiryAndPhysicalClose()
        verifyThrowingAndBoundedEventSinks()
    }.await()
}

private func verifyMeteredClosePreservesHeldAndWakesWaiters(): Unit {
    let dialer = W4PoolDialer()
    let resolver = W4StaticResolver(dialer.clock, "example.test")
    let resPolicy = HttpResourcePolicy(HttpResourceCaps(2, 2, 2), HttpResourceCaps(1, 1, 1),
        HttpResourceCaps(2, 2, 2), 4)
    let group = HttpAdmissionGroup(resPolicy, 2)
    let policy = Http1PoolPolicy(group, base: Http1PoolPolicy(HttpRequestPolicy(maximumRequests: 1,
        maximumRequestsPerOrigin: 1, maximumWaiters: 2)))
    let peerPolicy = Http1PoolPolicy(group, base: Http1PoolPolicy(HttpRequestPolicy(maximumRequests: 1,
        maximumRequestsPerOrigin: 1, maximumWaiters: 1)))
    let client = HttpClient(HttpRoute(HttpCleartextAssembly(dialer, resolver: Some(resolver))), poolPolicy: Some(policy))
    let peerClient = HttpClient(HttpRoute(HttpCleartextAssembly(dialer, resolver: Some(resolver))), poolPolicy: Some(peerPolicy))
    try {
        let held = client.request("http://example.test/one", Http1ClientRequest(HttpMethod("GET")))
        let snap = group.resourceSnapshot().getOrThrow()
        @Expect(snap.total.activeConnections == 1 && snap.total.activeRequests == 1 && snap.origins.size == 1)
        @Expect(@AssertThrows[IOException](
            peerClient.request("http://example.test/cap", Http1ClientRequest(HttpMethod("GET")))).kind, IOErrorKind.Busy)
        let waiter = spawnScoped {
            @AssertThrows[IOException](client.request("http://example.test/waiting", Http1ClientRequest(HttpMethod("GET")))).kind
        }
        while (group.snapshot().waiting == 0 || client.requestSnapshot().getOrThrow().queuedRequests == 0) {
            let _ = spawnScoped { () }.await()
        }
        client.retire()
        @Expect(waiter.await(), IOErrorKind.Closed)
        @Expect(group.resourceSnapshot().getOrThrow().total.activeRequests, 1)
        let body = Array<Byte>(3, repeat: 0)
        readExactDirect(held, body)
        @Expect(body, "one".toArray())
        held.close()
        held.close()
        client.close()
        @Expect(group.resourceSnapshot().getOrThrow().total.activeRequests == 0 && !group.snapshot().isSealed)
    } finally { try { peerClient.close(); client.close() } finally { dialer.engine.shutdown() } }
}

private func verifyStalledDialTransferAndConcurrentExclusiveLeaseClose(): Unit {
    let dialer = W4PoolDialer()
    let entered = W4Gate()
    let unblock = W4Gate()
    dialer.stallOnDial = Some((entered, unblock))
    let group = HttpAdmissionGroup(HttpResourcePolicy(HttpResourceCaps(2, 2, 2), HttpResourceCaps(2, 2, 2),
        HttpResourceCaps(2, 2, 2), 4), 2)
    let policy = Http1PoolPolicy(group, base: Http1PoolPolicy(HttpRequestPolicy(maximumRequests: 1,
        maximumRequestsPerOrigin: 1, maximumWaiters: 2),
        base: Http1PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1, maximumIdleConnections: 1)))
    let client = HttpClient(HttpRoute(HttpCleartextAssembly(dialer)), poolPolicy: Some(policy))
    try {
        let first = spawnScoped {
            try { let r = client.request("http://192.0.2.9/a", Http1ClientRequest(HttpMethod("GET"))); r.close(); false }
            catch (_: Exception) { true }
        }
        @Assert(entered.wait())
        let second = spawnScoped {
            @AssertThrows[IOException](client.request("http://192.0.2.9/b", Http1ClientRequest(HttpMethod("GET")))).kind
        }
        while (group.snapshot().waiting == 0 || client.requestSnapshot().getOrThrow().queuedRequests == 0) {
            let _ = spawnScoped { () }.await()
        }
        let closing = spawnScoped { client.close() }
        @Expect(second.await() == IOErrorKind.Closed && dialer.dials.load() == 1)
        unblock.signal()
        @Expect(first.await())
        closing.await()
    } finally { unblock.signal(); try { client.close() } finally { dialer.engine.shutdown() } }
    let budget = HttpBufferBudget(64u64)
    let lease = budget.reserve(16u64, dialer.clock)
    spawnScoped {
        let c1 = spawnScoped { lease.close(); lease.close() }
        let c2 = spawnScoped { lease.close(); lease.close() }
        c1.await()
        c2.await()
    }.await()
    @Expect(budget.snapshot().reservedBytes, 0u64)
}

@Test
func meteredAdmissionCloseWakesWaitersPreservesHeldLeaseAndSettlesOnce(): Unit {
    spawnScoped {
        verifyMeteredClosePreservesHeldAndWakesWaiters()
        verifyStalledDialTransferAndConcurrentExclusiveLeaseClose()
        let dialer = W4PoolDialer()
        dialer.replies = ["HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: ws\r\n\r\nx"]
        let policy = Http1PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1, maximumIdleConnections: 1)
        let client = HttpClient(HttpRoute(HttpCleartextAssembly(dialer)), poolPolicy: Some(policy))
        try {
            let hdr = HttpHeaders.builder().add("Connection", "Upgrade").add("Upgrade", "ws").build()
            match (client.upgrade("http://192.0.2.10/ws", Http1ClientRequest(HttpMethod("GET"), headers: hdr))) {
                case Http1UpgradeResult.Upgraded(_, _, upgraded, _) =>
                    client.retire()
                    @Expect(client.observationSnapshot().drainingConnections == 1 && !upgraded.isClosed())
                    upgraded.close()
                    upgraded.close()
                    @Expect(client.observationSnapshot().drainingConnections, 0)
                case _ => @Fail("Expected upgraded session")
            }
        } finally { try { client.close() } finally { dialer.engine.shutdown() } }
    }.await()
}

private class SingleUseW4Route <: HttpConnectionAssembly {
    private let wire: MemoryDuplex
    private let used = AtomicBool(false)

    init(wire: MemoryDuplex) { this.wire = wire }

    public prop clock: Clock { get() { wire.clock } }

    public func assemble(_: HttpOrigin, options!: IOOptions): HttpDuplex {
        options.checkActive(clock)
        if (!used.compareAndSwap(false, true)) {
            throw IllegalStateException("Expected a single multiplexed HTTP/2 wire")
        }
        HttpDuplex(wire, wire, wire)
    }
}

private func serveSlowAndFortySiblings(server: Http2Connection, exhausted: W4Gate, holdSlow: W4Gate): Int64 {
    var siblings = 0
    var slowStream: ?Http2Stream = None
    for (_ in 0..41) {
        let stream = server.acceptRequest()
        let path = stream.request.getOrThrow().path
        if (path == "/large-stall") {
            server.sendResponseHead(stream, 200)
            let writer = stream.output()
            let chunk = Array<Byte>(16384, repeat: b'a')
            for (_ in 0..3) { writeAllDirect(writer, ByteView(chunk)) }
            writeAllDirect(writer, ByteView(Array<Byte>(16383, repeat: b'a')))
            slowStream = Some(stream)
            exhausted.signal()
        } else {
            server.sendResponseHead(stream, 200)
            let _ = stream.output().write(ByteView("ok"), options: IOOptions())
            stream.endLocalStream()
            siblings++
        }
    }
    let _ = holdSlow.wait()
    if (let Some(stalled) <- slowStream) { stalled.abort() }
    siblings
}

private func drainFortySiblingsAdvancingClock(client: Http2Client, clock: ManualClock,
    timedOut: AtomicBool): Bool {
    var expiredDuringSiblings = false
    for (_ in 0..40) {
        let sib = client.openRequest("http://example.com/small", "GET", endStreamOnHeaders: true)
        @Expect(sib.awaitResponse().status, 200)
        let body = Array<Byte>(2, repeat: 0)
        readExactDirect(sib.reader(), body)
        @Expect(body == "ok".toArray() && sib.reader().read([0u8], options: IOOptions()) == 0)
        sib.close()
        clock.advance(10 * Duration.millisecond)
        if (timedOut.load()) { expiredDuringSiblings = true }
    }
    expiredDuringSiblings
}

@Test
func http2PerStreamReadDeadlineExpiresIndependentlyOfFortySiblings(): Unit {
    spawnScoped {
        let clock = ManualClock()
        let (cliWire, srvWire) = MemoryDuplex.pair(capacity: 131072, clock: clock)
        let exhausted = W4Gate()
        let holdSlow = W4Gate()
        let server = Http2Connection.server(HttpDuplex(srvWire, srvWire, srvWire))
        let client = Http2Client(HttpRoute(SingleUseW4Route(cliWire)))
        server.start()
        let serving = spawnScoped { serveSlowAndFortySiblings(server, exhausted, holdSlow) }
        try {
            let slow = client.openRequest("http://example.com/large-stall", "GET", endStreamOnHeaders: true)
            let _ = slow.awaitResponse()
            @Assert(exhausted.wait())
            readExactDirect(slow.reader(), Array<Byte>(65535, repeat: 0))
            let timedOut = AtomicBool(false)
            let waiting = spawnScoped {
                let err = @AssertThrows[IOException](slow.reader().read([0u8],
                    options: IOOptions().withTimeout(250 * Duration.millisecond, clock)))
                timedOut.store(err.kind == IOErrorKind.TimedOut)
                err.kind
            }
            while (clock.pending == 0) { let _ = spawnScoped { () }.await() }
            let expiredDuringSiblings = drainFortySiblingsAdvancingClock(client, clock, timedOut)
            @Expect(waiting.await() == IOErrorKind.TimedOut && expiredDuringSiblings)
            slow.abort()
            holdSlow.signal()
            @Expect(serving.await(), 40)
        } finally {
            holdSlow.signal()
            try { client.close() } finally { try { server.abort(); server.finish() } finally { cliWire.abort(); srvWire.abort() } }
        }
    }.await()
}
