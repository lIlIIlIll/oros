/*
 * Managed consumer proof for the D-028 SecurityReplacement native slice.
 *
 * Explicit opt-in only: `OROS_H2_SECURITY_PEER` must name
 * `consumer/interop/h2_client_security_interop.py`; without it this test fails instead
 * of self-skipping.
 *
 * Strict role only (`Http2Client`), real AWS-LC archive, real loopback TCP.
 * Sequence, all on the same pool:
 *
 * 1. `prepareHttp2` rejects invalid DER while an incumbent is already in use;
 *    subsequent requests still use that same physical H2 socket.
 * 2. Graceful publication emits GOAWAY while 4096 bytes of a third body are
 *    parked. The replacement generation opens no socket.
 * 3. SecurityReplacement publishes a binding with different trust and revokes
 *    the earlier draining connection before the caller closes its body.
 * 4. The held view reports Closed(0); both generation receipts wait for the
 *    caller to release it even after the peer observes physical termination.
 * 5. Two fresh attempts under removed trust fail before any application bytes.
 *    Restored trust completes a TLS 1.3 / h2 exchange and clean close_notify.
 */
package oros_tls_alpn_loopback

import oros.concurrent.spawnScoped
import oros.http.{Http2Client, Http2PoolPolicy, Http2Stream, HttpCleartextAssembly, HttpPoolRetirementMode, HttpRoute}
import oros.http.secure.HttpTlsRouteProfile
import oros.io.{DirectReader, IOErrorKind, IOException, IOOptions}
import oros.net.{DnsHostsFile, HostsFileResolver}
import oros.tls.{TlsCertificate, TlsCertificateChain, TlsErrorCode, TlsException, TlsProvider, TlsSecurityProfile,
    TlsTrustPolicy}
import oros_awslc.openAwsLcProvider
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.collection.ArrayList
import std.convert.Parsable
import std.env.{getStdOut, getVariable}
import std.fs.{Directory, File, FileInfo, OpenMode, removeIfExists}
import std.io.InputStream
import std.process.{ProcessRedirect, SubProcess, launch}
import std.unittest.*
import std.unittest.testmacro.*

private let SECURITY_GEN1_SIZE: Int64 = 32
private let SECURITY_HELD_PREFIX: Int64 = 4096
private let SECURITY_FINAL_SIZE: Int64 = 32
private let SECURITY_HOST: String = "peer.example.test"

private let SECURITY_GEN1_DIGEST: UInt64 = 0x48dfc2bb2dc40fa5
private let SECURITY_FINAL_DIGEST: UInt64 = 0xddbd01565aa69085

private func securityBytes(path: String): Array<Byte> {
    let info = FileInfo(path)
    if (!info.isRegular() || info.size <= 0 || info.size > 262144) {
        throw IllegalStateException("bad TLS material file")
    }
    let bytes = Array<Byte>(info.size, repeat: 0)
    let input = File(path, OpenMode.Read)
    try {
        var offset: Int64 = 0
        while (offset < bytes.size) {
            let count = input.read(bytes[offset..bytes.size])
            if (count == 0) { throw IllegalStateException("truncated TLS material") }
            offset += count
        }
        bytes
    } finally { input.close() }
}

private func securityTrust(work: String, name: String): TlsTrustPolicy {
    TlsTrustPolicy.customRoots(TlsCertificateChain([TlsCertificate(securityBytes("${work}/${name}.der"))]))
}

private func securityLine(stream: InputStream): String {
    let out = ArrayList<Byte>()
    let one = Array<Byte>(1, repeat: 0)
    while (true) {
        if (stream.read(one) != 1) { throw IllegalStateException("the peer ended before its next line") }
        if (one[0] == 0x0a) { break }
        out.add(one[0])
    }
    String.fromUtf8(out.toArray())
}

private func securityEmit(text: String): Unit {
    getStdOut().write("${text}\n".toArray())
    getStdOut().flush()
}

@OverflowWrapping
private func securityDigestInto(hash: UInt64, bytes: Array<Byte>): UInt64 {
    var state = hash
    for (byte in bytes) {
        state = state ^ UInt64(byte)
        state = state * 1099511628211
    }
    state
}

private func securityDigest(bytes: Array<Byte>): UInt64 { securityDigestInto(14695981039346656037, bytes) }

