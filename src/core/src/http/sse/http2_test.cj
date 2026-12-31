/*
 * HTTP/2 SSE session regressions, bound to the pinned profile cases.
 *
 * Reference: Wirestack `d496a242fec98cc3271f8f71b5a79a3aba60feea`,
 * `src/sse/streaming_profile_test.cj` and `src/http/sse_profile_test.cj`
 * (`http2StreamsWithoutLifetimeAccumulationAndPreservesSibling`), plus the cursor,
 * close/EOF and cancellation-distinction cases of `src/sse/native_session_test.cj`,
 * Apache-2.0.
 *
 * Changed for Oros: the fixture is a real client and a real server
 * `Http2Connection` over two `pipeDirect` duplexes, because `oros.http.h2` is an
 * `internal package` and this sibling package may only use public `oros.http`
 * API. Both connections run their own scoped reader and writer tasks, exactly as
 * a consumer starts them, and the peer's SSE body is a real flow-controlled DATA
 * publisher. Server-side tests use the public SseWriter with the same protocol
 * tasks and verify that retirement of one transfer does not close its siblings.
 *
 * Fixture boundary: no public API sends trailing HEADERS, and secure ALPN h2 SSE
 * is not exercised here; both are outside this W6 slice.
 */

package oros.http.sse

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.{CancellationSource, ScopeTask, spawnScoped}
@When[test]
import oros.http.{Http2Connection, Http2ConnectionLimits, Http2Stream, Http2WriteQueueFullException,
    HttpAdmissionGroup, HttpBufferBudget, HttpDuplex}
@When[test]
import oros.io.{DirectPipeReader, DirectPipeWriter, DirectResource, DirectWriter, IOErrorKind,
    IOException, IOOptions, pipeDirectOnClock}
@When[test]
import oros.testing.ManualClock
@When[test]
import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}
@When[test]
import std.collection.ArrayList
@When[test]
import std.sync.{AtomicBool, AtomicInt64, Monitor}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

/* Ends one pipe direction, which is what a terminated transport looks like to
 * the connection reader and writer tasks. */
@When[test]
private class SseH2Terminal <: DirectResource {
    private let inbound: DirectPipeWriter

    init(inbound: DirectPipeWriter) { this.inbound = inbound }

    public prop clock: Clock { get() { inbound.clock } }

    public func close(options!: IOOptions): Unit {
        try { inbound.close(options: options) } catch (_: Exception) {} catch (_: Error) {}
    }

    public func abort(): Unit {
        try { inbound.abort() } catch (_: Exception) {} catch (_: Error) {}
    }

    public func isClosed(): Bool { inbound.isClosed() }
}

/* Bounded one-way latch: `release` never blocks, `await` fails the fixture
 * rather than the code under test when the peer script is wrong. */
@When[test]
private class SseH2Latch {
    private let gate = Monitor()
    private var open = false

    func release(): Unit { synchronized(gate) { open = true; gate.notifyAll() } }

    func isOpen(): Bool { synchronized(gate) { open } }

    func await(why: String): Unit {
        let clock = SystemClock()
        let limit = clock.now() + 4 * Duration.second
        synchronized(gate) {
            while (!open) {
                let left = limit - clock.now()
                if (left <= Duration.Zero) { throw IllegalStateException("fixture boundary not reached: ${why}") }
                let _ = gate.wait(timeout: left)
            }
        }
    }
}

@When[test]
private class SseObservedClock <: Clock {
    let base = ManualClock()
    private let target: MonotonicInstant
    let registered = SseH2Latch()

    init(delay: Duration) { target = base.now() + delay }

    public func now(): MonotonicInstant { base.now() }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        let wake = base.scheduleWake(at, onDue)
        if (at == target) { registered.release() }
        wake
    }
}

/* The peer's scripted behaviour for one path. */
@When[test]
private class SseH2Peer {
    let path: String
    private let action: (Http2Connection, Http2Stream) -> Unit

    init(path: String, action: (Http2Connection, Http2Stream) -> Unit) {
        this.path = path
        this.action = action
    }

    func serve(connection: Http2Connection, stream: Http2Stream): Unit { action(connection, stream) }
}

@When[test]
private class SseH2HeldWriter <: DirectWriter {
    private let delegate: DirectWriter
    private let armed = AtomicBool(false)
    let entered = SseH2Latch()
    let released = SseH2Latch()

    init(delegate: DirectWriter) { this.delegate = delegate }
    public prop clock: Clock { get() { delegate.clock } }
    func arm(): Unit { armed.store(true) }

    public func write(bytes: ByteView, options!: IOOptions): Int64 {
        if (armed.swap(false)) { entered.release(); released.await("allow the held write to retire") }
        delegate.write(bytes, options: options)
    }
}

@When[test]
private class SseH2EndingFault <: DirectWriter {
    private let delegate: DirectWriter
    let failure = IOException(IOErrorKind.Faulted, 3, nativeStatus: 5)

    init(delegate: DirectWriter) { this.delegate = delegate }
    public prop clock: Clock { get() { delegate.clock } }

    public func write(bytes: ByteView, options!: IOOptions): Int64 {
        if (bytes.size == 9 && bytes[3] == 0u8 && bytes[4] == 1u8) {
            if (delegate.write(bytes.slice(0, failure.transferred), options: options) != failure.transferred) {
                throw IllegalStateException("fixture failed to write the exact END_STREAM header prefix")
            }
            throw failure
        }
        delegate.write(bytes, options: options)
    }
}

@When[test]
private func sseH2RetainsCause(failure: IOException, expected: IOException): Bool {
    if (refEq(failure, expected)) { return true }
    for (cause in failure.causes) {
        if (let Some(io) <- (cause as IOException) && sseH2RetainsCause(io, expected)) { return true }
    }
    false
}

