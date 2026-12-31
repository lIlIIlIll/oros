package oros_http_loopback_example

import oros.bytes.ByteView
import oros.http.{Http1ChunkException, Http1ChunkErrorCode, Http1ClientRequest, Http1MessageBody, Http1ParseException,
    Http1FramingErrorCode, Http1FramingException, Http1ParseErrorCode, Http1TruncatedMessage, HttpCleartextAssembly,
    HttpClient, HttpConnectionAssembly, HttpDuplex, HttpHeaders, HttpLimits, HttpMethod, HttpOrigin, HttpRoute}
import oros.http.sse.{SseErrorCode, SseException, SseSession, SseSessionPolicy}
import oros.io.{IOFailureReason, IOErrorKind, IOException, IOOptions}
import oros.net.{NetworkErrorCode, NetworkIOException, NetworkPhase}
import oros.time.Clock
import std.env.{getStdIn, getStdOut}
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine

func qualifySse(url: String, mode: String): Int64 {
    let streams = LinuxStreamEngine()
    try {
        let network = LinuxNetworkEngine(streams: streams)
        try {
            let clear = HttpCleartextAssembly(network)
            let assembly: HttpConnectionAssembly = if (mode == "get-refused") { SseRefusalBoundary(clear) } else { clear }
            let limits = if (mode == "get-wide") {
                HttpLimits(maxHeaderLineBytes: 12288, maxHeaderBytes: 131072, maxHeaderCount: 200)
            } else if (mode.startsWith("get-header-")) {
                HttpLimits(maxHeaderLineBytes: 96)
            } else { HttpLimits() }
            let client = HttpClient(HttpRoute(assembly), limits: limits)
            let options = IOOptions().withTimeout(6 * Duration.second, network.clock)
            try {
                if (mode.startsWith("get-")) {
                    if (mode == "get-wide") { verifyWideEventSource(client, url + "/events", limits, options) }
                    else { verifyEventSource(client, url + "/events", mode, options) }
                    println("PASS sse ${mode}")
                    return 0
                }
                let fields = HttpHeaders.builder().add("aCcEpT", "text/plain").add("ACCEPT", "image/png")
                    .add("lAsT-EvEnT-Id", "caller-7").build()
                let post = Http1ClientRequest(HttpMethod("POST"), headers: fields,
                    body: Some(Http1MessageBody.bytes(ByteView([0u8, 0xffu8, b'Z']))))
                let session = SseSession.oneShot(client, url + "/events", post, readBufferBytes: 1, options: options)
                try {
                    match (mode) {
                        case "consume" =>
                            let event = session.receive().getOrThrow()
                            requireFixture("unexpected SSE event", event.eventType == "sample" && event.data == "wide €" && event.lastEventId == "one")
                            requireFixture("SSE trailing partial dispatched", session.receive().isNone() && session.receive().isNone())
                            requireFixture("SSE cursor or retry lost", session.lastEventId == "one" &&
                                session.retryMilliseconds == Some(13u64))
                        case "empty" =>
                            requireFixture("204 produced an event", session.receive().isNone() && session.receive().isNone())
                        case "early" =>
                            requireFixture("wrong first early event", session.receive().getOrThrow().data == "first")
                            session.close()
                            var closed = false
                            try { let _ = session.receive() }
                            catch (e: IOException) { closed = e.kind == IOErrorKind.Closed && e.transferred == 0 }
                            requireFixture("explicit close masqueraded as EOF", closed)
                        case "invalid" =>
                            var refused = false
                            try { let _ = session.receive() }
                            catch (e: SseException) { refused = e.code == SseErrorCode.InvalidResponse }
                            requireFixture("invalid response not refused", refused)
                        case "truncated" =>
                            var truncated = false
                            try { let _ = session.receive() }
                            catch (e: IOException) { truncated = e.kind == IOErrorKind.UnexpectedEof }
                            requireFixture("truncated chunk not reported as transport EOF", truncated)
                        case "unstarted" => session.close()
                        case _ => throw IllegalArgumentException("unknown SSE qualification mode")
                    }
                } finally { session.close() }
                let next = client.request(url + "/after", Http1ClientRequest(HttpMethod("GET")), options: options)
                try { requireFixture("session interfered with plain client", next.head.status == 204) }
                finally { next.close(options: options) }
            } finally { client.close(options: options) }
        } finally { network.shutdown() }
    } finally { streams.shutdown() }
    println("PASS sse ${mode}")
    0
}

