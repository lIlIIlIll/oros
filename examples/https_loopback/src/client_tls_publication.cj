/*
 * Independent consumer proof for client-side TLS generation publication (D-028).
 *
 * One raw HTTP/1.1 client pool over the public production surface only:
 *
 *   HttpTlsRouteProfile.prepareHttp11(...).prepareBinding(),
 *   HttpClient(HttpRoute(clear), binding, ...), and
 *   HttpClient.rotateTls(binding, mode: Graceful|SecurityReplacement).
 *
 * The provider is the real AWS-LC static archive and the peer is Python's own
 * `ssl` stack on a real TCP listener. The peer records the negotiated TLS
 * version, SNI and ALPN per connection, so a generation is identified by facts
 * the peer observed, not by a client label.
 *
 *   --client-tls-publication <url> <root.der> <hosts> graceful|security|buffered ok
 *   --client-tls-publication <url> <root.der> <hosts> connect:<proxy-port> ok
 *   --client-tls-publication <url> <root.der> <hosts> upgrade ok
 *   --client-tls-race        <url> <root.der> <hosts> publication-first ok
 *
 * `graceful` holds the first generation's response body open, publishes a new
 * StrictTls13 generation and requires the held body to finish with exact bytes
 * before the previous generation's retirement receipt settles. `security`
 * retains two older generations with held bodies and requires the replacement
 * to destroy both without exposing a buffered byte, then complete an exchange.
 * The two publication orderings are separate managed runs: `graceful` is the
 * handshake-first race (publication is only permitted after the old request
 * already won its handshake and delivered a verified body prefix), while
 * `publication-first` retires an idle generation before any new request.
 *
 * The first generation is a `Modern` profile (TLS 1.2 or 1.3); every
 * replacement is `StrictTls13`. The peer records the negotiated version per
 * connection, so replacing the binding is only proven when the replacement
 * connection is TLS 1.3 while the older one was TLS 1.2.
 */

package oros_https_loopback_example

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.http.{Http1BodyReader, Http1ClientRequest, Http1PoolPolicy, Http1Release, Http1Response, Http1UpgradeResult,
    HttpClient, HttpCleartextAssembly, HttpClientSecurityBinding, HttpHeaders, HttpMethod, HttpPoolRetirementMode,
    HttpOrigin, HttpProxyAuthorizationProvider, HttpProxyConfig, HttpProxyEndpoint, HttpRoute, HttpTlsPublication,
    HttpUpgradedDuplex}
import oros.http.secure.HttpTlsRouteProfile
import oros.io.{DirectReader, DirectWriter, IOErrorKind, IOException, IOOptions}
import oros.net.{DnsHostsFile, HostsFileResolver, TcpDialer}
import oros.tls.{TlsCertificate, TlsCertificateChain, TlsProvider, TlsSecurityProfile, TlsTrustPolicy}
import oros_awslc.openAwsLcProvider
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.env.{getStdIn, getStdOut}

private let ClientTlsPayload: Int64 = 32

private func publicationEmit(text: String): Unit { getStdOut().write("${text}\n".toArray()) }

/* One permit line from the independent peer: `1\n`. */
private func publicationPermit(): Unit {
    let permit = Array<Byte>(1, repeat: 0)
    var first = -1
    while (true) {
        if (getStdIn().read(permit) != 1) { throw IllegalStateException("missing peer permit") }
        if (permit[0] == 0x0a) { break }
        if (first < 0) { first = Int64(permit[0]) } else { first = -2 }
    }
    if (first != Int64(b'1')) { throw IllegalStateException("the peer permit was not a single '1'") }
}

private func publicationReadInto(reader: Http1BodyReader, destination: Array<Byte>, options: IOOptions): Unit {
    var offset = 0
    while (offset < destination.size) {
        let target = if (offset == 0) { destination } else { destination.slice(offset, destination.size - offset) }
        let count = reader.read(target, options: options)
        if (count <= 0) { throw IllegalStateException("HTTP response body ended early") }
        offset += count
    }
}

/* The peer returns the generation tag it was asked for on the request path, so
 * an exact body is checked against the path's own expectation rather than a
 * client-side constant. */
private func publicationFill(generation: Int64): Byte {
    UInt8(0xa0 + generation)
}

