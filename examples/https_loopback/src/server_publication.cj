package oros_https_loopback_example

import oros.bytes.ByteView
import oros.concurrent.{ScopeTask, spawnScoped}
import oros.http.Http1ServerResponse
import oros.http.secure.{HttpServer, HttpServerHandlers, HttpServerRotationPolicy}
import oros.io.{IOErrorKind, IOException, IOOptions, readExactDirect, writeAllDirect}
import oros.net.{TcpConnection, TcpListener}
import oros.time.Clock
import oros.tls.{ClientAuthentication, TlsCapabilities, TlsClientContext, TlsEngine, TlsPrivateKey, TlsProvider,
    TlsProviderManifest, TlsReferenceIdentity, TlsRuntimeSnapshot, TlsServerContext, TlsServerContextPreflight,
    TlsVersion}
import oros_awslc.openAwsLcProvider
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.env.getStdOut
import std.net.IPSocketAddress
import std.sync.Monitor

private class PublicationBarrier {
    private let gate = Monitor()
    private var reached = false
    private var released = false

    func arrive(): Unit { synchronized(gate) { reached = true; gate.notifyAll() } }
    func waitForArrival(): Unit { synchronized(gate) { while (!reached) { gate.wait() } } }
    func release(): Unit { synchronized(gate) { released = true; gate.notifyAll() } }

    func park(): Unit {
        synchronized(gate) {
            reached = true
            gate.notifyAll()
            while (!released) { gate.wait() }
        }
    }
}

private class PublicationProvider <: TlsProvider & TlsServerContextPreflight {
    private let inner: TlsProvider
    private let preflight: TlsServerContextPreflight
    let validation = PublicationBarrier()
    var holdCandidate = false
    var validatedKey: ?TlsPrivateKey = None

    init(inner: TlsProvider) {
        this.inner = inner
        preflight = (inner as TlsServerContextPreflight).getOrThrow()
    }

    public func validateServerContext(context: TlsServerContext): Unit {
        preflight.validateServerContext(context)
        validatedKey = Some(context.identity.privateKey)
        if (holdCandidate) { validation.park() }
    }

    public func manifest(): TlsProviderManifest { inner.manifest() }
    public func capabilities(): TlsCapabilities { inner.capabilities() }
    public func runtimeSnapshot(): TlsRuntimeSnapshot { inner.runtimeSnapshot() }
    public func createClientEngine(context: TlsClientContext, reference: TlsReferenceIdentity,
        serverName!: ?String, peerPort!: ?UInt16): TlsEngine {
        inner.createClientEngine(context, reference, serverName: serverName, peerPort: peerPort)
    }
    public func createServerEngine(context: TlsServerContext): TlsEngine { inner.createServerEngine(context) }
    public func fillSecureRandom(output: Array<Byte>): Unit { inner.fillSecureRandom(output) }
    public func close(): Unit { inner.close() }
}

private class ObservedPublicationListener <: TcpListener {
    private let inner: TcpListener
    let retired = PublicationBarrier()
    init(inner: TcpListener) { this.inner = inner }
    public prop clock: Clock { get() { inner.clock } }
    public prop localAddress: IPSocketAddress { get() { inner.localAddress } }
    public func accept(options!: IOOptions): TcpConnection { inner.accept(options: options) }
    public func close(): Unit { inner.close(); retired.arrive() }
}

private class PublicationRequest {
    let active = PublicationBarrier()
    let fenced = PublicationBarrier()
    private let cancelled = PublicationBarrier()
    let holdFence: Bool

    init(holdFence: Bool) { this.holdFence = holdFence }

    func handle(target: String, options: IOOptions): Http1ServerResponse {
        if (target != "/hold") { return Http1ServerResponse(204, reason: "No Content") }
        let registration = options.token.subscribe({ =>
            if (holdFence) { fenced.park() }
            cancelled.arrive()
        })
        try {
            active.arrive()
            cancelled.waitForArrival()
            throw IOException(IOErrorKind.Cancelled, 0)
        } finally { registration.unsubscribe() }
    }
}

private func closeWins(server: HttpServer, listener: ObservedPublicationListener,
    provider: PublicationProvider, candidate: TlsServerContext): Unit {
    let replacing = spawnScoped { server.rotateTls(candidate, policy: HttpServerRotationPolicy.SecurityReplacement) }
    provider.validation.waitForArrival()
    let closing = spawnScoped { server.close() }
    try {
        listener.retired.waitForArrival()
        if (server.tlsGeneration() != 1) { throw IllegalStateException("unpublished generation escaped during close") }
    } finally { provider.validation.release() }
    let refused = try { let _ = replacing.await(); false } catch (_: IllegalStateException) { true }
    closing.await()
    if (!refused) { throw IllegalStateException("closed listener accepted a prepared generation") }
}

