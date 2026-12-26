/* Real Linux TCP and AWS-LC, gated after connect but before returning the wire. */
package oros_tls_alpn_loopback

import oros.concurrent.spawnScoped
import oros.http.{Http2Client, Http2PoolPolicy, HttpCleartextAssembly, HttpPoolRetirementMode, HttpRoute,
    HttpTlsPublication}
import oros.http.secure.HttpTlsRouteProfile
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.net.{DnsHostsFile, HostsFileResolver, TcpConnection, TcpDialer}
import oros.time.Clock
import oros.tls.{TlsCapabilities, TlsCertificate, TlsCertificateChain, TlsClientContext, TlsClientContextPreflight,
    TlsEngine, TlsErrorCode, TlsException, TlsProvider, TlsProviderManifest, TlsReferenceIdentity, TlsRuntimeSnapshot,
    TlsServerContext, TlsTrustPolicy}
import oros_awslc.openAwsLcProvider
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.collection.ArrayList
import std.convert.Parsable
import std.env.{getStdOut, getVariable}
import std.fs.{Directory, File, FileInfo, OpenMode, removeIfExists}
import std.net.IPSocketAddress
import std.process.{ProcessRedirect, SubProcess, launch}
import std.sync.{AtomicBool, Monitor}
import std.time.MonoTime
import std.unittest.*
import std.unittest.testmacro.*

private class FactoryLatch {
    private let gate = Monitor()
    private var ready = false

    func set(): Unit { synchronized(gate) { ready = true; gate.notifyAll() } }

    func wait(): Unit {
        synchronized(gate) {
            let deadline = MonoTime.now() + 7 * Duration.second
            while (!ready) {
                let left = deadline - MonoTime.now()
                if (left <= Duration.Zero) { throw IllegalStateException("the fixture gate was not released") }
                gate.wait(timeout: left)
            }
        }
    }
}

private class FactoryGatedDialer <: TcpDialer {
    let connected = FactoryLatch()
    let release = FactoryLatch()
    private let gated = AtomicBool(false)
    private let network: LinuxNetworkEngine

    init(network: LinuxNetworkEngine) { this.network = network }
    public prop clock: Clock { get() { network.clock } }

    public func connect(address: IPSocketAddress, options!: IOOptions): TcpConnection {
        let connection = network.connect(address, options: options)
        if (!gated.swap(true)) {
            connected.set()
            try { release.wait() } catch (failure: Exception) {
                connection.views.direct.abort()
                throw failure
            }
        }
        connection
    }
}

/* No TLS outcome is simulated. Only online calls are recorded; the selected
 * provider creates and owns every actual engine, including offline ones. */
private class FactoryObservedProvider <: TlsProvider & TlsClientContextPreflight {
    private let delegate: TlsProvider
    private let preflight: TlsClientContextPreflight
    private let gate = Monitor()
    private let calls = ArrayList<UInt64>()

    init(delegate: TlsProvider) {
        this.delegate = delegate
        preflight = (delegate as TlsClientContextPreflight).getOrThrow()
    }

    func versions(): Array<UInt64> { synchronized(gate) { calls.toArray() } }

    public func manifest(): TlsProviderManifest { delegate.manifest() }
    public func capabilities(): TlsCapabilities { delegate.capabilities() }
    public func runtimeSnapshot(): TlsRuntimeSnapshot { delegate.runtimeSnapshot() }
    public func validateClientContext(context: TlsClientContext): Unit { preflight.validateClientContext(context) }
    public func createServerEngine(context: TlsServerContext): TlsEngine { delegate.createServerEngine(context) }
    public func fillSecureRandom(output: Array<Byte>): Unit { delegate.fillSecureRandom(output) }
    public func close(): Unit { delegate.close() }

    public func createClientEngine(context: TlsClientContext, reference: TlsReferenceIdentity,
        serverName!: ?String, peerPort!: ?UInt16): TlsEngine {
        synchronized(gate) { calls.add(context.contextVersion) }
        delegate.createClientEngine(context, reference, serverName: serverName, peerPort: peerPort)
    }
}

