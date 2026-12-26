/*
 * Live Linux + AWS-LC W3 regressions:
 * - active engines outliving `TlsProvider.close()` before their first handshake step;
 * - HTTP/1.1 zero-length `Connection: close` over TLS when the peer withholds `close_notify`;
 * - `TlsSession.close(deadline)` retiring a blocked native Linux TCP read without peer assistance.
 *
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0):
 * src/internal/tls_engine/provider_test.cj, src/internal/http1/tls_client_pipeline_test.cj,
 * and src/net/m8_007_tls_cleanup_test.cj.
 */
package oros_https_loopback_example

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.http.{Http1ClientRequest, Http1PoolPolicy, HttpCleartextAssembly, HttpClient, HttpMethod, HttpRoute}
import oros.http.secure.HttpTlsRouteProfile
import oros.io.{DirectReader, IOErrorKind, IOException, IOFailureReason, IOOptions}
import oros.net.{DnsHostsFile, HostsFileResolver, TcpListener}
import oros.time.Clock
import oros.tls.{TlsCertificate, TlsCertificateChain, TlsClientContext, TlsEngine, TlsErrorCode,
    TlsException, TlsHandshakeStep, TlsLocalIdentity, TlsPlaintextRead, TlsPlaintextWrite, TlsPrivateKey,
    TlsProvider, TlsReferenceIdentity, TlsServerContext, TlsSession, TlsShutdownStep, TlsTrustPolicy, TlsVersion}
import oros.tls as tls
import oros_awslc.openAwsLcProvider
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.env.getVariable
import std.fs.File
import std.net.IPSocketAddress
import std.sync.{AtomicBool, Monitor}
import std.time.MonoTime
import std.unittest.*
import std.unittest.testmacro.*

private class CleanupGate {
    private let gate = Monitor()
    private var signaled = false

    func signal(): Unit {
        synchronized(gate) {
            signaled = true
            gate.notifyAll()
        }
    }

    func wait(timeout!: Duration = 5 * Duration.second): Bool {
        let deadline = MonoTime.now() + timeout
        synchronized(gate) {
            while (!signaled) {
                let remaining = deadline - MonoTime.now()
                if (remaining <= Duration.Zero) { break }
                gate.wait(timeout: remaining)
            }
            signaled
        }
    }
}

private class ObservedTcpReader <: DirectReader {
    private let delegate: DirectReader
    private let entered: CleanupGate
    private let armed = AtomicBool(false)

    init(delegate: DirectReader, entered: CleanupGate) {
        this.delegate = delegate
        this.entered = entered
    }

    public prop clock: Clock { get() { delegate.clock } }

    func arm(): Unit { armed.store(true) }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        if (armed.load()) { entered.signal() }
        delegate.read(destination, options: options)
    }
}

private struct PeerServerFixture {
    let provider: TlsProvider
    let context: TlsServerContext
    let listener: TcpListener

    init(provider: TlsProvider, context: TlsServerContext, listener: TcpListener) {
        this.provider = provider
        this.context = context
        this.listener = listener
    }
}

private func w3MaterialDir(): String {
    getVariable("OROS_TLS_TEST_MATERIAL") ?? throw IllegalStateException("Missing OROS_TLS_TEST_MATERIAL")
}

private func w3Trust(certPath: String): TlsTrustPolicy {
    TlsTrustPolicy.customRoots(TlsCertificateChain([TlsCertificate(materialBytes(certPath))]))
}

private func w3ClientContext(provider: TlsProvider, certPath: String,
    maximumVersion!: TlsVersion = TlsVersion.Tls13): TlsClientContext {
    TlsClientContext.builder(provider.capabilities())
        .trust(w3Trust(certPath))
        .versions(TlsVersion.Tls12, maximumVersion)
        .alpn(["http/1.1"])
        .build()
}

