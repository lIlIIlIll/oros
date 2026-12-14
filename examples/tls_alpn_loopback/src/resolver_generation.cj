package oros_tls_alpn_loopback

import oros.http.{Http1ClientRequest, HttpAdaptiveClient, HttpAdaptiveResponse, HttpCleartextAssembly,
    Http2PoolPolicy, HttpDnsRoute, HttpMethod, HttpPoolRetirementMode, HttpProxyConfig, HttpProxyEndpoint, HttpRoute,
    NoProxyPolicy}
import oros.http.secure.HttpAdaptiveTlsAssembly
import oros_awslc.openAwsLcProvider
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import oros.io.IOOptions
import oros.net.Resolver
import oros.time.Clock
import std.net.IPSocketAddress

private let DirectOrigin = "https://peer.example.test"
private let TunnelOrigin = "https://peer.example.test:9443"
private let ProxyHost = "proxy.example.test"

func runAdaptiveResolverLab(root: String, ports: Array<UInt16>): Unit {
    let provider = openAwsLcProvider()
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            let peers = resolverFixturePeers(net.clock, ports)
            let context = clientContext(provider, root, ["h2", "http/1.1"], optional: true)
            let route = resolverFixtureRoute(HttpCleartextAssembly(net), HttpAdaptiveTlsAssembly(provider, context), peers)
            let client = HttpAdaptiveClient(route, policy: Http2PoolPolicy(maximumConnections: 2,
                maximumConnectionsPerOrigin: 1, maximumWaiters: 0))
            try { qualifyAdaptiveResolver(client, peers, IOOptions().withTimeout(14 * Duration.second, net.clock)) }
            finally { client.close() }
        } finally { net.shutdown() }
    } finally { streams.shutdown(); provider.close() }
}
private let ProxyPort: UInt16 = 18080

private class PeerResolver <: Resolver {
    private let time: Clock
    private let endpoint: IPSocketAddress
    private let expectedHost: String
    private let service: UInt16
    var calls: Int64 = 0

    init(clock: Clock, port: UInt16, proxy: Bool) {
        time = clock
        endpoint = IPSocketAddress("127.0.0.1", port)
        expectedHost = if (proxy) { ProxyHost } else { "peer.example.test" }
        service = if (proxy) { ProxyPort } else { 443u16 }
    }

    public prop clock: Clock { get() { time } }

    public func resolve(host: String, service: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        options.checkActive(clock)
        if (host != expectedHost || service != this.service) {
            throw IllegalStateException("DNS tried to resolve the wrong leg")
        }
        calls++
        [endpoint]
    }
}

private func resolverFixtureRoute(cleartext: HttpCleartextAssembly, security: HttpAdaptiveTlsAssembly,
    resolvers: Array<PeerResolver>): HttpRoute {
    let selected = HttpProxyConfig(HttpProxyEndpoint.hostname(ProxyHost, ProxyPort),
        noProxy: NoProxyPolicy(["peer.example.test:443"]))
    HttpRoute(cleartext, adaptive: Some(security), proxy: Some(selected))
        .withResolver(resolvers[0], side: HttpDnsRoute.Origin)
        .withResolver(resolvers[2], side: HttpDnsRoute.Proxy)
}
private func resolverFixturePeers(clock: Clock, ports: Array<UInt16>): Array<PeerResolver> {
    [PeerResolver(clock, ports[0], false), PeerResolver(clock, ports[1], false),
        PeerResolver(clock, ports[2], true), PeerResolver(clock, ports[3], true)]
}
private func qualifyAdaptiveResolver(client: HttpAdaptiveClient, peers: Array<PeerResolver>, options: IOOptions): Unit {
    let first = adaptiveExchange(client, "${DirectOrigin}/old", options)
    try {
        requireAdaptiveBody(adaptiveExchange(client, "${TunnelOrigin}/old", options), "h2", "proxy-first", options)
        let direct = client.rotateResolver(peers[1], side: HttpDnsRoute.Origin, options: options)
        direct.checkCleanup()
        if (direct.generation != 2u64 || direct.previous.isRetired) {
            throw IllegalStateException("direct old HTTP/1 lease left before its body")
        }
        let tunneled = adaptiveExchange(client, "${TunnelOrigin}/kept", options)
        try {
            requireAdaptiveBody(first, "http/1.1", "direct-old", options)
            direct.previous.awaitRetired(options: options)
            requireAdaptiveBody(adaptiveExchange(client, "${DirectOrigin}/new", options), "h2", "direct-new", options)
            let proxy = client.rotateResolver(peers[3], side: HttpDnsRoute.Proxy, options: options)
            proxy.checkCleanup()
            if (proxy.generation != 3u64 || proxy.previous.isRetired) {
                throw IllegalStateException("old CONNECT H2 lease left before its body")
            }
            requireAdaptiveBody(adaptiveExchange(client, "${DirectOrigin}/kept", options), "h2", "direct-reused", options)
            requireAdaptiveBody(tunneled, "h2", "proxy-reused", options)
            proxy.previous.awaitRetired(options: options)
            requireAdaptiveBody(adaptiveExchange(client, "${TunnelOrigin}/new", options), "http/1.1", "proxy-new", options)
        } finally { closeAdaptiveResolverView(tunneled) }
    } finally { closeAdaptiveResolverView(first) }
    if (!peers.all({ resolver => resolver.calls == 1 })) {
        throw IllegalStateException("unchanged DNS leg opened another connection, or replacement bypassed DNS")
    }
    client.retireGeneration(HttpPoolRetirementMode.Graceful, options: options).awaitRetired(options: options)
}

private func adaptiveExchange(client: HttpAdaptiveClient, url: String, options: IOOptions): HttpAdaptiveResponse {
    let result = client.request(url, Http1ClientRequest(HttpMethod("GET")), options: options)
    match (result) {
        case HttpAdaptiveResponse.Http1(response) => if (response.head.status == 200u16) { return result }
        case HttpAdaptiveResponse.Http2(stream) => if (stream.awaitResponse(options: options).status == 200) { return result }
    }
    closeAdaptiveResolverView(result)
    throw IllegalStateException("adaptive resolver peer returned wrong status")
}

private func requireAdaptiveBody(view: HttpAdaptiveResponse, protocol: String, body: String, options: IOOptions): Unit {
    try {
        let actual = match (view) {
            case HttpAdaptiveResponse.Http1(response) => if (protocol == "http/1.1") { readAll(response.body, options) }
                else { throw IllegalStateException("unexpected HTTP/1.1") }
            case HttpAdaptiveResponse.Http2(stream) => if (protocol == "h2") { readAll(stream.reader(), options) }
                else { throw IllegalStateException("unexpected HTTP/2") }
        }
        if (actual != body.toArray()) { throw IllegalStateException("adaptive resolver peer returned wrong body") }
    } finally { closeAdaptiveResolverView(view) }
}

private func closeAdaptiveResolverView(view: HttpAdaptiveResponse): Unit {
    match (view) {
        case HttpAdaptiveResponse.Http1(response) => response.close()
        case HttpAdaptiveResponse.Http2(stream) => stream.close()
    }
}