private func publicationCheckPayload(bytes: Array<Byte>, generation: Int64): Unit {
    let expected = publicationFill(generation)
    if (!bytes.isEmpty() && bytes.any({ byte => byte != expected })) {
        throw IllegalStateException("unexpected client TLS publication payload")
    }
}

/* Decodes the provider-independent hex token the peer hands through argv, so a
 * random sentinel or trailer witness can be exact without a second channel. */
private func publicationHex(text: String): Array<Byte> {
    if (text.size % 2 != 0) { throw IllegalArgumentException("odd hex token") }
    let digits = Array<Byte>(text.size / 2, repeat: 0)
    var value = 0
    var nibbles = 0
    var index: Int64 = 0
    for (byte in text.toArray()) {
        let digit = if (byte >= b'0' && byte <= b'9') { Int64(byte - b'0') }
            else if (byte >= b'a' && byte <= b'f') { Int64(byte - b'a') + 10 }
            else if (byte >= b'A' && byte <= b'F') { Int64(byte - b'A') + 10 }
            else { throw IllegalArgumentException("bad hex token") }
        value = value * 16 + digit
        nibbles++
        if (nibbles == 2) {
            digits[index] = UInt8(value)
            value = 0
            nibbles = 0
            index++
        }
    }
    digits
}

private func publicationReleaseName(outcome: Http1Release): String {
    match (outcome) {
        case Http1Release.Reusable => "reusable"
        case Http1Release.Discarded => "discarded"
    }
}

private func publicationTrust(root: String): TlsTrustPolicy {
    TlsTrustPolicy.customRoots(TlsCertificateChain([TlsCertificate(materialBytes(root))]))
}

private func publicationPrepare(provider: TlsProvider, root: String, policy: TlsSecurityProfile): HttpTlsRouteProfile {
    HttpTlsRouteProfile.prepareHttp11(provider, publicationTrust(root), policy: policy)
}

/* One client pool over an unchanged raw TCP route; only the TLS binding changes. */
private class ClientTlsPublicationRun {
    private let provider: TlsProvider
    private let dialer: TcpDialer
    private let resolver: HostsFileResolver
    private let root: String
    private let url: String
    private let options: IOOptions

    init(provider: TlsProvider, network: LinuxNetworkEngine, root: String, hosts: String, url: String) {
        this.provider = provider
        dialer = network
        resolver = HostsFileResolver(DnsHostsFile.load(path: hosts), clock: network.clock)
        this.root = root
        this.url = url
        options = IOOptions().withTimeout(20 * Duration.second, network.clock)
    }

    private func open(security: HttpClientSecurityBinding, pool: ?Http1PoolPolicy, readSize!: Int64 = 8192,
        proxy!: ?HttpProxyConfig = None<HttpProxyConfig>): HttpClient {
        let route = HttpRoute(HttpCleartextAssembly(dialer, resolver: Some(resolver)), proxy: proxy)
        HttpClient(route, security, readSize: readSize, poolPolicy: pool)
    }

    /* One body byte per generation; the peer answers the exact tag `?g=`. */
    private func requestAt(client: HttpClient, generation: Int64): Http1Response {
        let response = request(client, generation)
        publicationEmit("HEAD g=${generation} status=${response.head.status}")
        response
    }

    private func request(client: HttpClient, generation: Int64): Http1Response {
        let target = "${url}?g=${generation}"
        let response = client.request(target, Http1ClientRequest(HttpMethod("GET")), options: options)
        if (response.head.status != 200) { throw IllegalStateException("unexpected HTTP status") }
        response
    }

    private func readHeld(response: Http1Response, size: Int64, generation: Int64): Array<Byte> {
        let prefix = Array<Byte>(size, repeat: 0)
        publicationReadInto(response.body, prefix, options)
        publicationCheckPayload(prefix, generation)
        prefix
    }

    /* The reader holds a verified trailer from the peer while its payload is
     * still incomplete: unread bytes are demonstrably client-side, so a later
     * zero-delivery failure is revocation of real buffered payload. A chunked
     * trailer is only recorded once the final chunk was decoded, never by a
     * transport fallback. */
    private func readHeldChunked(response: Http1Response, size: Int64, generation: Int64,
        witness: String, label: String): Array<Byte> {
        let prefix = readHeld(response, size, generation)
        let trailer = match (response.body.trailer) {
            case Some(value) => value
            case None => throw IllegalStateException("${label}: no verified chunked trailer before the cutover")
        }
        if (trailer.headers.getFirst("X-Publication-Witness") != Some(witness)) {
            throw IllegalStateException("${label}: the chunked trailer witness did not match")
        }
        if (response.body.isComplete || response.body.bodyBytesRead != size) {
            throw IllegalStateException("${label}: the body was already complete at the gate")
        }
        publicationEmit("HELD ${label} bytes=${size} trailer=verified unread=${ClientTlsPayload - size}")
        prefix
    }

