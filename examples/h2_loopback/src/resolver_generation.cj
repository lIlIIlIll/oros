package oros_h2_loopback

import oros.concurrent.spawnScoped
import oros.http.{Http2Client, Http2PoolPolicy, Http2Stream, HttpCleartextAssembly, HttpDnsRoute, HttpRoute}
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.net.Resolver
import oros.time.Clock
import oros_linux.net.LinuxNetworkEngine
import std.net.IPSocketAddress
import std.sync.Monitor

private let ResolverOrigin = "http://authority.example.test"

class H2FixtureResolver <: Resolver {
    private let endpoint: IPSocketAddress
    private let time: Clock
    var calls: Int64 = 0

    init(port: UInt16, clock: Clock) {
        endpoint = IPSocketAddress("127.0.0.1", port)
        time = clock
    }

    public prop clock: Clock { get() { time } }

    public func resolve(host: String, service: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        options.checkActive(clock)
        if (host != "authority.example.test" || service != 80u16) {
            throw IllegalStateException("resolver generation changed the logical authority")
        }
        calls++
        [endpoint]
    }
}

func qualifyResolverGeneration(net: LinuxNetworkEngine, original: UInt16, replacement: UInt16, options: IOOptions): Unit {
    let old = H2FixtureResolver(original, net.clock)
    let next = H2FixtureResolver(replacement, net.clock)
    let route = HttpRoute(HttpCleartextAssembly(net, resolver: Some(old)))
    let client = Http2Client(route, policy:
        Http2PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1, maximumWaiters: 0))
    try {
        let first = client.openRequest("${ResolverOrigin}/old", "GET", endStreamOnHeaders: true, options: options)
        let update = try {
            if (first.awaitResponse(options: options).status != 200) {
                throw IllegalStateException("old exchange did not receive its response head")
            }
            let published = client.rotateResolver(next, side: HttpDnsRoute.Origin, options: options)
            published.checkCleanup()
            if (published.generation != 2u64 || published.previous.isRetired || client.observationSnapshot().draining != 1) {
                throw IllegalStateException("old DNS generation did not retain its admitted view and physical slot")
            }
            expectResolverWaiterLimit(client, options)
            if (next.calls != 0) { throw IllegalStateException("new generation reached DNS before physical admission") }
            requireBody(first, 200, [b'o', b'l', b'd'], options)
            published
        } finally { closeFromStoppedScope(first) }
        update.previous.awaitRetired(options: options)
        let fresh = client.openRequest("${ResolverOrigin}/new", "GET", endStreamOnHeaders: true, options: options)
        try { requireBody(fresh, 200, [b'n', b'e', b'w'], options) } finally { fresh.close(options: options) }
        if (old.calls != 1 || next.calls != 1) { throw IllegalStateException("wrong resolver used for an admitted route") }
    } finally { client.close(options: options) }
}

private func closeFromStoppedScope(stream: Http2Stream): Unit {
    let gate = Monitor()
    let release = [false]
    let closing = spawnScoped { =>
        synchronized(gate) { while (!release[0]) { gate.wait() } }
        try { stream.close() }
        catch (failure: IOException) {
            if (failure.kind != IOErrorKind.Cancelled || failure.transferred != 0) { throw failure }
        }
    }
    closing.requestCancel()
    synchronized(gate) { release[0] = true; gate.notifyAll() }
    closing.await()
}

private func expectResolverWaiterLimit(client: Http2Client, options: IOOptions): Unit {
    try { let _ = client.openRequest("${ResolverOrigin}/blocked", "GET", options: options) }
    catch (failure: IOException) {
        if (failure.kind == IOErrorKind.Busy && failure.transferred == 0) { return }
        throw failure
    }
    throw IllegalStateException("replacement bypassed the original physical slot")
}
