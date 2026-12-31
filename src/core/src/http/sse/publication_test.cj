package oros.http.sse

@When[test]
import oros.bytes.{ByteBuffer, ByteView}
@When[test]
import oros.concurrent.CancellationSource
@When[test]
import oros.http.{Http1PoolPolicy, HttpBufferBudget, HttpClient, HttpConnectionAssembly, HttpDuplex, HttpOrigin,
    HttpRequestPolicy, HttpRoute}
@When[test]
import oros.io.{DirectBytesReader, DirectReader, DirectResource, DirectWriter, IOErrorKind, IOException, IOOptions}
@When[test]
import oros.testing.ManualClock
@When[test]
import oros.time.{Clock, MonotonicInstant, WakeToken}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

/* The deadline check samples now() before checking cancellation. Observe the
 * committed cursor synchronously there, without counting samples or sleeping. */
@When[test]
private class PublicationWire <: DirectReader & DirectWriter & DirectResource & HttpConnectionAssembly & Clock {
    private let time = ManualClock()
    private let input: DirectBytesReader
    let outbound = ByteBuffer()
    let stop = CancellationSource()
    var cursor: () -> String = { => "" }
    var dials = 0
    var retirements = 0

    init(text: String) { input = DirectBytesReader(ByteView(text)) }

    public prop clock: Clock { get() { this } }
    public func now(): MonotonicInstant {
        if (!stop.token.isCancellationRequested && cursor() == "new") { stop.cancel() }
        time.now()
    }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        time.scheduleWake(at, onDue)
    }
    public func assemble(_: HttpOrigin, options!: IOOptions): HttpDuplex {
        dials++
        HttpDuplex(this, this, this)
    }
    public func read(destination: Array<Byte>, options!: IOOptions): Int64 {
        options.checkActive(clock)
        input.read(destination)
    }
    public func write(source: ByteView, options!: IOOptions): Int64 {
        options.checkActive(clock)
        outbound.append(source)
        source.size
    }
    public func close(options!: IOOptions): Unit { retirements++ }
    public func abort(): Unit { retirements++ }
    public func isClosed(): Bool { retirements != 0 }
}

@When[test]
@Test
class SsePublicationTest {
    private let body = "id: old\ndata: A\n\nid: new\ndata: B\n\n"

    @TestCase
    func eventSourceKeepsCommittedCursorWhenCancellationWinsPublication(): Unit {
        let wire = PublicationWire("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" +
            "Connection: close\r\nContent-Length: ${body.size}\r\n\r\n" + body)
        let client = HttpClient(HttpRoute(wire), poolPolicy: Some(Http1PoolPolicy(HttpRequestPolicy())))
        let bytes = SseLimits().maximumRetainedBytes + 16384u64
        let budget = HttpBufferBudget(bytes)
        let policy = SseSessionPolicy(budget, base: SseSessionPolicy(maximumReconnects: 1))
        let session = SseSession.eventSource(client, "http://example.test/events", policy: policy,
            options: IOOptions(token: wire.stop.token))
        try {
            @Expect(session.receive().getOrThrow().lastEventId, "old")
            @Expect(client.requestSnapshot().getOrThrow().activeRequests, 1)
            @Expect(budget.snapshot().reservedBytes, bytes)
            @Expect(wire.retirements, 0)
            let sent = wire.outbound.length
            @Expect(sent > 0)
            wire.cursor = { => session.lastEventId }
            let failure = @AssertThrows[IOException](session.receive())
            @Expect(failure.kind, IOErrorKind.Cancelled)
            @Expect(wire.stop.token.isCancellationRequested)
            @Expect(session.lastEventId, "new")
            @Expect(session.isClosed())
            @Expect(refEq(@AssertThrows[IOException](session.receive()), failure))
            @Expect(session.reconnectCount, 0)
            @Expect(wire.dials, 1)
            @Expect(wire.outbound.length, sent)
            @Expect(wire.retirements, 1)
            @Expect(client.requestSnapshot().getOrThrow().activeRequests, 0)
            @Expect(budget.snapshot().reservedBytes, 0u64)
        } finally { session.close(); client.close(); budget.close() }
    }

    @TestCase
    func ordinaryReaderClearsCommittedCursorWhenCancellationWinsPublication(): Unit {
        let wire = PublicationWire(body)
        let reader = SseEventReader(wire, leaveOpen: false)
        try {
            @Expect(reader.nextEvent().getOrThrow().lastEventId, "old")
            wire.cursor = { => reader.lastEventId }
            let options = IOOptions(token: wire.stop.token, deadline: Some(wire.now() + Duration.minute))
            let failure = @AssertThrows[IOException](reader.nextEvent(options: options))
            @Expect(failure.kind, IOErrorKind.Cancelled)
            @Expect(wire.stop.token.isCancellationRequested)
            @Expect(reader.eventCount, 1)
            @Expect(reader.lastEventId, "")
            @Expect(reader.isClosed && !reader.isAtEof)
            @Expect(refEq(@AssertThrows[IOException](reader.nextEvent()), failure))
            @Expect(wire.retirements, 1)
        } finally { reader.close() }
    }
}