    /* For a fixed-length body `messageRemainder` is only the unconsumed tail of
     * the head parser's prefetch; a fallback transport read is bounded by the
     * remaining body length, so it cannot populate this. */
    private func requireRemainder(response: Http1Response, sentinel: Array<Byte>): Unit {
        let remainder = response.body.messageRemainder
        if (remainder.size != sentinel.size) {
            throw IllegalStateException("the prefetched sentinel was not retained exactly")
        }
        let observed = remainder.toArray()
        if (observed != sentinel) { throw IllegalStateException("the prefetched sentinel was altered") }
        publicationEmit("REMAINDER sentinel=exact bytes=${observed.size}")
    }

    private func readWhole(response: Http1Response, generation: Int64): Int64 {
        let whole = Array<Byte>(ClientTlsPayload, repeat: 0)
        publicationReadInto(response.body, whole, options)
        publicationCheckPayload(whole, generation)
        if (!response.body.isComplete) { throw IllegalStateException("HTTP response body did not end exactly") }
        whole.size
    }

    private func readRemainder(response: Http1Response, prefix: Int64, generation: Int64): Unit {
        let rest = Array<Byte>(ClientTlsPayload - prefix, repeat: 0)
        publicationReadInto(response.body, rest, options)
        publicationCheckPayload(rest, generation)
        if (!response.body.isComplete) { throw IllegalStateException("HTTP response body did not end exactly") }
    }

    /* The receipt names the exact prepared epoch and the new generation; a
     * reused context is not a publication of the candidate at all. */
    private func requirePublication(fresh: HttpTlsRouteProfile, publication: HttpTlsPublication,
        generation: UInt64): Unit {
        if (publication.contextVersion != fresh.contextVersion || publication.generation != generation) {
            throw IllegalStateException("publication did not carry the prepared epoch")
        }
    }

    private func snapshot(client: HttpClient, label: String): Unit {
        let counts = client.observationSnapshot()
        publicationEmit("SNAPSHOT ${label} leased=${counts.leasedConnections} idle=${counts.idleConnections} " +
            "connecting=${counts.connectingConnections} draining=${counts.drainingConnections}")
    }

    /* A revoked body must fail before it delivers even already-buffered bytes. */
    private func destroy(response: Http1Response, label: String): Unit {
        let probe = Array<Byte>(8, repeat: 0x5a)
        let before = response.body.bodyBytesRead
        try {
            let _ = response.body.read(probe, options: options)
            throw IllegalStateException("a revoked response body delivered bytes")
        } catch (error: IOException) {
            if (error.kind != IOErrorKind.Closed || error.transferred != 0) { throw error }
        }
        if (probe.any({ byte => byte != 0x5a })) {
            throw IllegalStateException("a revoked response body exposed buffered bytes")
        }
        if (response.body.bodyBytesRead != before) { throw IllegalStateException("a revoked body advanced") }
        response.abort()
        publicationEmit("DESTROYED ${label} kind=Closed transferred=0 buffered=false")
    }

