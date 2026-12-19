/* Adapted from Wirestack d496a242 src/sse/{native_session,native_framing}_test.cj (Apache-2.0).
 * A real empty response starts backoff. The clock advances only once both the
 * shorter parent deadline and the full retry alarm have been registered. */
package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.http.{Http1ChunkErrorCode, Http1ChunkException, Http1ClientRequest, Http1ConnectionOwnership, Http1PoolPolicy,
    Http1ServerConnection, Http1ServerResponse, Http1TruncatedMessage, HttpBufferBudget, HttpCleartextAssembly,
    HttpClient, HttpDuplex, HttpHeaders, HttpMethod, HttpRequestPolicy, HttpRoute}
import oros.http.sse.{SseLimits, SseSession, SseSessionPolicy}
import oros.io.{IOErrorKind, IOOptions, writeAllDirect}
import oros.net.{NetworkEventBuffer, NetworkEventKind, NetworkObserver, TcpListener}
import oros.testing.ManualClock as SessionTime
import oros.time.{Clock, MonotonicInstant, WakeToken}
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.net.IPSocketAddress

private class BackoffClock <: Clock {
    let time = SessionTime()
    let retry = Latch()
    let start: MonotonicInstant
    init() { start = time.now() }
    public func now(): MonotonicInstant { time.now() }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        let alarm = time.scheduleWake(at, onDue)
        if (at == start + Duration.second) { retry.open() }
        alarm
    }
}

private func replyToSse(listener: TcpListener, method: String): Unit {
    let accepted = listener.accept(options: IOOptions())
    let server = Http1ServerConnection(HttpDuplex.of(accepted.views.direct), ownership: Http1ConnectionOwnership.Owned)
    try {
        let request = server.nextRequest().getOrThrow()
        require(request.head.method.value == method && request.head.target == "/eof", "unexpected SSE request")
        if (method == "POST") {
            // The event is complete. The HTTP body is missing only its terminating chunk.
            let raw = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n8\r\ndata:x\n\n\r\n"
            let writer = accepted.views.direct.writer.getOrThrow()
            writeAllDirect(writer, ByteView(raw))
            writer.shutdownWrite(options: IOOptions())
            return
        }
        let headers = HttpHeaders.builder().add("Content-Type", "text/event-stream").add("Connection", "close").build()
        let _ = server.sendResponse(Http1ServerResponse(200, reason: "OK", headers: headers))
    } finally { server.close() }
}

private func verifySseDeadline(client: HttpClient, clock: BackoffClock, url: String): Unit {
    let limit = SseLimits().maximumRetainedBytes + 16384u64
    let buffers = HttpBufferBudget(limit)
    let policy = SseSessionPolicy(maximumReconnects: 5, maximumDuration: Duration.second,
        initialRetryDelay: Duration.second, minimumRetryDelay: Duration.second,
        maximumRetryDelay: Duration.second, jitterPermille: 0)
    let options = IOOptions(deadline: Some(clock.start + 100 * Duration.millisecond))
    let session = SseSession.eventSource(client, url, policy: SseSessionPolicy(buffers, base: policy), options: options)
    let receiving = spawnScoped { expectIO(IOErrorKind.TimedOut, 0, { => let _ = session.receive() }) }
    try {
        clock.retry.wait()
        require(buffers.snapshot().reservedBytes == limit && client.requestSnapshot().getOrThrow().activeRequests == 0,
            "SSE backoff must hold the codec but not the completed request")
        clock.time.advance(99 * Duration.millisecond)
        require(receiving.tryAwait().isNone(), "SSE expired before the parent deadline")
        clock.time.advance(Duration.millisecond)
        receiving.await()
        let released = buffers.snapshot()
        require(released.reservedBytes == 0u64 && released.waiting == 0 && released.highWaterBytes == limit,
            "SSE backoff leaked the codec reservation")
        require(session.isClosed() && session.reconnectCount == 0 && clock.time.pending == 0,
            "a parent deadline left a retry or alarm")
    } finally { session.close(); buffers.close() }
}

private func verifyTruncatedPost(client: HttpClient, url: String): Unit {
    let limit = SseLimits().maximumRetainedBytes + 16384u64
    let buffers = HttpBufferBudget(limit)
    let policy = SseSessionPolicy(buffers, base: SseSessionPolicy(maximumReconnects: 3))
    let session = SseSession.oneShot(client, url, Http1ClientRequest(HttpMethod("POST")), policy: policy)
    try {
        require(session.receive().getOrThrow().data == "x", "complete event lost before the truncated end")
        let failure = try {
            let _ = session.receive()
            throw IllegalStateException("missing chunk terminator treated as normal EOF")
        } catch (error: Http1TruncatedMessage) { error }
        require(failure.kind == IOErrorKind.UnexpectedEof && failure.transferred == 0 && failure.causes.size == 1,
            "truncated message lost its cause or invented progress")
        let cause = (failure.causes[0] as Http1ChunkException).getOrThrow()
        require(match (cause.code) { case Http1ChunkErrorCode.UnexpectedEof => true; case _ => false },
            "unexpected chunk failure")
        let released = buffers.snapshot()
        require(released.highWaterBytes == limit && released.reservedBytes == 0u64 && released.waiting == 0 &&
            session.reconnectCount == 0 && client.requestSnapshot().getOrThrow().activeRequests == 0,
            "failed POST retained a request or decoder")
    } finally { session.close(); buffers.close() }
}

func linuxSseDeadline(): Unit {
    let clock = BackoffClock()
    let streams = LinuxStreamEngine(clock: clock)
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try { spawnScoped { runSseDeadline(net, clock) }.await() } finally { net.shutdown() }
    } finally { streams.shutdown() }
}

private func runSseDeadline(net: LinuxNetworkEngine, clock: BackoffClock): Unit {
    let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
    try {
        let events = NetworkEventBuffer()
        let policy = Http1PoolPolicy(HttpRequestPolicy(maximumRequests: 1, maximumRequestsPerOrigin: 1,
            observer: Some(NetworkObserver(events))))
        let client = HttpClient(HttpRoute(HttpCleartextAssembly(net)), poolPolicy: Some(policy))
        let url = "http://127.0.0.1:${listener.localAddress.port}/eof"
        try {
            for (method in ["GET", "POST"]) {
                let peer = spawnScoped { replyToSse(listener, method) }
                if (method == "GET") { verifySseDeadline(client, clock, url) } else { verifyTruncatedPost(client, url) }
                peer.await()
                let batch = events.drain()
                var attempts = 0
                for (event in batch) {
                    if (let NetworkEventKind.AttemptStarted <- event.kind) { attempts++ }
                }
                require(attempts == 1, "expected a single SSE submission")
            }
        } finally { client.close() }
    } finally { listener.close() }
    println("[sse] get=1 parent=100ms retry=1000ms reconnects=0 requests=0 buffers=0 alarms=0")
    println("[sse] post=1 event=x chunk=UnexpectedEof(0) reconnects=0 requests=0 buffers=0")
}
