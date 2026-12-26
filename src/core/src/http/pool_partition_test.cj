/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/internal/http1/{connection_pool,pool_key}_test.cj and src/internal/connector/route_test.cj.
 * Check the actual Oros pool and physical openings. The test binding observes
 * security selection, not TLS protocol or certificate verification. */
package oros.http

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.io.{AdmittedRequest, AttachedProvider, CapabilitySet, Completion, DirectMemoryStream, EngineLimits,
    IOErrorKind, IOException, IOOptions, ProviderBinding, ProviderEngine, ProviderHost, ProviderStreamRetirement}
import oros.net.{Resolver, TcpConnection, TcpDialer}
import oros.testing.ManualClock
import oros.time.Clock
import std.collection.ArrayList
import std.net.IPSocketAddress
import std.sync.AtomicInt64
import std.unittest.*
import std.unittest.testmacro.*

// One response per read. A CONNECT must be consumed separately from the
// following origin response; never send origin bytes as tunnel-prefetch data.
private class PartitionWire <: ProviderBinding & AttachedProvider {
    private var host: ?ProviderHost = None
    private var firstRead = true
    let sent = DirectMemoryStream()
    let closes = AtomicInt64(0)

    public func attach(owner: ProviderHost): AttachedProvider { host = Some(owner); this }
    public func invoke(call: AdmittedRequest): Unit {
        let result = match (call.request) {
            case ReadSeq(buffer, capacity) =>
                let tunnel = firstRead && String.fromUtf8(sent.toArray()).startsWith("CONNECT ")
                firstRead = false
                let head = if (tunnel) { "HTTP/1.1 200 OK\r\n\r\n" } else { "HTTP/1.1 204 No Content\r\n\r\n" }
                if (capacity < head.size) { throw IllegalStateException("Response head does not fit") }
                ByteView(head).copyTo(buffer)
                Completion(0, transferred: head.size, value: head.size)
            case WriteSeq(bytes) =>
                let count = sent.write(bytes)
                Completion(0, transferred: count, value: count)
            case Close => closes.fetchAdd(1); Completion(0)
            case _ => throw IllegalStateException("Unexpected route operation")
        }
        host.getOrThrow().publish(call.admission, result, true)
    }
    public func shutdown(): Unit {
        let owner = (host.getOrThrow() as ProviderStreamRetirement) ?? throw IllegalStateException("Missing owner")
        owner.confirmStreamEndpointReleased()
    }
}

private class PartitionResolver <: Resolver {
    PartitionResolver(private let time: Clock, private let name: String, private let address: String) {}
    public prop clock: Clock { get() { time } }
    let queries = AtomicInt64(0)
    public func resolve(host: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        options.checkActive(clock)
        if (host != name) { throw IllegalStateException("Wrong DNS leg: ${host}") }
        queries.fetchAdd(1)
        [IPSocketAddress(address, port)]
    }
}

private class PartitionDialer <: TcpDialer {
    let time = ManualClock()
    let engine = ProviderEngine(EngineLimits(16384, 8, 4), time)
    let peers = ArrayList<IPSocketAddress>()
    let wires = ArrayList<PartitionWire>()
    var rejectNext = false
    public prop clock: Clock { get() { time } }
    public func connect(peer: IPSocketAddress, options!: IOOptions): TcpConnection {
        options.checkActive(clock)
        peers.add(peer)
        if (rejectNext) {
            rejectNext = false
            throw IOException(IOErrorKind.Other, 0, nativeStatus: 111)
        }
        let wire = PartitionWire()
        wires.add(wire)
        let caps = CapabilitySet(CapabilitySet.StreamDuplexOperations, 64, 4096)
        TcpConnection(peer, peer, engine.bindStream(wire, caps))
    }
}

private func partitionPolicy(limit: Int64): Http1PoolPolicy {
    Http1PoolPolicy(maximumConnections: limit, maximumConnectionsPerOrigin: 1,
        maximumIdleConnections: limit, maximumWaiters: 0)
}

private func partitionGet(client: HttpClient, url: String): Http1Response {
    client.request(url, Http1ClientRequest(HttpMethod("GET")))
}