    private func driveGraceful(client: HttpClient, fresh: HttpTlsRouteProfile): Unit {
        let response = request(client, 1)
        publicationEmit("HELD first bytes=${readHeld(response, 4, 1).size}")
        publicationEmit("READY rotate")
        publicationPermit()
        let publication = client.rotateTls(fresh.prepareBinding(), mode: HttpPoolRetirementMode.Graceful,
            options: options)
        publicationEmit("GRACEFUL generation=${publication.generation} context=${publication.contextVersion} " +
            "previousRetired=${publication.previous.isRetired}")
        requirePublication(fresh, publication, 2)
        publicationEmit("READY remainder")
        publicationPermit()
        readRemainder(response, 4, 1)
        publicationEmit("BODY exact=true bytes=${ClientTlsPayload}")
        publicationEmit("RELEASED outcome=${publicationReleaseName(response.release(options: options))}")
        publication.previous.awaitRetired(options: options)
        if (!publication.previous.isRetired) { throw IllegalStateException("the old generation is still retained") }
        publicationEmit("RETIRED previous=graceful")
        snapshot(client, "graceful")
        publicationEmit("READY next")
        publicationPermit()
        let next = request(client, 2)
        publicationEmit("EXCHANGE replacement exact=true bytes=${readWhole(next, 2)}")
        publicationEmit("RELEASED replacement=${publicationReleaseName(next.release(options: options))}")
        /* The replacement generation's plain HTTP connection is pooled and
         * reused: the peer answers a second request on the same socket. */
        publicationEmit("READY reuse")
        publicationPermit()
        let reused = request(client, 2)
        publicationEmit("REUSE same-socket exact=true bytes=${readWhole(reused, 2)}")
        publicationEmit("RELEASED reuse=${publicationReleaseName(reused.release(options: options))}")
    }

    /* Handshake-first: the peer permits publication only after this generation
     * already completed its handshake and produced a verified body prefix. */
    func graceful(): Unit {
        let old = publicationPrepare(provider, root, TlsSecurityProfile.Modern)
        let fresh = publicationPrepare(provider, root, TlsSecurityProfile.StrictTls13)
        if (old.contextVersion == fresh.contextVersion) { throw IllegalStateException("profiles reused an epoch") }
        publicationEmit("PROFILE old epoch=${old.contextVersion} policy=${old.securityProfile}")
        publicationEmit("PROFILE new epoch=${fresh.contextVersion} policy=${fresh.securityProfile}")
        let client = open(old.prepareBinding(), None<Http1PoolPolicy>)
        try { driveGraceful(client, fresh) } finally { client.close(options: options) }
        publicationEmit("RETIRED profiles old=${old.retire()} new=${fresh.retire()}")
        if (!old.isRetired || !fresh.isRetired) { throw IllegalStateException("a profile kept its credential") }
        publicationEmit("PASS client-tls-publication graceful")
    }

    private func driveSecurity(client: HttpClient, old: HttpTlsRouteProfile, mid: HttpTlsRouteProfile,
        fresh: HttpTlsRouteProfile, witness: String): Unit {
        let first = request(client, 1)
        let _ = readHeldChunked(first, 2, 1, witness, "first")
        publicationEmit("READY graceful")
        publicationPermit()
        let graceful = client.rotateTls(mid.prepareBinding(), mode: HttpPoolRetirementMode.Graceful, options: options)
        publicationEmit("GRACEFUL generation=${graceful.generation} previousRetired=${graceful.previous.isRetired}")
        if (graceful.previous.isRetired) { throw IllegalStateException("graceful retired a held body") }
        publicationEmit("READY second")
        publicationPermit()
        let second = request(client, 2)
        let _ = readHeldChunked(second, 2, 2, witness, "second")
        publicationEmit("READY security")
        publicationPermit()
        let security = client.rotateTls(fresh.prepareBinding(), mode: HttpPoolRetirementMode.SecurityReplacement,
            options: options)
        requirePublication(fresh, security, 3)
        /* The first Graceful receipt covers the generation that was already
         * drained: it may only settle when the security cutoff actually retired
         * that older cohort, not when the later replacement merely published. */
        requireFirstGracefulRetired(graceful)
        publicationEmit("SECURITY generation=${security.generation} context=${security.contextVersion} " +
            "previousRetired=${security.previous.isRetired} firstGracefulRetired=${graceful.previous.isRetired}")
        if (!security.previous.isRetired) {
            throw IllegalStateException("security left an older cohort retained")
        }
        destroy(first, "first")
        destroy(second, "second")
        let oldRetired = old.retire()
        let midRetired = mid.retire()
        publicationEmit("RETIRED older old=${oldRetired} mid=${midRetired}")
        if (!oldRetired || !midRetired) { throw IllegalStateException("an older profile kept its credential") }
        snapshot(client, "security")
        publicationEmit("READY replacement")
        publicationPermit()
        let replacement = request(client, 3)
        publicationEmit("EXCHANGE replacement exact=true bytes=${readWhole(replacement, 3)}")
        publicationEmit("RELEASED replacement=${publicationReleaseName(replacement.release(options: options))}")
    }