private func startPublication(server: HttpServer, candidate: TlsServerContext,
    request: PublicationRequest): ScopeTask<UInt64> {
    let replacing = spawnScoped { server.rotateTls(candidate, policy: HttpServerRotationPolicy.SecurityReplacement) }
    request.fenced.waitForArrival()
    if (server.tlsGeneration() != 2 || server.resourceSnapshot().connections != 1) {
        throw IllegalStateException("publication did not fence the active old exchange")
    }
    replacing
}

private func drivePublicationRace(server: HttpServer, listener: ObservedPublicationListener, control: TcpListener,
    provider: PublicationProvider, candidate: TlsServerContext, request: PublicationRequest): Unit {
    let budget = IOOptions(deadline: Some(listener.clock.now() + 15 * Duration.second))
    let tcp = control.accept(options: budget).views.direct
    try {
        let reader = tcp.reader.getOrThrow()
        let writer = tcp.writer.getOrThrow()
        request.active.waitForArrival()
        let expected = if (request.holdFence) { 2u64 } else { 1u64 }
        if (request.holdFence) {
            let replacing = startPublication(server, candidate, request)
            writeAllDirect(writer, ByteView("PUBLISHED 2\n"), options: budget)
            let command = Array<Byte>(1, repeat: 0)
            readExactDirect(reader, command, options: budget)
            if (command[0] != b'C') { throw IllegalArgumentException("expected peer close command") }
            let closing = spawnScoped { server.close() }
            listener.retired.waitForArrival()
            request.fenced.release()
            if (replacing.await() != expected) { throw IllegalStateException("close rewrote a committed generation") }
            closing.await()
        } else { closeWins(server, listener, provider, candidate) }
        let refusedFresh = try { let _ = server.rotateTls(candidate); false } catch (_: IllegalStateException) { true }
        if (!refusedFresh) { throw IllegalStateException("new TLS rotation entered after close returned") }
        if (!provider.validatedKey.getOrThrow().isClosed() || candidate.identity.privateKey.isClosed()) {
            throw IllegalStateException("retirement did not release exactly the prepared key copy")
        }
        let terminal = server.resourceSnapshot()
        if (terminal.connections != 0 || terminal.activeHandlers != 0 || terminal.retainedGenerations != 0 ||
            terminal.tlsGeneration != expected) { throw IllegalStateException("publication race leaked server ownership") }
        writeAllDirect(writer, ByteView("CLOSED ${expected}\n"), options: budget)
    } finally { tcp.abort() }
}

private func runPublicationRace(net: LinuxNetworkEngine, provider: PublicationProvider, initial: TlsServerContext,
    candidate: TlsServerContext, publicationFirst: Bool): Unit {
    let listener = ObservedPublicationListener(net.listen(IPSocketAddress("127.0.0.1", 0)))
    try {
        let control = net.listen(IPSocketAddress("127.0.0.1", 0))
        try {
            let request = PublicationRequest(publicationFirst)
            let handlers = HttpServerHandlers({ req, options => request.handle(req.head.target, options) },
                { _, _ => throw IllegalStateException("race selected the wrong protocol") })
            let server = HttpServer(listener, handlers, tls: Some((provider, initial)))
            provider.holdCandidate = !publicationFirst
            let serving = spawnScoped { server.serve() }
            getStdOut().write("${listener.localAddress.port} ${control.localAddress.port}\n".toArray())
            try { drivePublicationRace(server, listener, control, provider, candidate, request) }
            finally {
                provider.validation.release()
                request.fenced.release()
                try { server.close() } finally {
                    try { serving.await() }
                    catch (failure: IOException) { if (failure.kind != IOErrorKind.Closed) { throw failure } }
                }
            }
        } finally { control.close() }
    } finally { listener.close() }
}

func qualifyServerPublicationRace(ca: String, certificate: String, key: String, publicationFirst: Bool): Int64 {
    spawnScoped {
        let provider = PublicationProvider(openAwsLcProvider())
        try {
            let a = serverContext(provider, ca, certificate, key, ["http/1.1"], authentication: ClientAuthentication.None)
            try {
                let b = serverContext(provider, ca, certificate, key, ["http/1.1"], minimum: TlsVersion.Tls13,
                    authentication: ClientAuthentication.None)
                try {
                    let streams = LinuxStreamEngine()
                    try {
                        let net = LinuxNetworkEngine(streams: streams)
                        try { runPublicationRace(net, provider, a, b, publicationFirst) } finally { net.shutdown() }
                    } finally { streams.shutdown() }
                } finally { b.identity.privateKey.close() }
            } finally { a.identity.privateKey.close() }
        } finally { provider.close() }
    }.await()
    0
}