/*
 * A real client and server connection over in-memory pipes.
 *
 * The accept loop runs in its own scoped task, so a long-lived stream cannot
 * block a sibling: that multiplexing fact is what makes the sibling assertions
 * meaningful. Teardown aborts both connections and every pipe direction, then
 * joins the accept loop and every per-request task; nothing here waits on the
 * physical transport while the peer is still able to answer.
 */
@When[test]
private class SseH2Harness {
    let client: Http2Connection
    let server: Http2Connection
    let clientTransportWriter: SseH2HeldWriter
    let endFault: ?SseH2EndingFault
    private let clientIn: DirectPipeReader
    private let clientOut: DirectPipeWriter
    private let serverIn: DirectPipeReader
    private let serverOut: DirectPipeWriter
    private let peers: Array<SseH2Peer>
    private let gate = Monitor()
    private let seen = ArrayList<String>()
    private var handlers = ArrayList<ScopeTask<Unit>>()

    init(peers: Array<SseH2Peer>, clock!: Clock = SystemClock(),
        connectionLimits!: Http2ConnectionLimits = Http2ConnectionLimits(), failTerminal!: Bool = false) {
        this.peers = peers
        let (serverReader, clientWriter) = pipeDirectOnClock(65536, clock)
        let (clientReader, serverWriter) = pipeDirectOnClock(65536, clock)
        serverIn = serverReader
        clientOut = clientWriter
        clientIn = clientReader
        serverOut = serverWriter
        clientTransportWriter = SseH2HeldWriter(clientWriter)
        client = Http2Connection.client(HttpDuplex(clientReader, clientTransportWriter,
            SseH2Terminal(serverWriter)), connectionLimits: connectionLimits)
        endFault = if (failTerminal) { Some(SseH2EndingFault(serverWriter)) } else { None<SseH2EndingFault> }
        let transportWriter: DirectWriter = match (endFault) {
            case Some(fault) => fault
            case None => serverWriter
        }
        server = Http2Connection.server(HttpDuplex(serverReader, transportWriter,
            SseH2Terminal(clientWriter)))
    }

    func run<T>(body: () -> T): T {
        spawnScoped {
            client.start()
            server.start()
            client.awaitReady()
            server.awaitReady()
            let accepting = spawnScoped { accept() }
            var result: Option<T> = None
            var failure: Option<Exception> = None
            try {
                try { result = Some(body()) } catch (error: Exception) { failure = Some(error) }
            } finally { teardown(accepting) }
            match (failure) { case Some(error) => throw error; case None => () }
            match (result) { case Some(value) => value; case None => throw IllegalStateException("no scenario result") }
        }.await()
    }

    /* Paths the peer actually saw, in arrival order. */
    func observedPaths(): Array<String> { synchronized(gate) { seen.toArray() } }

    /* Opens one bodyless request on the client half of the fixture. */
    func open(path: String, regular!: Array<(String, String)> = [], method!: String = "GET"): Http2Stream {
        client.openRequest(method, "http", "origin.test", path, regular: regular,
            endStreamOnHeaders: true)
    }

    private func accept(): Unit {
        while (true) {
            let stream = try { server.acceptRequest() }
                catch (_: IOException) { return }
                catch (_: IllegalStateException) { return }
            let head = try { stream.awaitRequest() } catch (_: Exception) { continue }
            let peer = select(head.path)
            synchronized(gate) { seen.add(head.path) }
            let task = spawnScoped { peer.serve(server, stream) }
            synchronized(gate) { handlers.add(task) }
        }
    }

    private func select(path: String): SseH2Peer {
        for (peer in peers) { if (peer.path == path) { return peer } }
        throw IllegalStateException("unexpected peer path ${path}")
    }

    private func teardown(accepting: ScopeTask<Unit>): Unit {
        client.abort()
        server.abort()
        sseH2Quiet({ => clientIn.abort() })
        sseH2Quiet({ => clientOut.abort() })
        sseH2Quiet({ => serverIn.abort() })
        sseH2Quiet({ => serverOut.abort() })
        sseH2Quiet({ =>
            let _ = accepting.await()
        })
        let pending = synchronized(gate) {
            let snapshot = handlers.clone()
            handlers = ArrayList<ScopeTask<Unit>>()
            snapshot
        }
        for (task in pending) {
            sseH2Quiet({ =>
                let _ = task.await()
            })
        }
    }
}

@When[test]
private func sseH2Quiet(action: () -> Unit): Unit {
    try { action() } catch (_: Exception) {} catch (_: Error) {}
}

/* SSE framing the peer publishes; the cursor is the visible sequence number. */
@When[test]
private func sseH2EventBytes(sequence: Int64): Array<Byte> {
    "id:${sequence}\ndata:x\n\n".toArray()
}

@When[test]
private func sseH2Write(stream: Http2Stream, bytes: Array<Byte>): Unit {
    if (bytes.isEmpty()) { return }
    let written = stream.output().write(ByteView(bytes), options: IOOptions())
    if (written != bytes.size) { throw IllegalStateException("partial HTTP/2 SSE write") }
}

@When[test]
private func sseH2EventStreamHeaders(): Array<(String, String)> {
    [("content-type", "text/event-stream"), ("cache-control", "no-cache")]
}

/* Opens an SSE head with the body still to come (no END_STREAM on HEADERS). */
@When[test]
private func sseH2OpenEventStream(connection: Http2Connection, stream: Http2Stream,
    fields!: Array<(String, String)> = sseH2EventStreamHeaders()): Unit {
    connection.sendResponseHead(stream, 200, regular: fields)
}

