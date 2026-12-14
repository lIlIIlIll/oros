/*
 * Independent consumer proof for prepared TLS client route profiles.
 *
 * One focused mode on the existing ALPN loopback consumer, over the public
 * production surface only:
 *
 *   HttpTlsRouteProfile.prepareHttp11 / prepareHttp2 / prepareAdaptive,
 *   .pin() / .retire(), the three profile assembly factories, and
 *   HttpDuplex.resource viewed as the exported HttpPhysicalRetirementEvidence.
 *
 * The provider is the real AWS-LC static archive and the peer is Python `ssl`
 * (+ hyper-h2), so no part of the exchange is scripted here. Each scenario is
 * gated over stdin permits: a marker cannot be printed before the peer reached
 * the matching step, and retirement of a live admitted duplex is proven across
 * the peer's real raw-endpoint close.
 *
 *   --profile        <url> <root.der> <hosts> h1|h2|adaptive ok
 *   --profile-tickets <url> <root.der> <hosts> tickets
 *
 * `--profile` proves, per protocol: one real HTTPS exchange on a published
 * profile; a sibling lease released before use refuses its assembly with zero
 * dials; a new invalid trust configuration keeps the provider's native error
 * identity without touching the live wire; an explicit retire() keeps the
 * admitted duplex usable; the raw endpoint reports EOF; and only then does the
 * exported terminal prove physical retirement.
 *
 * `--profile-tickets` proves the same-origin, same-provider, same-port positive
 * control: a second connection published from the same prepared epoch resumes,
 * a freshly prepared profile with identical material (new epoch) does not. The
 * peer reports the resumption fact, never this client.
 */

package oros_tls_alpn_loopback

import oros.bytes.{ByteBuffer, ByteView}
import oros.concurrent.spawnScoped
import oros.http.{Http1ClientRequest, Http1ConnectionOwnership, HttpClientConnection, Http2Connection,
    HttpAuthenticatedSelection, HttpCleartextAssembly, HttpDuplex, HttpMethod, HttpOrigin,
    HttpPhysicalRetirementEvidence, HttpRoute}
import oros.http.secure.{HttpTlsRouteLease, HttpTlsRouteProfile}
import oros.io.{DirectReader, IOOptions}
import oros.net.{DnsHostsFile, HostsFileResolver, TcpConnection, TcpDialer}
import oros.time.Clock
import oros.tls.{TlsCertificate, TlsCertificateChain, TlsErrorCode, TlsException, TlsLocalIdentity, TlsPrivateKey,
    TlsProvider, TlsTrustPolicy}
import oros_awslc.openAwsLcProvider
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.env.{getStdIn, getStdOut}
import std.fs.{File, FileInfo, OpenMode}
import std.net.IPSocketAddress
import std.sync.AtomicInt64

/* The peer writes one regular DER file into a private per-run directory. */
private func routeMaterialBytes(path: String): Array<Byte> {
    let info = FileInfo(path)
    if (!info.isRegular() || info.size <= 0 || info.size > 262144) { throw IllegalArgumentException("bad TLS material") }
    let bytes = Array<Byte>(info.size, repeat: 0)
    let input = File(path, OpenMode.Read)
    try {
        var offset: Int64 = 0
        while (offset < bytes.size) {
            let count = input.read(bytes[offset..bytes.size])
            if (count == 0) { throw IllegalArgumentException("truncated TLS material") }
            offset += count
        }
        if (input.read(Array<Byte>(1, repeat: 0)) != 0) { throw IllegalArgumentException("TLS material grew") }
        bytes
    } finally { input.close() }
}

private func routeRootTrust(path: String): TlsTrustPolicy {
    TlsTrustPolicy.customRoots(TlsCertificateChain([TlsCertificate(routeMaterialBytes(path))]))
}

/* Counts the dials an assembly actually performed; a refusal must not move it. */
private class RouteCountingDialer <: TcpDialer {
    private let inner: TcpDialer
    let calls = AtomicInt64(0)

    init(inner: TcpDialer) { this.inner = inner }

    public prop clock: Clock { get() { inner.clock } }