private func verifyWideEventSource(client: HttpClient, url: String, limits: HttpLimits, options: IOOptions): Unit {
    let fields = HttpHeaders.builder(limits: limits)
    for (index in 0..120) { fields.add("X-Review-${index}", "value") }
    fields.add("X-Review-Long", String.fromUtf8(Array<Byte>(9000, repeat: b'a')))
    let session = SseSession.eventSource(client, url, headers: fields.build(), options: options)
    try {
        requireFixture("wide-header session did not complete", session.receive().getOrThrow().data == "ack" &&
            session.receive().isNone() && session.reconnectCount == 0)
    } finally { session.close() }
}

private func verifyCursorReplay(session: SseSession, mode: String): Unit {
    let first = session.receive().getOrThrow()
    requireFixture("wrong initial SSE event", first.data == "A" && first.lastEventId == "1" &&
        session.reconnectCount == 0)
    let next = session.receive().getOrThrow()
    requireFixture("missing, duplicate or concatenated replay", next.data == "B" && next.lastEventId == "2" &&
        session.lastEventId == "2" && session.reconnectCount == 1)
    if (mode == "get-replay-eof") {
        requireFixture("exact body reported a failure", session.lastFailure.isNone())
    } else {
        requireFixture("missing body truncation", session.lastFailure.getOrThrow() is Http1TruncatedMessage)
    }
}

private func verifyCursorHeader(session: SseSession, mode: String): Unit {
    let first = session.receive().getOrThrow()
    requireFixture("wrong initial header event", first.data == "A" && session.reconnectCount == 0)
    if (mode == "get-header-reject") {
        requireFixture("wide SSE cursor not committed", first.lastEventId == String.fromUtf8(Array<Byte>(96, repeat: b'x')))
        var refused = false
        try { let _ = session.receive() }
        catch (error: SseException) {
            refused = error.code == SseErrorCode.InvalidMetadata && error.cause.getOrThrow() is IllegalArgumentException
        }
        requireFixture("oversized cursor not rejected before submission", refused && session.reconnectCount == 0)
    } else {
        let next = session.receive().getOrThrow()
        requireFixture("partial wide cursor displaced committed ID", first.lastEventId == "one" &&
            next.data == "B" && next.lastEventId == "one" && session.lastEventId == "one" &&
            session.reconnectCount == 1 && session.lastFailure.isNone())
    }
}

private func verifyTransportRetry(session: SseSession, mode: String): Unit {
    let first = session.receive().getOrThrow()
    requireFixture("initial SSE prefix not delivered", first.data == "first" && first.lastEventId == "wire-7")
    getStdOut().write("FIRST\n".toArray())
    let next = session.receive().getOrThrow()
    requireFixture("retry replayed or lost bytes", next.data == "next" && next.lastEventId == "wire-7" &&
        session.reconnectCount == 1)
    let failure = session.lastFailure
    if (mode == "get-close") {
        requireFixture("orderly close was treated as failure", failure.isNone())
    } else if (mode == "get-fixed") {
        requireFixture("truncated HTTP fixed body did not retain cause", failure.getOrThrow() is Http1TruncatedMessage)
    } else {
        let io = (failure.getOrThrow() as IOException).getOrThrow()
        requireFixture("reset reason failed to survive real TCP", io.failureReason == Some(IOFailureReason.SocketReset) &&
            io.transferred == 0 && io.nativeStatus == 104)
    }
}