private class FactoryPeer {
    private let process: SubProcess
    let work: String
    let url: String

    init(process: SubProcess, work: String) {
        this.process = process
        this.work = work
        let ready = line(process)
        if (!ready.startsWith("PORT ")) { throw IllegalStateException("invalid peer port announcement") }
        let port = UInt16.parse(ready[5..ready.size])
        url = "https://peer.example.test:${port}/echo"
    }

    private static func line(process: SubProcess): String {
        let data = ArrayList<Byte>()
        let one = Array<Byte>(1, repeat: 0)
        while (data.size < 160) {
            if (process.stdOutPipe.read(one) != 1) { throw IllegalStateException("missing peer event") }
            if (one[0] == b'\n') { return String.fromUtf8(data.toArray()) }
            data.add(one[0])
        }
        throw IllegalStateException("overlong peer event")
    }

    func expect(prefix: String): Unit {
        let observed = line(process)
        if (!observed.startsWith(prefix)) {
            throw IllegalStateException("peer reported '${observed}', expected '${prefix}'")
        }
        getStdOut().write("${observed}\n".toArray())
        getStdOut().flush()
    }

    func trust(root: String): TlsTrustPolicy {
        let path = "${work}/${root}.der"
        let info = FileInfo(path)
        if (!info.isRegular() || info.size <= 0 || info.size > 4096) {
            throw IllegalStateException("invalid test certificate file")
        }
        let data = Array<Byte>(info.size, repeat: 0)
        let file = File(path, OpenMode.Read)
        try {
            var offset = 0
            while (offset < data.size) {
                let n = file.read(data[offset..data.size])
                if (n == 0) { throw IllegalStateException("truncated test certificate") }
                offset += n
            }
        } finally { file.close() }
        TlsTrustPolicy.customRoots(TlsCertificateChain([TlsCertificate(data)]))
    }
}

private func factoryPub(client: Http2Client, profile: HttpTlsRouteProfile, dialer: FactoryGatedDialer,
    mode: HttpPoolRetirementMode, options: IOOptions, inspect: () -> Unit): HttpTlsPublication {
    try {
        dialer.connected.wait()
        inspect()
        @Assert(client.observationSnapshot().connecting, 1)
        let receipt = client.rotateTls(profile.prepareBinding(), mode: mode, options: options)
        receipt.checkCleanup()
        @Assert(receipt.generation, 2u64)
        @Assert(!receipt.previous.isRetired)
        receipt
    } finally { dialer.release.set() }
}

private func factoryRequest(client: Http2Client, peer: FactoryPeer, options: IOOptions): Unit {
    let opened = client.openRequest(peer.url, "GET", endStreamOnHeaders: true, options: options)
    try {
        @Assert(opened.awaitResponse(options: options).status, 200)
        let reader = opened.reader()
        let payload = Array<Byte>(4, repeat: 0)
        var offset = 0
        while (offset < payload.size) {
            let n = reader.read(payload.slice(offset, payload.size - offset), options: options)
            @Assert(n > 0)
            offset += n
        }
        @Assert(payload, "none".toArray())
        @Assert(reader.read(Array<Byte>(1, repeat: 0), options: options), 0)
    } finally { opened.close(options: options) }
}

