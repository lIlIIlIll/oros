/* Public HTTP and provider APIs only: no network is needed for offline publication. */
package oros_tls_alpn_loopback

import oros.concurrent.spawnScoped
import oros.http.{Http2Client, HttpCleartextAssembly, HttpDnsRoute, HttpRoute}
import oros.http.secure.HttpTlsRouteProfile
import oros.io.IOOptions
import oros.net.{Resolver, TcpConnection, TcpDialer}
import oros.time.{Clock, SystemClock}
import oros.tls.{TlsCapabilities, TlsCertificate, TlsCertificateChain, TlsClientContext, TlsClientContextPreflight,
    TlsEngine, TlsLocalIdentity, TlsPrivateKey, TlsProvider, TlsProviderManifest, TlsReferenceIdentity,
    TlsRuntimeSnapshot, TlsServerContext, TlsTrustPolicy}
import oros_awslc.openAwsLcProvider
import std.collection.ArrayList
import std.env.{getStdOut, getVariable}
import std.fs.{Directory, File, FileInfo, OpenMode, removeIfExists}
import std.net.IPSocketAddress
import std.process.{ProcessRedirect, launch}
import std.sync.AtomicInt64
import std.unittest.*
import std.unittest.testmacro.*

private class RotationOfflineRoute <: TcpDialer & Resolver {
    private let time = SystemClock()
    public prop clock: Clock { get() { time } }

    public func connect(_: IPSocketAddress, options!: IOOptions): TcpConnection {
        throw IllegalStateException("offline TLS publication reached TCP")
    }

    public func resolve(_: String, _: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        throw IllegalStateException("offline TLS publication reached DNS")
    }
}

/* Holds references only to observe whether each actual provider credential copy
 * is shredded. The real preflight still validates the credentials offline. */
private class RotationPreflight <: TlsProvider & TlsClientContextPreflight {
    private let selected: TlsProvider
    private let preflight: TlsClientContextPreflight
    private let keys = ArrayList<TlsPrivateKey>()
    let onlineCalls = AtomicInt64(0)

    init(selected: TlsProvider) {
        this.selected = selected
        preflight = (selected as TlsClientContextPreflight).getOrThrow()
    }

    prop count: Int64 { get() { keys.size } }
    func key(index: Int64): TlsPrivateKey { keys[index] }
    func allClosed(): Bool { keys.all({ key => key.isClosed() }) }

    public func manifest(): TlsProviderManifest { selected.manifest() }
    public func capabilities(): TlsCapabilities { selected.capabilities() }
    public func runtimeSnapshot(): TlsRuntimeSnapshot { selected.runtimeSnapshot() }
    public func close(): Unit { selected.close() }
    public func fillSecureRandom(_: Array<Byte>): Unit { throw IllegalStateException("unexpected random request") }

    public func createClientEngine(_: TlsClientContext, _: TlsReferenceIdentity,
        serverName!: ?String, peerPort!: ?UInt16): TlsEngine {
        let _ = onlineCalls.fetchAdd(1)
        throw IllegalStateException("offline TLS publication entered the online client factory")
    }

    public func createServerEngine(_: TlsServerContext): TlsEngine {
        let _ = onlineCalls.fetchAdd(1)
        throw IllegalStateException("offline TLS publication entered the server factory")
    }

    public func validateClientContext(context: TlsClientContext): Unit {
        let key = context.identity.getOrThrow().privateKey
        if (key.isClosed()) { throw IllegalStateException("preflight received a closed credential copy") }
        keys.add(key)
        preflight.validateClientContext(context)
    }
}

private class RotationMaterial {
    let trust: TlsTrustPolicy
    let source: TlsLocalIdentity
    let control: TlsLocalIdentity

    init(work: String) {
        trust = TlsTrustPolicy.customRoots(TlsCertificateChain([TlsCertificate(rotationBytes(work + "/root.der"))]))
        let chain = TlsCertificateChain([TlsCertificate(rotationBytes(work + "/client.der"))])
        let der = rotationBytes(work + "/client.pk8")
        try {
            source = TlsLocalIdentity(chain, TlsPrivateKey.pkcs8(der))
            control = TlsLocalIdentity(chain, TlsPrivateKey.pkcs8(der))
        } finally { for (index in 0..der.size) { der[index] = 0 } }
    }

    func close(): Unit {
        try { source.privateKey.close() } finally { control.privateKey.close() }
    }
}

private func rotationBytes(path: String): Array<Byte> {
    let stat = FileInfo(path)
    if (!stat.isRegular() || stat.size <= 0 || stat.size > 4096) {
        throw IllegalStateException("invalid TLS rotation fixture material")
    }
    let data = Array<Byte>(stat.size, repeat: 0)
    let file = File(path, OpenMode.Read)
    try {
        var offset = 0
        while (offset < data.size) {
            let n = file.read(data[offset..data.size])
            if (n == 0) { throw IllegalStateException("short TLS rotation fixture material") }
            offset += n
        }
    } finally { file.close() }
    data
}

