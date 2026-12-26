/* Rotate one active H2 pool against an independent peer that enforces mTLS. */
package oros_tls_alpn_loopback

import oros.concurrent.spawnScoped
import oros.http.{Http2Client, Http2PoolPolicy, Http2Stream, HttpCleartextAssembly, HttpPoolRetirementMode, HttpRoute}
import oros.http.secure.HttpTlsRouteProfile
import oros.io.{DirectReader, IOErrorKind, IOException, IOOptions}
import oros.net.{DnsHostsFile, HostsFileResolver}
import oros.tls.{TlsCertificate, TlsCertificateChain, TlsErrorCode, TlsException, TlsLocalIdentity, TlsPrivateKey,
    TlsProvider, TlsSecurityProfile, TlsTrustPolicy}
import oros_awslc.openAwsLcProvider
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.collection.ArrayList
import std.convert.Parsable
import std.env.{getStdOut, getVariable}
import std.fs.{Directory, File, FileInfo, OpenMode, removeIfExists}
import std.process.{ProcessRedirect, SubProcess, launch}
import std.unittest.*
import std.unittest.testmacro.*

private class MtlsPeer {
    private let process: SubProcess
    let work: String
    let base: String

    init(process: SubProcess, work: String) {
        this.process = process
        this.work = work
        let hello = event(process)
        if (!hello.startsWith("PORT ")) { throw IllegalStateException("the mTLS peer did not announce its port") }
        let port = UInt16.parse(hello[5..hello.size])
        base = "https://peer.example.test:${port}"
    }

    private static func event(process: SubProcess): String {
        let bytes = ArrayList<Byte>()
        let byte = Array<Byte>(1, repeat: 0)
        while (bytes.size < 160) {
            if (process.stdOutPipe.read(byte) != 1) { throw IllegalStateException("missing mTLS peer event") }
            if (byte[0] == b'\n') { return String.fromUtf8(bytes.toArray()) }
            bytes.add(byte[0])
        }
        throw IllegalStateException("overlong mTLS peer event")
    }

    func expect(expected: String): Unit {
        let line = event(process)
        if (line != expected) { throw IllegalStateException("expected peer '${expected}', observed '${line}'") }
        getStdOut().write("${line}\n".toArray())
        getStdOut().flush()
    }

    func bytes(name: String): Array<Byte> {
        let path = "${work}/${name}"
        let info = FileInfo(path)
        if (!info.isRegular() || info.size <= 0 || info.size > 4096) {
            throw IllegalStateException("invalid mTLS fixture material")
        }
        let data = Array<Byte>(info.size, repeat: 0)
        let file = File(path, OpenMode.Read)
        try {
            var offset = 0
            while (offset < data.size) {
                let n = file.read(data[offset..data.size])
                if (n <= 0) { throw IllegalStateException("truncated mTLS fixture material") }
                offset += n
            }
        } finally { file.close() }
        data
    }
}

private func mtlsRead(reader: DirectReader, size: Int64, options: IOOptions): Array<Byte> {
    let bytes = Array<Byte>(size, repeat: 0)
    var offset = 0
    while (offset < size) {
        let n = reader.read(bytes.slice(offset, size - offset), options: options)
        @Assert(n > 0)
        offset += n
    }
    bytes
}

private func mtlsGet(client: Http2Client, url: String, options: IOOptions): Http2Stream {
    client.openRequest(url, "GET", endStreamOnHeaders: true, options: options)
}

private func mtlsEcho(client: Http2Client, peer: MtlsPeer, options: IOOptions): Unit {
    let stream = mtlsGet(client, peer.base + "/echo", options)
    try {
        @Assert(stream.awaitResponse(options: options).status, 200)
        @Assert(mtlsRead(stream.reader(), 4, options), "none".toArray())
        @Assert(stream.reader().read(Array<Byte>(1, repeat: 0), options: options), 0)
    } finally { stream.close(options: options) }
}

private func mtlsQuiet(client: Http2Client): Unit {
    let state = client.observationSnapshot()
    @Assert(state.connecting == 0 && state.reusable == 0 && state.draining == 0 && state.quarantined == 0)
}

private func mtlsMissingCertificate(error: Exception): Bool {
    if (let Some(tls) <- (error as TlsException) && tls.tlsCode == TlsErrorCode.ClientCertificateRequired) {
        return true
    }
    if (let Some(io) <- (error as IOException)) { return io.causes.any(mtlsMissingCertificate) }
    false
}