    /* Checks the still-open first Graceful receipt without waiting: it must be
     * already retired at the security cutoff, which is what makes the cutoff
     * cover an earlier drained generation. */
    private func requireFirstGracefulRetired(graceful: HttpTlsPublication): Unit {
        if (!graceful.previous.isRetired) {
            throw IllegalStateException("the security cutoff did not retire the earlier graceful generation")
        }
    }

    func security(witness: String): Unit {
        let old = publicationPrepare(provider, root, TlsSecurityProfile.Modern)
        let mid = publicationPrepare(provider, root, TlsSecurityProfile.StrictTls13)
        let fresh = publicationPrepare(provider, root, TlsSecurityProfile.StrictTls13)
        publicationEmit("PROFILE old epoch=${old.contextVersion} policy=${old.securityProfile}")
        publicationEmit("PROFILE mid epoch=${mid.contextVersion} policy=${mid.securityProfile}")
        publicationEmit("PROFILE new epoch=${fresh.contextVersion} policy=${fresh.securityProfile}")
        if (old.contextVersion == mid.contextVersion || mid.contextVersion == fresh.contextVersion) {
            throw IllegalStateException("profiles reused an epoch")
        }
        let pool = Http1PoolPolicy(maximumConnections: 4, maximumConnectionsPerOrigin: 4,
            maximumIdleConnections: 4, maximumWaiters: 4)
        let client = open(old.prepareBinding(), Some(pool))
        try { driveSecurity(client, old, mid, fresh, witness) } finally { client.close(options: options) }
        let freshRetired = fresh.retire()
        publicationEmit("RETIRED profiles old=${old.isRetired} mid=${mid.isRetired} new=${freshRetired}")
        if (!freshRetired) { throw IllegalStateException("the replacement profile kept its credential") }
        publicationEmit("PASS client-tls-publication security")
    }

    private func drivePublicationFirst(client: HttpClient, fresh: HttpTlsRouteProfile): Unit {
        let warm = request(client, 1)
        let size = readWhole(warm, 1)
        publicationEmit("WARM released=${publicationReleaseName(warm.release(options: options))} bytes=${size}")
        publicationEmit("READY publish")
        publicationPermit()
        let publication = client.rotateTls(fresh.prepareBinding(), mode: HttpPoolRetirementMode.Graceful,
            options: options)
        requirePublication(fresh, publication, 2)
        publicationEmit("PUBLISHED generation=${publication.generation} previousRetired=${publication.previous.isRetired}")
        if (!publication.previous.isRetired) {
            throw IllegalStateException("publication did not retire the idle generation")
        }
        snapshot(client, "publication-first")
        publicationEmit("READY next")
        publicationPermit()
        let next = request(client, 2)
        publicationEmit("EXCHANGE after-publication exact=true bytes=${readWhole(next, 2)}")
        publicationEmit("RELEASED replacement=${publicationReleaseName(next.release(options: options))}")
    }