private func w3Tls12ServerContext(provider: TlsProvider, certPath: String, keyPath: String): TlsServerContext {
    let raw = materialBytes(keyPath)
    let key = try { TlsPrivateKey.pkcs8(raw) } finally { for (i in 0..raw.size) { raw[i] = 0 } }
    try {
        let chain = TlsCertificateChain([TlsCertificate(materialBytes(certPath))])
        TlsServerContext.builder(provider.capabilities())
            .identity(TlsLocalIdentity(chain, key))
            .versions(TlsVersion.Tls12, TlsVersion.Tls12)
            .alpn(["http/1.1"])
            .clientAuthentication(tls.ClientAuthentication.None)
            .build()
    } finally { key.close() }
}

private func stepComplete(engine: TlsEngine): Bool {
    match (engine.handshakeStep()) {
        case TlsHandshakeStep.Complete => true
        case _ => false
    }
}

private func pumpCiphertextOnce(from: TlsEngine, to: TlsEngine): Unit {
    while (from.pendingCiphertext() > 0) {
        let scratch = Array<Byte>(from.pendingCiphertext(), repeat: 0)
        let drained = from.drainCiphertext(scratch)
        var view = ByteView(scratch).slice(0, drained)
        while (view.size > 0) {
            let fed = to.feedCiphertext(view)
            view = view.slice(fed, view.size - fed)
        }
    }
}

private func verifyEngineHandshakeAndData(client: TlsEngine, server: TlsEngine): Unit {
    var clientDone = false
    var serverDone = false
    for (_ in 0..16) {
        if (!clientDone) { clientDone = stepComplete(client) }
        pumpCiphertextOnce(client, server)
        if (!serverDone) { serverDone = stepComplete(server) }
        pumpCiphertextOnce(server, client)
        if (clientDone && serverDone) { break }
    }
    @Assert(clientDone && serverDone)
    @Expect(match (client.writePlaintext(ByteView("ok".toArray()))) {
        case TlsPlaintextWrite.Consumed(2) => true; case _ => false
    })
    pumpCiphertextOnce(client, server)
    let received = Array<Byte>(4, repeat: 0)
    @Expect(match (server.readPlaintext(received)) {
        case TlsPlaintextRead.Data(2) => true; case _ => false
    })
    @Expect(received[0..2], "ok".toArray())
    let _ = client.shutdownStep()
    pumpCiphertextOnce(client, server)
    let _ = server.shutdownStep()
    pumpCiphertextOnce(server, client)
    @Expect(match (client.shutdownStep()) { case TlsShutdownStep.Complete => true; case _ => false })
    client.close()
    client.close()
    server.close()
    server.close()
}

private func withLoopbackListener(body: (LinuxNetworkEngine, TcpListener, IOOptions) -> Unit): Unit {
    spawnScoped {
        let streams = LinuxStreamEngine()
        try {
            let net = LinuxNetworkEngine(streams: streams)
            try {
                let options = IOOptions().withTimeout(10 * Duration.second, net.clock)
                let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
                try { body(net, listener, options) } finally { listener.close() }
            } finally { net.shutdown() }
        } finally { streams.shutdown() }
    }.await()
}

@Test
func activeAwsLcEnginesCompleteHandshakeAndCloseAfterProviderClose(): Unit {
    let dir = w3MaterialDir()
    let cert = dir + "/leaf.der"
    let provider = openAwsLcProvider(enableClientSessions: true)
    let serverCtx = serverContext(provider, cert, cert, dir + "/leaf.pk8", ["http/1.1"],
        authentication: tls.ClientAuthentication.None)
    try {
        let clientCtx = w3ClientContext(provider, cert)
        let client = provider.createClientEngine(clientCtx, TlsReferenceIdentity.dns("example.com"),
            serverName: Some("example.com"), peerPort: Some(443u16))
        let server = provider.createServerEngine(serverCtx)
        try {
            provider.close()
            @Expect(@AssertThrows[TlsException](provider.runtimeSnapshot()).tlsCode, TlsErrorCode.Closed)
            @Expect(@AssertThrows[TlsException](provider.createServerEngine(serverCtx)).tlsCode, TlsErrorCode.Closed)
            verifyEngineHandshakeAndData(client, server)
        } finally {
            client.close()
            server.close()
        }
    } finally {
        serverCtx.identity.privateKey.close()
        provider.close()
    }
}