@When[test]
private func sseH2Drain(stream: Http2Stream): String {
    let body = stream.reader()
    let buffer = Array<Byte>(8, repeat: 0u8)
    let received = ArrayList<Byte>()
    while (true) {
        let count = body.read(buffer, options: IOOptions())
        if (count == 0) { break }
        for (index in 0..count) { received.add(buffer[index]) }
    }
    String.fromUtf8(received.toArray())
}

/* Reads the 1..count sequence and asserts the exact cursor, payload and type. */
/* Strict positive cursor; a non-numeric or absent cursor fails the fixture. */
@When[test]
private func sseH2Cursor(text: String): Int64 {
    if (text.isEmpty()) { throw IllegalStateException("event had no cursor") }
    var value: Int64 = 0
    for (index in 0..text.size) {
        let byte = text[index]
        if (byte < 0x30 || byte > 0x39) { throw IllegalStateException("event cursor was [" + text + "]") }
        value = value * 10 + Int64(byte - 0x30)
    }
    value
}

@When[test]
private func sseH2ExpectEvents(session: SseHttp2Session, count: Int64, start!: Int64 = 0): Unit {
    var previous: Int64 = start
    for (expected in 1..=count) {
        let event = match (session.nextEvent()) {
            case Some(value) => value
            case None => throw IllegalStateException("SSE stream ended before event ${expected}")
        }
        /* `id` commits at the line, so the cursor is strictly advancing and the
         * session's own cursor must agree with the last delivered event. */
        let cursor = sseH2Cursor(event.lastEventId)
        if (cursor <= previous) {
            throw IllegalStateException("event ${expected} cursor went backwards: ${cursor}")
        }
        previous = cursor
        if (event.data != "x" || event.eventType != "message") {
            throw IllegalStateException("event ${expected} was [" + event.data + "][" + event.eventType + "]")
        }
        if (session.lastEventId != event.lastEventId) {
            throw IllegalStateException("session cursor [" + session.lastEventId + "] != event cursor [" +
                event.lastEventId + "]")
        }
    }
}

@Test
class SseHttp2SessionTest {
    /*
     * The pinned long-lived read: bounded buffer, no per-event growth, a clean
     * release that returns the only lease, and a fresh stream on the very same
     * connection afterwards.
     */
    @TestCase
    func boundedStreamingKeepsOneLeaseAndCommitsTheCursor(): Unit {
        let harness = SseH2Harness([
            SseH2Peer("/events", { connection, stream =>
                let head = stream.awaitRequest()
                if (head.fields.first("last-event-id").isSome()) {
                    throw IllegalStateException("a first session offered a cursor")
                }
                sseH2OpenEventStream(connection, stream)
                for (sequence in 1..=256) { sseH2Write(stream, sseH2EventBytes(sequence)) }
                stream.endLocalStream()
            }),
            SseH2Peer("/restart", { connection, stream =>
                let head = stream.awaitRequest()
                if (head.fields.first("last-event-id") != Some("32")) {
                    throw IllegalStateException("the committed cursor was not offered on the next stream")
                }
                sseH2OpenEventStream(connection, stream)
                for (sequence in 1..=3) { sseH2Write(stream, sseH2EventBytes(sequence)) }
                stream.endLocalStream()
            })
        ])
        harness.run {
            let first = harness.open("/events", regular: SseHttp2Session.resumeFields())
            let session = SseHttp2Session.attach(first, readBufferBytes: 8)
            var committed = ""
            try {
                let reserved = session.reservedBufferBytes
                if (reserved < 9u64) { throw IllegalStateException("the session reserved no read buffer") }
                sseH2ExpectEvents(session, 32)
                if (session.reservedBufferBytes != reserved) {
                    throw IllegalStateException("the SSE reservation grew with the number of events")
                }
                if (session.eventCount != 32) { throw IllegalStateException("event accounting is wrong") }
                if (session.lastEventId != "32") {
                    throw IllegalStateException("cursor was [" + session.lastEventId + "]")
                }
                if (session.sourceBytesRead <= 0) {
                    throw IllegalStateException("no wire bytes were accounted")
                }
                if (session.status != 200) { throw IllegalStateException("retained status is not the peer's") }
                if (session.responseHeaders.getOrThrow().first("content-type") != Some("text/event-stream")) {
                    throw IllegalStateException("retained response head lost its media type")
                }
                /* Captured while live: an explicit close seals the cursor. */
                committed = session.lastEventId
            } finally { session.close() }
            if (!session.isClosed()) { throw IllegalStateException("close did not close the session") }
            if (!first.isClosed()) { throw IllegalStateException("a closed session left its lease unretired") }
            /* The connection still admits a new logical stream, and the committed
             * cursor is offered back on it. */
            let second = harness.open("/restart", regular:
                SseHttp2Session.resumeFields(lastEventId: committed))
            let again = SseHttp2Session.attach(second, readBufferBytes: 8)
            try { sseH2ExpectEvents(again, 3) } finally { again.close() }
            if (!second.isClosed()) { throw IllegalStateException("the second lease outlived its session") }
            if (!harness.client.isRunning) { throw IllegalStateException("the shared connection closed") }
            let paths = harness.observedPaths()
            if (paths.size != 2 || paths[0] != "/events" || paths[1] != "/restart") {
                throw IllegalStateException("requests were [" + String.join(paths, delimiter: ",") + "]")
            }
        }
    }