    func publicationFirst(): Unit {
        let old = publicationPrepare(provider, root, TlsSecurityProfile.Modern)
        let fresh = publicationPrepare(provider, root, TlsSecurityProfile.StrictTls13)
        publicationEmit("PROFILE old epoch=${old.contextVersion} policy=${old.securityProfile}")
        publicationEmit("PROFILE new epoch=${fresh.contextVersion} policy=${fresh.securityProfile}")
        let client = open(old.prepareBinding(), None<Http1PoolPolicy>)
        try { drivePublicationFirst(client, fresh) } finally { client.close(options: options) }
        publicationEmit("RETIRED profiles old=${old.retire()} new=${fresh.retire()}")
        if (!old.isRetired || !fresh.isRetired) { throw IllegalStateException("a profile kept its credential") }
        publicationEmit("PASS client-tls-race publication-first")
    }

/* Buffered: the peer sends the head and the whole body in one TLS record and
 * then half-closes its TCP write side. Only bytes the client already received
 * can complete the body after the publication, so a read that succeeds with
 * the peer's write side gone proves the remainder was buffered client-side and
 * survived the graceful publication. */
    func buffered(sentinel: Array<Byte>): Unit {
        let old = publicationPrepare(provider, root, TlsSecurityProfile.Modern)
        let fresh = publicationPrepare(provider, root, TlsSecurityProfile.StrictTls13)
        publicationEmit("PROFILE old epoch=${old.contextVersion} policy=${old.securityProfile}")
        publicationEmit("PROFILE new epoch=${fresh.contextVersion} policy=${fresh.securityProfile}")
        /* A large read size lets the head pump take the whole record, so the
         * body remainder and the sentinel stay in the reader's own prefetch. */
        let client = open(old.prepareBinding(), None<Http1PoolPolicy>, readSize: 65536)
        try {
            let response = requestAt(client, 1)
            let prefix = readHeld(response, 4, 1)
            if (response.body.isComplete || response.body.bodyBytesRead != 4 || prefix.size != 4) {
                throw IllegalStateException("the buffered body was not left with unread bytes")
            }
            publicationEmit("HELD first bytes=4")
            publicationEmit("BUFFERED read=4 unread=${ClientTlsPayload - 4} complete=false")
            publicationEmit("READY rotate")
            publicationPermit()
            let publication = client.rotateTls(fresh.prepareBinding(), mode: HttpPoolRetirementMode.Graceful,
                options: options)
            requirePublication(fresh, publication, 2)
            publicationEmit("GRACEFUL generation=2 previousRetired=${publication.previous.isRetired}")
            if (publication.previous.isRetired) { throw IllegalStateException("graceful retired a live body") }
            publicationEmit("READY remainder")
            publicationPermit()
            readRemainder(response, 4, 1)
            if (!response.body.isComplete) { throw IllegalStateException("the buffered body never completed") }
            publicationEmit("BODY prefetched=28 exact=true sentinel=exact bytes=${sentinel.size}")
            requireRemainder(response, sentinel)
            /* The peer's sentinel is proof of HTTP prefetch, not of on-wire
             * completeness; the abort is this side's provable stop. */
            response.abort()
            publicationEmit("ABORTED buffered=true")
            publication.previous.awaitRetired(options: options)
            publicationEmit("RETIRED previous=buffered")
            snapshot(client, "buffered")
            publicationEmit("READY next")
            publicationPermit()
            let next = requestAt(client, 2)
            publicationEmit("EXCHANGE replacement exact=true bytes=${readWhole(next, 2)}")
            publicationEmit("RELEASED replacement=${publicationReleaseName(next.release(options: options))}")
        } finally { client.close(options: options) }
        publicationEmit("RETIRED profiles old=${old.retire()} new=${fresh.retire()}")
        if (!old.isRetired || !fresh.isRetired) { throw IllegalStateException("a profile kept its credential") }
        publicationEmit("PASS client-tls-publication buffered")
    }

/* Strict H1 prepared TLS over a foreign CONNECT proxy. The route knows only the
 * proxy; the origin is reached through the tunnel the peer relays. */
    func connect(proxyPort: UInt16, secure: Bool): Unit {
        let old = publicationPrepare(provider, root, TlsSecurityProfile.Modern)
        let fresh = publicationPrepare(provider, root, TlsSecurityProfile.StrictTls13)
        let endpoint = HttpProxyEndpoint.hostname("proxy.example.test", proxyPort)
        let proxy = HttpProxyConfig(endpoint, authorizationProvider: Some(PublicationProxyAuth()),
            connectTimeout: Some(5 * Duration.second))
        publicationEmit("PROFILE old epoch=${old.contextVersion} new=${fresh.contextVersion}")
        let client = open(old.prepareBinding(), None<Http1PoolPolicy>, proxy: Some(proxy))
        try {
            let first = requestAt(client, 1)
            let _ = readHeld(first, 4, 1)
            publicationEmit("HELD tunnel bytes=4")
            publicationEmit("READY cutover")
            publicationPermit()
            let mode = if (secure) { HttpPoolRetirementMode.SecurityReplacement }
                else { HttpPoolRetirementMode.Graceful }
            let publication = client.rotateTls(fresh.prepareBinding(), mode: mode, options: options)
            requirePublication(fresh, publication, 2)
            if (secure) {
                publicationEmit("SECURITY generation=2 previousRetired=${publication.previous.isRetired}")
                /* The peer captures both tunnel terminals first: the cutoff,
                 * not this client's own abort, is what ended them. */
                publicationEmit("READY observe")
                publicationPermit()
                /* Security revoked the live tunnel: the readable prefix stays
                 * delivered, nothing further does. */
                destroy(first, "tunnel")
                publicationEmit("READY reopen")
                publicationPermit()
                let second = requestAt(client, 2)
                publicationEmit("EXCHANGE reopened exact=true bytes=${readWhole(second, 2)}")
                publicationEmit("RELEASED reopened=${publicationReleaseName(second.release(options: options))}")
                publicationEmit("READY close")
                publicationPermit()
            } else {
                publicationEmit("GRACEFUL generation=2 previousRetired=${publication.previous.isRetired}")
                if (publication.previous.isRetired) {
                    throw IllegalStateException("graceful retired a live tunneled body")
                }
                publicationEmit("READY remainder")
                publicationPermit()
                readRemainder(first, 4, 1)
                if (!first.body.isComplete) { throw IllegalStateException("the tunneled body truncated") }
                publicationEmit("BODY tunneled exact=true bytes=${ClientTlsPayload}")
                publicationEmit("RELEASED tunneled=${publicationReleaseName(first.release(options: options))}")
                publication.previous.awaitRetired(options: options)
                publicationEmit("RETIRED previous=tunnel")
                /* The replacement reopens a fresh authenticated CONNECT. */
                publicationEmit("READY reopen")
                publicationPermit()
                let second = requestAt(client, 2)
                publicationEmit("EXCHANGE reopened exact=true bytes=${readWhole(second, 2)}")
                publicationEmit("RELEASED reopened=${publicationReleaseName(second.release(options: options))}")
                publicationEmit("READY close")
                publicationPermit()
            }
        } finally { client.close(options: options) }
        publicationEmit("RETIRED profiles old=${old.retire()} new=${fresh.retire()}")
        if (!old.isRetired || !fresh.isRetired) { throw IllegalStateException("a profile kept its credential") }
        publicationEmit("PASS client-tls-publication connect${if (secure) { "-secure" } else { "" }}")
    }

