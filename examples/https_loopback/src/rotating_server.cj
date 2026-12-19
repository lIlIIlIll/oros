package oros_https_loopback_example

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.http.Http1ServerResponse
import oros.http.secure.{HttpServer, HttpServerHandlers, HttpServerRotationPolicy}
import oros.io.{EngineLimits, IOErrorKind, IOException, IOOptions, readExactDirect, writeAllDirect}
import oros.net.{NetworkEvent, NetworkEventKind, NetworkEventOutcome, NetworkEventSink, NetworkObserver, TcpListener}
import oros.time.Clock
import oros.tls.{ClientAuthentication, TlsProvider, TlsServerContext, TlsVersion}
import oros_awslc.openAwsLcProvider
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.env.getStdOut
import std.net.IPSocketAddress
import std.sync.Monitor

// Handler tasks can complete out of order. Match their own start, not the
// last start observed on a different stream or connection.
private class RotationEvents <: NetworkEventSink {
    private let current = ThreadLocal<NetworkEvent>()
    private let returned = ThreadLocal<Bool>()
    private let gate = Monitor()
    private var started = 0
    private var invoked = 0
    private var paired = 0
    private var invalid = false

    public func emit(event: NetworkEvent): Unit {
        synchronized(gate) {
            match ((event.kind, event.outcome)) {
                case (RequestStarted, Started) =>
                    if (current.get().isSome()) { invalid = true }
                    started++
                    current.set(Some(event))
                case (RequestCompleted, Succeeded) | (RequestCompleted, Failed) =>
                    if (let Some(start) <- current.get() && start.connectionId == event.connectionId &&
                        start.requestId == event.requestId && start.streamId == event.streamId) {
                        let succeeded = match (event.outcome) { case Succeeded => true; case _ => false }
                        if (returned.get() != Some(succeeded)) { invalid = true }
                        paired++
                    } else { invalid = true }
                    current.set(None<NetworkEvent>)
                    returned.set(None<Bool>)
                case _ => invalid = true
            }
        }
    }

    func handle<T>(stream: ?Int64, action: () -> T): T {
        let event = current.get().getOrThrow()
        if (event.requestId.isNone() || event.connectionId.isNone() || event.streamId != stream ||
            event.attemptId.isSome()) {
            throw IllegalStateException("wrong handler event identity")
        }
        synchronized(gate) { invoked++ }
        returned.set(Some(false))
        let value = action()
        returned.set(Some(true))
        value
    }

    func verify(): Unit {
        synchronized(gate) {
            if (invalid || started != invoked || paired != invoked) {
                throw IllegalStateException("unpaired server handler event")
            }
        }
    }
}

private class RotationWitness {
    private let gate = Monitor()
    private var held = false
    private var released = false
    private var cancelled = false

    func awaitHeld(): Unit { synchronized(gate) { while (!held) { gate.wait() } } }
    func release(): Unit { synchronized(gate) { released = true; gate.notifyAll() } }
    func awaitCancellation(): Unit { synchronized(gate) { while (!cancelled) { gate.wait() } } }

    func handle(target: String, clock: Clock, options: IOOptions): Unit {
        if (target == "/forbidden") { throw IllegalStateException("draining server admitted new HTTP work") }
        if (target != "/hold") { return }
        try {
            options.withStopNotifications(clock, { => synchronized(gate) { gate.notifyAll() } }, { =>
                synchronized(gate) {
                    held = true
                    gate.notifyAll()
                    while (!released) {
                        if (options.token.isCancellationRequested) { throw IOException(IOErrorKind.Cancelled, 0) }
                        gate.wait()
                    }
                }
                options.checkActive(clock)
            })
        } catch (failure: IOException) {
            if (failure.kind == IOErrorKind.Cancelled) {
                synchronized(gate) { cancelled = true; gate.notifyAll() }
            }
            throw failure
        }
    }
}

private struct RotationCredentials {
    let initial: TlsServerContext
    let replacement: TlsServerContext
    let restored: TlsServerContext
    init(initial: TlsServerContext, replacement: TlsServerContext, restored: TlsServerContext) {
        this.initial = initial
        this.replacement = replacement
        this.restored = restored
    }
}