private func rotationPrepare(provider: RotationPreflight, trust: TlsTrustPolicy, identity: TlsLocalIdentity):
    HttpTlsRouteProfile {
    let index = provider.count
    let candidate = HttpTlsRouteProfile.prepareHttp2(provider, trust, identity: Some(identity))
    @Assert(provider.count, index + 1)
    let copy = provider.key(index)
    @Assert(!copy.isClosed() && !refEq(copy, identity.privateKey))
    candidate
}

private func rotationInstall(client: Http2Client, previous: HttpTlsRouteProfile, candidate: HttpTlsRouteProfile,
    expected: UInt64, options: IOOptions): Unit {
    let publication = client.rotateTls(candidate.prepareBinding(), options: options)
    publication.checkCleanup()
    @Assert(publication.generation == expected && publication.contextVersion == candidate.contextVersion)
    publication.previous.awaitRetired(options: options)
    @Assert(publication.previous.isRetired && previous.isRetired && !candidate.isRetired)
}

private func rotationTryClosed(client: Http2Client, route: RotationOfflineRoute, provider: RotationPreflight,
    material: RotationMaterial, previous: HttpTlsRouteProfile, options: IOOptions): HttpTlsRouteProfile {
    material.source.privateKey.close()
    let dns = client.rotateResolver(route, side: HttpDnsRoute.Origin, options: options)
    dns.checkCleanup()
    @Assert(dns.generation, 2u64)
    @Assert(dns.previous.isRetired)
    @Assert(provider.count, 101)
    @Assert(!previous.isRetired && !provider.key(100).isClosed())
    let _ = @AssertThrows[IllegalStateException](HttpTlsRouteProfile.prepareHttp2(provider, material.trust,
        identity: Some(material.source)))
    @Assert(provider.count, 101)
    @Assert(!previous.isRetired && !provider.key(100).isClosed())
    let control = rotationPrepare(provider, material.trust, material.control)
    rotationInstall(client, previous, control, 102u64, options)
    @Assert(provider.key(100).isClosed() && !provider.key(101).isClosed())
    control
}

private func rotationDrive(provider: RotationPreflight, material: RotationMaterial): Unit {
    let offline = RotationOfflineRoute()
    let options = IOOptions().withTimeout(10 * Duration.second, offline.clock)
    let assembled = HttpRoute(HttpCleartextAssembly(offline, resolver: Some(offline)))
    var active = rotationPrepare(provider, material.trust, material.source)
    let client = Http2Client(assembled, active.prepareBinding())
    try {
        for (index in 0..100) {
            let candidate = rotationPrepare(provider, material.trust, material.source)
            rotationInstall(client, active, candidate, UInt64(index + 2), options)
            @Assert(provider.key(index).isClosed() && !provider.key(index + 1).isClosed())
            @Assert(!material.source.privateKey.isClosed())
            active = candidate
        }
        active = rotationTryClosed(client, offline, provider, material, active, options)
        client.close(options: options)
        @Assert(active.isRetired && provider.allClosed())
        @Assert(provider.onlineCalls.load(), 0)
        let empty = client.observationSnapshot()
        @Assert(empty.connecting == 0 && empty.reusable == 0 && empty.draining == 0 && empty.quarantined == 0 &&
            empty.streamLeases == 0 && empty.waiting == 0)
        getStdOut().write("PASS h2-client-rapid tls=2..101 dns=2 preflights=101+1 closed-copy-count=102 online=0\n".toArray())
        getStdOut().flush()
    } finally { client.close(options: options) }
}

private func rotationMain(): Unit {
    let generator = getVariable("OROS_H2_ROTATION_MATERIAL").getOrThrow({ =>
        IllegalStateException("set OROS_H2_ROTATION_MATERIAL to the native material generator")
    })
    let work = Directory.createTemp(getVariable("TMPDIR") ?? ".").toString()
    try {
        let process = launch("python3", [generator, work], stdIn: ProcessRedirect.Inherit,
            stdOut: ProcessRedirect.Inherit, stdErr: ProcessRedirect.Inherit)
        try { @Assert(process.wait(timeout: Some(8 * Duration.second)), 0) }
        finally { if (process.isAlive()) { process.terminate(force: true); let _ = process.wait() } }
        let material = RotationMaterial(work)
        try {
            let provider = RotationPreflight(openAwsLcProvider())
            try { rotationDrive(provider, material) } finally { provider.close() }
        } finally { material.close() }
    } finally { removeIfExists(work, recursive: true) }
}

@Test
func rapidTlsRotationsRetireKeysWithoutReopeningClosedSourceOnDnsChange(): Unit {
    spawnScoped { => rotationMain() }.await()
}
