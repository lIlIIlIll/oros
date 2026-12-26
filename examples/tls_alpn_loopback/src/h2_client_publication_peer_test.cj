/*
 * Managed consumer proof for the D-028 strict/adaptive HTTP/2 native slice.
 *
 * Explicit opt-in only: this test runs when `OROS_H2_PUBLICATION_PEER` names the
 * independent Python peer (`consumer/interop/h2_client_publication_interop.py`). It
 * fails instead of self-skipping, so a green run always means the real peer ran.
 *
 * Per prepared role (`strict` = Http2Client, `adaptive` = HttpAdaptiveClient)
 * over the real AWS-LC archive and real loopback TCP:
 *
 *   HttpTlsRouteProfile.prepareHttp2/prepareAdaptive -> .prepareBinding()
 *   -> a raw HttpRoute (managed TCP only, no preconfigured TLS assembly)
 *   -> Http2Client/HttpAdaptiveClient -> .rotateTls(newerBinding, Graceful)
 *
 * The peer moves a 262144-byte response on TLS 1.2 with ALPN h2, answers a
 * sibling stream on that same socket, keeps the first body incomplete at the
 * Graceful publication, and opens a second TCP connection negotiating TLS 1.3
 * with the same SNI and ALPN while the old body is still parked. The older
 * generation's receipt must remain unsettled until that body is released, and
 * both connections must end with a real close_notify.
 *
 * Payload bytes are verified against exact FNV-1a 64 digests and lengths, so a
 * truncated tail, a substituted generation or a replayed prefix fails. There
 * are no sleeps: every step is gated on a peer-observed fact.
 */
package oros_tls_alpn_loopback

import oros.concurrent.spawnScoped
import oros.http.{Http1ClientRequest, HttpAdaptiveClient, HttpAdaptiveResponse, Http2Client, Http2PoolPolicy, Http2Stream,
    HttpCleartextAssembly, HttpClientSecurityBinding, HttpMethod, HttpPoolRetirement, HttpPoolRetirementMode, HttpRoute,
    HttpTlsPublication}
import oros.http.secure.HttpTlsRouteProfile
import oros.io.{DirectReader, IOOptions}
import oros.net.{DnsHostsFile, HostsFileResolver}
import oros.tls.{TlsCertificate, TlsCertificateChain, TlsProvider, TlsSecurityProfile, TlsTrustPolicy}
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

private let PUBLICATION_OLD_SIZE: Int64 = 262144
private let PUBLICATION_PREFIX_SIZE: Int64 = 4096
private let PUBLICATION_SIBLING_SIZE: Int64 = 32
private let PUBLICATION_NEW_SIZE: Int64 = 4096
private let PUBLICATION_HOST: String = "peer.example.test"

/* Exact FNV-1a 64 digests of the peer's deterministic payloads. */
private let PUBLICATION_PREFIX_DIGEST: UInt64 = 0x3abe50c59a5312a9
private let PUBLICATION_OLD_DIGEST: UInt64 = 0x63c04732ee328a62
private let PUBLICATION_SIBLING_DIGEST: UInt64 = 0xddbd01565aa69085
private let PUBLICATION_NEW_DIGEST: UInt64 = 0x14e7a6d235c18325