private func readHttpHead(session: TlsSession, options: IOOptions): String {
    let requestBuf = Array<Byte>(512, repeat: 0)
    var total: Int64 = 0
    while (total < requestBuf.size) {
        let n = session.read(requestBuf[total..requestBuf.size], options: options)
        if (n == 0) { break }
        total += n
        if (String.fromUtf8(requestBuf[0..total]).contains("\r\n\r\n")) { break }
    }
    String.fromUtf8(requestBuf[0..total])
}

private func serveWithholdingCloseNotify(peer: PeerServerFixture, holdGate: CleanupGate,
    clientSentAlert: ?CleanupGate, options: IOOptions): Bool {
    let tcp = peer.listener.accept(options: options)
    try {
        let stream = tcp.views.direct
        let reader = stream.reader.getOrThrow()
        let writer = stream.writer.getOrThrow()
        let session = TlsSession.accept(peer.provider, peer.context, reader, writer, stream, options: options)
        try {
            let requestText = readHttpHead(session, options)
            let reply = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".toArray()
            var sent: Int64 = 0
            while (sent < reply.size) {
                sent += session.write(ByteView(reply).slice(sent, reply.size - sent), options: options)
            }
            if (let Some(alertGate) <- clientSentAlert && reader.read([0u8], options: options) > 0) {
                alertGate.signal()
            }
            @Assert(holdGate.wait())
            requestText.startsWith("GET /zero ")
        } finally { session.abort() }
    } finally { tcp.views.direct.abort() }
}

private func verifyZeroLengthAbort(client: HttpClient, url: String, peer: PeerServerFixture,
    options: IOOptions): Unit {
    spawnScoped {
        let holdAbort = CleanupGate()
        let peerOne = spawnScoped { serveWithholdingCloseNotify(peer, holdAbort, None, options) }
        try {
            let first = client.request(url, Http1ClientRequest(HttpMethod("GET")), options: options)
            @Expect(first.head.status, 200u16)
            @Expect(!first.isReusable)
            @Expect(first.read([0u8], options: options), 0)
            first.abort()
            let snap = client.observationSnapshot()
            @Expect(snap.leasedConnections + snap.idleConnections + snap.drainingConnections, 0)
        } finally {
            holdAbort.signal()
            @Expect(peerOne.await())
        }
    }.await()
}

private func verifyZeroLengthCancelledRelease(client: HttpClient, url: String, peer: PeerServerFixture,
    options: IOOptions): Unit {
    spawnScoped {
        let holdCancel = CleanupGate()
        let alertSeen = CleanupGate()
        let peerTwo = spawnScoped { serveWithholdingCloseNotify(peer, holdCancel, Some(alertSeen), options) }
        try {
            let stop = CancellationSource()
            let second = client.request(url, Http1ClientRequest(HttpMethod("GET")), options: options)
            @Expect(second.head.status, 200u16)
            let releasing = spawnScoped {
                @AssertThrows[IOException](second.release(options: IOOptions(token: stop.token))).kind
            }
            @Assert(alertSeen.wait())
            stop.cancel()
            @Expect(releasing.await(), IOErrorKind.Cancelled)
            let snap = client.observationSnapshot()
            @Expect(snap.leasedConnections + snap.idleConnections + snap.drainingConnections, 0)
        } finally {
            holdCancel.signal()
            @Expect(peerTwo.await())
        }
    }.await()
}