private func securityReadExact(reader: DirectReader, destination: Array<Byte>, options: IOOptions): Unit {
    var offset: Int64 = 0
    while (offset < destination.size) {
        let count = reader.read(destination.slice(offset, destination.size - offset), options: options)
        if (count <= 0) { throw IllegalStateException("response body ended early: read=${offset}") }
        offset += count
    }
}

private func securityReadAll(reader: DirectReader, size: Int64, options: IOOptions): Array<Byte> {
    let payload = Array<Byte>(size, repeat: 0)
    securityReadExact(reader, payload, options)
    let trailer = Array<Byte>(1, repeat: 0)
    if (reader.read(trailer, options: options) != 0) {
        throw IllegalStateException("response body exceeded its declared length")
    }
    payload
}

private func securityRequireDigest(payload: Array<Byte>, expected: UInt64, label: String): Unit {
    if (payload.size == 0 || securityDigest(payload) != expected) {
        throw IllegalStateException("${label} payload digest differs: bytes=${payload.size}")
    }
}

private class SecurityPeer {
    let process: SubProcess
    let work: String
    let port: UInt16
    let authority: String

    init(process: SubProcess, work: String, port: UInt16) {
        this.process = process
        this.work = work
        this.port = port
        authority = "${SECURITY_HOST}:${port}"
    }

    func expect(prefix: String): Unit {
        let line = securityLine(process.stdOutPipe)
        if (!line.startsWith(prefix)) {
            throw IllegalStateException("peer reported '${line}', expected '${prefix}'")
        }
        securityEmit(line)
    }

    func finish(): Unit {
        let status = process.wait(timeout: Some(120 * Duration.second))
        if (status != 0) { throw IllegalStateException("the independent peer exited with ${status}") }
    }

    func stop(): Unit {
        try { if (process.isAlive()) { process.terminate(force: true) } } catch (_: Exception) {}
        try { let _ = process.wait(timeout: Some(10 * Duration.second)) } catch (_: Exception) {}
    }
}

private func securityStart(script: String, work: String): SecurityPeer {
    let process = launch("python3", [script, "peer", "strict", work],
        stdIn: ProcessRedirect.Inherit, stdOut: ProcessRedirect.Pipe, stdErr: ProcessRedirect.Inherit)
    let line = securityLine(process.stdOutPipe)
    if (!line.startsWith("PORT ")) { throw IllegalStateException("the peer did not announce a port: ${line}") }
    SecurityPeer(process, work, UInt16.parse(line[5..line.size]))
}

private func securityInvariant(client: Http2Client, label: String, leases: Int64): Unit {
    let snapshot = client.observationSnapshot()
    if (snapshot.connecting != 0 || snapshot.waiting != 0) {
        throw IllegalStateException("${label} left an opening or a pool waiter")
    }
    if (snapshot.streamLeases != leases) {
        throw IllegalStateException("${label} retained ${snapshot.streamLeases} stream leases, expected ${leases}")
    }
}

private func securityRequest(client: Http2Client, peer: SecurityPeer, path: String, options: IOOptions): Http2Stream {
    let stream = client.openRequest("https://${peer.authority}${path}", "GET", endStreamOnHeaders: true,
        options: options)
    if (stream.awaitResponse(options: options).status != 200) {
        throw IllegalStateException("${path} did not answer 200")
    }
    stream
}

/* The invalid-DER candidate never obtains a binding or dials. The peer
 * requires the next request to use the same connection as the incumbent. */
private func securityRejectInvalidDer(provider: TlsProvider): Unit {
    let broken = TlsTrustPolicy.customRoots(TlsCertificateChain([TlsCertificate(Array<Byte>(96, repeat: 0x5a))]))
    let failure = try {
        let _ = HttpTlsRouteProfile.prepareHttp2(provider, broken)
        None<TlsException>
    } catch (error: TlsException) { Some(error) }
    if (let Some(error) <- failure) {
        if (error.tlsCode != TlsErrorCode.ProviderFailure || error.providerStatus != 6) {
            throw IllegalStateException("invalid DER reported ${error.tlsCode}/${error.providerStatus}")
        }
        securityEmit("REJECT invalid_der code=${error.tlsCode} status=${error.providerStatus}")
    } else {
        throw IllegalStateException("an invalid DER root was accepted")
    }
}