private func factoryDrive(peer: FactoryPeer, provider: FactoryObservedProvider, dialer: FactoryGatedDialer,
    security: Bool, options: IOOptions): Unit {
    let resolver = HostsFileResolver(DnsHostsFile.load(path: peer.work + "/hosts"), clock: dialer.clock)
    let route = HttpRoute(HttpCleartextAssembly(dialer, resolver: Some(resolver)))
    let original = HttpTlsRouteProfile.prepareHttp2(provider, peer.trust("root"))
    let replacement = HttpTlsRouteProfile.prepareHttp2(provider, peer.trust("root3"))
    let client = Http2Client(route, original.prepareBinding(), policy: Http2PoolPolicy(maximumConnections: 1,
        maximumConnectionsPerOrigin: 1, maximumWaiters: 0))
    try {
        let mode = if (security) { HttpPoolRetirementMode.SecurityReplacement } else { HttpPoolRetirementMode.Graceful }
        let pending = spawnScoped { =>
            if (security) {
                let denied = @AssertThrows[IOException](factoryRequest(client, peer, options))
                @Assert(denied.kind == IOErrorKind.Closed && denied.transferred == 0)
            } else { factoryRequest(client, peer, options) }
        }
        let published = factoryPub(client, replacement, dialer, mode, options, { =>
            peer.expect("ORIGINAL accepted before factory")
            @Assert(provider.versions().isEmpty())
        })
        pending.await()
        published.previous.awaitRetired(options: options)
        if (security) {
            peer.expect("ORIGINAL revoked raw-eof tls_bytes=0")
            @Assert(provider.versions().isEmpty())
        } else {
            peer.expect("ORIGINAL graceful tls=TLSv1.2 alpn=h2 body=none terminal=close-notify")
            @Assert(provider.versions(), [original.contextVersion])
        }
        factoryRejectReplacement(client, peer, provider, original, replacement, options, security)
    } finally {
        dialer.release.set()
        try { client.close(options: options) } finally {
            let _ = original.retire()
            let _ = replacement.retire()
        }
    }
}

private func factoryRejectReplacement(client: Http2Client, peer: FactoryPeer, provider: FactoryObservedProvider,
    original: HttpTlsRouteProfile, replacement: HttpTlsRouteProfile, options: IOOptions, security: Bool): Unit {
    let error = @AssertThrows[TlsException](factoryRequest(client, peer, options))
    @Assert(error.tlsCode == TlsErrorCode.CertificateUntrusted)
    peer.expect("REJECT attempt=1 ")
    let expected = if (security) { [replacement.contextVersion] } else {
        [original.contextVersion, replacement.contextVersion]
    }
    @Assert(provider.versions(), expected)
    @Assert(original.isRetired && !replacement.isRetired)
    let quiet = client.observationSnapshot()
    @Assert(quiet.connecting == 0 && quiet.reusable == 0 && quiet.draining == 0 && quiet.quarantined == 0 &&
        quiet.streamLeases == 0)
    client.close(options: options)
    @Assert(original.isRetired && replacement.isRetired)
}

private func factoryCase(mode: String): Unit {
    let script = getVariable("OROS_H2_FACTORY_PEER").getOrThrow({ =>
        IllegalStateException("set OROS_H2_FACTORY_PEER to consumer/interop/h2_client_factory_interop.py")
    })
    let work = Directory.createTemp(getVariable("TMPDIR") ?? ".").toString()
    let process = launch("python3", [script, mode, work], stdIn: ProcessRedirect.Inherit,
        stdOut: ProcessRedirect.Pipe, stdErr: ProcessRedirect.Inherit)
    try {
        let peer = FactoryPeer(process, work)
        let provider = FactoryObservedProvider(openAwsLcProvider())
        let streams = LinuxStreamEngine()
        try {
            let network = LinuxNetworkEngine(streams: streams)
            try {
                factoryDrive(peer, provider, FactoryGatedDialer(network), mode == "security",
                    IOOptions().withTimeout(18 * Duration.second, network.clock))
                peer.expect("PEER PASS mode=${mode} accepts=2 rejected_http_bytes=0")
                @Assert(process.wait(timeout: Some(8 * Duration.second)), 0)
            } finally { network.shutdown() }
        } finally { try { streams.shutdown() } finally { provider.close() } }
    } finally {
        if (process.isAlive()) { process.terminate(force: true) }
        let _ = process.wait(timeout: Some(8 * Duration.second))
        removeIfExists(work, recursive: true)
    }
}

@Test
func gracefulTlsRotationUsesTheAdmittedFactoryContext(): Unit {
    spawnScoped { => factoryCase("graceful") }.await()
}

@Test
func securityTlsRotationDeniesTheLateFactoryBeforeAnyTlsByte(): Unit {
    spawnScoped { => factoryCase("security") }.await()
}