    /*
     * The sibling half of the pinned case: a second logical stream completes on
     * the same TCP-shaped connection while the SSE stream is still open, and the
     * SSE stream keeps delivering afterwards.
     */
    @TestCase
    func siblingCompletesWhileTheSseStreamStaysOpen(): Unit {
        let harness = SseH2Harness([
            SseH2Peer("/events", { connection, stream =>
                sseH2OpenEventStream(connection, stream)
                for (sequence in 1..=128) { sseH2Write(stream, sseH2EventBytes(sequence)) }
                stream.endLocalStream()
            }),
            SseH2Peer("/sibling", { connection, stream =>
                connection.sendResponseHead(stream, 200, regular: [("content-length", "2")])
                sseH2Write(stream, "ok".toArray())
                stream.endLocalStream()
            })
        ])
        harness.run {
            let wire = harness.open("/events", regular: SseHttp2Session.resumeFields())
            let session = SseHttp2Session.attach(wire, readBufferBytes: 16)
            try {
                sseH2ExpectEvents(session, 4)
                if (!session.isLive) { throw IllegalStateException("the SSE stream ended early") }
                let sibling = harness.open("/sibling")
                try {
                    if (sseH2Drain(sibling) != "ok") {
                        throw IllegalStateException("the sibling did not complete on the shared connection")
                    }
                } finally { sibling.close() }
                /* The long-lived stream is unaffected by the sibling's completion. */
                sseH2ExpectEvents(session, 5, start: 4)
                if (session.lastEventId != "9") { throw IllegalStateException("the SSE cursor did not advance") }
                if (wire.isClosed()) { throw IllegalStateException("the sibling's close released the SSE stream") }
            } finally { session.close() }
        }
    }

    /*
     * Cancellation is scoped to one logical stream: a sibling opened first keeps
     * its own data and ends normally after this SSE session was closed.
     */
    @TestCase
    func cancellationRetiresOnlyItsOwnStreamAndLeavesTheSiblingLive(): Unit {
        let tail = SseH2Latch()
        let harness = SseH2Harness([
            SseH2Peer("/events", { connection, stream =>
                sseH2OpenEventStream(connection, stream)
                for (sequence in 1..=64) { sseH2Write(stream, sseH2EventBytes(sequence)) }
                /* Hold the tail so the stream cannot end by itself: the only way
                 * out is the client's own retirement. */
                tail.await("/events tail")
                stream.endLocalStream()
            }),
            SseH2Peer("/held", { connection, stream =>
                sseH2OpenEventStream(connection, stream)
                sseH2Write(stream, sseH2EventBytes(1))
                tail.await("/held tail")
                sseH2Write(stream, sseH2EventBytes(2))
                stream.endLocalStream()
            })
        ])
        harness.run {
            let heldWire = harness.open("/held", regular: SseHttp2Session.resumeFields())
            let held = SseHttp2Session.attach(heldWire, readBufferBytes: 16)
            let wire = harness.open("/events", regular: SseHttp2Session.resumeFields())
            let session = SseHttp2Session.attach(wire, readBufferBytes: 16)
            try {
                sseH2ExpectEvents(session, 2)
                let first = held.nextEvent().getOrThrow()
                if (first.lastEventId != "1") { throw IllegalStateException("the sibling cursor is wrong") }
                session.close()
                if (session.isLive) { throw IllegalStateException("the closed session stayed live") }
                if (!wire.isClosed()) {
                    throw IllegalStateException("cancellation left its own lease unretired")
                }
                if (!held.isLive) { throw IllegalStateException("the sibling session was closed with its neighbour") }
                if (heldWire.isClosed()) { throw IllegalStateException("the sibling stream was retired") }
                tail.release()
                sseH2ExpectEvents(held, 1, start: 1)
                if (held.lastEventId != "2") { throw IllegalStateException("the sibling cursor did not commit") }
                if (held.nextEvent().isSome()) { throw IllegalStateException("the sibling dispatched an event after its end") }
            } finally {
                tail.release()
                session.close()
                held.close()
            }
            if (!harness.client.isRunning) { throw IllegalStateException("cancelling one stream closed the connection") }
        }
    }

    /* A peer RST_STREAM is a typed stream failure, and the sibling is untouched. */
    @TestCase
    func peerResetIsTypedAndLeavesTheSiblingAlive(): Unit {
        let harness = SseH2Harness([
            SseH2Peer("/reset", { connection, stream =>
                sseH2OpenEventStream(connection, stream)
                sseH2Write(stream, sseH2EventBytes(1))
                connection.resetStream(stream)
            }),
            SseH2Peer("/sibling", { connection, stream =>
                connection.sendResponseHead(stream, 200, regular: [("content-length", "2")])
                sseH2Write(stream, "ok".toArray())
                stream.endLocalStream()
            })
        ])
        harness.run {
            let wire = harness.open("/reset", regular: SseHttp2Session.resumeFields())
            let session = SseHttp2Session.attach(wire, readBufferBytes: 16)
            var kind = IOErrorKind.Other
            try {
                sseH2ExpectEvents(session, 1)
                match (session.nextEvent()) {
                    case Some(_) => throw IllegalStateException("a reset stream dispatched another event")
                    case None => throw IllegalStateException("a reset stream reported a normal EOF")
                }
            } catch (error: IOException) { kind = error.kind }
            finally { session.close() }
            if (kind != IOErrorKind.BrokenPipe) { throw IllegalStateException("a reset was not a typed BrokenPipe") }
            if (session.isLive) { throw IllegalStateException("a failed session stayed live") }
            let sibling = harness.open("/sibling")
            try {
                if (sseH2Drain(sibling) != "ok") {
                    throw IllegalStateException("a sibling did not survive a stream reset")
                }
            } finally { sibling.close() }
            if (!harness.client.isRunning) { throw IllegalStateException("a stream reset closed the connection") }
        }
    }