private func publicationMaterial(path: String): Array<Byte> {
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

private func publicationTrust(path: String): TlsTrustPolicy {
    TlsTrustPolicy.customRoots(TlsCertificateChain([TlsCertificate(publicationMaterial(path))]))
}

private func publicationLine(stream: InputStream): String {
    let out = ArrayList<Byte>()
    let one = Array<Byte>(1, repeat: 0)
    while (true) {
        if (stream.read(one) != 1) { throw IllegalStateException("the peer ended before its next line") }
        if (one[0] == 0x0a) { break }
        out.add(one[0])
    }
    String.fromUtf8(out.toArray())
}

private func publicationExpect(stream: InputStream, prefix: String): String {
    let line = publicationLine(stream)
    if (!line.startsWith(prefix)) { throw IllegalStateException("peer reported '${line}', expected '${prefix}'") }
    line
}

private func publicationEmit(text: String): Unit {
    getStdOut().write("${text}\n".toArray())
    getStdOut().flush()
}

/* FNV-1a 64; wrapping multiplication is the algorithm, not an error. */
@OverflowWrapping
private func publicationDigestInto(hash: UInt64, bytes: Array<Byte>): UInt64 {
    var state = hash
    for (byte in bytes) {
        state = state ^ UInt64(byte)
        state = state * 1099511628211
    }
    state
}

private func publicationDigest(bytes: Array<Byte>): UInt64 {
    publicationDigestInto(14695981039346656037, bytes)
}

private func publicationReadExact(reader: DirectReader, destination: Array<Byte>, options: IOOptions): Unit {
    var offset: Int64 = 0
    while (offset < destination.size) {
        let count = reader.read(destination.slice(offset, destination.size - offset), options: options)
        if (count <= 0) { throw IllegalStateException("response body ended early: read=${offset}") }
        offset += count
    }
}

private func publicationReadAll(reader: DirectReader, size: Int64, options: IOOptions): Array<Byte> {
    let payload = Array<Byte>(size, repeat: 0)
    publicationReadExact(reader, payload, options)
    let trailer = Array<Byte>(1, repeat: 0)
    if (reader.read(trailer, options: options) != 0) {
        throw IllegalStateException("response body exceeded its declared length")
    }
    payload
}

private func publicationRequireDigest(payload: Array<Byte>, expected: UInt64, label: String): Unit {
    if (payload.size == 0 || publicationDigest(payload) != expected) {
        throw IllegalStateException("${label} payload digest differs: bytes=${payload.size}")
    }
}

/* A publication must not leave an opening or a waiter behind in the same pool;
 * the later request has to reach a genuinely new physical connection. */
private func publicationRequireQuiet(snapshot: (Int64, Int64), label: String): Unit {
    let (connecting, waiting) = snapshot
    if (connecting != 0 || waiting != 0) {
        throw IllegalStateException("${label} left an opening or a pool waiter")
    }
}

private func publicationPool(): Http2PoolPolicy {
    Http2PoolPolicy(maximumConnections: 2, maximumConnectionsPerOrigin: 2, maximumWaiters: 0)
}

private class PublicationPeer {
    let process: SubProcess
    let work: String
    let port: UInt16
    let authority: String

    init(process: SubProcess, work: String, port: UInt16) {
        this.process = process
        this.work = work
        this.port = port
        authority = "${PUBLICATION_HOST}:${port}"
    }

    func expect(prefix: String): Unit { publicationEmit(publicationExpect(process.stdOutPipe, prefix)) }

    func permit(step: Byte): Unit {
        process.stdInPipe.write([step, b'\n'])
        process.stdInPipe.flush()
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

private func publicationStart(peerScript: String, work: String, mode: String): PublicationPeer {
    let process = launch("python3", [peerScript, "peer", mode, work],
        stdIn: ProcessRedirect.Pipe, stdOut: ProcessRedirect.Pipe, stdErr: ProcessRedirect.Inherit)
    let line = publicationLine(process.stdOutPipe)
    if (!line.startsWith("PORT ")) { throw IllegalStateException("the peer did not announce a port: ${line}") }
    PublicationPeer(process, work, UInt16.parse(line[5..line.size]))
}

private func publicationRoute(network: LinuxNetworkEngine, hosts: String): HttpRoute {
    let resolver = HostsFileResolver(DnsHostsFile.load(path: hosts), clock: network.clock)
    HttpRoute(HttpCleartextAssembly(network, resolver: Some(resolver)))
}

/* Shared body/tail checks: the held response must be the old generation's exact
 * 262144 bytes, and the hash must continue across the prefix boundary. */
private func publicationConsumeHeld(reader: DirectReader, prefix: Array<Byte>, options: IOOptions,
    peer: PublicationPeer): Unit {
    if (publicationDigest(prefix) != PUBLICATION_PREFIX_DIGEST) {
        throw IllegalStateException("the held prefix is not the peer's first 4096 bytes")
    }
    publicationEmit("HELD prefix=4096 parked=true")
    peer.permit(b'1')
    let remainder = Array<Byte>(PUBLICATION_OLD_SIZE - PUBLICATION_PREFIX_SIZE, repeat: 0)
    publicationReadExact(reader, remainder, options)
    let combined = publicationDigestInto(publicationDigest(prefix), remainder)
    if (combined != PUBLICATION_OLD_DIGEST) {
        throw IllegalStateException("the held response is not the old generation's exact 262144 bytes")
    }
    let trailer = Array<Byte>(1, repeat: 0)
    if (reader.read(trailer, options: options) != 0) {
        throw IllegalStateException("the held response exceeded its declared length")
    }
    peer.expect("BODY sent=262144")
    publicationEmit("BODY released=258048 exact=true")
}

private func publicationRetireOld(stream: Http2Stream, receipt: HttpPoolRetirement, peer: PublicationPeer,
    options: IOOptions): Unit {
    let release = spawnScoped { => stream.close(options: options) }
    peer.expect("OLD notify withheld-response=true")
    try { @Assert(!receipt.isRetired) }
    finally { peer.permit(b'2') }
    release.await()
    receipt.awaitRetired(options: options)
    peer.expect("OLD close close-notify")
    publicationEmit("RETIRED previous=true after_body_and_tls_close=true")
}

private func publicationRejectPreparedBinding(profile: HttpTlsRouteProfile,
    publish: (HttpClientSecurityBinding) -> HttpTlsPublication): Unit {
    let binding = profile.prepareBinding()
    try {
        // The valid preparation owns a provisional pin. Sealing the profile
        // makes promotion fail, not preparation or entry-point validation.
        @Assert(!profile.retire())
        let _ = @AssertThrows[IllegalStateException](publish(binding))
        @Assert(profile.isRetired)
        publicationEmit("ROLLBACK prepared-tls rejected=true retired=true")
    } finally {
        binding.discard()
        let _ = profile.retire()
    }
}

private func publicationStrict(provider: TlsProvider, network: LinuxNetworkEngine, peer: PublicationPeer,
    options: IOOptions): Unit {
    let route = publicationRoute(network, peer.work + "/hosts")
    let oldProfile = HttpTlsRouteProfile.prepareHttp2(provider, publicationTrust(peer.work + "/old/root.der"))
    let newProfile = HttpTlsRouteProfile.prepareHttp2(provider, publicationTrust(peer.work + "/new/root.der"),
        policy: TlsSecurityProfile.StrictTls13)
    let old = oldProfile.prepareBinding()
    let fresh = newProfile.prepareBinding()
    var published = false
    let client = Http2Client(route, old, policy: publicationPool())
    var first: ?Http2Stream = None
    try {
        let stream = client.openRequest("https://${peer.authority}/old-hold", "GET",
            endStreamOnHeaders: true, options: options)
        first = Some(stream)
        if (stream.awaitResponse(options: options).status != 200) {
            throw IllegalStateException("the old generation did not answer 200")
        }
        let reader = stream.reader()
        let prefix = Array<Byte>(PUBLICATION_PREFIX_SIZE, repeat: 0)
        publicationReadExact(reader, prefix, options)

        publicationRejectPreparedBinding(
            HttpTlsRouteProfile.prepareHttp2(provider, publicationTrust(peer.work + "/new/root.der")),
            { binding => client.rotateTls(binding, mode: HttpPoolRetirementMode.SecurityReplacement, options: options) })

        let sibling = client.openRequest("https://${peer.authority}/old-sibling", "GET",
            endStreamOnHeaders: true, options: options)
        try {
            if (sibling.awaitResponse(options: options).status != 200) {
                throw IllegalStateException("the sibling stream did not answer 200")
            }
            publicationRequireDigest(publicationReadAll(sibling.reader(), PUBLICATION_SIBLING_SIZE, options),
                PUBLICATION_SIBLING_DIGEST, "sibling")
            publicationEmit("SIBLING bytes=32 same_socket=true")
        } finally { sibling.close(options: options) }
        let before = client.observationSnapshot()
        publicationRequireQuiet((before.connecting, before.waiting), "sibling")
        if (before.streamLeases != 1) {
            throw IllegalStateException("the parked body did not retain exactly one stream lease")
        }

        let publication = client.rotateTls(fresh, mode: HttpPoolRetirementMode.Graceful, options: options)
        published = true
        publication.checkCleanup()
        if (publication.generation != 2 || publication.previous.isRetired) {
            throw IllegalStateException("the Graceful publication sealed its receipt before the body finished")
        }
        publicationEmit("GRACEFUL generation=${publication.generation} previousRetired=false")
        peer.expect("OLD GOAWAY no-error last=0")

        /* The replacement request must reach a second TCP connection while the
         * first response is still parked: a replayed old socket would fail on
         * the peer's exact SNI/ALPN/TLS-version and path checks. */
        let replacement = client.openRequest("https://${peer.authority}/new", "GET",
            endStreamOnHeaders: true, options: options)
        try {
            if (replacement.awaitResponse(options: options).status != 200) {
                throw IllegalStateException("the replacement generation did not answer 200")
            }
            publicationRequireDigest(publicationReadAll(replacement.reader(), PUBLICATION_NEW_SIZE, options),
                PUBLICATION_NEW_DIGEST, "replacement")
            publicationEmit("EXCHANGE replacement bytes=4096 peer_tls=TLSv1.3")
        } finally { replacement.close(options: options) }

        @Assert(!publication.previous.isRetired)
        @Assert(!oldProfile.isRetired && !newProfile.isRetired)
        publicationEmit("TLS owners while old body held=2")
        publicationConsumeHeld(reader, prefix, options, peer)
        publicationRetireOld(stream, publication.previous, peer, options)
        @Assert(oldProfile.isRetired && !newProfile.isRetired)
        publicationEmit("TLS owners after old body and wire retired=1")
        first = None

        let receipt = client.retireGeneration(HttpPoolRetirementMode.Graceful, options: options)
        receipt.awaitRetired(options: options)
        client.close(options: options)
        @Assert(oldProfile.isRetired && newProfile.isRetired)
        publicationEmit("TLS owners after whole pool retired=0")
        let drained = client.observationSnapshot()
        publicationRequireQuiet((drained.connecting, drained.waiting), "close")
        peer.expect("NEW close close-notify")
        peer.expect("PEER PASS")
        peer.finish()
        publicationEmit("PASS h2-client-publication strict tls1.2->tls1.3 alpn=h2 bytes=262144 sibling=32")
    } finally {
        if (let Some(stream) <- first) { try { stream.close(options: options) } catch (_: Exception) {} }
        if (!published) { fresh.discard() }
        try { client.close(options: options) } catch (_: Exception) {}
        try { let _ = oldProfile.retire() } catch (_: Exception) {}
        try { let _ = newProfile.retire() } catch (_: Exception) {}
    }
}

private func publicationAdaptive(provider: TlsProvider, network: LinuxNetworkEngine, peer: PublicationPeer,
    options: IOOptions): Unit {
    let route = publicationRoute(network, peer.work + "/hosts")
    let oldProfile = HttpTlsRouteProfile.prepareAdaptive(provider, publicationTrust(peer.work + "/old/root.der"))
    let newProfile = HttpTlsRouteProfile.prepareAdaptive(provider, publicationTrust(peer.work + "/new/root.der"),
        policy: TlsSecurityProfile.StrictTls13)
    let old = oldProfile.prepareBinding()
    let fresh = newProfile.prepareBinding()
    var published = false
    let client = HttpAdaptiveClient(route, old, policy: publicationPool())
    var first: ?Http2Stream = None
    try {
        let response = client.request("https://${peer.authority}/old-hold", Http1ClientRequest(HttpMethod("GET")),
            options: options)
        let stream = match (response) {
            case HttpAdaptiveResponse.Http2(value) => value
            case HttpAdaptiveResponse.Http1(_) =>
                throw IllegalStateException("the adaptive role selected HTTP/1.1 instead of h2")
        }
        first = Some(stream)
        if (stream.awaitResponse(options: options).status != 200) {
            throw IllegalStateException("the old adaptive generation did not answer 200")
        }
        let reader = stream.reader()
        let prefix = Array<Byte>(PUBLICATION_PREFIX_SIZE, repeat: 0)
        publicationReadExact(reader, prefix, options)

        publicationRejectPreparedBinding(
            HttpTlsRouteProfile.prepareAdaptive(provider, publicationTrust(peer.work + "/new/root.der")),
            { binding => client.rotateTls(binding, mode: HttpPoolRetirementMode.SecurityReplacement, options: options) })

        let siblingResponse = client.request("https://${peer.authority}/old-sibling",
            Http1ClientRequest(HttpMethod("GET")), options: options)
        let sibling = match (siblingResponse) {
            case HttpAdaptiveResponse.Http2(value) => value
            case HttpAdaptiveResponse.Http1(_) =>
                throw IllegalStateException("the adaptive sibling left h2 unexpectedly")
        }
        try {
            if (sibling.awaitResponse(options: options).status != 200) {
                throw IllegalStateException("the adaptive sibling did not answer 200")
            }
            publicationRequireDigest(publicationReadAll(sibling.reader(), PUBLICATION_SIBLING_SIZE, options),
                PUBLICATION_SIBLING_DIGEST, "sibling")
            publicationEmit("SIBLING bytes=32 same_socket=true")
        } finally { sibling.close(options: options) }
        let before = client.observationSnapshot()
        publicationRequireQuiet((before.connecting, before.waiting), "sibling")
        if (before.streamLeases != 1) {
            throw IllegalStateException("the parked adaptive body did not retain exactly one stream lease")
        }

        let publication = client.rotateTls(fresh, mode: HttpPoolRetirementMode.Graceful, options: options)
        published = true
        publication.checkCleanup()
        if (publication.generation != 2 || publication.previous.isRetired) {
            throw IllegalStateException("the adaptive Graceful publication sealed its receipt too early")
        }
        publicationEmit("GRACEFUL generation=${publication.generation} previousRetired=false")
        peer.expect("OLD GOAWAY no-error last=0")

        let replacementResponse = client.request("https://${peer.authority}/new",
            Http1ClientRequest(HttpMethod("GET")), options: options)
        let replacement = match (replacementResponse) {
            case HttpAdaptiveResponse.Http2(value) => value
            case HttpAdaptiveResponse.Http1(_) =>
                throw IllegalStateException("the replacement adaptive request left h2")
        }
        try {
            if (replacement.awaitResponse(options: options).status != 200) {
                throw IllegalStateException("the adaptive replacement did not answer 200")
            }
            publicationRequireDigest(publicationReadAll(replacement.reader(), PUBLICATION_NEW_SIZE, options),
                PUBLICATION_NEW_DIGEST, "replacement")
            publicationEmit("EXCHANGE replacement bytes=4096 peer_tls=TLSv1.3")
        } finally { replacement.close(options: options) }

        @Assert(!publication.previous.isRetired)
        @Assert(!oldProfile.isRetired && !newProfile.isRetired)
        publicationEmit("TLS owners while old body held=2")
        publicationConsumeHeld(reader, prefix, options, peer)
        publicationRetireOld(stream, publication.previous, peer, options)
        @Assert(oldProfile.isRetired && !newProfile.isRetired)
        publicationEmit("TLS owners after old body and wire retired=1")
        first = None

        let receipt = client.retireGeneration(HttpPoolRetirementMode.Graceful, options: options)
        receipt.awaitRetired(options: options)
        client.close(options: options)
        @Assert(oldProfile.isRetired && newProfile.isRetired)
        publicationEmit("TLS owners after whole pool retired=0")
        let drained = client.observationSnapshot()
        publicationRequireQuiet((drained.connecting, drained.waiting), "close")
        peer.expect("NEW close close-notify")
        peer.expect("PEER PASS")
        peer.finish()
        publicationEmit("PASS h2-client-publication adaptive tls1.2->tls1.3 alpn=h2 bytes=262144 sibling=32")
    } finally {
        if (let Some(stream) <- first) { try { stream.close(options: options) } catch (_: Exception) {} }
        if (!published) { fresh.discard() }
        try { client.close(options: options) } catch (_: Exception) {}
        try { let _ = oldProfile.retire() } catch (_: Exception) {}
        try { let _ = newProfile.retire() } catch (_: Exception) {}
    }
}

private func publicationRun(mode: String): Unit {
    let peerScript = getVariable("OROS_H2_PUBLICATION_PEER").getOrThrow({
        => IllegalStateException(
            "This fixture requires OROS_H2_PUBLICATION_PEER=/path/to/h2_client_publication_interop.py; " +
            "it never self-skips")
    })
    let scratch = getVariable("TMPDIR") ?? "."
    let work = Directory.createTemp(scratch).toString()
    var peer: ?PublicationPeer = None
    let provider = openAwsLcProvider()
    let streams = LinuxStreamEngine()
    try {
        let network = LinuxNetworkEngine(streams: streams)
        try {
            let started = publicationStart(peerScript, work, mode)
            peer = Some(started)
            let options = IOOptions().withTimeout(45 * Duration.second, network.clock)
            if (mode == "strict") {
                publicationStrict(provider, network, started, options)
            } else {
                publicationAdaptive(provider, network, started, options)
            }
        } finally { network.shutdown() }
    } finally {
        if (let Some(running) <- peer) { running.stop() }
        try { streams.shutdown() } finally { provider.close() }
        removeIfExists(work, recursive: true)
    }
}

@Test
func strictHttp2GracefulTlsPublicationKeepsOldBodyAcrossNewerConnection(): Unit {
    spawnScoped { => publicationRun("strict") }.await()
}

@Test
func adaptiveHttp2GracefulTlsPublicationKeepsOldBodyAcrossNewerConnection(): Unit {
    spawnScoped { => publicationRun("adaptive") }.await()
}