    /* Real TLS-backed protocol switch: the upgraded duplex stays the only owner
     * of its charge across the publication and across this client's close, and
     * the generation receipt settles only after that owner's own final EOF. */
    func upgrade(): Unit {
        let old = publicationPrepare(provider, root, TlsSecurityProfile.Modern)
        let fresh = publicationPrepare(provider, root, TlsSecurityProfile.StrictTls13)
        publicationEmit("PROFILE old epoch=${old.contextVersion} new=${fresh.contextVersion}")
        let client = open(old.prepareBinding(), None<Http1PoolPolicy>)
        let headers = HttpHeaders.builder().add("Connection", "Upgrade").add("Upgrade", "oros-review/1").build()
        let request = Http1ClientRequest(HttpMethod("GET"), headers: headers)
        var upgraded: ?HttpUpgradedDuplex = None
        try {
            let result = client.upgrade(url, request, options: options)
            let tunnel = match (result) {
                case Http1UpgradeResult.Upgraded(_, protocol, duplex, _) =>
                    if (protocol != "oros-review/1") { throw IllegalStateException("unexpected switched protocol") }
                    duplex
                case Http1UpgradeResult.Refused(response) =>
                    let _ = response.release(options: options)
                    throw IllegalStateException("the peer refused the protocol switch")
            }
            upgraded = Some(tunnel)
            publicationEmit("SWITCHED protocol=oros-review/1 prefetched=${tunnel.prefetched.size}")
            let echo = Array<Byte>(4, repeat: 0)
            if (echoOut(tunnel, "ping", echo) != 4 || String.fromUtf8(echo) != "pong") {
                throw IllegalStateException("the switched stream lost its exact echo")
            }
            publicationEmit("ECHO before=exact bytes=4")
            publicationEmit("READY rotate")
            publicationPermit()
            let publication = client.rotateTls(fresh.prepareBinding(), mode: HttpPoolRetirementMode.Graceful,
                options: options)
            requirePublication(fresh, publication, 2)
            publicationEmit("GRACEFUL generation=2 previousRetired=${publication.previous.isRetired}")
            if (publication.previous.isRetired) {
                throw IllegalStateException("publication retired a switched stream it must not own")
            }
            /* Closing this client must not revoke or join the transferred owner. */
            client.close(options: options)
            publicationEmit("CLIENT closed=true")
            if (echoOut(tunnel, "even", echo) != 4 || String.fromUtf8(echo) != "echo") {
                throw IllegalStateException("client close revoked the transferred stream")
            }
            publicationEmit("ECHO after-close=exact bytes=4")
            if (publication.previous.isRetired) {
                throw IllegalStateException("receipt settled before the owner closed")
            }
            publicationEmit("READY final")
            publicationPermit()
            tunnel.close(options: options)
            publicationEmit("SWITCHED closed=true")
            publication.previous.awaitRetired(options: options)
            publicationEmit("RETIRED previous=upgrade")
        } finally {
            if (let Some(tunnel) <- upgraded && !tunnel.isClosed()) { tunnel.abort() }
            client.close(options: options)
        }
        publicationEmit("RETIRED profiles old=${old.retire()} new=${fresh.retire()}")
        if (!old.isRetired || !fresh.isRetired) { throw IllegalStateException("a profile kept its credential") }
        publicationEmit("PASS client-tls-publication upgrade")
    }

