package oros_https_loopback_example

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.http.HttpDuplex
import oros.io.IOOptions
import oros.net.TcpListener
import oros.tls.{TlsClientContext, TlsConnectRetirement, TlsErrorCode, TlsException, TlsProvider,
    TlsPeerEvidence, TlsReferenceIdentity, TlsServerContext, TlsSession}
import oros_awslc.openAwsLcProvider
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.env.getStdOut
import std.net.IPSocketAddress

private func checkTicketEvidence(session: TlsSession, resumed: Bool, server: Bool): Unit {
    match (session.peerEvidence()) {
        case Some(TlsPeerEvidence.Resumed) where resumed => ()
        case Some(TlsPeerEvidence.Verified(peer)) where !resumed =>
            if (peer.size < 1 || peer.matchedPinIndex.isSome() || peer.verifiedReferenceIdentity.isNone() != server) {
                throw IllegalStateException("Incorrect TLS peer verification facts")
            }
        case _ => throw IllegalStateException("Session reuse must not report a fresh certificate exchange")
    }
}

private func ticketExchange(provider: TlsProvider, ctx: TlsServerContext, listener: TcpListener,
    sequence: Int64, options: IOOptions): Unit {
    let tcp = listener.accept(options: options)
    let wire = HttpDuplex.of(tcp.views.direct)
    let retirement = TlsConnectRetirement()
    let session = TlsSession.accept(provider, ctx, wire.reader, wire.writer, wire.resource,
        options: options, retirement: Some(retirement))
    try {
        if (retirement.combinedRetirementConfirmed()) {
            throw IllegalStateException("active server session produced a premature terminal receipt")
        }
        let info = session.handshakeInfo().getOrThrow()
        if (info.resumed != (sequence == 1 || sequence == 5)) { throw IllegalStateException("unexpected session reuse at ${sequence}") }
        checkTicketEvidence(session, info.resumed, true)
        let one = Array<Byte>(1, repeat: 0)
        if (session.read(one, options: options) != 1 || one[0] != UInt8(sequence) ||
            session.write(ByteView(one), options: options) != 1) { throw IllegalStateException("ticket exchange payload") }
        session.close(options: options)
        retirement.requireCombinedRetirement()
    } finally { if (!session.isClosed()) { session.abort() } }
}

private func rejectedServerHandshake(provider: TlsProvider, context: TlsServerContext,
    listener: TcpListener, options: IOOptions): Unit {
    let tcp = listener.accept(options: options)
    let wire = HttpDuplex.of(tcp.views.direct)
    let retirement = TlsConnectRetirement()
    try {
        TlsSession.accept(provider, context, wire.reader, wire.writer, wire.resource,
            options: options, retirement: Some(retirement)).abort()
        throw IllegalStateException("received a TLS session from a peer that sent no ClientHello")
    } catch (error: TlsException) {
        if (error.tlsCode != TlsErrorCode.PeerClosedWithoutCloseNotify) { throw error }
    }
    retirement.requireCombinedRetirement()
}

/* The unrelated root certificate with the leaf's key passes context shape
 * validation, but cannot be installed by AWS-LC. No listen/dial is needed. */
private func rejectMismatchedServerCandidate(provider: TlsProvider, ca: String, pkcs8: String): Unit {
    let mismatched = serverContext(provider, ca, ca, pkcs8, ["ticket-probe"])
    try {
        let unexpectedlyPrepared = try { mismatched.prepareReplacement(provider) }
            catch (_: TlsException) { return }
        unexpectedlyPrepared.identity.privateKey.close()
        throw IllegalStateException("AWS-LC accepted a nonmatching server certificate and private key")
    } finally { mismatched.identity.privateKey.close() }
}

private func exchangePreparedTicket(provider: TlsProvider, original: TlsServerContext, listener: TcpListener,
    index: Int64, options: IOOptions): Unit {
    let prepared = original.prepareReplacement(provider)
    try {
        if (prepared.contextVersion == original.contextVersion) {
            throw IllegalStateException("prepared server context reused the incumbent ticket epoch")
        }
        ticketExchange(provider, prepared, listener, index, options)
    } finally { prepared.identity.privateKey.close() }
}

func serveTickets(ca: String, cert: String, pkcs8: String): Int64 {
    let provider = openAwsLcProvider()
    try {
        let original = serverContext(provider, ca, cert, pkcs8, ["ticket-probe"])
        try {
            spawnScoped {
                let streams = LinuxStreamEngine()
                try {
                    let net = LinuxNetworkEngine(streams: streams)
                    try {
                        let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
                        try {
                            getStdOut().write("${listener.localAddress.port}\n".toArray())
                            for (index in 0..6) {
                                let options = IOOptions(deadline: Some(net.clock.now() + 8 * Duration.second))
                                if (index == 0) { rejectedServerHandshake(provider, original, listener, options) }
                                if (index == 1) { rejectMismatchedServerCandidate(provider, ca, pkcs8) }
                                if (index == 4) {
                                    exchangePreparedTicket(provider, original, listener, index, options)
                                } else { ticketExchange(provider, original, listener, index, options) }
                            }
                        } finally { listener.close() }
                    } finally { net.shutdown() }
                } finally { streams.shutdown() }
            }.await()
        } finally { original.identity.privateKey.close() }
    } finally { provider.close() }
    0
}

// The low-level TLS entry point must not guess a port. After the final
// handshake the provider may close, but this admitted engine retains its lease.
func rawClientTicket(net: LinuxNetworkEngine, provider: TlsProvider, context: TlsClientContext,
    port: UInt16, index: Int64): Unit {
    let options = IOOptions(deadline: Some(net.clock.now() + 8 * Duration.second))
    let addr = IPSocketAddress("127.0.0.1", port)
    let reference = TlsReferenceIdentity.ip(addr.address)
    let wire = HttpDuplex.of(net.connect(addr, options: options).views.direct)
    let keyed = index == 11
    let session = TlsSession.connect(provider, context, reference, wire.reader, wire.writer, wire.resource,
        peerPort: if (keyed) { Some(port) } else { None<UInt16> }, options: options)
    try {
        if (session.handshakeInfo().getOrThrow().resumed != keyed) { throw IllegalStateException("raw resumption mismatch") }
        checkTicketEvidence(session, keyed, false)
        if (keyed) {
            provider.close()
            try {
                let unexpected = provider.createClientEngine(context, reference, serverName: None<String>, peerPort: Some(port))
                unexpected.close()
                throw IllegalStateException("closed provider admitted an engine")
            } catch (error: TlsException) { if (error.tlsCode != TlsErrorCode.Closed) { throw error } }
        }
        let payload: Array<Byte> = [UInt8(index)]
        let one = Array<Byte>(1, repeat: 0)
        if (session.write(ByteView(payload), options: options) != 1 || session.read(one, options: options) != 1 ||
            one[0] != payload[0]) { throw IllegalStateException("raw ticket exchange mismatch") }
        session.close(options: options)
    } finally { if (!session.isClosed()) { session.abort() } }
}