private func verifyEventSource(client: HttpClient, url: String, mode: String, options: IOOptions): Unit {
    let maximum = if (mode == "get-default") { 0 } else if (mode == "get-reuse" || mode == "get-limit") { 2 } else { 1 }
    let step = 2 * Duration.millisecond
    let policy = SseSessionPolicy(maximumReconnects: maximum, minimumRetryDelay: step,
        initialRetryDelay: step, maximumRetryDelay: 8 * step, jitterPermille: 0)
    let headers = HttpHeaders.builder().add("aCcEpT", "image/png").add("lAsT-eVeNt-Id", "caller-ignored").build()
    let session = SseSession.eventSource(client, url, headers: headers, policy: policy, readBufferBytes: 3, options: options)
    try {
        match (mode) {
            case "get-replay-eof" | "get-replay-truncated" => verifyCursorReplay(session, mode)
            case "get-header-reject" | "get-header-resume" => verifyCursorHeader(session, mode)
            case "get-reuse" =>
                let first = session.receive().getOrThrow()
                let next = session.receive().getOrThrow()
                requireFixture("reconnect concatenated response parser state", first.data == "first" &&
                    first.lastEventId == "one" && next.data == "next" && next.lastEventId == "")
                requireFixture("204 was not terminal", session.receive().isNone() && session.receive().isNone())
                requireFixture("reconnect count, cursor or hint was lost", session.reconnectCount == 2 &&
                    session.lastEventId == "" && session.retryMilliseconds == Some(0u64) && session.lastFailure.isNone())
            case "get-fixed" | "get-close" | "get-reset" => verifyTransportRetry(session, mode)
            case "get-default" | "get-204" =>
                requireFixture("default EOF or 204 reconnected", session.receive().isNone() && session.reconnectCount == 0)
            case "get-refused" =>
                requireFixture("the listener did not accept a retry", session.receive().isNone() && session.reconnectCount == 1)
                let error = (session.lastFailure.getOrThrow() as NetworkIOException).getOrThrow()
                requireFixture("initial ECONNREFUSED was not retained", error.nativeStatus == 111 && error.transferred == 0)
            case "get-limit" =>
                var correct = false
                try { let _ = session.receive() }
                catch (error: SseException) {
                    correct = error.code == SseErrorCode.ReconnectLimit && error.cause.isNone()
                }
                requireFixture("reconnect limit not enforced", correct && session.reconnectCount == 2)
            case "get-head" =>
                var refused = false
                try { let _ = session.receive() }
                catch (error: Http1ParseException) {
                    refused = match (error.code) { case Http1ParseErrorCode.InvalidHeader => true; case _ => false }
                }
                requireFixture("malformed head was retried", refused && session.reconnectCount == 0)
            case "get-clte" | "get-204-cl" | "get-103-cl" =>
                var refused = false
                try { let _ = session.receive() }
                catch (error: Http1FramingException) {
                    refused = match ((mode, error.code)) {
                        case ("get-clte", Http1FramingErrorCode.ContentLengthWithTransferEncoding) => true
                        case ("get-204-cl", Http1FramingErrorCode.ForbiddenBodyFraming) => true
                        case ("get-103-cl", Http1FramingErrorCode.ForbiddenBodyFraming) => true
                        case _ => false
                    }
                }
                requireFixture("conflicting framing was treated as retryable truncation", refused && session.reconnectCount == 0)
            case "get-chunk" =>
                var refused = false
                try { let _ = session.receive() }
                catch (error: Http1ChunkException) {
                    refused = match (error.code) { case Http1ChunkErrorCode.InvalidChunkSize => true; case _ => false }
                }
                requireFixture("malformed chunk was retried", refused && session.reconnectCount == 0)
                let snapshot = client.observationSnapshot()
                requireFixture("malformed chunk left an owned exchange",
                    snapshot.leasedConnections == 0 && snapshot.drainingConnections == 0 && snapshot.queuedRequests == 0)
            case _ => throw IllegalArgumentException("unknown EventSource qualification mode")
        }
    } finally { session.close() }
}

/* Coordinates only the qualification peer. The first failure must come from
 * the actual Linux dial, and the peer listens only after we observe it. */
private class SseRefusalBoundary <: HttpConnectionAssembly {
    private let inner: HttpConnectionAssembly
    init(inner: HttpConnectionAssembly) { this.inner = inner }
    public prop clock: Clock { get() { inner.clock } }

    public func assemble(origin: HttpOrigin, options!: IOOptions = IOOptions()): HttpDuplex {
        try { inner.assemble(origin, options: options) }
        catch (error: NetworkIOException) {
            let refused = match ((error.phase, error.code)) {
                case (NetworkPhase.TcpConnect, NetworkErrorCode.ConnectRefused) => true
                case _ => false
            }
            if (!refused) { throw error }
            getStdOut().write("REFUSED\n".toArray())
            let permit = Array<Byte>(1, repeat: 0)
            if (getStdIn().read(permit) != 1 || permit[0] != b'1') { throw IllegalStateException("missing listen permit") }
            throw error
        }
    }
}
