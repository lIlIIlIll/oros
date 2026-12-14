package oros_http_loopback_example

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.http.{Http1ClientRequest, Http1ConnectResult, Http1PoolPolicy, Http1Response, HttpCleartextAssembly,
    HttpClient, HttpDnsRoute, HttpMethod, HttpPoolRetirementMode, HttpProxyConfig, HttpProxyEndpoint, HttpRoute,
    HttpVersion, NoProxyPolicy}
import oros.io.{IOErrorKind, IOException, IOOptions, readExactDirect, writeAllDirect}
import oros.net.Resolver
import oros.time.Clock
import std.convert.Parsable
import std.net.IPSocketAddress

func qualifyDnsSecurity(ports: Array<String>, viaProxy: Bool): Int64 {
    withRotationNetwork({ net, _ =>
        let oldPort = UInt16.parse(ports[0])
        let nextPort = UInt16.parse(ports[1])
        let otherPort = UInt16.parse(ports[2])
        let initial = securityResolver(net.clock, oldPort, viaProxy)
        let other = securityResolver(net.clock, otherPort, !viaProxy)
        let direct = if (viaProxy) { other } else { initial }
        let proxy = if (viaProxy) { initial } else { other }
        let policy = HttpProxyConfig(HttpProxyEndpoint.hostname("proxy.example.test", 8781),
            noProxy: NoProxyPolicy(["bypass.example.test"]))
        let route = HttpRoute(HttpCleartextAssembly(net, resolver: Some(direct)), proxy: Some(policy),
            proxyTransport: Some(HttpCleartextAssembly(net, resolver: Some(proxy))))
        let client = HttpClient(route, poolPolicy: Some(Http1PoolPolicy(maximumConnections: 6,
            maximumConnectionsPerOrigin: 5, maximumIdleConnections: 2, maximumWaiters: 0)))
        let options = boundedOptions(net.clock, budget: 15 * Duration.second)
        try { exerciseDnsSecurity(client, (initial, other), (oldPort, nextPort), viaProxy, options) }
        finally { client.close(options: options) }
    })
    println("PASS http1 resolver selective security")
    0
}

private func securityResolver(clock: Clock, port: UInt16, viaProxy: Bool): RotationResolver {
    let address = IPSocketAddress("127.0.0.1", port)
    if (viaProxy) { RotationResolver(address, clock, authority: "proxy.example.test", service: 8781u16) }
    else { RotationResolver(address, clock, authority: "bypass.example.test") }
}

private func exerciseDnsSecurity(client: HttpClient, resolvers: (RotationResolver, RotationResolver),
    ports: (UInt16, UInt16), viaProxy: Bool, options: IOOptions): Unit {
    let (initial, other) = resolvers
    let (oldPort, nextPort) = ports
    let side = if (viaProxy) { HttpDnsRoute.Proxy } else { HttpDnsRoute.Origin }
    let target = if (viaProxy) { "http://authority.example.test" } else { "http://bypass.example.test" }
    let unaffected = if (viaProxy) { "http://bypass.example.test" } else { "http://authority.example.test" }
    let get = Http1ClientRequest(HttpMethod("GET"))
    checkRotationResponse(client, unaffected + "/before", "before", options)
    let body1 = client.request(target + "/held/1", get, options: options)
    let entered = ResolverOpening()
    let stopped = ResolverOpening()
    initial.beforeAnswer = { inherited =>
        inherited.withStopNotifications(client.clock, { =>
            if (inherited.token.isCancellationRequested) { stopped.release() }
        }, { => entered.enter(client.clock, IOOptions()) })
    }
    let late = spawnScoped {
        try { client.request(target + "/late", get, options: options).abort(); false }
        catch (failure: IOException) {
            (failure.kind == IOErrorKind.Closed || failure.kind == IOErrorKind.Cancelled) && failure.transferred == 0
        }
    }
    try {
        entered.awaitEntry(client.clock, options)
        let middle = securityResolver(client.clock, oldPort, viaProxy)
        let first = client.rotateResolver(middle, side: side, options: options)
        first.checkCleanup()
        let body2 = client.request(target + "/held/2", get, options: options)
        let recent = securityResolver(client.clock, oldPort, viaProxy)
        let second = client.rotateResolver(recent, side: side, options: options)
        second.checkCleanup()
        let body3 = client.request(target + "/held/3", get, options: options)
        let successor = securityResolver(client.clock, nextPort, viaProxy)
        let third = client.rotateResolver(successor, side: side, mode: HttpPoolRetirementMode.SecurityReplacement,
            options: options)
        third.checkCleanup()
        stopped.awaitPermit(client.clock, options)
        requireFixture("cut lost the live original DNS reservation", third.generation == 4u64 && !third.previous.isRetired)
        for (body in [body1, body2, body3]) { expectRevokedBody(body, options) }
        checkRotationResponse(client, unaffected + "/after", "after", options)
        checkRotationResponse(client, target + "/successor/4", "four", options)
        let latest = securityResolver(client.clock, nextPort, viaProxy)
        let fourth = client.rotateResolver(latest, side: side, mode: HttpPoolRetirementMode.SecurityReplacement,
            options: options)
        fourth.checkCleanup()
        requireFixture("another cut lost the earlier pending cohort", fourth.generation == 5u64 && !fourth.previous.isRetired)
        checkRotationResponse(client, target + "/successor/5", "five", options)
        entered.release()
        requireFixture("a revoked DNS owner delivered a response", late.await())
        for (change in [first, second, third, fourth]) { change.previous.awaitRetired(options: options) }
        requireFixture("the cutoff retried an old route or touched the other leg",
            initial.calls == 2 && middle.calls == 1 && recent.calls == 1 && successor.calls == 1 &&
            latest.calls == 1 && other.calls == 1)
    } finally { entered.release() }
}

