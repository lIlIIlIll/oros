package oros.http

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.spawnScoped
@When[test]
import oros.io.{AdmittedRequest, AttachedProvider, CapabilitySet, Completion, DirectMemoryStream, EngineLimits,
    IOErrorKind, IOException, IOOptions, ProviderBinding, ProviderEngine, ProviderHost, ProviderStreamRetirement}
@When[test]
import oros.net.{Resolver, TcpConnection, TcpDialer}
@When[test]
import oros.testing.ManualClock
@When[test]
import oros.time.Clock
@When[test]
import std.collection.ArrayList
@When[test]
import std.net.IPSocketAddress
@When[test]
import std.sync.{AtomicInt64, Monitor}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private class H1ResourceStream <: ProviderBinding & AttachedProvider {
    private let inbound = ByteView("HTTP/1.1 204 No Content\r\n\r\n")
    private var offset: Int64 = 0
    private var host: ?ProviderHost = None
    private let written = DirectMemoryStream()
    let closes = AtomicInt64(0)

    public func attach(host: ProviderHost): AttachedProvider {
        this.host = host
        this
    }

    public func invoke(call: AdmittedRequest): Unit {
        let result = match (call.request) {
            case ReadSeq(destination, capacity) =>
                let count = min(capacity, inbound.size - offset)
                for (index in 0..count) { destination[index] = inbound[offset + index] }
                offset += count
                Completion(0, transferred: count, value: count)
            case WriteSeq(source) =>
                let count = written.write(source)
                Completion(0, transferred: count, value: count)
            case Close =>
                closes.fetchAdd(1)
                Completion(0)
            case _ => throw IllegalStateException("unexpected H1 resource test stream operation")
        }
        host.getOrThrow().publish(call.admission, result, true)
    }

    public func shutdown(): Unit {
        (host.getOrThrow() as ProviderStreamRetirement).getOrThrow().confirmStreamEndpointReleased()
    }
}

@When[test]
private class H1ResourceDialer <: TcpDialer & Resolver {
    private let engine: ProviderEngine
    private let time: ManualClock
    private let gate = Monitor()
    private let streams = ArrayList<H1ResourceStream>()
    let dials = AtomicInt64(0)

    init(engine: ProviderEngine, time: ManualClock) {
        this.engine = engine
        this.time = time
    }

    public prop clock: Clock { get() { time } }

    public func resolve(_: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        options.checkActive(clock)
        [IPSocketAddress("192.0.2.40", port)]
    }

    public func connect(peer: IPSocketAddress, options!: IOOptions): TcpConnection {
        options.checkActive(clock)
        let provider = H1ResourceStream()
        let views = engine.bindStream(provider, CapabilitySet(CapabilitySet.StreamDuplexOperations, 4096, 4096))
        synchronized(gate) { streams.add(provider) }
        dials.fetchAdd(1)
        TcpConnection(peer, peer, views)
    }

    func closes(index: Int64): Int64 { synchronized(gate) { streams[index].closes.load() } }
}

@When[test]
private func h1MeteredPolicy(group: HttpAdmissionGroup, maximumConnections: Int64): Http1PoolPolicy {
    let physical = Http1PoolPolicy(maximumConnections: maximumConnections,
        maximumConnectionsPerOrigin: maximumConnections, maximumIdleConnections: maximumConnections,
        maximumWaiters: 0, idleTimeout: 5 * Duration.second)
    let requests = HttpRequestPolicy(maximumRequests: 8, maximumRequestsPerOrigin: 8,
        maximumOwners: 8, maximumWaiters: 0)
    Http1PoolPolicy(group, base: Http1PoolPolicy(requests, base: physical))
}

@When[test]
private func h1MeteredGroup(connectionCaps: HttpResourceCaps, maximumOwners!: Int64): HttpAdmissionGroup {
    let requests = HttpResourceCaps(8, 8, 8)
    HttpAdmissionGroup(HttpResourcePolicy(connectionCaps, requests, requests, maximumOwners), 0)
}

@When[test]
private func h1Request(client: HttpClient, host: String): Http1Response {
    client.request("http://${host}/", Http1ClientRequest(HttpMethod("GET")))
}