    /* Status and media type are the pinned response rule; a wrong head fails typed. */
    @TestCase
    func rejectedHeadRetiresTheLeaseAndNeverDispatches(): Unit {
        let harness = SseH2Harness([
            SseH2Peer("/wrong-media", { connection, stream =>
                sseH2OpenEventStream(connection, stream, fields: [("content-type", "text/plain")])
                sseH2Write(stream, sseH2EventBytes(1))
                stream.endLocalStream()
            }),
            SseH2Peer("/no-media", { connection, stream =>
                connection.sendResponseHead(stream, 200, regular: [("cache-control", "no-cache")])
                sseH2Write(stream, sseH2EventBytes(1))
                stream.endLocalStream()
            }),
            SseH2Peer("/teapot", { connection, stream =>
                connection.sendResponseHead(stream, 418, endStreamOnHeaders: true)
            }),
            SseH2Peer("/no-content", { connection, stream =>
                connection.sendResponseHead(stream, 204, endStreamOnHeaders: true)
            })
        ])
        harness.run {
            for (path in ["/wrong-media", "/no-media", "/teapot"]) {
                let wire = harness.open(path, regular: SseHttp2Session.resumeFields())
                let session = SseHttp2Session.attach(wire)
                var rejected = false
                try {
                    let _ = session.nextEvent()
                } catch (error: SseException) {
                    rejected = error.code == SseErrorCode.InvalidResponse
                } finally { session.close() }
                if (!rejected) { throw IllegalStateException("${path} was not a typed InvalidResponse") }
                if (!wire.isClosed()) { throw IllegalStateException("${path} kept its lease after rejection") }
            }
            /* 204 is a normal end and needs no media type. */
            let emptyWire = harness.open("/no-content")
            let empty = SseHttp2Session.attach(emptyWire, lastEventId: "last-from-previous-stream")
            try {
                if (empty.nextEvent().isSome()) { throw IllegalStateException("a 204 dispatched an event") }
                if (empty.status != 204) { throw IllegalStateException("the retained 204 status was lost") }
                @Expect(emptyWire.isClosed())
                @Expect(empty.lastEventId, "last-from-previous-stream")
                if (empty.nextEvent().isSome()) { throw IllegalStateException("a 204 was not terminal") }
            } finally { empty.close() }
            if (!harness.client.isRunning) { throw IllegalStateException("a rejected head closed the connection") }
        }
    }

    @TestCase
    func groupedBudgetRejectsSseOnAnOpenHttp2StreamWithoutWaiting(): Unit {
        let harness = SseH2Harness([SseH2Peer("/blocked", { connection, stream =>
            sseH2OpenEventStream(connection, stream)
            sseH2Write(stream, "data: blocked\n\n".toArray())
            stream.endLocalStream()
        })])
        harness.run {
            let bytes = SseLimits().maximumRetainedBytes + 1u64
            let group = HttpAdmissionGroup(1)
            let budget = HttpBufferBudget(group, bytes, maximumWaiters: 1)
            let wire = harness.open("/blocked", regular: SseHttp2Session.resumeFields())
            let _ = wire.awaitResponse()
            let held = budget.reserve(bytes, wire.clock)
            let session = SseHttp2Session.attach(wire, policy: SseSessionPolicy(budget), readBufferBytes: 1)
            let options = IOOptions(deadline: Some(wire.clock.now() + Duration.second))
            try {
                let failure = @AssertThrows[IOException](session.nextEvent(options: options))
                @Expect(failure.kind == IOErrorKind.Busy && failure.transferred == 0)
                @Expect(wire.isClosed() && session.isClosed())
                @Expect(budget.snapshot().waiting == 0 && group.snapshot().waiting == 0)
                @Expect(budget.snapshot().reservedBytes == bytes)
            } finally { session.close(); held.close(); budget.close() }
        }
    }

    /*
     * EOF ends the session normally, keeps the committed cursor, discards the
     * incomplete trailing event, and refuses a second receive.
     */
    @TestCase
    func peerEofKeepsTheCursorAndDiscardsTheTrailingEvent(): Unit {
        let harness = SseH2Harness([SseH2Peer("/eof", { connection, stream =>
            sseH2OpenEventStream(connection, stream)
            sseH2Write(stream, "id: 7\ndata: one\n\nid: 9\ndata: partial".toArray())
            stream.endLocalStream()
        }), SseH2Peer("/resume", { connection, stream =>
            if (stream.awaitRequest().fields.first("last-event-id") != Some("7")) {
                throw IllegalStateException("resume crossed an incomplete block")
            }
            sseH2OpenEventStream(connection, stream)
            sseH2Write(stream, "data: next\n\n".toArray())
            stream.endLocalStream()
        })])
        harness.run {
            let wire = harness.open("/eof", regular: SseHttp2Session.resumeFields())
            let bytes = SseLimits().maximumRetainedBytes + 16384u64
            let budget = HttpBufferBudget(bytes)
            let session = SseHttp2Session.attach(wire, policy: SseSessionPolicy(budget))
            @Expect(budget.snapshot().reservedBytes, 0u64)
            try {
                let event = session.nextEvent().getOrThrow()
                @Expect(budget.snapshot().reservedBytes, bytes)
                if (event.lastEventId != "7" || event.data != "one") {
                    throw IllegalStateException("the first EOF-scoped event was mis-decoded")
                }
                if (session.nextEvent().isSome()) { throw IllegalStateException("the incomplete trailing event was dispatched") }
                if (session.lastEventId != "7") {
                    throw IllegalStateException("EOF cursor was [" + session.lastEventId + "]")
                }
                if (session.nextEvent().isSome()) { throw IllegalStateException("a finished session dispatched an event") }
            } finally { session.close() }
            if (session.isLive) { throw IllegalStateException("a finished session stayed live") }
            if (!wire.isClosed()) { throw IllegalStateException("EOF left the lease unretired") }
            @Expect(budget.snapshot().reservedBytes, 0u64)
            let cursor = session.lastEventId
            let next = harness.open("/resume", regular: SseHttp2Session.resumeFields(lastEventId: cursor))
            let resumed = SseHttp2Session.attach(next, lastEventId: cursor, policy: SseSessionPolicy(budget))
            try {
                let event = resumed.nextEvent().getOrThrow()
                @Expect(event.data, "next")
                @Expect(event.lastEventId, "7")
                @Expect(resumed.nextEvent().isNone())
            } finally { resumed.close() }
            @Expect(next.isClosed())
            @Expect(budget.snapshot().reservedBytes, 0u64)
        }
    }

