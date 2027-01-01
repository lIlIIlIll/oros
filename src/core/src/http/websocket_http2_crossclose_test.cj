/*
 * D-037-adjacent cross-close regressions for RFC 8441 WebSocket on HTTP/2.
 *
 * Reference: Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/http/websocket_lifecycle_test.cj
 * (`http2ParentCancellationStopsBlockedSenderAndCloseWithoutClosingSibling`,
 * `writersHaveOneBoundedWaiterAndPreserveHttp2Sibling`), Apache-2.0.
 *
 * Changed for Oros: these are the two rows the earlier disposition left as
 * "部分" because the blocked sender and the sibling lived in different cases.
 * Here the peer advertises a one-byte initial stream window, so the client's
 * first masked frame really stalls inside its DATA write on the same
 * connection that carries the sibling request. Both cases assert in one window
 * that a cancelled sender stops its own stream, that a third concurrent sender
 * is refused at admission, and that sibling logical requests still complete
 * before and after that stream is retired.
 */

package oros.http

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.{CancellationSource, Channel, ScopeTask, spawnScoped}
@When[test]
import oros.http.h2.Http2Limits
@When[test]
import oros.io.{DirectPipeReader, DirectPipeWriter, DirectResource, IOErrorKind, IOException, IOOptions,
    pipeDirectOnClock}
@When[test]
import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}
@When[test]
import std.sync.Monitor
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private class WsCrossMask <: WebSocketCrypto {
    public func randomBytes(size: Int64): Array<Byte> {
        if (size != 4) { throw IllegalStateException("RFC 8441 requires no handshake nonce") }
        [9u8, 8u8, 7u8, 6u8]
    }
    public func sha1Base64(_: Array<Byte>): String { throw IllegalStateException("RFC 8441 requires no digest") }
}

/* Delegates to the system clock and records every timer registration, which is
 * how the test proves that a blocked caller already owns its admission slot
 * before it probes the third writer. */
@When[test]
private class WsCrossClock <: Clock {
    private let system = SystemClock()
    private let gate = Monitor()
    private var registrations = 0

    public func now(): MonotonicInstant { system.now() }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        let alarm = system.scheduleWake(at, onDue)
        synchronized(gate) { registrations++; gate.notifyAll() }
        alarm
    }

    func awaitRegistrations(count: Int64): Unit {
        let limit = SystemClock().now() + 4 * Duration.second
        synchronized(gate) {
            while (registrations < count) {
                let left = limit - SystemClock().now()
                if (left <= Duration.Zero) {
                    throw IllegalStateException("the WebSocket waiter never registered its stop")
                }
                let _ = gate.wait(timeout: left)
            }
        }
    }
}

@When[test]
private class WsCrossPipe <: DirectResource {
    private let reader: DirectPipeReader
    private let writer: DirectPipeWriter
    init(reader: DirectPipeReader, writer: DirectPipeWriter) { this.reader = reader; this.writer = writer }
    public prop clock: Clock { get() { reader.clock } }
    public func isClosed(): Bool { reader.isClosed() && writer.isClosed() }
    public func abort(): Unit { try { reader.abort() } finally { writer.abort() } }
    public func close(options!: IOOptions = IOOptions()): Unit { abort() }
}

/* A real client/server connection pair on one in-memory transport. The server
 * advertises a one-byte initial stream window, which is what makes the
 * client's next DATA write wait instead of completing. */
@When[test]
private class WsCrossPair {
    let client: Http2Connection
    let server: Http2Connection
    let clock = WsCrossClock()

    init() {
        let (atServer, fromClient) = pipeDirectOnClock(65536, clock)
        let (atClient, fromServer) = pipeDirectOnClock(65536, clock)
        client = Http2Connection.client(HttpDuplex(atClient, fromClient, WsCrossPipe(atClient, fromClient)))
        server = Http2Connection.server(HttpDuplex(atServer, fromServer, WsCrossPipe(atServer, fromServer)),
            limits: Http2Limits(initialWindowSize: 1u32),
            configuration: Http2ServerConfiguration(allowExtendedConnect: true))
    }

    // The enclosing test scope owns both connections and joins their tasks.
    func start(): Unit {
        client.start()
        server.start()
        client.awaitReady()
        server.awaitReady()
    }

    func abort(): Unit {
        try { client.abort() } finally { server.abort() }
    }

