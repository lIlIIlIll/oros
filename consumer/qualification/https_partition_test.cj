/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/internal/http1/{tls_client_pipeline,pool_key}_test.cj. Use real TLS and
 * distinct CONNECT listeners; only the explicit HTTP/1 role is eligible. */
package oros_https_loopback_example

import oros.concurrent.spawnScoped
import oros.http.{Http1ClientRequest, Http1PoolPolicy, HttpCleartextAssembly, HttpClient,
    HttpHeaders, HttpMethod, HttpPoolRetirementMode, HttpProxyConfig, HttpProxyEndpoint, HttpRoute}
import oros.http.secure.HttpTlsRouteProfile
import oros.io.{IOOptions, readExactDirect}
import oros.net.{DnsHostsFile, HostsFileResolver, Resolver}
import oros.time.Clock
import oros.tls.{TlsCertificate, TlsCertificateChain, TlsErrorCode, TlsException, TlsLocalIdentity,
    TlsPrivateKey, TlsProvider, TlsTrustPolicy}
import oros_awslc.openAwsLcProvider
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.convert.Parsable
import std.env.getVariable
import std.net.IPSocketAddress
import std.sync.AtomicInt64
import std.unittest.*
import std.unittest.testmacro.*

private func peerSetting(name: String): String {
    getVariable(name) ?? throw IllegalStateException("Missing TLS peer setting ${name}")
}

// A proxy may resolve only its own endpoint. Even a discarded origin lookup
// would be a disclosure, so record every call before checking its arguments.
private class ProxyOnlyDns <: Resolver {
    ProxyOnlyDns(private let hosts: HostsFileResolver, private let name: String, private let port: UInt16) {}
    let calls = AtomicInt64(0)
    public prop clock: Clock { get() { hosts.clock } }

    public func resolve(host: String, service: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        calls.fetchAdd(1)
        if (host != name || service != port) { throw IllegalStateException("Unexpected local lookup") }
        hosts.resolve(host, service, options: options)
    }
}