    /* Writes one token and reads the peer's same-length answer. */
    private func echoOut(tunnel: HttpUpgradedDuplex, text: String, destination: Array<Byte>): Int64 {
        let reader: DirectReader = tunnel.reader
        let writer: DirectWriter = tunnel.writer
        if (writer.write(ByteView(text.toArray()), options: IOOptions()) != 4) {
            throw IllegalStateException("the switched stream accepted a short write")
        }
        var offset = 0
        while (offset < destination.size) {
            let count = reader.read(destination, options: IOOptions())
            if (count <= 0) { throw IllegalStateException("the switched stream ended before its echo") }
            offset += count
        }
        offset
    }
}

/* Parses the `connect:<port>` scenario token. */
private func publicationToken(scenario: String, prefix: String): ?String {
    if (scenario.size <= prefix.size || scenario[0..prefix.size] != prefix) { return None<String> }
    Some(scenario[prefix.size..scenario.size])
}

private func publicationProxyPort(scenario: String, offset: Int64): UInt16 {
    var value: Int64 = 0
    var digits = 0
    for (index in offset..scenario.size) {
        let byte = scenario[index]
        if (byte < b'0' || byte > b'9') { throw IllegalArgumentException("bad proxy port") }
        value = value * 10 + Int64(byte - b'0')
        digits++
    }
    if (digits == 0 || value <= 0 || value > 65535) { throw IllegalArgumentException("bad proxy port") }
    UInt16(value)
}

/* A fixed proxy credential: the peer asserts this exact field, and its
 * presence makes every tunnel non-reusable, so each request CONNECTs anew. */
private class PublicationProxyAuth <: HttpProxyAuthorizationProvider {
    public func authorization(proxy: HttpProxyEndpoint, origin: HttpOrigin): ?String {
        if (proxy.hostName != Some("proxy.example.test") || !origin.isSecure) {
            throw IllegalStateException("the prepared HTTPS route selected an unexpected proxy target")
        }
        Some("Basic publication-fixture")
    }
}

private func publicationDispatch(args: Array<String>, scenario: String): Int64 {
    let provider = openAwsLcProvider()
    let streams = LinuxStreamEngine()
    try {
        let network = LinuxNetworkEngine(streams: streams)
        try {
            let run = ClientTlsPublicationRun(provider, network, args[2], args[3], args[1])
            match (scenario) {
                case "graceful" => run.graceful()
                case "upgrade" => run.upgrade()
                case "publication-first" => run.publicationFirst()
                case _ =>
                    if (let Some(token) <- publicationToken(scenario, "buffered:")) {
                        run.buffered(publicationHex(token))
                    } else if (let Some(token) <- publicationToken(scenario, "security:")) {
                        run.security(token)
                    } else if (scenario.startsWith("connect-secure:")) {
                        run.connect(publicationProxyPort(scenario, 15), true)
                    } else if (scenario.startsWith("connect:")) {
                        run.connect(publicationProxyPort(scenario, 8), false)
                    } else { throw IllegalArgumentException("unknown client TLS publication scenario") }
            }
            0
        } finally { network.shutdown() }
    } finally { streams.shutdown(); provider.close() }
}

/* Dispatched from the package entry point; the existing modes are untouched. */
func clientTlsPublicationMain(args: Array<String>): Int64 {
    if (args.size != 6 || args[5] != "ok") {
        eprintln("usage: main --client-tls-publication|--client-tls-race <url> <root.der> <hosts> " +
            "graceful|security:<hex>|buffered:<hex>|upgrade|connect:<port>|" +
            "connect-secure:<port>|publication-first ok")
        return 2
    }
    spawnScoped { publicationDispatch(args, args[4]) }.await()
}