    /* A complete sibling exchange on the same connection: one request, one
     * response body, independent of the WebSocket stream's fate. */
    func sibling(path: String): Unit {
        let request = client.openRequest("GET", "http", "example.test", path, endStreamOnHeaders: true)
        let accepted = server.acceptRequest()
        @Expect(accepted.awaitRequest().path, path)
        server.sendResponseHead(accepted, 200, regular: [("content-length", "3")])
        @Expect(accepted.output().write(ByteView("net"), options: IOOptions()), 3)
        accepted.endLocalStream()
        accepted.close()
        @Expect(request.awaitResponse().status, 200)
        let bytes = Array<Byte>(3, repeat: 0u8)
        @Expect(request.reader().read(bytes, options: IOOptions()), 3)
        @Expect(bytes, "net".toArray())
        @Expect(request.reader().read(bytes, options: IOOptions()), 0)
        request.close()
    }

    func awaitBlockedClientSend(stream: Http2Stream): Unit {
        let limit = SystemClock().now() + 4 * Duration.second
        // Observe DATA on the same monitor that publishes it. Do not consume
        // the byte: returning its receive credit would unblock the sender.
        synchronized(stream.gate) {
            while (stream.inbound.length == 0) {
                let remaining = limit - SystemClock().now()
                if (remaining <= Duration.Zero) {
                    throw IllegalStateException("the client DATA write never reached the peer")
                }
                let _ = stream.gate.wait(timeout: remaining)
            }
        }
        @Expect(stream.bufferedBytes, 1)
        // DATA can arrive before the next short write starts. Only the WebSocket
        // sends on this client now; wait for its credit request before cancelling.
        client.awaitBlockedSenderForTest(limit)
    }
}

@When[test]
private func wsCrossRequest(): WebSocketHandshakeRequest {
    WebSocketHandshakeRequest(HttpOrigin.parse("http://example.test/ws"), protocols: ["cross"])
}

@When[test]
private func wsCrossSession(result: Http2WebSocketResult): WebSocketSession {
    match (result) {
        case Http2WebSocketResult.Connected(session) => session
        case _ => throw IllegalStateException("WebSocket CONNECT was refused")
    }
}

@When[test]
@Test
class WebSocketHttp2CrossCloseTest {
    // The handshake does not own later frame calls. Supply the same token
    // explicitly to the active writer and every contender.
    @TestCase
    func sixteenWritersShareOneWaiterAndCancelWithoutRetiringTheSibling(): Unit {
        spawnScoped {
            let pair = WsCrossPair()
            try {
                pair.start()
                let pending = spawnScoped { connectWebSocket(pair.client, wsCrossRequest(), WsCrossMask()) }
                let incoming = pair.server.acceptRequest()
                let server = acceptWebSocket(pair.server, incoming, subProtocol: Some("cross"))
                let session = wsCrossSession(pending.await())
                let stop = CancellationSource()
                try {
                    let options = IOOptions(token: stop.token)
                    let active = spawnScoped {
                        @AssertThrows[WebSocketException](session.send(
                            WebSocketFrame(WebSocketOpcode.Binary, payload: Array<Byte>(1024 * 1024, repeat: 42)),
                            options: options))
                    }
                    pair.awaitBlockedClientSend(incoming)
                    verifyWriterCapacity(session, stop, options)
                    let failure = active.await()
                    @Expect(failure.code, WebSocketErrorCode.ContextStopped)
                    @Expect((failure.cause.getOrThrow() as IOException).getOrThrow().kind, IOErrorKind.Cancelled)
                    @Expect(session.isClosed())
                    pair.sibling("/after-writer-contenders")
                } finally {
                    stop.cancel()
                    try { session.close() } finally { server.close() }
                }
            } finally { pair.abort() }
        }.await()
    }

    private func verifyWriterCapacity(session: WebSocketSession, stop: CancellationSource, options: IOOptions): Unit {
        let results = Channel<WebSocketErrorCode>(16)
        let callers = Array<ScopeTask<Unit>>(16, { _ =>
            spawnScoped {
                let error = @AssertThrows[WebSocketException](session.send(
                    WebSocketFrame(WebSocketOpcode.Binary, payload: [7u8]), options: options))
                results.send(error.code)
            }
        })
        try {
            for (_ in 0..15) {
                @Expect(results.receive().getOrThrow(), WebSocketErrorCode.CapacityExceeded)
            }
            @Expect(!session.isClosed())
        } finally { stop.cancel() }
        for (caller in callers) { caller.await() }
        @Expect(results.receive().getOrThrow(), WebSocketErrorCode.ContextStopped)
    }