    public func connect(peer: IPSocketAddress, options!: IOOptions): TcpConnection {
        calls.fetchAdd(1)
        inner.connect(peer, options: options)
    }
}

private func routeEmit(text: String): Unit { getStdOut().write("${text}\n".toArray()) }

/* One permit line from the independent peer: `1\n`. The console reader is
 * line-buffered, so a permit is consumed through its newline; nothing else
 * (a bare byte, or a second permit) can be mistaken for this gate. */
private func routePermit(): Unit {
    let permit = Array<Byte>(1, repeat: 0)
    var first = -1
    while (true) {
        if (getStdIn().read(permit) != 1) { throw IllegalStateException("missing peer permit") }
        if (permit[0] == 0x0a) { break }
        if (first < 0) { first = Int64(permit[0]) } else { first = -2 }
    }
    if (first != Int64(b'1')) { throw IllegalStateException("the peer permit was not a single '1'") }
}

private func routeReadAll(reader: DirectReader, options: IOOptions): Array<Byte> {
    let buffer = ByteBuffer()
    let scratch = Array<Byte>(4096, repeat: 0)
    while (true) {
        let count = reader.read(scratch, options: options)
        if (count == 0) { break }
        if (count < 0 || count > scratch.size) { throw IllegalStateException("invalid body progress") }
        buffer.append(ByteView(scratch).slice(0, count))
    }
    buffer.takeArray()
}

private func routeCheckPayload(payload: Array<Byte>): Unit {
    if (payload.size != 32 || payload.any({ byte => byte != 0xa5u8 })) {
        throw IllegalStateException("unexpected response payload")
    }
}

/* One HTTP/1.1 exchange on a duplex this driver still owns. `Borrowed` keeps
 * the terminal here, so the exported evidence is observed on this exact object
 * instead of an HTTP-owned wrapper. */
private func routeExchangeH1(connection: HttpClientConnection, options: IOOptions): Int64 {
    let response = connection.sendRequest(Http1ClientRequest(HttpMethod("GET")), options: options)
    if (response.head.status != 200) { throw IllegalStateException("unexpected HTTP/1.1 status") }
    let payload = routeReadAll(response.body, options)
    let _ = response.release(options: options)
    routeCheckPayload(payload)
    payload.size
}

private func routeExchangeH2(connection: Http2Connection, origin: HttpOrigin, options: IOOptions): Int64 {
    let stream = connection.openRequest("GET", "https", origin.authority, origin.requestTarget,
        endStreamOnHeaders: true, options: options)
    if (stream.awaitResponse(options: options).status != 200) {
        throw IllegalStateException("unexpected HTTP/2 status")
    }
    let payload = routeReadAll(stream.reader(), options)
    stream.close(options: options)
    routeCheckPayload(payload)
    payload.size
}

/* The profile contract exports its terminal through the ordinary duplex; if a
 * future change dropped that capability the proof must fail loudly here. */
private func routeEvidence(duplex: HttpDuplex): HttpPhysicalRetirementEvidence {
    match (duplex.resource as HttpPhysicalRetirementEvidence) {
        case Some(evidence) => evidence
        case None => throw IllegalStateException("the exported duplex has no retirement evidence")
    }
}

/* The peer closes its TCP endpoint without a TLS close_notify, so this is a raw
 * transport EOF: either a clean zero-length read or the provider's own
 * "peer closed without close_notify" classification. Both are the same fact. */
private func routeObserveRawEof(duplex: HttpDuplex, options: IOOptions): String {
    let scratch = Array<Byte>(1, repeat: 0)
    try {
        if (duplex.reader.read(scratch, options: options) == 0) { return "raw=0" }
        throw IllegalStateException("the raw endpoint produced data after the peer close")
    } catch (error: TlsException) {
        if (error.tlsCode != TlsErrorCode.PeerClosedWithoutCloseNotify) { throw error }
        return "raw=no-close-notify"
    }
}

/* The peer already closed the transport, so no graceful close is attempted: the
 * borrowed connection gives up its message state and the duplex's own terminal
 * retires the TLS session. */