@When[test]
@Test
func h1ReclaimsStaleIdleAcrossDirectAndProxyRoutesBeforeSharedConnectionLimit(): Unit {
    spawnScoped {
        let time = ManualClock()
        // Both initial connections must fit, but a third cannot bind before retirement.
        let engine = ProviderEngine(EngineLimits(4096, 8, 2), time)
        let dialer = H1ResourceDialer(engine, time)
        let group = h1MeteredGroup(HttpResourceCaps(2, 2, 1), maximumOwners: 8)
        let raw = HttpCleartextAssembly(dialer, resolver: Some<Resolver>(dialer))
        let proxy = HttpProxyConfig(HttpProxyEndpoint.hostname("proxy.example", 3128u16),
            noProxy: NoProxyPolicy(["alpha.example", "gamma.example"]))
        let route = HttpRoute(raw, proxy: Some(proxy), proxyTransport: Some(raw))
        let client = HttpClient(route, poolPolicy: Some(h1MeteredPolicy(group, 3)))
        try {
            let alpha = h1Request(client, "alpha.example")
            time.advance(10 * Duration.second)
            let beta = h1Request(client, "beta.example")
            @Expect(beta.release() == Http1Release.Reusable)
            time.advance(6 * Duration.second)
            @Expect(alpha.release() == Http1Release.Reusable)

            let gamma = h1Request(client, "gamma.example")
            @Expect(dialer.dials.load(), 3)
            @Expect(dialer.closes(0), 0)
            @Expect(dialer.closes(1), 1)
            @Expect(dialer.closes(2), 0)
            let snapshot = group.resourceSnapshot().getOrThrow()
            @Expect(snapshot.total.activeConnections == 2 && snapshot.total.reservedConnections == 0)
            var alphaDirect = false
            var betaProxy = false
            var gammaDirect = false
            for (row in snapshot.routes) {
                if (row.origin == "http://alpha.example:80" && row.proxy.isNone()) {
                    alphaDirect = row.counts.activeConnections == 1
                }
                if (row.origin == "http://beta.example:80" && row.proxy == Some("proxy.example:3128")) {
                    betaProxy = true
                }
                if (row.origin == "http://gamma.example:80" && row.proxy.isNone()) {
                    gammaDirect = row.counts.activeConnections == 1
                }
            }
            @Expect(alphaDirect && !betaProxy && gammaDirect)
            @Expect(gamma.release() == Http1Release.Reusable)
        } finally {
            try { client.close() } finally { engine.shutdown() }
        }
    }.await()
}

@When[test]
@Test
func h1CannotEvictAnotherPoolsIdleConnectionToCreateAnOwnerRow(): Unit {
    spawnScoped {
        let time = ManualClock()
        let engine = ProviderEngine(EngineLimits(4096, 8, 1), time)
        let dialer = H1ResourceDialer(engine, time)
        let group = h1MeteredGroup(HttpResourceCaps(2, 2, 2), maximumOwners: 1)
        let raw = HttpCleartextAssembly(dialer, resolver: Some<Resolver>(dialer))
        let policy = h1MeteredPolicy(group, 1)
        let alphaClient = HttpClient(HttpRoute(raw), poolPolicy: Some(policy))
        let betaClient = HttpClient(HttpRoute(raw), poolPolicy: Some(policy))
        try {
            let alpha = h1Request(alphaClient, "alpha.example")
            @Expect(alpha.release() == Http1Release.Reusable)
            let blocked = @AssertThrows[IOException](h1Request(betaClient, "beta.example"))
            @Expect(blocked.kind == IOErrorKind.Busy && dialer.dials.load() == 1)

            alphaClient.close()
            @Expect(dialer.closes(0), 1)
            let beta = h1Request(betaClient, "beta.example")
            @Expect(dialer.dials.load(), 2)
            @Expect(beta.release() == Http1Release.Reusable)
            betaClient.close()
            @Expect(group.resourceSnapshot().getOrThrow().routes.isEmpty())
        } finally {
            try {
                try { alphaClient.close() } finally { betaClient.close() }
            } finally { engine.shutdown() }
        }
    }.await()
}