    /* The blocked masked frame is the only sender; cancelling it stops that
     * WebSocket stream alone and sibling requests on the same connection keep
     * working before and after. */
    @TestCase
    func cancelledBlockedSenderStopsItsStreamAndSiblingsKeepCompleting(): Unit {
        spawnScoped {
            let pair = WsCrossPair()
            try {
                pair.start()
                let pending = spawnScoped { connectWebSocket(pair.client, wsCrossRequest(), WsCrossMask()) }
                let incoming = pair.server.acceptRequest()
                @Expect(incoming.awaitRequest().path, "/ws")
                let server = acceptWebSocket(pair.server, incoming, subProtocol: Some("cross"))
                let client = wsCrossSession(pending.await())
                try {
                    pair.sibling("/before-blocked-send")
                    let stop = CancellationSource()
                    let sending = spawnScoped {
                        try {
                            client.send(WebSocketFrame(WebSocketOpcode.Binary, payload: [0x11u8, 0x22u8]),
                                options: IOOptions(token: stop.token))
                            throw IllegalStateException("the stalled sender completed")
                        } catch (error: WebSocketException) { error }
                    }
                    pair.awaitBlockedClientSend(incoming)
                    stop.cancel()
                    let failure = sending.await()
                    let cause = (failure.cause.getOrThrow() as IOException).getOrThrow()
                    @Expect(cause.kind, IOErrorKind.Cancelled)
                    @Expect(client.isClosed())
                    pair.sibling("/after-cancelled-sender")
                } finally { try { client.close() } finally { server.close() } }
            } finally { pair.abort() }
        }.await()
    }

    /* One active sender plus one waiter is the whole admission capacity for
     * this direction: the third sender is refused without touching the wire,
     * cancelling the waiter leaves the session and the sibling usable, and
     * cancelling the active sender retires only its stream. */
    @TestCase
    func oneBoundedWriterWaiterKeepsTheSiblingUsableOnTheSameConnection(): Unit {
        spawnScoped {
            let pair = WsCrossPair()
            try {
                pair.start()
                let pending = spawnScoped { connectWebSocket(pair.client, wsCrossRequest(), WsCrossMask()) }
                let incoming = pair.server.acceptRequest()
                @Expect(incoming.awaitRequest().path, "/ws")
                let server = acceptWebSocket(pair.server, incoming, subProtocol: Some("cross"))
                let client = wsCrossSession(pending.await())
                let activeStop = CancellationSource()
                try {
                    let active = spawnScoped {
                        try {
                            client.send(WebSocketFrame(WebSocketOpcode.Binary, payload: [0x11u8, 0x22u8]),
                                options: IOOptions(token: activeStop.token))
                            throw IllegalStateException("the active sender completed")
                        } catch (error: WebSocketException) { error }
                    }
                    pair.awaitBlockedClientSend(incoming)
                    let waiterStop = CancellationSource()
                    let waiter = spawnScoped {
                        try {
                            client.send(WebSocketFrame(WebSocketOpcode.Binary, payload: [0x33u8]),
                                options: IOOptions(token: waiterStop.token,
                                    deadline: Some(SystemClock().now() + Duration.minute)))
                            throw IllegalStateException("the queued sender completed")
                        } catch (error: WebSocketException) { error }
                    }
                    /* The waiter's own timer proves it holds the one reserved
                     * turn, so a third sender must be refused at admission. */
                    pair.clock.awaitRegistrations(1)
                    let overflow = @AssertThrows[WebSocketException](client.send(
                        WebSocketFrame(WebSocketOpcode.Binary, payload: [0x44u8])))
                    @Expect(overflow.code, WebSocketErrorCode.CapacityExceeded)
                    @Expect(!client.isClosed())
                    pair.sibling("/while-one-waiter")
                    waiterStop.cancel()
                    @Expect(waiter.await().code, WebSocketErrorCode.ContextStopped)
                    @Expect(!client.isClosed())
                    pair.sibling("/after-waiter-cancel")
                    activeStop.cancel()
                    let failed = active.await()
                    @Expect((failed.cause.getOrThrow() as IOException).getOrThrow().kind, IOErrorKind.Cancelled)
                    @Expect(client.isClosed())
                    pair.sibling("/after-active-cancel")
                    let closed = @AssertThrows[WebSocketException](client.send(
                        WebSocketFrame(WebSocketOpcode.Binary, payload: [0x55u8])))
                    @Expect(closed.code, WebSocketErrorCode.Closed)
                } finally {
                    activeStop.cancel()
                    try { client.close() } finally { server.close() }
                }
            } finally { pair.abort() }
        }.await()
    }
}