private func routeStopBorrowed(connection: HttpClientConnection, duplex: HttpDuplex): Unit {
    try { connection.close(options: IOOptions()) } catch (_: Exception) {} catch (_: Error) {}
    duplex.resource.abort()
}

/* A root the native provider must reject: real DER parsing, not a scripted
 * refusal. It is prepared while the live wire exists. */
private func routeInvalidTrust(): TlsTrustPolicy {
    TlsTrustPolicy.customRoots(TlsCertificateChain([TlsCertificate(Array<Byte>(96, repeat: 0x5a))]))
}

private class RouteProfileRun {
    let provider: TlsProvider
    let network: LinuxNetworkEngine
    let dialer: RouteCountingDialer
    let resolver: HostsFileResolver
    let origin: HttpOrigin
    let url: String
    let options: IOOptions

    init(provider: TlsProvider, network: LinuxNetworkEngine, dialer: RouteCountingDialer,
        resolver: HostsFileResolver, origin: HttpOrigin, url: String, options: IOOptions) {
        this.provider = provider; this.network = network; this.dialer = dialer; this.resolver = resolver
        this.origin = origin; this.url = url; this.options = options
    }

    /* An assembly whose issuing lease was returned refuses before any dial. */
    func refuseSibling(action: () -> Unit): Unit {
        let before = dialer.calls.load()
        var refused = false
        try { action() } catch (_: IllegalStateException) { refused = true }
        let moved = dialer.calls.load() - before
        if (!refused || moved != 0) {
            throw IllegalStateException("a released lease reached the dialer: dials=${moved}")
        }
        routeEmit("SIBLING refused=true dials=${moved}")
    }

    /* An invalid new trust configuration is refused by the real provider and
     * leaves the current wire alone. */
    func rejectInvalidTrust(kind: String): Unit {
        let before = dialer.calls.load()
        let refusal = try {
            let _ = HttpTlsRouteProfile.prepareHttp11(provider, routeInvalidTrust())
            None<TlsException>
        } catch (error: TlsException) { Some(error) }
        let moved = dialer.calls.load() - before
        match (refusal) {
            case Some(error) =>
                routeEmit("REJECT-INDEPENDENT kind=${kind} code=${error.tlsCode} " +
                    "status=${error.providerStatus} dials=${moved}")
            case None => throw IllegalStateException("an invalid trust configuration was published")
        }
    }

    func prepare(kind: String, trust: TlsTrustPolicy, identity!: ?TlsLocalIdentity = None): HttpTlsRouteProfile {
        let profile = match (kind) {
            case "h1" => HttpTlsRouteProfile.prepareHttp11(provider, trust, identity: identity)
            case "h2" => HttpTlsRouteProfile.prepareHttp2(provider, trust, identity: identity)
            case "adaptive" => HttpTlsRouteProfile.prepareAdaptive(provider, trust, identity: identity)
            case _ => throw IllegalArgumentException("unknown profile kind")
        }
        routeEmit("PROFILE prepared kind=${kind} epoch=${profile.contextVersion}")
        profile
    }

