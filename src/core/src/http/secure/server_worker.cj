package oros.http.secure

import oros.concurrent.{CancellationSource, ScopeTask, spawnScoped}
import oros.http.{Http1ConnectionOwnership, Http1Release, Http1ServerConnection, Http1ServerRequest,
    Http1ServerResponse, Http1ChunkException, Http1FramingException, Http1ParseException, HttpAssemblyException,
    Http2Connection, Http2Stream, HttpDuplex,
    HttpServerGeneration, HttpServerGenerationState}
import oros.io.{DirectStream, IOErrorKind, IOException, IOOptions}
import oros.net.{NetworkEventKind, NetworkEventOutcome, NetworkObserver}
import oros.time.Clock
import oros.tls.TlsConnectRetirement
import std.collection.ArrayList
import std.sync.Monitor

/** One admitted HTTP/2 exchange, not the physical connection. A handler
 * borrows the stream until it returns. DATA and half-close use the stream. */
public class Http2ServerExchange {
    private let connection: Http2Connection
    public let stream: Http2Stream

    init(connection: Http2Connection, stream: Http2Stream) {
        this.connection = connection
        this.stream = stream
    }

    public func sendHead(status: Int64, headers!: Array<(String, String)> = [], endStream!: Bool = false,
        options!: IOOptions = IOOptions()): Unit {
        connection.sendResponseHead(stream, status, regular: headers, endStreamOnHeaders: endStream, options: options)
    }
}

/** Propagate application exceptions by default. Respond500 sends a fixed
 * empty HTTP/1 error and ends the connection, never a diagnostic payload. */
public enum Http1HandlerFailure { | Propagate | Respond500 }

/** Callbacks have no listener or provider ownership. On retirement a handler
 * must stop with its supplied IOOptions and return all borrowed exchange views. */
public struct HttpServerHandlers {
    let http1: (Http1ServerRequest, IOOptions) -> Http1ServerResponse
    let http2: (Http2ServerExchange, IOOptions) -> Unit

    private let failure: Http1HandlerFailure

    public init(http1: (Http1ServerRequest, IOOptions) -> Http1ServerResponse,
        http2: (Http2ServerExchange, IOOptions) -> Unit) {
        this(http1, http2, http1Failure: Http1HandlerFailure.Propagate)
    }

    /** Only the application callback is covered. Transport, parsing, framing,
     * assembly, cancellation and Error failures keep their original identity. */
    public init(http1: (Http1ServerRequest, IOOptions) -> Http1ServerResponse,
        http2: (Http2ServerExchange, IOOptions) -> Unit, http1Failure!: Http1HandlerFailure) {
        this.http1 = http1
        this.http2 = http2
        failure = http1Failure
    }

    // Decorate callbacks once per wire, before any handler can run. In particular
    // the HTTP/1 failure policy remains outside the observed application call.
    func observed(sink: NetworkObserver, clock: Clock): HttpServerHandlers {
        let connection = sink.nextProtocolId()
        let one = http1
        let two = http2
        HttpServerHandlers({ request, options =>
            observeHandler(sink, connection, None, clock, { => one(request, options) })
        }, { exchange, options =>
            observeHandler(sink, connection, Some(Int64(exchange.stream.id.value)), clock,
                { => two(exchange, options) })
        }, http1Failure: failure)
    }

    func handleHttp1(connection: Http1ServerConnection, request: Http1ServerRequest,
        options: IOOptions): Http1ServerResponse {
        if (let Http1HandlerFailure.Propagate <- failure) { return http1(request, options) }
        try { http1(request, options) }
        catch (error: Exception) {
            if (error is IOException || error is Http1ParseException || error is Http1FramingException ||
                error is Http1ChunkException || error is HttpAssemblyException) {
                throw error
            }
            options.checkActive(request.body.clock)
            connection.sealRequests()
            Http1ServerResponse(500, reason: "Internal Server Error")
        }
    }
}