    /*
     * The session-owned fields are exactly `Accept` and a non-empty cursor. A
     * cursor that cannot be a field value is refused while the fields are being
     * built, so it can never be submitted; `attach` refuses an unusable cursor or
     * an impossible policy before it reads a single body byte.
     */
    @TestCase
    func cursorFieldsAreExplicitAndAnIllegalCursorIsRefusedEarly(): Unit {
        let harness = SseH2Harness([SseH2Peer("/events", { connection, stream =>
            let head = stream.awaitRequest()
            if (head.fields.all("accept") != ["text/event-stream"]) {
                throw IllegalStateException("the peer did not see exactly one Accept")
            }
            if (head.fields.first("last-event-id") != Some("wire-7")) {
                throw IllegalStateException("the peer did not see the resumed cursor")
            }
            sseH2OpenEventStream(connection, stream)
            sseH2Write(stream, "data: resuming\n\n".toArray())
            stream.endLocalStream()
        })])
        harness.run {
            let plain = SseHttp2Session.resumeFields()
            if (plain.size != 1 || plain[0][0] != "accept" || plain[0][1] != "text/event-stream") {
                throw IllegalStateException("a cursorless session offered more than Accept")
            }
            let resumed = SseHttp2Session.resumeFields(lastEventId: "wire-7")
            if (resumed.size != 2 || resumed[1][0] != "last-event-id" || resumed[1][1] != "wire-7") {
                throw IllegalStateException("a resumed session did not offer its cursor")
            }
            /* The single deliberate wire carries exactly those two fields. */
            let wire = harness.open("/events", regular: SseHttp2Session.resumeFields(lastEventId: "wire-7"))
            let session = SseHttp2Session.attach(wire, lastEventId: "wire-7")
            try {
                let event = session.nextEvent().getOrThrow()
                @Expect(event.data, "resuming")
                @Expect(event.lastEventId, "wire-7")
                @Expect(session.lastEventId, "wire-7")
                @Expect(session.nextEvent().isNone())
            } finally { session.close() }

            /* Nothing was submitted for any of the refused inputs. */
            var malformed = false
            try { let _ = SseHttp2Session.resumeFields(lastEventId: "bad\ncursor") }
            catch (error: SseException) { malformed = error.code == SseErrorCode.InvalidMetadata }
            if (!malformed) { throw IllegalStateException("an illegal cursor was rendered") }
            for (cursor in ["bad\u{1}cursor", "\tleading", "trailing "]) {
                let error = @AssertThrows[SseException](SseHttp2Session.resumeFields(lastEventId: cursor))
                @Expect(error.code == SseErrorCode.InvalidMetadata)
            }
            if (harness.observedPaths().toArray() != ["/events"]) {
                throw IllegalStateException("a refused cursor submitted a request")
            }
        }
    }

    /*
     * The idle cap bounds one body read only: caller think time between events is
     * never an idle read, and an exceeding read fails typed and retires only that
     * stream.
     */
    @TestCase
    func idleCapAppliesToBodyReadsOnlyAndFailsTyped(): Unit {
        let stalled = SseH2Latch()
        let clock = SseObservedClock(Duration.second * 7)
        let harness = SseH2Harness([
            SseH2Peer("/stall", { connection, stream =>
                sseH2OpenEventStream(connection, stream)
                sseH2Write(stream, sseH2EventBytes(1))
                stalled.await("/stall tail")
                sseH2Write(stream, sseH2EventBytes(2))
                stream.endLocalStream()
            }),
            SseH2Peer("/held", { connection, stream =>
                sseH2OpenEventStream(connection, stream)
                sseH2Write(stream, sseH2EventBytes(1))
                stalled.await("/held tail")
                stream.endLocalStream()
            })
        ], clock: clock)
        harness.run {
            let heldWire = harness.open("/held", regular: SseHttp2Session.resumeFields())
            let held = SseHttp2Session.attach(heldWire)
            let wire = harness.open("/stall", regular: SseHttp2Session.resumeFields())
            let session = SseHttp2Session.attach(wire,
                policy: SseSessionPolicy(bodyReadIdle: Some(Duration.second * 3)))
            var idleKind = IOErrorKind.Other
            try {
                sseH2ExpectEvents(session, 1)
                /* Caller think time is not a body read: no idle failure here. */
                clock.base.advance(Duration.second * 4)
                if (!held.isLive) { throw IllegalStateException("the sibling session ended during a caller pause") }
                let read = spawnScoped { session.nextEvent() }
                clock.registered.await("the second body read installed its idle alarm")
                clock.base.advance(Duration.second * 3)
                match (read.await()) {
                    case Some(_) => throw IllegalStateException("a stalled body produced an event")
                    case None => throw IllegalStateException("an idle stop reported a normal EOF")
                }
            } catch (error: IOException) { idleKind = error.kind }
            finally {
                stalled.release()
                session.close()
            }
            if (idleKind != IOErrorKind.TimedOut) {
                throw IllegalStateException("the idle cap did not surface as TimedOut")
            }
            if (session.isLive) { throw IllegalStateException("an idle-stopped session stayed live") }
            if (!held.isLive) { throw IllegalStateException("an idle stop closed the sibling session") }
            let delivered = match (held.nextEvent()) {
                case Some(value) => value
                case None => throw IllegalStateException("the sibling lost its event after a neighbour idle stop")
            }
            if (delivered.lastEventId != "1") {
                throw IllegalStateException("the sibling event was [" + delivered.lastEventId + "]")
            }
            if (held.nextEvent().isSome()) { throw IllegalStateException("the sibling dispatched a phantom event") }
            held.close()
            if (!harness.client.isRunning) { throw IllegalStateException("an idle stop closed the connection") }
        }
    }

