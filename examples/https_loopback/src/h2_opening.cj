package oros_https_loopback_example

import oros.http.{Http1ClientRequest, Http2Client, Http2PoolPolicy, HttpCleartextAssembly, HttpMethod, HttpOrigin,
    HttpHeaders, HttpProxyConfig, HttpProxyConnectException, HttpProxyEndpoint, HttpRetryPolicy, HttpRoute}
import oros.http.secure.Http2TlsConnector
import oros.io.IOOptions
import oros.net.Resolver
import oros.time.{Clock, MonotonicInstant}
import oros.tls.{TlsErrorCode, TlsException}
import oros_awslc.openAwsLcProvider
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.convert.Parsable
import std.net.IPSocketAddress

private class TlsOpeningResolver <: Resolver {
    let clockSource: Clock
    let destination: HttpOrigin
    let first: UInt16
    let due: MonotonicInstant
    var calls = 0

    init(clock: Clock, target: HttpOrigin, refused: UInt16, due: MonotonicInstant) {
        clockSource = clock
        destination = target
        first = refused
        this.due = due
    }
    public prop clock: Clock { get() { clockSource } }
    public func resolve(host: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        options.checkActive(clock)
        if (host != destination.endpointHost || Int64(port) != destination.port || options.deadline != Some(due)) {
            throw IllegalStateException("strict H2 retried with the wrong resolver leg or root deadline")
        }
        calls++
        [IPSocketAddress("127.0.0.1", if (calls == 1 && first != 0) { first } else { port })]
    }
}

private func verifyTlsOpening(client: Http2Client, url: String, options: IOOptions, mode: String): Unit {
    try {
        let headers = HttpHeaders.builder().add("Authorization", "Bearer origin-h2").build()
        let response = client.request(url, Http1ClientRequest(HttpMethod("GET"), headers: headers), options: options,
            retry: Some(HttpRetryPolicy()))
        try {
            let reader = response.reader()
            let payload = [0u8]
            if (mode != "success" || response.awaitResponse(options: options).status != 200 ||
                reader.read(payload, options: options) != 1 || payload[0] != b'R' ||
                reader.read(payload, options: options) != 0) {
                throw IllegalStateException("wrong strict authenticated H2 response")
            }
        } finally { response.close(options: options) }
        client.retire(options: options)
    } catch (error: TlsException) {
        let expected = (mode == "trust" && error.tlsCode == TlsErrorCode.CertificateUntrusted) ||
            (mode == "identity" && error.tlsCode == TlsErrorCode.IdentityMismatch) ||
            (mode == "alpn" && error.tlsCode == TlsErrorCode.NoSharedAlpn)
        if (!expected) { throw error }
    } catch (error: HttpProxyConnectException) {
        error.checkCleanup()
        if (mode != "proxy-refused" || error.status != 407) { throw error }
    }
}

func runH2TlsOpening(url: String, endpoints: (String, String), root: String, mode: String): Unit {
    if (mode == "resolver-normal" || mode == "resolver-close") {
        runStrictTlsResolverGeneration(root, endpoints, mode == "resolver-close")
        return
    }
    let (refused, proxyPort) = endpoints
    let origin = HttpOrigin.parse(url)
    let proxy = if (proxyPort != "direct") { Some(HttpOrigin.parse("http://proxy.example.test:${proxyPort}")) }
        else { None<HttpOrigin> }
    let provider = openAwsLcProvider()
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            let due = net.clock.now() + 8 * Duration.second
            let resolver = TlsOpeningResolver(net.clock, proxy.getOrDefault { => origin }, UInt16.parse(refused), due)
            let context = clientContext(provider, trustPolicy(root, "der", None<String>), ["h2"])
            let secure = Http2TlsConnector(provider, context, net, resolver: Some(resolver))
            let routing = proxy.map { target => HttpProxyConfig(HttpProxyEndpoint.hostname(target.host, UInt16(target.port))) }
            let route = HttpRoute(HttpCleartextAssembly(net, resolver: Some(resolver)), proxy: routing,
                secureHttp2: Some(secure))
            let client = Http2Client(route, policy: Http2PoolPolicy(maximumConnections: 2, maximumConnectionsPerOrigin: 2))
            try {
                verifyTlsOpening(client, url, IOOptions(deadline: Some(due)), mode)
                if (resolver.calls != (if (mode == "success") { 2 } else { 1 }) ||
                    client.observationSnapshot().streamLeases != 0) {
                    throw IllegalStateException("TLS/CONNECT retry re-entered incorrectly or retained a logical stream")
                }
            } finally { client.close() }
        } finally { net.shutdown() }
    } finally { try { streams.shutdown() } finally { provider.close() } }
    println("PASS h2 TLS opening ${mode}")
}