private func observeHandler<T>(sink: NetworkObserver, connection: Int64, stream: ?Int64,
    clock: Clock, action: () -> T): T {
    let id = sink.nextProtocolId()
    sink.reportHandler(NetworkEventKind.RequestStarted, NetworkEventOutcome.Started, id, connection, clock,
        stream: stream)
    var outcome = NetworkEventOutcome.Failed
    try {
        let value = action()
        outcome = NetworkEventOutcome.Succeeded
        value
    } finally {
        sink.reportHandler(NetworkEventKind.RequestCompleted, outcome, id, connection, clock, stream: stream)
    }
}

class HttpServerHandlerTask {
    var owner: ?Int64 = None
    var task: ?ScopeTask<Unit> = None
}

enum HttpServerWireTask {
    Unattached | Running(ScopeTask<Unit>) | Joined
}

/* Lifetimes are recorded against the admitted raw wire, even when TLS or HTTP
 * creation fails. The parent keeps this object until its task is joined. */
class HttpServerWire {
    let generation: ServerCredentialEpoch
    let raw: DirectStream
    let receipt: TlsConnectRetirement
    let stop = CancellationSource()
    var task = HttpServerWireTask.Unattached
    var owner: ?Thread = None
    var finished = false
    private let gate = Monitor()
    private var protocol: ?HttpTlsServerConnection = None
    private var revocationClaimed = false

    private var handlers: HttpServerHandlers

    init(raw: DirectStream, generation: ServerCredentialEpoch, handlers: HttpServerHandlers) {
        this.handlers = handlers
        this.raw = raw
        this.generation = generation
        receipt = TlsConnectRetirement({ => requireServerGeneration(generation.permit) })
    }

    private func promote(connection: HttpTlsServerConnection): Unit {
        synchronized(gate) { protocol = Some(connection) }
    }

    func applyFence(): Unit {
        let (action, connection, notify) = synchronized(gate) {
            let state = generation.permit.state()
            let notify = state == HttpServerGenerationState.Revoked && !revocationClaimed
            if (notify) { revocationClaimed = true }
            (state, protocol, notify)
        }
        if (action == HttpServerGenerationState.Revoked) {
            // A stopped signer or handler is not a retired scope. Abort only
            // the raw wire here; its original worker joins native and handler work.
            let wire = captureServeFailure({ => if (!raw.endpointRetirementConfirmed()) { raw.abort() } })
            let signal = captureServeFailure({ => if (notify) { stop.cancel() } })
            if (let Some(raise) <- wire) { raise() }
            if (let Some(raise) <- signal) { raise() }
        } else if (action == HttpServerGenerationState.Draining && let Some(active) <- connection) {
            match (active) {
                case HttpTlsServerConnection.Http11(h1) => h1.sealRequests()
                case HttpTlsServerConnection.Http2(h2) => h2.shutdown()
            }
        }
    }

    func run(server: HttpServer, handshake: IOOptions): Unit {
        requireServerGeneration(generation.permit)
        let options = IOOptions(token: stop.token)
        if (let Some(sink) <- server.observer) { handlers = handlers.observed(sink, raw.clock) }
        let connection = open(server, handshake)
        promote(connection)
        match (connection) {
            case HttpTlsServerConnection.Http11(h1) => serveHttp1(server, h1, options)
            case HttpTlsServerConnection.Http2(h2) => serveHttp2(server, h2, options)
        }
    }

    private func open(server: HttpServer, options: IOOptions): HttpTlsServerConnection {
        let wire = HttpDuplex.of(raw)
        if (let Some((provider, context)) <- generation.tls) {
            requireServerGeneration(generation.permit)
            return options.withAdditionalCancellation(stop.token, { child =>
                acceptManagedHttpTls(provider, context, wire, child, server.http2Configuration,
                    HttpServerTlsAttempt(generation.permit, receipt))
            })
        }
        HttpTlsServerConnection.Http11(Http1ServerConnection(wire, ownership: Http1ConnectionOwnership.Owned,
            generation: Some(generation.permit)))
    }

    private func serveHttp1(server: HttpServer, h1: Http1ServerConnection, options: IOOptions): Unit {
        try {
            while (let Some(request) <- h1.nextRequest(options: options)) {
                let response = server.withHandler(generation.permit, { =>
                    handlers.handleHttp1(h1, request, options)
                })
                if (let Http1Release.Discarded <- h1.sendResponse(response, options: options)) { return }
            }
        } finally { h1.close() }
    }