    /* Explicit HTTP/1.1: publish, exchange, refuse a returned sibling lease and
     * an invalid new trust policy, retire while the admitted duplex is live,
     * then prove that only the raw endpoint close precedes physical retirement. */
    func driveH1(profile: HttpTlsRouteProfile, lease: HttpTlsRouteLease): Unit {
        let assembly = profile.http11Assembly(lease, dialer, resolver: Some(resolver))
        let duplex = assembly.assemble(origin, options: options)
        let evidence = routeEvidence(duplex)
        if (evidence.physicalRetirementConfirmed()) {
            throw IllegalStateException("an open duplex already claimed physical retirement")
        }
        routeEmit("DUPLEX exported=true physical=false")
        let connection = HttpClientConnection(origin, duplex, ownership: Http1ConnectionOwnership.Borrowed)
        routeEmit("EXCHANGE first proto=http/1.1 bytes=${routeExchangeH1(connection, options)}")
        let siblingLease = profile.pin()
        let sibling = profile.http11Assembly(siblingLease, dialer, resolver: Some(resolver))
        siblingLease.release()
        refuseSibling({ => sibling.assemble(origin, options: options) })
        rejectInvalidTrust("h1")
        routeEmit("READY retire")
        routePermit()
        /* The live lease is still out, so the seal is recorded but the
         * credential copy must not be cleared yet. */
        if (profile.retire() || profile.isRetired) {
            throw IllegalStateException("the credential was cleared under a live lease")
        }
        routeEmit("SEALED retired=false pending=true")
        routeEmit("EXCHANGE live proto=http/1.1 bytes=${routeExchangeH1(connection, options)}")
        routeEmit("READY close")
        if (evidence.physicalRetirementConfirmed()) {
            throw IllegalStateException("physical retirement was claimed before the raw endpoint closed")
        }
        routePermit()
        routeEmit("EOF ${routeObserveRawEof(duplex, options)}")
        routeStopBorrowed(connection, duplex)
        if (!evidence.physicalRetirementConfirmed()) {
            throw IllegalStateException("the exported terminal did not prove retirement")
        }
        routeEmit("TERMINAL physical=true")
        lease.release()
        if (!profile.retire() || !profile.isRetired) {
            throw IllegalStateException("the returned lease did not complete retirement")
        }
        routeEmit("RETIRED final=true")
    }

    /* Explicit HTTP/2: the same ordering, with the connection owner's own
     * shutdown/finish terminal carrying the counted use. */
    func driveH2(profile: HttpTlsRouteProfile, lease: HttpTlsRouteLease): Unit {
        let assembly = profile.http2Assembly(lease, dialer, resolver: Some(resolver))
        let duplex = assembly.assemble(origin, options: options)
        let evidence = routeEvidence(duplex)
        if (evidence.physicalRetirementConfirmed()) {
            throw IllegalStateException("an open duplex already claimed physical retirement")
        }
        routeEmit("DUPLEX exported=true physical=false")
        let connection = Http2Connection.client(duplex)
        try {
            connection.start(options: options)
            connection.awaitReady(options: options)
            routeEmit("EXCHANGE first proto=h2 bytes=${routeExchangeH2(connection, origin, options)}")
            let siblingLease = profile.pin()
            let sibling = profile.http2Assembly(siblingLease, dialer, resolver: Some(resolver))
            siblingLease.release()
            refuseSibling({ => sibling.assemble(origin, options: options) })
            rejectInvalidTrust("h2")
            routeEmit("READY retire")
            routePermit()
            if (profile.retire() || profile.isRetired) {
                throw IllegalStateException("the credential was cleared under a live lease")
            }
            routeEmit("SEALED retired=false pending=true")
            routeEmit("EXCHANGE live proto=h2 bytes=${routeExchangeH2(connection, origin, options)}")
            routeEmit("READY close")
            connection.shutdown(options: options)
            routeEmit("SHUTDOWN queued")
            if (evidence.physicalRetirementConfirmed()) {
                throw IllegalStateException("physical retirement was claimed before the raw endpoint closed")
            }
            /* The peer closes its raw endpoint after the queued GOAWAY; the
             * transport abort is this side's own terminal, so a proven close is
             * required before the physical receipt can be claimed. */
            routePermit()
            connection.abort()
            if (!evidence.physicalRetirementConfirmed()) {
                throw IllegalStateException("the exported terminal did not prove retirement")
            }
        } catch (failure: Exception) { connection.abort(); throw failure }
          catch (failure: Error) { connection.abort(); throw failure }
        if (!evidence.physicalRetirementConfirmed()) {
            throw IllegalStateException("the exported terminal did not prove retirement")
        }
        routeEmit("TERMINAL physical=true")
        lease.release()
        if (!profile.retire() || !profile.isRetired) {
            throw IllegalStateException("the returned lease did not complete retirement")
        }
        routeEmit("RETIRED final=true")
    }