private func expectRevokedBody(response: Http1Response, options: IOOptions): Unit {
    let bytes = [0xffu8]
    let stopped = try { let _ = response.body.read(bytes, options: options); false }
        catch (failure: IOException) { failure.kind == IOErrorKind.Closed && failure.transferred == 0 }
    requireFixture("an old pool-owned response delivered bytes after the cut", stopped && bytes[0] == 0xffu8)
    response.close(options: options)
}

func qualifyTransferredDnsSecurity(port: String): Int64 {
    withRotationNetwork({ net, _ =>
        let addr = IPSocketAddress("127.0.0.1", UInt16.parse(port))
        let dns = RotationResolver(addr, net.clock)
        let client = HttpClient(HttpRoute(HttpCleartextAssembly(net, resolver: Some(dns))),
            poolPolicy: Some(Http1PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1,
                maximumIdleConnections: 1)))
        let options = boundedOptions(net.clock, budget: 10 * Duration.second)
        try { verifyTransferredDnsSecurity(client, dns, options) } finally { client.close() }
    })
    println("PASS http1 resolver transferred CONNECT")
    0
}

private func verifyTransferredDnsSecurity(client: HttpClient, dns: Resolver, options: IOOptions): Unit {
    let tunnel = match (client.connect("http://authority.example.test/", options: options)) {
        case Http1ConnectResult.Connected(head, tunnel, _) =>
            requireFixture("CONNECT switched a non-H1 connection", head.version == HttpVersion.Http11)
            tunnel
        case Http1ConnectResult.Refused(response) =>
            response.close()
            throw IllegalStateException("the independent peer refused CONNECT")
    }
    let (graceful, security) = try {
        let first = client.rotateResolver(dns, side: HttpDnsRoute.Origin, options: options)
        requireFixture("graceful rotation lost the exported connection",
            !first.previous.isRetired && client.observationSnapshot().drainingConnections == 1)
        let second = client.rotateResolver(dns, side: HttpDnsRoute.Origin,
            mode: HttpPoolRetirementMode.SecurityReplacement, options: options)
        first.checkCleanup()
        second.checkCleanup()
        client.close(options: options)
        let held = client.observationSnapshot()
        requireFixture("rotation refunded the transferred HTTP owner", !first.previous.isRetired &&
            !second.previous.isRetired && held.drainingConnections == 1 && held.leasedConnections == 0)
        writeAllDirect(tunnel.writer, ByteView("owner"), options: options)
        let result = Array<Byte>(5, repeat: 0)
        readExactDirect(tunnel.reader, result, options: options)
        requireFixture("rotation stopped the transferred duplex", String.fromUtf8(result) == "owner")
        (first, second)
    } finally { tunnel.close(options: options) }
    tunnel.close(options: options) // A repeated caller-owned terminal cannot refund twice.
    graceful.previous.awaitRetired(options: options)
    security.previous.awaitRetired(options: options)
    let collected = client.observationSnapshot()
    requireFixture("the exported resource remained charged after the actual terminal",
        collected.drainingConnections == 0 && collected.leasedConnections == 0 &&
        collected.idleConnections == 0 && collected.connectingConnections == 0)
}