    private func serveHttp2(server: HttpServer, h2: Http2Connection, options: IOOptions): Unit {
        let tasks = ArrayList<HttpServerHandlerTask>()
        try {
            h2.start(options: options)
            while (true) {
                reapHttp2Handlers(server, tasks)
                if (tasks.size == 64) { joinHttp2Handler(server, tasks.remove(at: 0)) }
                let request = try { h2.acceptRequest(options: options) }
                    catch (failure: IOException) {
                        if (failure.kind == IOErrorKind.Closed) { break }
                        throw failure
                    }
                startHttp2Handler(server, tasks, h2, request, options)
            }
        } finally {
            try { joinHttp2Handlers(server, tasks) } finally { h2.finish() }
        }
    }

    private func startHttp2Handler(server: HttpServer, tasks: ArrayList<HttpServerHandlerTask>, connection: Http2Connection,
        stream: Http2Stream, options: IOOptions): Unit {
        let entry = HttpServerHandlerTask()
        server.registerHandler(entry)
        try {
            tasks.add(entry)
            entry.task = Some(spawnScoped {
                server.enterHandler(entry)
                serveStream(server, connection, stream, options)
            })
        } catch (failure: Error) {
            server.retireHandler(entry)
            stream.close()
            throw failure
        }
    }

    private func serveStream(server: HttpServer, h2: Http2Connection, stream: Http2Stream, options: IOOptions): Unit {
        try {
            server.withHandler(generation.permit, { => handlers.http2(Http2ServerExchange(h2, stream), options) })
        } catch (failure: IOException) {
            if (failure.kind != IOErrorKind.Closed && failure.kind != IOErrorKind.Cancelled) { throw failure }
        } finally { stream.close() }
    }

    func confirmed(): Bool {
        if (!raw.endpointRetirementConfirmed() || !receipt.combinedRetirementConfirmed()) { return false }
        if (let Some(HttpTlsServerConnection.Http2(connection)) <- synchronized(gate) { protocol }) {
            return connection.retirementConfirmed()
        }
        true
    }

    func checkProtocolJoin(): Unit {
        if (let Some(HttpTlsServerConnection.Http2(connection)) <- synchronized(gate) { protocol }) {
            connection.checkRetirementWaitAllowed()
        }
    }

    func retryRaw(): Unit {
        if (!receipt.combinedRetirementConfirmed()) { let _ = receipt.retryCombinedRetirement() }
        if (!raw.endpointRetirementConfirmed()) { raw.abort() }
        receipt.requireCombinedRetirement()
        if (let Some(HttpTlsServerConnection.Http2(connection)) <- synchronized(gate) { protocol }) {
            if (!connection.retirementConfirmed()) { connection.finish() }
        }
    }
}

private func reapHttp2Handlers(server: HttpServer, tasks: ArrayList<HttpServerHandlerTask>): Unit {
    var index = tasks.size
    while (index > 0) {
        index--
        if (let Some(task) <- tasks[index].task && task.tryAwait().isSome()) {
            server.retireHandler(tasks.remove(at: index))
        }
    }
}

private func joinHttp2Handler(server: HttpServer, entry: HttpServerHandlerTask): Unit {
    try { if (let Some(task) <- entry.task) { task.await() } }
    finally { server.retireHandler(entry) }
}

private func joinHttp2Handlers(server: HttpServer, tasks: ArrayList<HttpServerHandlerTask>): Unit {
    var failure: ?() -> Nothing = None
    for (entry in tasks) {
        let outcome = captureServeFailure({ => joinHttp2Handler(server, entry) })
        if (failure.isNone()) { failure = outcome }
    }
    if (let Some(raise) <- failure) { raise() }
}

func captureServeFailure(action: () -> Unit): ?() -> Nothing {
    try { action(); None }
    catch (error: Exception) { Some({ => throw error }) }
    catch (error: Error) { Some({ => throw error }) }
}