    /* Closing before the first event publishes nothing and retires nothing else. */
    @TestCase
    func closeBeforeTheFirstEventDoesNotReadOrBlock(): Unit {
        let harness = SseH2Harness([SseH2Peer("/events", { connection, stream =>
            sseH2OpenEventStream(connection, stream)
            stream.endLocalStream()
        })])
        harness.run {
            let wire = harness.open("/events", regular: SseHttp2Session.resumeFields())
            let session = SseHttp2Session.attach(wire)
            session.close()
            if (!session.isClosed()) { throw IllegalStateException("close did not close the session") }
            var refused = false
            try { let _ = session.nextEvent() } catch (_: IOException) { refused = true }
            if (!refused) { throw IllegalStateException("a closed session accepted another call") }
            if (!wire.isClosed()) { throw IllegalStateException("a closed session left its lease unretired") }
            if (!harness.client.isRunning) { throw IllegalStateException("closing a session closed the connection") }
        }
    }

    @TestCase
    func attachmentCancellationAndLocalCloseWakeActiveHeadAndBodyWaits(): Unit {
        for (body in [false, true]) {
            for (close in [false, true]) { checkHeldPull(body, close) }
        }
    }

    private func checkHeldPull(body: Bool, close: Bool): Unit {
        let lifetime = Duration.second * 5
        let idle = Duration.second * 2
        let clock = SseObservedClock(if (body) { idle } else { lifetime })
        let allowPeer = SseH2Latch()
        let harness = SseH2Harness([
            SseH2Peer("/held", { connection, stream =>
                if (body) { sseH2OpenEventStream(connection, stream) }
                allowPeer.await("the held stream has been retired")
            }),
            SseH2Peer("/sibling", { connection, stream =>
                connection.sendResponseHead(stream, 204, endStreamOnHeaders: true)
            })
        ], clock: clock)
        harness.run {
            let parent = CancellationSource()
            let wire = harness.open("/held")
            let policy = SseSessionPolicy(maximumDuration: lifetime, bodyReadIdle: Some(idle))
            let session = SseHttp2Session.attach(wire, policy: policy, options: IOOptions(token: parent.token))
            try {
                let waiting = spawnScoped { session.nextEvent() }
                clock.registered.await("the head or body stop has been registered")
                if (close) { session.close() } else { parent.cancel() }
                let failure = @AssertThrows[IOException](waiting.await())
                let expected = if (close) { IOErrorKind.Closed } else { IOErrorKind.Cancelled }
                @Expect(failure.kind == expected)
                @Expect(failure.transferred, 0)
                @Expect(session.eventCount, 0)
                @Expect(wire.isClosed())
                @Expect(session.status, if (body) { 200 } else { 0 })
                let sibling = harness.open("/sibling")
                @Expect(sibling.awaitResponse().status, 204)
                sibling.close()
            } finally {
                allowPeer.release()
                session.close()
            }
        }
    }

    @TestCase
    func closeAfterClientAbortSettlesPendingConnectionCredit(): Unit {
        let harness = SseH2Harness([
            SseH2Peer("/events", { connection, stream =>
                sseH2OpenEventStream(connection, stream)
                sseH2Write(stream, sseH2EventBytes(1))
            })
        ])
        harness.run {
            let stream = harness.open("/events")
            let session = SseHttp2Session.attach(stream)
            @Expect(session.nextEvent().getOrThrow().data, "x")
            @Expect(session.lastEventId, "1")
            // The small event leaves coalesced connection credit until close.
            harness.client.abort()
            session.close()
            session.close()
            @Expect(stream.isClosed() && session.isClosed())
            @Expect(session.eventCount, 1)
        }
    }

    @TestCase
    func closingOneSessionWithAFullOrdinaryWriterKeepsSiblingsUsable(): Unit {
        let harness = SseH2Harness([
            SseH2Peer("/held", { connection, stream => sseH2OpenEventStream(connection, stream) }),
            SseH2Peer("/busy", { connection, stream =>
                connection.sendResponseHead(stream, 204, endStreamOnHeaders: true)
                stream.close()
            })
        ], connectionLimits: Http2ConnectionLimits(maxPendingWrites: 2u32))
        harness.run {
            let owned = harness.open("/held")
            let _ = owned.awaitResponse()
            let session = SseHttp2Session.attach(owned)
            try {
                harness.clientTransportWriter.arm()
                let _ = harness.open("/busy")
                harness.clientTransportWriter.entered.await("the client owns a stalled transport write")
                let _ = harness.open("/busy")
                let survivor = harness.open("/busy")
                session.close()
                @Expect(session.isClosed())
                let refused = @AssertThrows[IOException](session.nextEvent())
                @Expect(refused.kind == IOErrorKind.Closed)
                harness.clientTransportWriter.released.release()
                @Expect(survivor.awaitResponse().status, 204)
                survivor.close()
                @Expect(owned.isClosed())
                @Expect(session.isClosed())
            } finally {
                harness.clientTransportWriter.released.release()
                session.close()
            }
        }
    }
}