@Test
func closingAnOldResponseCannotReleaseTheNextResponse(): Unit {
    spawnScoped {
        let dialer = PartitionDialer()
        let client = HttpClient(HttpRoute(HttpCleartextAssembly(dialer)), poolPolicy: Some(partitionPolicy(1)))
        let url = "http://192.0.2.1/"
        try {
            let first = partitionGet(client, url)
            @Expect(first.release() == Http1Release.Reusable)
            let second = partitionGet(client, url)
            @Expect(!refEq(first, second))
            first.close()
            @AssertThrows[IllegalStateException](first.release())
            let held = client.observationSnapshot()
            @Expect(held.leasedConnections == 1 && held.idleConnections == 0)
            @Expect(second.release() == Http1Release.Reusable)
            @Expect(client.observationSnapshot().idleConnections, 1)
            @Expect(dialer.peers.size, 1)
        } finally { try { client.close() } finally { dialer.engine.shutdown() } }
        @Expect(dialer.wires[0].closes.load(), 1)
    }.await()
}

// A duplicate public release stops at the response. Replay the actual checkout
// separately to exercise the pool's generation check against a live successor.
@Test
func staleReturnCannotReleaseTheNextPhysicalClaim(): Unit {
    spawnScoped {
        let dialer = PartitionDialer()
        let pool = Http1ClientPool(HttpRoute(HttpCleartextAssembly(dialer)), HttpLimits(), 8192,
            Some(partitionPolicy(1)))
        let origin = HttpOrigin.parse("http://192.0.2.1/")
        let options = IOOptions()
        try {
            pool.withResolverEpoch(origin, { epoch =>
                let first = pool.acquire(origin, epoch, options, None, None)
                @Assert(first.returnToPool(options))
                let second = pool.acquire(origin, epoch, options, None, None)
                try {
                    @Expect(!refEq(first, second) && refEq(first.connection, second.connection))
                    @Expect(!first.returnToPool(options))
                    let held = pool.observationSnapshot()
                    @Expect(held.leasedConnections == 1 && held.idleConnections == 0)
                    second.authorizeDelivery(options)
                } finally { @Expect(second.returnToPool(options)) }
                @Expect(pool.observationSnapshot().idleConnections, 1)
                @Expect(dialer.peers.size, 1)
                ()
            })
        } finally { try { pool.close(options) } finally { dialer.engine.shutdown() } }
        @Expect(dialer.wires[0].closes.load(), 1)
    }.await()
}

@Test
func failedPhysicalOpeningRestoresTheOnlyReservation(): Unit {
    spawnScoped {
        let dialer = PartitionDialer()
        let client = HttpClient(HttpRoute(HttpCleartextAssembly(dialer)), poolPolicy: Some(partitionPolicy(1)))
        let url = "http://192.0.2.1/"
        try {
            dialer.rejectNext = true
            let refused = @AssertThrows[IOException](partitionGet(client, url))
            @Expect(refused.nativeStatus, 111)
            let after = client.observationSnapshot()
            @Expect(after.connectingConnections + after.leasedConnections + after.idleConnections, 0)
            @Expect(after.drainingConnections + after.queuedRequests, 0)
            let replacement = partitionGet(client, url)
            @Expect(replacement.head.status, 204)
            replacement.abort()
            @Expect(dialer.peers.size, 2)
            @Expect(dialer.wires[0].closes.load(), 1)
            let end = client.observationSnapshot()
            @Expect(end.connectingConnections + end.leasedConnections + end.idleConnections + end.drainingConnections, 0)
        } finally { try { client.close() } finally { dialer.engine.shutdown() } }
    }.await()
}

private class PartitionSecurity {
    let pin = HttpClientSecurityPins().reserve()
    let authenticated = ArrayList<String>()
    func prepare(version: UInt64): HttpClientSecurityBinding {
        HttpClientSecurityBinding(HttpClientSecurityRole.Http1, version, pin, pin.release, {
            origin, wire, start, _, _ =>
                pin.requireActive()
                start.requireOpen()
                authenticated.add(origin.authority)
                HttpAuthenticatedSelection.Http1(wire)
        })
    }
}

private func usePartition(client: HttpClient, url: String): Unit {
    let response = partitionGet(client, url)
    @Expect(response.head.status, 204)
    @Expect(response.release() == Http1Release.Reusable)
}