    /* Adaptive: the profile publishes the one assembly core asks for. The
     * admitted wire outlives the seal, and a sibling assembly issued earlier
     * cannot start a new selection. */
    func driveAdaptive(profile: HttpTlsRouteProfile, lease: HttpTlsRouteLease): Unit {
        let siblingLease = profile.pin()
        siblingLease.release()
        let route = HttpRoute(HttpCleartextAssembly(dialer, resolver: Some(resolver)),
            adaptive: Some(profile.adaptiveAssembly(lease)))
        let selection = route.selectProtocol(url, options: options)
        let (label, duplex) = match (selection) {
            case HttpAuthenticatedSelection.Http1(wire) => ("http/1.1", wire)
            case HttpAuthenticatedSelection.Http2(wire) => ("h2", wire)
        }
        let evidence = routeEvidence(duplex)
        if (evidence.physicalRetirementConfirmed()) {
            throw IllegalStateException("an open duplex already claimed physical retirement")
        }
        routeEmit("ADAPTIVE protocol=${label}")
        routeEmit("DUPLEX exported=true physical=false")
        routeEmit("READY retire")
        routePermit()
        /* The live lease is still out, so the seal is recorded but the
         * credential copy must not be cleared yet. */
        if (profile.retire() || profile.isRetired) {
            throw IllegalStateException("the credential was cleared under a live lease")
        }
        routeEmit("SEALED retired=false pending=true")
        /* Adaptive admission is decided on an already-acquired wire, so the
         * pre-dial refusal this profile exports is publication itself: a
         * returned lease cannot build the assembly at all. */
        refuseSibling({ => let _ = profile.adaptiveAssembly(siblingLease) })
        rejectInvalidTrust("adaptive")
        match (label) {
            case "http/1.1" =>
                let connection = HttpClientConnection(origin, duplex, ownership: Http1ConnectionOwnership.Borrowed)
                routeEmit("EXCHANGE live proto=http/1.1 bytes=${routeExchangeH1(connection, options)}")
                routeEmit("READY close")
                if (evidence.physicalRetirementConfirmed()) {
                    throw IllegalStateException("physical retirement was claimed before the raw endpoint closed")
                }
                routePermit()
                routeEmit("EOF ${routeObserveRawEof(duplex, options)}")
                routeStopBorrowed(connection, duplex)
            case _ =>
                let connection = Http2Connection.client(duplex)
                try {
                    connection.start(options: options)
                    connection.awaitReady(options: options)
                    routeEmit("EXCHANGE live proto=h2 bytes=${routeExchangeH2(connection, origin, options)}")
                    routeEmit("READY close")
                    connection.shutdown(options: options)
                    routeEmit("SHUTDOWN queued")
                    if (evidence.physicalRetirementConfirmed()) {
                        throw IllegalStateException("physical retirement was claimed before the raw endpoint closed")
                    }
                    routePermit()
                    connection.abort()
                    if (!evidence.physicalRetirementConfirmed()) {
                        throw IllegalStateException("the exported terminal did not prove retirement")
                    }
                } catch (failure: Exception) { connection.abort(); throw failure }
                  catch (failure: Error) { connection.abort(); throw failure }
        }
        if (!evidence.physicalRetirementConfirmed()) {
            throw IllegalStateException("the exported terminal did not prove retirement")
        }
        routeEmit("TERMINAL physical=true")
        lease.release()
        if (!profile.retire() || !profile.isRetired) {
            throw IllegalStateException("the returned lease did not complete retirement")
        }
        routeEmit("RETIRED final=true")
    }

    /* Same origin, same provider, same port: the same prepared epoch may resume;
     * a freshly prepared epoch with identical material may not. */
    func tickets(trust: TlsTrustPolicy): Unit {
        let original = prepare("h1", trust)
        let firstLease = original.pin()
        let secondLease = original.pin()
        ticketExchange(original, firstLease, "1")
        let fresh = prepare("h1", trust)
        rejectInvalidTrust("tickets")
        ticketExchange(original, secondLease, "2")
        firstLease.release()
        secondLease.release()
        if (!original.retire()) { throw IllegalStateException("the first epoch did not retire") }
        routeEmit("RETIRED epoch=${original.contextVersion}")
        if (original.contextVersion == fresh.contextVersion) {
            throw IllegalStateException("fresh profile reused the original ticket partition")
        }
        let freshLease = fresh.pin()
        ticketExchange(fresh, freshLease, "3")
        freshLease.release()
        if (!fresh.retire()) { throw IllegalStateException("the fresh epoch did not retire") }
        routeEmit("RETIRED epoch=${fresh.contextVersion}")
    }

