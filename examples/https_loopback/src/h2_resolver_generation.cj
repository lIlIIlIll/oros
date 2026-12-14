package oros_https_loopback_example

import oros.concurrent.{CancellationSource, spawnScoped}
import oros.http.{Http2Client, Http2PoolPolicy, Http2Stream, HttpCleartextAssembly, HttpDnsRoute,
    HttpPoolRetirement, HttpPoolRetirementMode, HttpRoute}
import oros.http.secure.Http2TlsConnector
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.net.Resolver
import oros.time.Clock
import oros_awslc.openAwsLcProvider
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.convert.Parsable
import std.env.{getStdIn, getStdOut}
import std.net.IPSocketAddress

private class StrictResolverPeer <: Resolver {
    private let time: Clock
    private let address: IPSocketAddress
    var calls: Int64 = 0

    init(time: Clock, actualPort: UInt16) {
        this.time = time
        address = IPSocketAddress("127.0.0.1", actualPort)
    }
    public prop clock: Clock { get() { time } }
    public func resolve(host: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        options.checkActive(clock)
        if (host != "peer.example.test" || port != 443u16) {
            throw IllegalStateException("strict TLS rollover changed its logical origin")
        }
        calls++
        [address]
    }
}

func runStrictTlsResolverGeneration(root: String, endpoints: (String, String), interrupted: Bool): Unit {
    let provider = openAwsLcProvider()
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            let (oldPort, newPort) = endpoints
            let previous = StrictResolverPeer(net.clock, UInt16.parse(oldPort))
            let replacement = StrictResolverPeer(net.clock, UInt16.parse(newPort))
            let tls = Http2TlsConnector(provider, clientContext(provider, trustPolicy(root, "der", None<String>), ["h2"]), net)
            let route = HttpRoute(HttpCleartextAssembly(net, resolver: Some(previous)), secureHttp2: Some(tls))
            let client = Http2Client(route, policy: Http2PoolPolicy(maximumConnections: 1,
                maximumConnectionsPerOrigin: 1, maximumWaiters: 0))
            try { verifyStrictResolverGeneration(client, previous, replacement, interrupted) }
            finally { client.close() }
        } finally { net.shutdown() }
    } finally { streams.shutdown(); provider.close() }
    println(if (interrupted) { "PASS strict TLS resolver close" } else { "PASS strict TLS resolver normal" })
}

private func verifyStrictResolverGeneration(client: Http2Client, old: StrictResolverPeer,
    next: StrictResolverPeer, interrupted: Bool): Unit {
    let root = IOOptions().withTimeout(12 * Duration.second, client.clock)
    let url = "https://peer.example.test"
    let first = client.openRequest("${url}/old", "GET", endStreamOnHeaders: true, options: root)
    try {
        if (first.awaitResponse(options: root).status != 200) { throw IllegalStateException("wrong old TLS response") }
        let change = client.rotateResolver(next, side: HttpDnsRoute.Origin, options: root)
        change.checkCleanup()
        if (change.generation != 2u64 || change.previous.isRetired || next.calls != 0) {
            throw IllegalStateException("published TLS DNS replacement lost the original charge")
        }
        checkStrictBody(first, b'a', root)
        if (interrupted) {
            verifyRejectedCloseObserver(client, first, change.previous, root)
        } else {
            first.close(options: root)
            change.previous.awaitRetired(options: root)
            let fresh = client.openRequest("${url}/new", "GET", endStreamOnHeaders: true, options: root)
            try { checkStrictBody(fresh, b'b', root) } finally { fresh.close(options: root) }
            client.retireGeneration(HttpPoolRetirementMode.Graceful, options: root).awaitRetired(options: root)
        }
    } finally { first.close() }
    if (old.calls != 1 || next.calls != (if (interrupted) { 0 } else { 1 })) {
        throw IllegalStateException("strict TLS attempted a route outside the retained DNS leg")
    }
}

private func checkStrictBody(view: Http2Stream, expected: Byte, options: IOOptions): Unit {
    let byte = [0u8]
    if (view.awaitResponse(options: options).status != 200 || view.reader().read(byte, options: options) != 1 ||
        byte[0] != expected || view.reader().read(byte, options: options) != 0) {
        throw IllegalStateException("strict TLS resolver result differed from its actual peer")
    }
}

private func verifyRejectedCloseObserver(client: Http2Client, first: Http2Stream, receipt: HttpPoolRetirement,
    root: IOOptions): Unit {
    let stop = CancellationSource()
    let observer = spawnScoped {
        root.withAdditionalCancellation(stop.token, { active =>
            try { first.close(options: active); false }
            catch (error: IOException) { error.kind == IOErrorKind.Cancelled && error.transferred == 0 }
        })
    }
    awaitStrictPeerPermit(b'1')
    stop.cancel()
    if (!observer.await() || receipt.isRetired) {
        throw IllegalStateException("stopped observer did not leave TLS terminal with its original owner")
    }
    getStdOut().write("TLS DNS OBSERVER STOPPED\n".toArray())
    getStdOut().flush()
    awaitStrictPeerPermit(b'2')
    client.close(options: root)
    receipt.awaitRetired(options: root)
    if (!client.isClosed()) { throw IllegalStateException("administrative close did not join the retired TLS socket") }
}

private func awaitStrictPeerPermit(expected: Byte): Unit {
    // The standard console reads a line. Consume its two bytes before proceeding.
    let input = getStdIn()
    let permit = [0u8]
    if (input.read(permit) != 1 || permit[0] != expected || input.read(permit) != 1 || permit[0] != b'\n') {
        throw IllegalStateException("missing strict TLS retirement permit")
    }
}