@Test
func changingOneOriginCoordinateOpensANewWireEvenAtTheSameProxy(): Unit {
    spawnScoped {
        let dialer = PartitionDialer()
        let proxy = PartitionResolver(dialer.clock, "proxy.test", "192.0.2.20")
        let config = HttpProxyConfig(HttpProxyEndpoint.hostname("proxy.test", 8080))
        let raw = HttpCleartextAssembly(dialer, resolver: Some<Resolver>(proxy))
        let security = PartitionSecurity()
        let client = HttpClient(HttpRoute(raw, proxy: Some(config)), security.prepare(1u64),
            poolPolicy: Some(partitionPolicy(4)))
        try {
            let urls = ["https://origin.test/", "https://other.test/", "https://origin.test:8443/",
                "http://origin.test:443/"]
            for (_ in 0..2) {
                for (url in urls) { usePartition(client, url) }
            }
            @Expect(proxy.queries.load(), 4)
            @Assert(dialer.wires.size, 4)
            for (peer in dialer.peers) { @Expect(peer, IPSocketAddress("192.0.2.20", 8080)) }
            let targets = ["origin.test:443", "other.test:443", "origin.test:8443"]
            for (i in 0..targets.size) {
                let request = String.fromUtf8(dialer.wires[i].sent.toArray())
                @Expect(request.startsWith("CONNECT ${targets[i]} HTTP/1.1\r\n"))
            }
            @Expect(security.authenticated.toArray(), ["origin.test", "other.test", "origin.test:8443"])
            let plain = String.fromUtf8(dialer.wires[3].sent.toArray())
            @Expect(plain.startsWith("GET http://origin.test:443/ HTTP/1.1\r\n"))
        } finally { try { client.close() } finally { dialer.engine.shutdown() } }
        @Expect(security.pin.isReturned)
        for (wire in dialer.wires) { @Expect(wire.closes.load(), 1) }
    }.await()
}

@Test
func proxyDnsAndSecurityChangesRetireOnlyMatchingIdleWires(): Unit {
    spawnScoped {
        let dialer = PartitionDialer()
        let direct = PartitionResolver(dialer.clock, "direct.test", "192.0.2.10")
        let proxy = PartitionResolver(dialer.clock, "proxy.test", "192.0.2.20")
        let config = HttpProxyConfig(HttpProxyEndpoint.hostname("proxy.test", 8080),
            noProxy: NoProxyPolicy(["direct.test"]))
        let raw = HttpCleartextAssembly(dialer, resolver: Some<Resolver>(direct))
        let via = HttpCleartextAssembly(dialer, resolver: Some<Resolver>(proxy))
        let route = HttpRoute(raw, proxy: Some(config), proxyTransport: Some(via))
        let old = PartitionSecurity()
        let next = PartitionSecurity()
        let client = HttpClient(route, old.prepare(1u64), poolPolicy: Some(partitionPolicy(3)))
        try {
            let clear = "http://direct.test/"
            let secure = "https://direct.test/"
            let tunnel = "https://origin.test/"
            for (url in [clear, secure, tunnel, clear, secure, tunnel]) { usePartition(client, url) }
            @Expect(dialer.peers.toArray(), [IPSocketAddress("192.0.2.10", 80),
                IPSocketAddress("192.0.2.10", 443), IPSocketAddress("192.0.2.20", 8080)])
            @Expect(old.authenticated.toArray(), ["direct.test", "origin.test"])
            @Expect(String.fromUtf8(dialer.wires[2].sent.toArray()).startsWith("CONNECT origin.test:443 HTTP/1.1\r\n"))
            let newer = PartitionResolver(dialer.clock, "proxy.test", "192.0.2.21")
            let change = client.rotateResolver(newer, side: HttpDnsRoute.Proxy)
            change.checkCleanup()
            change.previous.awaitRetired()
            @Expect(dialer.wires[2].closes.load(), 1)
            for (url in [clear, secure, tunnel]) { usePartition(client, url) }
            @Expect(dialer.peers.size, 4)
            @Expect(dialer.peers[3], IPSocketAddress("192.0.2.21", 8080))
            @Expect(old.authenticated.toArray(), ["direct.test", "origin.test", "origin.test"])
            let update = client.rotateTls(next.prepare(2u64), mode: HttpPoolRetirementMode.SecurityReplacement)
            update.checkCleanup()
            update.previous.awaitRetired()
            @Expect(old.pin.isReturned && !next.pin.isReturned)
            @Expect(dialer.wires[1].closes.load() == 1 && dialer.wires[3].closes.load() == 1)
            @Expect(dialer.wires[0].closes.load(), 0)
            for (url in [clear, secure, tunnel, secure, tunnel]) { usePartition(client, url) }
            @Expect(next.authenticated.toArray(), ["direct.test", "origin.test"])
            @Expect(dialer.peers.size, 6)
            @Expect(dialer.peers[4], IPSocketAddress("192.0.2.10", 443))
            @Expect(dialer.peers[5], IPSocketAddress("192.0.2.21", 8080))
            @Expect(direct.queries.load() == 3 && proxy.queries.load() == 1 && newer.queries.load() == 2)
        } finally { try { client.close() } finally { dialer.engine.shutdown() } }
        @Expect(next.pin.isReturned)
        for (wire in dialer.wires) { @Expect(wire.closes.load(), 1) }
    }.await()
}