private class SecurePartition {
    let work = peerSetting("OROS_PARTITION_WORK")
    let base = peerSetting("OROS_PARTITION_URL")
    let options: IOOptions
    let raw: HttpCleartextAssembly
    let network: LinuxNetworkEngine
    let policy = Http1PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1,
        maximumIdleConnections: 1, maximumWaiters: 0)
    let trust: TlsTrustPolicy

    init(network: LinuxNetworkEngine) {
        this.network = network
        options = IOOptions().withTimeout(20 * Duration.second, network.clock)
        let resolver = HostsFileResolver(DnsHostsFile.load(path: work + "/hosts"), clock: network.clock)
        raw = HttpCleartextAssembly(network, resolver: Some(resolver))
        trust = trustPolicy(work + "/root.der", "der", None)
    }

    func exchange(client: HttpClient, path: String, body: String, close!: Bool = false): Unit {
        let headers = if (close) { HttpHeaders.builder().add("Connection", "close").build() } else { HttpHeaders() }
        let response = client.request(base + path, Http1ClientRequest(HttpMethod("GET"), headers: headers),
            options: options)
        try {
            @Assert(response.head.status, 200)
            let bytes = Array<Byte>(body.size, repeat: 0)
            readExactDirect(response, bytes, options: options)
            @Assert(bytes, body.toArray())
            @Assert(response.read([0u8], options: options), 0)
        } finally { response.release(options: options) }
        let sample = client.observationSnapshot()
        @Assert(sample.leasedConnections + sample.connectingConnections + sample.drainingConnections, 0)
        @Assert(sample.idleConnections, if (close) { 0i64 } else { 1i64 })
    }

    func via(provider: TlsProvider, name: String, port: UInt16): Unit {
        let config = HttpProxyConfig(HttpProxyEndpoint.hostname(name, port))
        let profile = HttpTlsRouteProfile.prepareHttp11(provider, trust)
        let hosts = HostsFileResolver(DnsHostsFile.load(path: work + "/proxies"), clock: network.clock)
        let dns = ProxyOnlyDns(hosts, name, port)
        let leg = HttpCleartextAssembly(network, resolver: Some<Resolver>(dns))
        let client = HttpClient(HttpRoute(leg, proxy: Some(config)), profile.prepareBinding(), poolPolicy: Some(policy))
        try {
            exchange(client, "/one", "secure-one")
            exchange(client, "/two", "secure-two", close: true)
        } finally { client.close(options: options) }
        @Assert(profile.isRetired)
        @Assert(dns.calls.load(), 1)
    }

    func replace(client: HttpClient, profile: HttpTlsRouteProfile): Unit {
        let update = client.rotateTls(profile.prepareBinding(), mode: HttpPoolRetirementMode.SecurityReplacement,
            options: options)
        update.checkCleanup()
        update.previous.awaitRetired(options: options)
        @Assert(update.contextVersion, profile.contextVersion)
        @Assert(client.observationSnapshot().idleConnections, 0)
    }

    func rotate(provider: TlsProvider, other: TlsProvider, identity: TlsLocalIdentity): Unit {
        let first = HttpTlsRouteProfile.prepareHttp11(provider, trust, identity: Some(identity))
        let client = HttpClient(HttpRoute(raw), first.prepareBinding(), poolPolicy: Some(policy))
        try {
            exchange(client, "/authenticated", "leaf")
            // A newer context is insufficient if its ALPN role is wrong.
            let h2 = HttpTlsRouteProfile.prepareHttp2(provider, trust, identity: Some(identity))
            let wrongRole = h2.prepareBinding()
            try {
                @AssertThrows[IllegalArgumentException](client.rotateTls(wrongRole, options: options))
            } finally {
                wrongRole.discard()
                @Assert(h2.retire())
            }
            @Assert(!first.isRetired && client.observationSnapshot().idleConnections == 1)
            exchange(client, "/unchanged", "same-leaf")
            let anonymous = HttpTlsRouteProfile.prepareHttp11(provider, trust)
            replace(client, anonymous)
            @Assert(first.isRetired)
            exchange(client, "/anonymous", "none")
            let fresh = HttpTlsRouteProfile.prepareHttp11(other, trust)
            replace(client, fresh)
            @Assert(anonymous.isRetired)
            exchange(client, "/provider", "fresh")
            let wrong = trustPolicy(work + "/untrusted.der", "der", None)
            let refused = HttpTlsRouteProfile.prepareHttp11(other, wrong)
            replace(client, refused)
            @Assert(fresh.isRetired)
            let error = @AssertThrows[TlsException](client.request(base + "/forbidden",
                Http1ClientRequest(HttpMethod("GET")), options: options))
            @Assert(error.tlsCode == TlsErrorCode.CertificateUntrusted)
            let failed = client.observationSnapshot()
            @Assert(failed.idleConnections + failed.connectingConnections + failed.leasedConnections +
                failed.drainingConnections, 0)
            let restored = HttpTlsRouteProfile.prepareHttp11(other, trust)
            replace(client, restored)
            @Assert(refused.isRetired)
            exchange(client, "/restored", "restored", close: true)
            client.close(options: options)
            @Assert(restored.isRetired)
        } finally { client.close(options: options) }
    }
}

private func exercisePartitions(network: LinuxNetworkEngine, provider: TlsProvider): Unit {
    let run = SecurePartition(network)
    run.via(provider, "first.example.test", UInt16.parse(peerSetting("OROS_FIRST_PROXY")))
    run.via(provider, "second.example.test", UInt16.parse(peerSetting("OROS_SECOND_PROXY")))
    let der = materialBytes(run.work + "/client.pk8")
    let key = try { TlsPrivateKey.pkcs8(der) } finally { for (i in 0..der.size) { der[i] = 0 } }
    try {
        let identity = TlsLocalIdentity(TlsCertificateChain([TlsCertificate(materialBytes(run.work + "/client.der"))]), key)
        let other = openAwsLcProvider(enableClientSessions: true)
        try { run.rotate(provider, other, identity) } finally { other.close() }
    } finally { key.close() }
}

@Test
func realTlsPartitionsReuseOnlyTheSelectedAuthenticatedWire(): Unit {
    spawnScoped {
        let provider = openAwsLcProvider(enableClientSessions: true)
        try {
            let streams = LinuxStreamEngine()
            try {
                let network = LinuxNetworkEngine(streams: streams)
                try { exercisePartitions(network, provider) } finally { network.shutdown() }
            } finally { streams.shutdown() }
        } finally { provider.close() }
    }.await()
}