private func securityRun(provider: TlsProvider, network: LinuxNetworkEngine, peer: SecurityPeer,
    options: IOOptions): Unit {
    let route = HttpRoute(HttpCleartextAssembly(network,
        resolver: Some(HostsFileResolver(DnsHostsFile.load(path: peer.work + "/hosts"), clock: network.clock))))
    let gen1Profile = HttpTlsRouteProfile.prepareHttp2(provider, securityTrust(peer.work, "root"))
    let gen2Profile = HttpTlsRouteProfile.prepareHttp2(provider, securityTrust(peer.work, "root2"))
    let gen3Profile = HttpTlsRouteProfile.prepareHttp2(provider, securityTrust(peer.work, "root3"),
        policy: TlsSecurityProfile.StrictTls13)
    let gen4Profile = HttpTlsRouteProfile.prepareHttp2(provider, securityTrust(peer.work, "root2"),
        policy: TlsSecurityProfile.StrictTls13)

    let incumbent = gen1Profile.prepareBinding()
    let client = Http2Client(route, incumbent, policy: Http2PoolPolicy(maximumConnections: 1,
        maximumConnectionsPerOrigin: 1, maximumWaiters: 0))
    var held: ?Http2Stream = None
    try {
        let first = securityRequest(client, peer, "/gen1", options)
        try {
            securityRequireDigest(securityReadAll(first.reader(), SECURITY_GEN1_SIZE, options),
                SECURITY_GEN1_DIGEST, "incumbent")
        } finally { first.close(options: options) }
        securityInvariant(client, "first", 0)

        securityRejectInvalidDer(provider)
        let reuse = securityRequest(client, peer, "/gen1-reuse", options)
        try {
            securityRequireDigest(securityReadAll(reuse.reader(), SECURITY_GEN1_SIZE, options),
                SECURITY_GEN1_DIGEST, "same-socket reuse")
        } finally { reuse.close(options: options) }
        securityInvariant(client, "reuse", 0)
        securityEmit("REUSE same_socket=true leases=0")

        let parked = securityRequest(client, peer, "/held", options)
        held = Some(parked)
        let reader = parked.reader()
        let prefix = Array<Byte>(SECURITY_HELD_PREFIX, repeat: 0)
        securityReadExact(reader, prefix, options)
        peer.expect("HELD prefix=4096")
        peer.expect("GEN1 same_socket streams=1,3,5")
        if (securityDigest(prefix) != 0xef616c516ecd6325) {
            throw IllegalStateException("the held prefix is not the peer's first 4096 bytes")
        }
        securityInvariant(client, "held", 1)
        securityEmit("HELD prefix=4096 parked=true")

        let draining = client.rotateTls(gen2Profile.prepareBinding(), mode: HttpPoolRetirementMode.Graceful,
            options: options)
        draining.checkCleanup()
        if (draining.generation != 2 || draining.previous.isRetired) {
            throw IllegalStateException("the Graceful publication settled the incumbent too early")
        }
        securityEmit("GRACEFUL generation=2 previousRetired=false")
        peer.expect("OLD goaway no-error last=0")
        @Assert(reader.read(Array<Byte>(), options: options), 0)

        // The replacement selects every earlier generation, including the
        // Graceful one that still holds the parked body.
        let replacement = client.rotateTls(gen3Profile.prepareBinding(),
            mode: HttpPoolRetirementMode.SecurityReplacement, options: options)
        replacement.checkCleanup()
        if (replacement.generation != 3) {
            throw IllegalStateException("the SecurityReplacement did not publish a third generation")
        }
        for (capacity in [0, 1]) {
            let destination = Array<Byte>(capacity, repeat: 0xff)
            let refused = @AssertThrows[IOException](reader.read(destination, options: options))
            @Assert(refused.kind == IOErrorKind.Closed && refused.transferred == 0)
            if (capacity > 0) { @Assert(destination[0], 0xffu8) }
        }
        securityEmit("REVOKED view=Closed transferred=0 empty_and_nonempty=true")
        // The snapshot counts leases on registered physical entries. The
        // separate configuration receipts still track the detached old view.
        securityInvariant(client, "revoked", 0)

        peer.expect("OLD terminal=abrupt")
        @Assert(!draining.previous.isRetired)
        @Assert(!replacement.previous.isRetired)
        @Assert(!gen1Profile.isRetired)
        securityEmit("OLD TCP retired before caller release; logical receipts pending")
        parked.close(options: options)
        held = None
        draining.previous.awaitRetired(options: options)
        replacement.previous.awaitRetired(options: options)
        securityInvariant(client, "release", 0)

        for (attempt in [1, 2]) {
            let error = @AssertThrows[TlsException](client.openRequest("https://${peer.authority}/final", "GET",
                endStreamOnHeaders: true, options: options))
            @Assert(error.tlsCode == TlsErrorCode.CertificateUntrusted)
            peer.expect("REJECT attempt=${attempt} ")
            securityInvariant(client, "removed", 0)
        }
        @Assert(gen1Profile.isRetired && gen2Profile.isRetired && !gen3Profile.isRetired)
        let rejectedState = client.observationSnapshot()
        @Assert(rejectedState.connecting == 0 && rejectedState.reusable == 0 && rejectedState.draining == 0 &&
            rejectedState.quarantined == 0)
        securityEmit("TLS owners after trust rejection=1 physical=0")
        let restored = client.rotateTls(gen4Profile.prepareBinding(), options: options)
        restored.checkCleanup()
        @Assert(restored.generation, 4u64)
        restored.previous.awaitRetired(options: options)
        securityEmit("REJECT removed_trust code=CertificateUntrusted attempts=2 bytes=0")

        let final = securityRequest(client, peer, "/final", options)
        try {
            securityRequireDigest(securityReadAll(final.reader(), SECURITY_FINAL_SIZE, options),
                SECURITY_FINAL_DIGEST, "final")
            securityEmit("EXCHANGE final bytes=32 peer_tls=TLSv1.3")
        } finally { final.close(options: options) }

        client.retireGeneration(HttpPoolRetirementMode.Graceful, options: options).awaitRetired(options: options)
        client.close(options: options)
        @Assert(gen1Profile.isRetired && gen2Profile.isRetired && gen3Profile.isRetired && gen4Profile.isRetired)
        securityEmit("TLS owners after whole pool retired=0")
        securityInvariant(client, "close", 0)
        let drained = client.observationSnapshot()
        @Assert(drained.reusable == 0 && drained.draining == 0 && drained.quarantined == 0)
        peer.expect("FINAL close close-notify")
        peer.expect("PEER PASS")
        peer.finish()
        securityEmit("PASS h2-client-security strict generations=4 revoked=Closed(0) rejects=2")
    } finally {
        if (let Some(stream) <- held) { try { stream.close(options: options) } catch (_: Exception) {} }
        try { client.close(options: options) } catch (_: Exception) {}
        try { let _ = gen1Profile.retire() } catch (_: Exception) {}
        try { let _ = gen2Profile.retire() } catch (_: Exception) {}
        try { let _ = gen3Profile.retire() } catch (_: Exception) {}
        try { let _ = gen4Profile.retire() } catch (_: Exception) {}
    }
}

private func securityMain(): Unit {
    let script = getVariable("OROS_H2_SECURITY_PEER").getOrThrow({
        => IllegalStateException(
            "This fixture requires OROS_H2_SECURITY_PEER=/path/to/h2_client_security_interop.py; " +
            "it never self-skips")
    })
    let work = Directory.createTemp(getVariable("TMPDIR") ?? ".").toString()
    var peer: ?SecurityPeer = None
    let provider = openAwsLcProvider()
    let streams = LinuxStreamEngine()
    try {
        let network = LinuxNetworkEngine(streams: streams)
        try {
            let started = securityStart(script, work)
            peer = Some(started)
            securityRun(provider, network, started, IOOptions().withTimeout(45 * Duration.second, network.clock))
        } finally { network.shutdown() }
    } finally {
        if (let Some(running) <- peer) { running.stop() }
        try { streams.shutdown() } finally { provider.close() }
        removeIfExists(work, recursive: true)
    }
}

@Test
func strictHttp2SecurityReplacementRevokesHeldBodyAndRequiresNewTrust(): Unit {
    spawnScoped { => securityMain() }.await()
}