    private func ticketExchange(profile: HttpTlsRouteProfile, lease: HttpTlsRouteLease, label: String): Unit {
        let assembly = profile.http11Assembly(lease, dialer, resolver: Some(resolver))
        let duplex = assembly.assemble(origin, options: options)
        let connection = HttpClientConnection(origin, duplex, ownership: Http1ConnectionOwnership.Borrowed)
        let size = routeExchangeH1(connection, options)
        /* A graceful terminal: close_notify is what lets the provider capture
         * the session ticket issued after this exchange. */
        connection.close(options: options)
        duplex.resource.close(options: options)
        routeEmit("TICKET conn=${label} bytes=${size} epoch=${profile.contextVersion}")
    }
}

private func routeProfileMain(args: Array<String>): Int64 {
    if (args.size != 6 && args.size != 8) {
        eprintln("usage: main --profile <https-url> <root.der> <hosts-file> h1|h2|adaptive ok [<client.der> <client.pk8>]")
        return 2
    }
    let kind = args[4]
    if (args[5] != "ok") { throw IllegalArgumentException("unsupported expected outcome") }
    let origin = HttpOrigin.parse(args[1])
    let provider = openAwsLcProvider()
    let streams = LinuxStreamEngine()
    try {
        let network = LinuxNetworkEngine(streams: streams)
        try {
            let resolver = HostsFileResolver(DnsHostsFile.load(path: args[3]), clock: network.clock)
            let dialer = RouteCountingDialer(network)
            let options = IOOptions().withTimeout(15 * Duration.second, network.clock)
            let run = RouteProfileRun(provider, network, dialer, resolver, origin, args[1], options)
            let trust = routeRootTrust(args[2])
            let profile = if (args.size == 8) {
                let key = TlsPrivateKey.pkcs8(routeMaterialBytes(args[7]))
                try {
                    let chain = TlsCertificateChain([TlsCertificate(routeMaterialBytes(args[6]))])
                    run.prepare(kind, trust, identity: Some(TlsLocalIdentity(chain, key)))
                } finally { key.close() }
            } else {
                run.prepare(kind, trust)
            }
            let lease = profile.pin()
            match (kind) {
                case "h1" => run.driveH1(profile, lease)
                case "h2" => run.driveH2(profile, lease)
                case "adaptive" => run.driveAdaptive(profile, lease)
                case _ => throw IllegalArgumentException("unknown profile kind")
            }
            if (!profile.isRetired) { throw IllegalStateException("the published profile is still live") }
            routeEmit("PASS profile kind=${kind} dials=${dialer.calls.load()}")
            0
        } finally { network.shutdown() }
    } finally { streams.shutdown(); provider.close() }
}

private func routeTicketsMain(args: Array<String>): Int64 {
    if (args.size != 5) {
        eprintln("usage: main --profile-tickets <https-url> <root.der> <hosts-file> tickets")
        return 2
    }
    let origin = HttpOrigin.parse(args[1])
    let provider = openAwsLcProvider(enableClientSessions: true)
    let streams = LinuxStreamEngine()
    try {
        let network = LinuxNetworkEngine(streams: streams)
        try {
            let resolver = HostsFileResolver(DnsHostsFile.load(path: args[3]), clock: network.clock)
            let dialer = RouteCountingDialer(network)
            let options = IOOptions().withTimeout(15 * Duration.second, network.clock)
            let run = RouteProfileRun(provider, network, dialer, resolver, origin, args[1], options)
            run.tickets(routeRootTrust(args[2]))
            routeEmit("PASS tickets dials=${dialer.calls.load()}")
            0
        } finally { network.shutdown() }
    } finally { streams.shutdown(); provider.close() }
}

/* Dispatched from the package entry point; the existing modes are untouched. */
func routeProfileDispatch(args: Array<String>): Int64 {
    if (args[0] == "--profile") { return spawnScoped({ => routeProfileMain(args) }).await() }
    spawnScoped({ => routeTicketsMain(args) }).await()
}