@Test
func zeroLengthConnectionCloseDeliversImmediatelyAndRetiresWithoutPeerShutdown(): Unit {
    let dir = w3MaterialDir()
    let cert = dir + "/leaf.der"
    File.writeTo(dir + "/w3-hosts", "127.0.0.1 example.com\n".toArray())
    let provider = openAwsLcProvider()
    let serverCtx = serverContext(provider, cert, cert, dir + "/leaf.pk8", Array<String>(),
        authentication: tls.ClientAuthentication.None)
    try {
        withLoopbackListener({ net, listener, options =>
            let resolver = HostsFileResolver(DnsHostsFile.load(path: dir + "/w3-hosts"), clock: net.clock)
            let raw = HttpCleartextAssembly(net, resolver: Some(resolver))
            let profile = HttpTlsRouteProfile.prepareHttp11(provider, w3Trust(cert))
            let policy = Http1PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1,
                maximumIdleConnections: 1, maximumWaiters: 0)
            let client = HttpClient(HttpRoute(raw), profile.prepareBinding(), poolPolicy: Some(policy))
            try {
                let url = "https://example.com:${listener.localAddress.port}/zero"
                let peer = PeerServerFixture(provider, serverCtx, listener)
                verifyZeroLengthAbort(client, url, peer, options)
                verifyZeroLengthCancelledRelease(client, url, peer, options)
            } finally {
                client.close(options: options)
                @Expect(profile.retire())
            }
        })
    } finally {
        serverCtx.identity.privateKey.close()
        provider.close()
    }
}

private func acceptAndHoldTlsPeer(peer: PeerServerFixture, serverReady: CleanupGate,
    holdPeer: CleanupGate, options: IOOptions): Unit {
    let accepted = peer.listener.accept(options: options)
    try {
        let s = accepted.views.direct
        let srv = TlsSession.accept(peer.provider, peer.context,
            s.reader.getOrThrow(), s.writer.getOrThrow(), s, options: options)
        try {
            serverReady.signal()
            @Assert(holdPeer.wait())
        } finally { srv.abort() }
    } finally { accepted.views.direct.abort() }
}

private func verifyCloseDeadlineRetiresBlockedRead(session: TlsSession, observedReader: ObservedTcpReader,
    entered: CleanupGate, options: IOOptions): Unit {
    spawnScoped {
        observedReader.arm()
        let reading = spawnScoped {
            let failure = @AssertThrows[TlsException](session.read([0u8], options: options))
            failure.tlsCode == TlsErrorCode.Closed &&
                failure.failureReason == Some(IOFailureReason.LocalReadRetired)
        }
        try {
            @Assert(entered.wait())
            @Expect(reading.tryAwait().isNone())
            let closeError = @AssertThrows[IOException](session.close(
                options: IOOptions().withTimeout(25 * Duration.millisecond, session.clock)))
            @Expect(closeError.kind, IOErrorKind.TimedOut)
            @Expect(reading.await())
            @Expect(session.isClosed())
            @Expect(session.physicalRetirementConfirmed())
        } finally {
            session.abort()
            let _ = reading.await()
        }
    }.await()
}

@Test
func closeDeadlineReleasesBlockedNativeTcpReadWithoutPeerAssistance(): Unit {
    let dir = w3MaterialDir()
    let cert = dir + "/leaf.der"
    let provider = openAwsLcProvider()
    let serverCtx = w3Tls12ServerContext(provider, cert, dir + "/leaf.pk8")
    try {
        withLoopbackListener({ net, listener, options =>
            spawnScoped {
                let serverReady = CleanupGate()
                let holdPeer = CleanupGate()
                let peer = PeerServerFixture(provider, serverCtx, listener)
                let peerDone = spawnScoped { acceptAndHoldTlsPeer(peer, serverReady, holdPeer, options) }
                let dialed = net.connect(IPSocketAddress("127.0.0.1", listener.localAddress.port), options: options)
                try {
                    let entered = CleanupGate()
                    let raw = dialed.views.direct
                    let observedReader = ObservedTcpReader(raw.reader.getOrThrow(), entered)
                    let clientCtx = w3ClientContext(provider, cert, maximumVersion: TlsVersion.Tls12)
                    let session = TlsSession.connect(provider, clientCtx,
                        TlsReferenceIdentity.dns("example.com"), observedReader,
                        raw.writer.getOrThrow(), raw, serverName: Some("example.com"), options: options)
                    @Assert(serverReady.wait())
                    verifyCloseDeadlineRetiresBlockedRead(session, observedReader, entered, options)
                    @Expect(raw.isClosed())
                } finally {
                    dialed.views.direct.abort()
                    holdPeer.signal()
                    peerDone.await()
                }
            }.await()
        })
    } finally {
        serverCtx.identity.privateKey.close()
        provider.close()
    }
}