private func driveRotation(control: TcpListener, server: HttpServer, witness: RotationWitness,
    credentials: RotationCredentials, options: IOOptions): Unit {
    let tcp = control.accept(options: options).views.direct
    let command = Array<Byte>(1, repeat: 0)
    try {
        let reader = match (tcp.reader) {
            case Some(view) => view
            case None => throw IllegalStateException("control connection cannot read")
        }
        let writer = match (tcp.writer) {
            case Some(view) => view
            case None => throw IllegalStateException("control connection cannot write")
        }
        while (true) {
            readExactDirect(reader, command, options: options)
            let result = match (command[0]) {
                case b'H' => witness.awaitHeld(); "HELD"
                case b'C' => witness.awaitCancellation(); "CANCELLED"
                case b'R' => witness.release(); "RELEASED"
                case b'G' => "ROTATED ${spawn { server.rotateTls(credentials.replacement) }.get()}"
                case b'S' =>
                    let rotation = spawn { server.rotateTls(credentials.replacement,
                        policy: HttpServerRotationPolicy.SecurityReplacement) }
                    "ROTATED ${rotation.get()}"
                case b'A' => "ROTATED ${server.rotateTls(credentials.restored)}"
                case b'I' => try {
                    let _ = server.rotateTls(credentials.initial)
                    "UNEXPECTED"
                } catch (_: IllegalStateException) {
                    formatServerResources(server, "REFUSED")
                }
                case b'B' => formatServerResources(server, "LIVE")
                case b'L' => try {
                    "ROTATED ${server.rotateTls(credentials.replacement)}"
                } catch (_: IllegalStateException) { formatServerResources(server, "REFUSED") }
                case b'Q' => (spawn { server.close() }).get(); formatServerResources(server, "CLOSED")
                case _ => throw IllegalArgumentException("unknown rotation test command")
            }
            writeAllDirect(writer, ByteView(result + "\n"), options: options)
            if (command[0] == b'Q') { return }
        }
    } finally { tcp.abort() }
}

private func formatServerResources(server: HttpServer, state: String): String {
    let snapshot = server.resourceSnapshot()
    "${state} ${snapshot.connections} ${snapshot.activeHandlers} ${snapshot.retainedGenerations} ${snapshot.tlsGeneration}"
}

private func qualifyRotation(net: LinuxNetworkEngine, provider: TlsProvider, credentials: RotationCredentials,
    maximumConnections: Int64): Unit {
    let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
    try {
        let control = net.listen(IPSocketAddress("127.0.0.1", 0))
        try {
            let events = RotationEvents()
            let witness = RotationWitness()
            let handlers = HttpServerHandlers(
                { request, options =>
                    events.handle(None<Int64>, { =>
                        witness.handle(request.head.target, net.clock, options)
                        Http1ServerResponse(204, reason: "No Content")
                    })
                },
                { exchange, options =>
                    events.handle(Some(Int64(exchange.stream.id.value)), { =>
                        witness.handle(exchange.stream.awaitRequest(options: options).path, net.clock, options)
                        exchange.sendHead(204, endStream: true, options: options)
                    })
                })
            let server = HttpServer(listener, handlers, tls: Some((provider, credentials.initial)),
                maximumConnections: maximumConnections, observer: Some(NetworkObserver(events)))
            credentials.initial.identity.privateKey.close()
            getStdOut().write("${listener.localAddress.port} ${control.localAddress.port}\n".toArray())
            let running = spawnScoped { server.serve() }
            let options = IOOptions(deadline: Some(net.clock.now() + 18 * Duration.second))
            try { driveRotation(control, server, witness, credentials, options) }
            finally {
                try { server.close() }
                finally {
                    try { running.await() }
                    catch (failure: IOException) { if (failure.kind != IOErrorKind.Closed) { throw failure } }
                }
            }
            events.verify()
        } finally { control.close() }
    } finally { listener.close() }
}

func serveRotatingTls(ca: String, cert: String, pkcs8: String, maximumConnections!: Int64 = 128): Int64 {
    spawnScoped {
        let provider = openAwsLcProvider()
        try {
            let protocols = ["h2", "http/1.1"]
            let initial = serverContext(provider, ca, cert, pkcs8, protocols, authentication: ClientAuthentication.None)
            try {
                let replacement = serverContext(provider, ca, cert, pkcs8, protocols, minimum: TlsVersion.Tls13)
                try {
                    let restored = serverContext(provider, ca, cert, pkcs8, protocols, minimum: TlsVersion.Tls13,
                        authentication: ClientAuthentication.None)
                    try {
                        let streams = LinuxStreamEngine(limits: EngineLimits(4 * 1024 * 1024, 256, 128))
                        try {
                            let net = LinuxNetworkEngine(streams: streams)
                            try { qualifyRotation(net, provider, RotationCredentials(initial, replacement, restored),
                                maximumConnections) }
                            finally { net.shutdown() }
                        } finally { streams.shutdown() }
                    } finally { restored.identity.privateKey.close() }
                } finally { replacement.identity.privateKey.close() }
            } finally { initial.identity.privateKey.close() }
        } finally { provider.close() }
    }.await()
    0
}
