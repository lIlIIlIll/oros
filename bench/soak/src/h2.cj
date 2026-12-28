package oros_network_soak

import oros.concurrent.{CancellationSource, spawnScoped}
import oros.http.{Http2Client, Http2PoolPolicy, Http2Stream, HttpCleartextAssembly, HttpRoute}
import oros.http.secure.Http2TlsConnector
import oros.http.sse.{SseHttp2Session, SseSessionPolicy}
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.net.Resolver
import oros.time.Clock
import oros.tls.{TlsClientContext, TlsProvider, TlsServerContext}
import oros_awslc.openAwsLcProvider
import oros_linux.net.LinuxNetworkEngine
import std.collection.ArrayList
import std.net.IPSocketAddress
import std.sync.{AtomicBool, AtomicInt64}

private const H2_SOAK_HOST: String = "example.com"
private const H2_SSE_READ_BUFFER_BYTES: Int64 = 64
private let H2_CYCLE_DEADLINE: Duration = 20 * Duration.second
private const H2_SSE_EVENTS_BEFORE_SIBLING: Int64 = 2
private const H2_SSE_EVENTS_AFTER_SIBLING: Int64 = 2
private const H2_RECONNECT_PERIOD: Int64 = 4

private class LoopbackExampleResolver <: Resolver {
    private let clockSource: Clock

    init(clock: Clock) {
        this.clockSource = clock
    }

    public prop clock: Clock { get() { clockSource } }

    public func resolve(host: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        options.checkActive(clockSource)
        if (host != H2_SOAK_HOST) {
            throw IllegalArgumentException("h2 soak: unexpected resolver host: ${host}")
        }
        [IPSocketAddress("127.0.0.1", port)]
    }
}

private func requireH2(condition: Bool, detail: String): Unit {
    if (!condition) {
        throw IllegalStateException("h2 soak: ${detail}")
    }
}

private func readStreamText(stream: Http2Stream, options: IOOptions): String {
    let body = stream.reader()
    let scratch = Array<Byte>(256, repeat: 0u8)
    let out = ArrayList<Byte>()
    while (true) {
        let count = body.read(scratch, options: options)
        if (count == 0) { break }
        requireH2(count > 0 && count <= scratch.size, "invalid stream read count: ${count}")
        for (i in 0..count) { out.add(scratch[i]) }
    }
    String.fromUtf8(out.toArray())
}

private func fetchText(client: Http2Client, url: String, options: IOOptions, what: String): String {
    let stream = client.openRequest(url, "GET", endStreamOnHeaders: true, options: options)
    try {
        let head = stream.awaitResponse(options: options)
        requireH2(head.status == 200, "${what} expected status 200, got ${head.status}")
        readStreamText(stream, options)
    } finally {
        stream.close(options: options)
    }
}

private func expectSseEvent(session: SseHttp2Session, expectedId: Int64, cycle: Int64, what: String): Unit {
    let event = match (session.nextEvent()) {
        case Some(value) => value
        case None => throw IllegalStateException("h2 soak: SSE stream ended early during ${what}")
    }
    let expectedIdText = expectedId.toString()
    let expectedData = "event-${cycle}-${expectedId}"
    requireH2(event.lastEventId == expectedIdText,
        "${what} expected id=${expectedIdText}, got ${event.lastEventId}")
    requireH2(session.lastEventId == expectedIdText,
        "${what} session cursor mismatch: ${session.lastEventId}")
    requireH2(event.data == expectedData,
        "${what} expected data=${expectedData}, got ${event.data}")
}

private func assertClientDrained(client: Http2Client, label: String): Unit {
    let snap = client.observationSnapshot()
    requireH2(client.isClosed(), "${label} client still reports open")
    requireH2(snap.connecting == 0, "${label} connecting=${snap.connecting}")
    requireH2(snap.reusable == 0, "${label} reusable=${snap.reusable}")
    requireH2(snap.draining == 0, "${label} draining=${snap.draining}")
    requireH2(snap.quarantined == 0, "${label} quarantined=${snap.quarantined}")
    requireH2(snap.streamLeases == 0, "${label} streamLeases=${snap.streamLeases}")
    requireH2(snap.waiting == 0, "${label} waiting=${snap.waiting}")
}

public class H2Load {
    private let net: LinuxNetworkEngine
    private let provider: TlsProvider
    private let clientContext: TlsClientContext
    private let serverContext: TlsServerContext
    private let resolver: LoopbackExampleResolver
    private let peer: H2LoopbackPeer
    private let baseUrl: String
    private var client: Http2Client
    private let closedFlag = AtomicBool(false)

    private let requestCount = AtomicInt64(0)
    private let eventCount = AtomicInt64(0)
    private let reconnectCount = AtomicInt64(0)
    private let cancelCount = AtomicInt64(0)
    private let clientSpawned = AtomicInt64(0)
    private let clientJoined = AtomicInt64(0)
    let retiredClients = ReleasedOwners()

