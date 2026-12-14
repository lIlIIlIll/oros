package oros_http_loopback_example

import oros.bytes.ByteView
import oros.http.{Http1ConnectResult, Http1PoolPolicy, HttpAssemblyErrorCode, HttpAssemblyException,
    HttpCleartextAssembly, HttpClient, HttpOrigin, HttpPoolRetirementMode, HttpProxyAuthorizationProvider, HttpProxyConfig,
    HttpProxyEndpoint, HttpRoute, HttpUpgradedDuplex, connectHttp1}
import oros.io.IOOptions
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.net.IPSocketAddress

func qualifyHttpConnect(proxy: String): Int64 {
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            let assembly = HttpCleartextAssembly(net)
            let endpoint = HttpOrigin.parse(proxy)
            let target = HttpOrigin.parse("https://[2001:db8::8]/not-a-connect-target?ignored=1")
            let options = boundedOptions(net.clock, budget: 8 * Duration.second)
            let established = connectHttp1(assembly.assemble(endpoint, options: options), target,
                authorization: Some("Basic tunnel-fixture"), options: options)
            match (established) {
                case Http1ConnectResult.Connected(head, tunnel, interim) =>
                    try {
                        requireFixture("unexpected proxy tunnel stages", head.status == 204 &&
                            interim.size == 1 && interim[0].status == 103)
                        let payload = ByteView("client-over-tunnel")
                        var sent: Int64 = 0
                        while (sent < payload.size) {
                            let count = tunnel.writer.write(payload.slice(sent, payload.size - sent), options: options)
                            requireFixture("short tunnel write stalled", count > 0)
                            sent += count
                        }
                        requireFixture("proxy prefetch or subsequent tunnel bytes were lost",
                            String.fromUtf8(readAll(tunnel.reader, options)) == "prefetch-following")
                    } finally { tunnel.close(options: options) }
                case Http1ConnectResult.Refused(response) =>
                    response.abort()
                    throw IllegalStateException("peer did not establish the expected tunnel")
            }
            match (connectHttp1(assembly.assemble(endpoint, options: options), target, options: options)) {
                case Http1ConnectResult.Connected(_, tunnel, _) =>
                    tunnel.abort()
                    throw IllegalStateException("407 unexpectedly produced a tunnel")
                case Http1ConnectResult.Refused(response) =>
                    try {
                        requireFixture("proxy refusal was not preserved", response.head.status == 407 &&
                            String.fromUtf8(readAll(response, options)) == "denied")
                    } finally { response.close(options: options) }
            }
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
    println("PASS http1-connect-interop")
    0
}

private class PooledTunnelProxyAuth <: HttpProxyAuthorizationProvider {
    public func authorization(_: HttpProxyEndpoint, target: HttpOrigin): ?String {
        requireFixture("proxy authorization used the wrong target", target.isSecure && target.port == 443)
        Some("Basic tunnel-fixture")
    }
}

private func tunnelProxy(endpoint: String): HttpProxyConfig {
    let parsed = HttpOrigin.parse(endpoint)
    let address = IPSocketAddress(parsed.host, UInt16(parsed.port))
    HttpProxyConfig(HttpProxyEndpoint.address(address.address, address.port),
        authorizationProvider: Some(PooledTunnelProxyAuth()), connectTimeout: Some(2 * Duration.second))
}

func qualifyPooledHttpConnect(url: String, proxy!: ?String = None): Int64 {
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            let route = HttpRoute(HttpCleartextAssembly(net), proxy: proxy.map(tunnelProxy))
            let caps = Http1PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1,
                maximumIdleConnections: 1, maximumWaiters: 0)
            let client = HttpClient(route, poolPolicy: Some(caps))
            let options = boundedOptions(net.clock, budget: 8 * Duration.second)
            try {
                match (client.connect(url, options: options)) {
                    case Http1ConnectResult.Connected(head, tunnel, interim) =>
                        try {
                            requireFixture("unexpected pooled CONNECT stages", head.status == 204 &&
                                interim.size == 1 && interim[0].status == 103)
                            provePooledTunnel(client, tunnel, url, options)
                        } finally { tunnel.close(options: options) }
                    case Http1ConnectResult.Refused(message) =>
                        message.abort()
                        throw IllegalStateException("pooled CONNECT refused an admitted tunnel")
                }
            } finally { client.close(options: options) }
            let refused = HttpClient(route, poolPolicy: Some(caps))
            try {
                match (refused.connect(url, options: options)) {
                    case Http1ConnectResult.Connected(_, tunnel, _) =>
                        tunnel.abort()
                        throw IllegalStateException("a pooled 407 returned a tunnel")
                    case Http1ConnectResult.Refused(message) =>
                        try {
                            requireFixture("lost pooled CONNECT refusal", message.head.status == 407 &&
                                String.fromUtf8(readAll(message, options)) == "denied")
                        } finally { message.close(options: options) }
                }
                requireFixture("a refusal left a physical connection idle", refused.observationSnapshot().idleConnections == 0)
            } finally { refused.close(options: options) }
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
    println("PASS http1-connect-pool")
    0
}

private func provePooledTunnel(client: HttpClient, tunnel: HttpUpgradedDuplex, url: String, options: IOOptions): Unit {
    let initial = client.observationSnapshot()
    requireFixture("transferred tunnel lost its physical charge or remained an HTTP lease",
        initial.drainingConnections == 1 && initial.leasedConnections == 0 && initial.idleConnections == 0)
    let refused = try { let _ = client.connect(url, options: options); false }
        catch (failure: HttpAssemblyException) { failure.code == HttpAssemblyErrorCode.MessageFailed }
    requireFixture("transferred tunnel allowed a second physical socket at cap one", refused)
    let receipt = client.retireGeneration(HttpPoolRetirementMode.Graceful, options: options)
    client.retireGeneration(HttpPoolRetirementMode.SecurityReplacement, options: options)
    client.close(options: options)
    requireFixture("retirement returned the tunnel charge prematurely", !receipt.isRetired)
    let payload = ByteView("client-over-tunnel")
    var sent: Int64 = 0
    while (sent < payload.size) {
        let count = tunnel.writer.write(payload.slice(sent, payload.size - sent), options: options)
        requireFixture("pooled tunnel write stalled", count > 0)
        sent += count
    }
    requireFixture("lost buffered or live tunnel bytes",
        String.fromUtf8(readAll(tunnel.reader, options)) == "prefetch-following")
    tunnel.close(options: options)
    tunnel.close(options: options)
    receipt.awaitRetired(options: options)
    requireFixture("the physical charge did not follow the actual TCP terminal",
        client.observationSnapshot().drainingConnections == 0)
}