private func mtlsRemove(client: Http2Client, peer: MtlsPeer, before: HttpTlsRouteProfile,
    anonymous: HttpTlsRouteProfile, options: IOOptions): Unit {
    let hold = mtlsGet(client, peer.base + "/hold", options)
    let retired = try {
        @Assert(hold.awaitResponse(options: options).status, 200)
        let reader = hold.reader()
        let prefix = mtlsRead(reader, 4096, options)
        @Assert(prefix, Array<Byte>(4096, { i => UInt8((i * 17 + 7) % 251) }))
        mtlsEcho(client, peer, options)
        peer.expect("OLD authenticated leaf=exact resumed=false streams=1,3 prefix=4096")
        @Assert(client.observationSnapshot().streamLeases, 1)
        let update = client.rotateTls(anonymous.prepareBinding(), mode: HttpPoolRetirementMode.SecurityReplacement,
            options: options)
        update.checkCleanup()
        @Assert(update.generation, 2u64)
        for (cap in [0, 1]) {
            let dest = Array<Byte>(cap, repeat: 0xff)
            let stopped = @AssertThrows[IOException](reader.read(dest, options: options))
            @Assert(stopped.kind == IOErrorKind.Closed && stopped.transferred == 0)
            if (cap == 1) { @Assert(dest[0], 0xffu8) }
        }
        peer.expect("OLD terminal=abrupt")
        mtlsQuiet(client)
        @Assert(!update.previous.isRetired && !before.isRetired)
        update.previous
    } finally { hold.close(options: options) }
    retired.awaitRetired(options: options)
    @Assert(before.isRetired && !anonymous.isRetired)
    let denied = @AssertThrows[IOException](mtlsEcho(client, peer, options))
    peer.expect("ANONYMOUS missing-client-certificate authenticated=false http=0")
    if (!mtlsMissingCertificate(denied)) {
        throw IllegalStateException("the rejected exchange lost its missing client certificate: ${denied}")
    }
    mtlsQuiet(client)
}

private func mtlsDrive(peer: MtlsPeer, provider: TlsProvider, network: LinuxNetworkEngine,
    identity: TlsLocalIdentity, options: IOOptions): Unit {
    let trust = TlsTrustPolicy.customRoots(TlsCertificateChain([TlsCertificate(peer.bytes("root.der"))]))
    let strict = TlsSecurityProfile.StrictTls13
    let first = HttpTlsRouteProfile.prepareHttp2(provider, trust, identity: Some(identity), policy: strict)
    let anonymous = HttpTlsRouteProfile.prepareHttp2(provider, trust, policy: strict)
    let resolver = HostsFileResolver(DnsHostsFile.load(path: peer.work + "/hosts"), clock: network.clock)
    let route = HttpRoute(HttpCleartextAssembly(network, resolver: Some(resolver)))
    let client = Http2Client(route, first.prepareBinding(), policy: Http2PoolPolicy(maximumConnections: 1,
        maximumConnectionsPerOrigin: 1, maximumWaiters: 0))
    try {
        mtlsRemove(client, peer, first, anonymous, options)
        let restored = HttpTlsRouteProfile.prepareHttp2(provider, trust, identity: Some(identity), policy: strict)
        let installed = client.rotateTls(restored.prepareBinding(), mode: HttpPoolRetirementMode.SecurityReplacement,
            options: options)
        installed.checkCleanup()
        @Assert(installed.generation, 3u64)
        installed.previous.awaitRetired(options: options)
        @Assert(first.isRetired && anonymous.isRetired && !restored.isRetired)
        @Assert(!identity.privateKey.isClosed())
        mtlsEcho(client, peer, options)
        peer.expect("RESTORED authenticated leaf=exact resumed=false bytes=4")
        client.close(options: options)
        @Assert(restored.isRetired)
        mtlsQuiet(client)
        peer.expect("RESTORED terminal=abrupt")
        peer.expect("PEER PASS h2-mtls accepts=3")
    } finally { client.close(options: options) }
}

private func mtlsMain(): Unit {
    let script = getVariable("OROS_H2_MTLS_PEER").getOrThrow({ =>
        IllegalStateException("set OROS_H2_MTLS_PEER to consumer/interop/h2_client_mtls_rotation_interop.py")
    })
    let work = Directory.createTemp(getVariable("TMPDIR") ?? ".").toString()
    try {
        let process = launch("python3", [script, work], stdIn: ProcessRedirect.Inherit, stdOut: ProcessRedirect.Pipe,
            stdErr: ProcessRedirect.Inherit)
        try {
            let peer = MtlsPeer(process, work)
            let der = peer.bytes("client.pk8")
            let key = try { TlsPrivateKey.pkcs8(der) } finally { for (i in 0..der.size) { der[i] = 0 } }
            try {
                let identity = TlsLocalIdentity(TlsCertificateChain([TlsCertificate(peer.bytes("client.der"))]), key)
                let provider = openAwsLcProvider(enableClientSessions: true)
                try {
                    let streams = LinuxStreamEngine()
                    try {
                        let network = LinuxNetworkEngine(streams: streams)
                        try { mtlsDrive(peer, provider, network, identity,
                            IOOptions().withTimeout(18 * Duration.second, network.clock)) }
                        finally { network.shutdown() }
                    } finally { streams.shutdown() }
                } finally { provider.close() }
            } finally { key.close() }
            @Assert(process.wait(timeout: Some(6 * Duration.second)), 0)
        } finally { if (process.isAlive()) { process.terminate(force: true); let _ = process.wait() } }
    } finally { removeIfExists(work, recursive: true) }
}

@Test
func mtlsIdentityRemovalRevokesOldBodyAndRestorationMakesFreshAuthenticatedExchange(): Unit {
    spawnScoped { => mtlsMain() }.await()
}