    public init(net: LinuxNetworkEngine, ca: String, cert: String, key: String) {
        this.net = net
        let prov = openAwsLcProvider()
        var sCtx: ?TlsServerContext = None
        var startedPeer: ?H2LoopbackPeer = None
        try {
            let cCtx = buildH2ClientContext(prov, ca)
            let serverCtx = buildH2ServerContext(prov, cert, key)
            sCtx = Some(serverCtx)
            let res = LoopbackExampleResolver(net.clock)
            let loopback = H2LoopbackPeer(net, prov, serverCtx)
            startedPeer = Some(loopback)
            let secure = Http2TlsConnector(prov, cCtx, net, resolver: Some(res))
            let route = HttpRoute(HttpCleartextAssembly(net, resolver: Some(res)), secureHttp2: Some(secure))
            let policy = Http2PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1)

            this.provider = prov
            this.clientContext = cCtx
            this.serverContext = serverCtx
            this.resolver = res
            this.peer = loopback
            this.baseUrl = "https://${H2_SOAK_HOST}:${loopback.port}"
            this.client = Http2Client(route, policy: policy)
        } catch (e: Exception) {
            cleanupPartialInit(startedPeer, sCtx, prov)
            throw e
        } catch (e: Error) {
            cleanupPartialInit(startedPeer, sCtx, prov)
            throw e
        }
    }

    private static func cleanupPartialInit(startedPeer: ?H2LoopbackPeer, sCtx: ?TlsServerContext,
        prov: TlsProvider): Unit {
        try {
            if (let Some(p) <- startedPeer) { p.close() }
        } finally {
            try {
                if (let Some(sc) <- sCtx) { sc.identity.privateKey.close() }
            } finally {
                prov.close()
            }
        }
    }

    public prop requests: Int64 { get() { requestCount.load() } }
    public prop events: Int64 { get() { eventCount.load() } }
    public prop reconnects: Int64 { get() { reconnectCount.load() } }
    public prop cancellations: Int64 { get() { cancelCount.load() } }
    public prop spawned: Int64 { get() { clientSpawned.load() + peer.spawned } }
    public prop joined: Int64 { get() { clientJoined.load() + peer.joined } }

    public prop acceptedConnections: Int64 { get() { peer.acceptedConnections } }
    public prop activeServerConnections: Int64 { get() { peer.activeConnections } }
    public prop streamResetsObserved: Int64 { get() { peer.streamResetsObserved } }

    private func newClient(): Http2Client {
        let secure = Http2TlsConnector(provider, clientContext, net, resolver: Some(resolver))
        let route = HttpRoute(HttpCleartextAssembly(net, resolver: Some(resolver)), secureHttp2: Some(secure))
        Http2Client(route, policy: Http2PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1))
    }

    public func cycle(index: Int64): Int64 {
        requireH2(!closedFlag.load(), "cycle called after close")
        requireH2(index >= 0, "cycle index must be >= 0")

        let options = IOOptions(deadline: Some(net.clock.now() + H2_CYCLE_DEADLINE))
        let currentClient = client
        var maxLatencyNs: Int64 = 0

        runMuxStage(currentClient, index, options)
        let resetNs = runSseResetStage(currentClient, index, options)
        if (resetNs > maxLatencyNs) { maxLatencyNs = resetNs }

        if (index % H2_RECONNECT_PERIOD == 0) {
            let cancelNs = runReconnectStage(currentClient, index, options)
            if (cancelNs > maxLatencyNs) { maxLatencyNs = cancelNs }
        }
        maxLatencyNs
    }

    private func runMuxStage(currentClient: Http2Client, index: Int64, options: IOOptions): Unit {
        let urlA = "${baseUrl}/mux/a?c=${index}"
        let urlB = "${baseUrl}/mux/b?c=${index}"
        clientSpawned.fetchAdd(1)
        let taskA = spawnScoped { fetchText(currentClient, urlA, options, "mux-a") }
        clientSpawned.fetchAdd(1)
        let taskB = spawnScoped { fetchText(currentClient, urlB, options, "mux-b") }

        var bodyB = ""
        let bodyA = try {
            taskA.await()
        } finally {
            clientJoined.fetchAdd(1)
            try {
                bodyB = taskB.await()
            } finally { clientJoined.fetchAdd(1) }
        }

        requireH2(bodyA == "mux-a-${index}", "unexpected mux-a body: ${bodyA}")
        requireH2(bodyB == "mux-b-${index}", "unexpected mux-b body: ${bodyB}")
        requireH2(bodyA != bodyB, "multiplexed responses were not distinct")
        requestCount.fetchAdd(2)

        let muxSnap = currentClient.observationSnapshot()
        requireH2(muxSnap.reusable == 1 && muxSnap.streamLeases == 0,
            "multiplexed exchange did not leave one idle connection")
    }

    private func runSseResetStage(currentClient: Http2Client, index: Int64, options: IOOptions): Int64 {
        let resetsBefore = peer.streamResetsObserved
        let sseWire = currentClient.openRequest(
            "${baseUrl}/events?c=${index}",
            "GET",
            regular: SseHttp2Session.resumeFields(),
            endStreamOnHeaders: true,
            options: options
        )
        let session = SseHttp2Session.attach(
            sseWire,
            readBufferBytes: H2_SSE_READ_BUFFER_BYTES,
            policy: SseSessionPolicy(maximumDuration: H2_CYCLE_DEADLINE),
            options: options
        )
        requestCount.fetchAdd(1)
        var nextId: Int64 = 1
        var resetNs: Int64 = 0
        try {
            for (_ in 0..H2_SSE_EVENTS_BEFORE_SIBLING) {
                expectSseEvent(session, nextId, index, "sse-before-sibling")
                nextId += 1
            }
            requireH2(session.status == 200, "SSE status was not 200")
            requireH2(
                session.responseHeaders.getOrThrow().first("content-type") == Some("text/event-stream"),
                "SSE content-type was not text/event-stream"
            )

            let siblingBody = fetchText(currentClient, "${baseUrl}/sibling?c=${index}", options, "sse-sibling")
            requireH2(siblingBody == "sibling-${index}", "unexpected sibling body: ${siblingBody}")
            requestCount.fetchAdd(1)

            for (_ in 0..H2_SSE_EVENTS_AFTER_SIBLING) {
                expectSseEvent(session, nextId, index, "sse-after-sibling")
                nextId += 1
            }
            requireH2(!sseWire.isClosed(), "sibling completion closed the SSE stream")
        } finally {
            let resetStart = net.clock.now()
            session.close(options: options)
            peer.awaitStreamReset(resetsBefore, options)
            resetNs = (net.clock.now() - resetStart).toNanoseconds()
        }
        eventCount.fetchAdd(H2_SSE_EVENTS_BEFORE_SIBLING + H2_SSE_EVENTS_AFTER_SIBLING)
        cancelCount.fetchAdd(1)
        requireH2(sseWire.isClosed(), "SSE stream lease survived session.close")
        let sseSnap = currentClient.observationSnapshot()
        requireH2(sseSnap.reusable == 1 && sseSnap.streamLeases == 0,
            "SSE reset did not leave one clean reusable connection")
        resetNs
    }

    private func runReconnectStage(currentClient: Http2Client, index: Int64, options: IOOptions): Int64 {
        let acceptedBefore = peer.acceptedConnections
        let stallsBefore = peer.stallArrivals
        let cancelSource = CancellationSource()
        let cancelOpts = IOOptions(token: cancelSource.token, deadline: options.deadline)

        clientSpawned.fetchAdd(1)
        let stallTask = spawnScoped {
            try {
                let stream = currentClient.openRequest(
                    "${baseUrl}/stall?c=${index}",
                    "GET",
                    endStreamOnHeaders: true,
                    options: cancelOpts
                )
                try {
                    let _ = stream.awaitResponse(options: cancelOpts)
                    let _ = readStreamText(stream, cancelOpts)
                    false
                } finally {
                    stream.close(options: IOOptions(deadline: options.deadline))
                }
            } catch (e: IOException) {
                if (e.kind == IOErrorKind.Cancelled && cancelSource.token.isCancellationRequested) {
                    return true
                }
                throw e
            }
        }

        peer.awaitStallArrival(stallsBefore, options)
        let cancelStart = net.clock.now()
        cancelSource.cancel()
        let wasCancelled = try {
            stallTask.await()
        } finally {
            peer.releaseStall()
            clientJoined.fetchAdd(1)
        }
        currentClient.close(options: options)
        let cancelNs = (net.clock.now() - cancelStart).toNanoseconds()
        requireH2(wasCancelled, "stalled stream did not terminate with IOErrorKind.Cancelled")
        assertClientDrained(currentClient, "retired-reconnect")
        retiredClients.observe(currentClient)

        let replacement = newClient()
        this.client = replacement
        let probeBody = fetchText(replacement, "${baseUrl}/probe?c=${index}", options, "reconnect-probe")
        requireH2(probeBody == "probe-${index}", "unexpected reconnect probe body: ${probeBody}")
        requestCount.fetchAdd(1)
        requireH2(peer.acceptedConnections > acceptedBefore,
            "reconnect did not establish a new authenticated TLS+H2 connection")
        let postSnap = replacement.observationSnapshot()
        requireH2(postSnap.reusable == 1 && postSnap.streamLeases == 0,
            "reconnect probe did not leave one reusable connection")
        reconnectCount.fetchAdd(1)
        cancelNs
    }

    public func close(): Unit {
        if (closedFlag.swap(true)) { return }
        let closeOpts = IOOptions(deadline: Some(net.clock.now() + 10 * Duration.second))
        try {
            client.close(options: closeOpts)
            assertClientDrained(client, "close")
        } finally {
            try {
                peer.close()
            } finally {
                try {
                    serverContext.identity.privateKey.close()
                } finally {
                    provider.close()
                }
            }
        }
        let s = spawned
        let j = joined
        requireH2(j == s, "task leak on close: spawned=${s} joined=${j}")
    }
}
