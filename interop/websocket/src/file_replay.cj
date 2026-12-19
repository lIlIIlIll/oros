package oros_ws_interop

import oros.concurrent.spawnScoped
import oros.http.{Http1ClientRequest, Http1PoolPolicy, Http1Release, Http1ServerResponse, HttpCleartextAssembly,
    HttpClient, HttpFileBody, HttpFileRoot, HttpMethod, HttpRequestPolicy, HttpRoute}
import oros.http.secure.{Http1HandlerFailure, HttpServer, HttpServerHandlers}
import oros.io.{IOErrorKind, IOException}
import oros.net.{NetworkEvent, NetworkEventBuffer, NetworkEventKind, NetworkEventOutcome,
    NetworkEventSink, NetworkObserver}
import oros_linux.net.LinuxNetworkEngine
import std.net.IPSocketAddress

private class ReplayEvents <: NetworkEventSink {
    let log = NetworkEventBuffer(capacity: 6)
    var server: ?HttpServer = None

    public func emit(event: NetworkEvent): Unit {
        // The sink is called during handler admission, outside the listener lock.
        if (server.getOrThrow().resourceSnapshot().activeHandlers == 1) { log.emit(event) }
        throw IllegalStateException("diagnostics must not change handler output")
    }

    func verify(): Unit {
        let rows = log.drain()
        require(rows.size == 6 && log.snapshot().droppedEvents == 0, "missing or duplicate callback event")
        for (offset in [0, 2, 4]) {
            let first = rows[offset]
            let last = rows[offset + 1]
            require(first.connectionId.isSome() && first.connectionId == last.connectionId &&
                first.streamId.isNone() && last.streamId.isNone(), "invalid HTTP/1 connection correlation")
            require(first.requestId.isSome() && first.requestId == last.requestId &&
                first.attemptId.isNone() && last.attemptId.isNone(), "invalid request identity")
            for (prior in 0..offset) {
                require(first.requestId != rows[prior].requestId, "request identity reused")
            }
            let paired = match ((first.kind, first.outcome, last.kind, last.outcome)) {
                case (RequestStarted, Started, RequestCompleted, Succeeded) => offset < 4
                case (RequestStarted, Started, RequestCompleted, Failed) => offset == 4
                case _ => false
            }
            require(paired, "handler result confused with response delivery")
        }
        require(rows[0].connectionId == rows[2].connectionId, "replayed requests lost their shared connection")
    }
}

func verifyFileReplay(engine: LinuxNetworkEngine, root: HttpFileRoot, expected: Array<Byte>): Unit {
    let budget = boundedOptions(engine.clock)
    let file = HttpFileBody(root, "payload.bin", maximumBytes: expected.size, options: budget)
    let handlers = HttpServerHandlers({ request, options =>
        if (request.head.target == "/failure") { throw IllegalStateException("private detail") }
        let content = readAll(request.body, options: options)
        Http1ServerResponse(if (content == expected) { 204u16 } else { 400u16 })
    }, { _, _ => throw IllegalStateException("unexpected HTTP/2") }, http1Failure: Http1HandlerFailure.Respond500)
    let listener = engine.listen(IPSocketAddress("127.0.0.1", 0))
    let events = ReplayEvents()
    let server = try { HttpServer(listener, handlers, observer: Some(NetworkObserver(events))) }
        catch (failure: Exception) { listener.close(); throw failure }
        catch (failure: Error) { listener.close(); throw failure }
    events.server = Some(server)
    let serving = spawnScoped { server.serve(options: budget) }
    try {
        let base = "http://127.0.0.1:${listener.localAddress.port}"
        let policy = Http1PoolPolicy(HttpRequestPolicy(maximumRequests: 1, maximumRequestsPerOrigin: 1, maximumWaiters: 0))
        let client = HttpClient(HttpRoute(HttpCleartextAssembly(engine)), poolPolicy: Some(policy))
        try {
            file.withBody({ body =>
                for (_ in 0..2) {
                    let request = Http1ClientRequest(HttpMethod("PUT"), body: Some(body))
                    let response = client.request(base + "/file", request, options: budget)
                    try { require(response.head.status == 204, "replayed file bytes differ") }
                    finally { response.close(options: budget) }
                }
            }, options: budget)
            let failure = client.request(base + "/failure", Http1ClientRequest(HttpMethod("GET")), options: budget)
            require(failure.head.status == 500 && failure.head.headers.getFirst("content-length") == Some("0") &&
                failure.head.headers.getFirst("connection") == Some("close"), "expected an empty terminal 500")
            require(failure.release(options: budget) == Http1Release.Discarded, "500 kept the connection reusable")
            require(client.requestSnapshot().getOrThrow().activeRequests == 0, "file request was not retired")
        } finally { client.close(options: budget) }
    } finally {
        try { server.close() } finally {
            try { serving.await() } catch (failure: IOException) {
                if (failure.kind != IOErrorKind.Closed) { throw failure }
            }
        }
    }
    events.verify()
    events.server = None
    println("PASS file-replay passes=2 handler-error=500 connection=close active=0")
}