@When[test]
@Test
class SseHttp2WriterTest {
    @TestCase
    func sendCommitsFramedEventsAndHeadDoesNotReadTheBody(): Unit {
        let producer = SseWriter(maximumBufferBytes: 32)
        let skipped = SseWriter()
        let done = SseH2Latch()
        let harness = SseH2Harness([
            SseH2Peer("/events", { server, stream => producer.sendHttp2Response(server, stream); done.release() }),
            SseH2Peer("/head", { server, stream => skipped.sendHttp2Response(server, stream) }),
            SseH2Peer("/sibling", { server, stream => server.sendResponseHead(stream, 204, endStreamOnHeaders: true) })
        ])
        harness.run {
            let events = harness.open("/events")
            let head = harness.open("/head", method: "HEAD")
            @Expect(head.awaitResponse().fields.first("content-type"), Some("text/event-stream"))
            @Expect(sseH2Drain(head), "")
            let first = spawnScoped {
                producer.write(SseEvent("hello", lastEventId: "1"))
                producer.flush()
            }
            let session = SseHttp2Session.attach(events)
            @Expect(session.nextEvent().getOrThrow().data, "hello")
            first.await()
            let sibling = harness.open("/sibling")
            @Expect(sibling.awaitResponse().status, 204)
            producer.write(SseEvent("goodbye", lastEventId: "2"))
            producer.complete()
            @Expect(session.nextEvent().getOrThrow().lastEventId, "2")
            @Expect(session.nextEvent().isNone())
            done.await("server confirmed HTTP/2 END_STREAM")
            @Expect(producer.isClosed())
            session.close()
            sibling.close()
            head.close()
        }
    }

    @TestCase
    func manualCloseCancelsTheOwnedSendButDoesNotCloseAConcurrentRequest(): Unit {
        let producer = SseWriter()
        let exited = SseH2Latch()
        let expectedStop = AtomicBool(false)
        let harness = SseH2Harness([
            SseH2Peer("/events", { server, stream =>
                try { producer.sendHttp2Response(server, stream) }
                catch (failure: IOException) {
                    expectedStop.store(failure.kind == IOErrorKind.Cancelled || failure.kind == IOErrorKind.Closed)
                } finally { exited.release() }
            }),
            SseH2Peer("/sibling", { server, stream => server.sendResponseHead(stream, 204, endStreamOnHeaders: true) })
        ])
        harness.run {
            let events = SseHttp2Session.attach(harness.open("/events"))
            producer.write(SseEvent("before close"))
            @Expect(events.nextEvent().getOrThrow().data, "before close")
            let sibling = harness.open("/sibling")
            producer.close()
            exited.await("SSE serving task retired")
            @Expect(expectedStop.load())
            let reset = @AssertThrows[IOException](events.nextEvent())
            @Expect(reset.kind == IOErrorKind.BrokenPipe)
            @Expect(sibling.awaitResponse().status, 204)
            sibling.close()
            events.close()
        }
    }

    @TestCase
    func peerResetWakesTheEmptyProducerAndPreservesTheExactEventPrefix(): Unit {
        let producer = SseWriter()
        let completed = SseH2Latch()
        let ready = SseH2Latch()
        let broken = AtomicBool(false)
        let transferred = AtomicInt64(-1)
        let harness = SseH2Harness([
            SseH2Peer("/events", { server, stream =>
                try {
                    ready.release()
                    producer.sendHttp2Response(server, stream)
                } catch (failure: IOException) {
                    broken.store(failure.kind == IOErrorKind.BrokenPipe)
                    transferred.store(failure.transferred)
                } finally { completed.release() }
            }),
            SseH2Peer("/sibling", { server, stream => server.sendResponseHead(stream, 204, endStreamOnHeaders: true) })
        ])
        harness.run {
            let wire = harness.open("/events")
            let events = SseHttp2Session.attach(wire)
            try {
                ready.await("producer serving task exists")
                producer.write(SseEvent("one"))
                @Expect(events.nextEvent().getOrThrow().data, "one")
                wire.close()
                completed.await("peer reset retires a response waiting for another event")
                @Expect(broken.load())
                @Expect(transferred.load(), "event: message\nid: \ndata: one\n\n".size)
                @Expect(producer.isClosed())
                let sibling = harness.open("/sibling")
                @Expect(sibling.awaitResponse().status, 204)
                sibling.close()
            } finally {
                producer.close()
                events.close()
            }
        }
    }

    @TestCase
    func partialEndStreamWriteRetainsBodyProgressAndThePhysicalCause(): Unit {
        let producer = SseWriter()
        let finished = SseH2Latch()
        let retained = Monitor()
        let observed = ArrayList<IOException>()
        let harness = SseH2Harness([
            SseH2Peer("/events", { server, stream =>
                try { producer.sendHttp2Response(server, stream) }
                catch (failure: IOException) { synchronized(retained) { observed.add(failure) } }
                finally { finished.release() }
            })
        ], failTerminal: true)
        harness.run {
            let events = SseHttp2Session.attach(harness.open("/events"))
            try {
                producer.write(SseEvent("one"))
                @Expect(events.nextEvent().getOrThrow().data, "one")
                producer.complete()
                finished.await("terminal physical failure reached the SSE writer")
                let failure = synchronized(retained) { observed[0] }
                @Expect(failure.kind == IOErrorKind.Faulted)
                @Expect(failure.nativeStatus, 5)
                @Expect(failure.transferred, "event: message\nid: \ndata: one\n\n".size)
                @Expect(sseH2RetainsCause(failure, harness.endFault.getOrThrow().failure))
                @Expect(producer.isClosed())
            } finally {
                producer.close()
                events.close()
            }
        }
    }
}
