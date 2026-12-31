package oros.http.sse

@When[test]
import oros.bytes.{ByteBuffer, ByteView}
@When[test]
import oros.concurrent.{CancellationSource, spawnScoped}
@When[test]
import oros.http.{Http1ChunkErrorCode, Http1ChunkException, Http1ClientRequest, Http1TruncatedMessage,
    HttpClient, HttpConnectionAssembly, HttpDuplex, HttpHeaders, HttpLimits, HttpMethod, HttpOrigin,
    HttpRoute}
@When[test]
import oros.io.{DirectReader, DirectResource, DirectWriter, IOFailureReason, IOErrorKind, IOException, IOOptions}
@When[test]
import oros.testing.ManualClock
@When[test]
import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}
@When[test]
import std.collection.ArrayList
@When[test]
import std.sync.Monitor
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private class SseTestBoundary {
    private let gate = Monitor()
    private var open = false
    func signal(): Unit { synchronized(gate) { open = true; gate.notifyAll() } }
    func wait(): Unit {
        let clock = SystemClock()
        let until = clock.now() + 4 * Duration.second
        synchronized(gate) {
            while (!open) {
                let left = until - clock.now()
                if (left <= Duration.Zero) { throw IllegalStateException("Missing SSE HTTP boundary") }
                let _ = gate.wait(timeout: left)
            }
        }
    }
    func isOpen(): Bool { synchronized(gate) { open } }
}

@When[test]
private class Wire <: DirectReader & DirectWriter & DirectResource & HttpConnectionAssembly {
    let time: ManualClock
    private let view: Clock
    let outbound = ByteBuffer()
    let readDeadlines = ArrayList<?MonotonicInstant>()
    let readStarted = SseTestBoundary()
    let stopObserved = SseTestBoundary()
    let readRetired = SseTestBoundary()
    let releaseRead = SseTestBoundary()
    var closeBy: ?MonotonicInstant = None
    var beforeHead: (IOOptions) -> Unit = { _ => () }
    var beforeBody: (IOOptions) -> Unit = { _ => () }
    var completedHeaderReadAfterStop = false
    var closeFailure: ?IOException = None
    var abortFailure: ?IOException = None
    var afterReadFailure: ?IOException = None
    var beforeReadFailure: (IOOptions) -> Unit = { _ => () }
    var writeFailure: ?IOException = None
    var beforeAbort: () -> Unit = { => () }
    var dials = 0
    var aborts = 0
    var closes = 0
    private var retired = false
    private let parts: Array<Array<Byte>>
    private var index = 0

    init(parts: Array<String>, time!: ManualClock = ManualClock(), view!: ?Clock = None) {
        this.parts = Array(parts.size, { i => parts[i].toArray() })
        this.time = time
        this.view = view.getOrDefault({ => time })
    }
    public prop clock: Clock { get() { view } }
    public func assemble(_: HttpOrigin, options!: IOOptions): HttpDuplex {
        dials++
        HttpDuplex(this, this, this)
    }
    public func read(destination: Array<Byte>, options!: IOOptions): Int64 {
        if (index == 0) { beforeHead(options) }
        else { readDeadlines.add(options.deadline); beforeBody(options) }
        if (index != 0 || !completedHeaderReadAfterStop) { options.checkActive(time) }
        let bytes = parts[index]
        if (bytes.size > destination.size) { throw IllegalStateException("SSE HTTP test took an unexpected read window") }
        for (i in 0..bytes.size) { destination[i] = bytes[i] }
        index++
        if (let Some(error) <- afterReadFailure && index == parts.size) {
            beforeReadFailure(options)
            throw error
        }
        bytes.size
    }
    public func write(source: ByteView, options!: IOOptions): Int64 {
        if (let Some(error) <- writeFailure) {
            outbound.append(source.slice(0, error.transferred))
            throw error
        }
        outbound.append(source)
        source.size
    }
    public func close(options!: IOOptions): Unit {
        closes++
        closeBy = options.deadline
        if (let Some(error) <- closeFailure) { throw error }
        retired = true
    }
    public func abort(): Unit {
        aborts++
        beforeAbort()
        if (let Some(error) <- abortFailure) { throw error }
        retired = true
    }
    public func isClosed(): Bool { retired }
    func waitForStop(options: IOOptions): Unit {
        pauseUntilStop(options)
        try { options.checkActive(time) } finally { readRetired.signal() }
    }

    func pauseUntilStop(options: IOOptions): Unit {
        options.withStopNotifications(time, { => stopObserved.signal() }, { =>
            readStarted.signal(); stopObserved.wait(); releaseRead.wait()
        })
    }
}

@When[test]
private class ReconnectClock <: Clock {
    let time = ManualClock()
    private let gate = Monitor()
    private let scheduled = ArrayList<MonotonicInstant>()
    var beforeWake: (MonotonicInstant) -> Unit = { _ => () }

    public func now(): MonotonicInstant { time.now() }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        beforeWake(at)
        let alarm = time.scheduleWake(at, onDue)
        synchronized(gate) { scheduled.add(at); gate.notifyAll() }
        alarm
    }
    func alarmAt(index: Int64): MonotonicInstant {
        let system = SystemClock()
        let limit = system.now() + 4 * Duration.second
        synchronized(gate) {
            while (scheduled.size <= index) {
                let left = limit - system.now()
                if (left <= Duration.Zero) { throw IllegalStateException("SSE backoff did not arm") }
                let _ = gate.wait(timeout: left)
            }
            scheduled[index]
        }
    }
}

@When[test]
private class ReconnectRoute <: HttpConnectionAssembly {
    let timing = ReconnectClock()
    let wires = ArrayList<Wire>()
    var dials = 0

    public prop clock: Clock { get() { timing } }
    func add(parts: Array<String>): Wire {
        let wire = Wire(parts, time: timing.time, view: Some(timing))
        wires.add(wire)
        wire
    }
    public func assemble(origin: HttpOrigin, options!: IOOptions): HttpDuplex {
        let wire = wires[dials]
        dials++
        wire.assemble(origin, options: options)
    }
}

@When[test]
@Test
class SseSessionTest {
    private let url = "http://example.test/events"
    private let request = Http1ClientRequest(HttpMethod("GET"))
    private let sseHead = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n"

    @TestCase
    func idleCapsOnlyBodyReadsAndNormalReleaseUsesOriginalParentDeadline(): Unit {
        let first = "data: one\n\n"
        let second = "data: two\n\n"
        let wire = Wire([sseHead + "Content-Length: ${first.size + second.size}\r\n\r\n", first, second])
        let parent = wire.time.now() + 10 * Duration.second
        let client = HttpClient(HttpRoute(wire))
        wire.beforeHead = { opts => @Expect(opts.deadline, Some(parent)); wire.time.advance(3 * Duration.second) }
        let opts = IOOptions(deadline: Some(parent))
        let session = SseSession.oneShot(client, url, request, options: opts,
            policy: SseSessionPolicy(maximumDuration: Duration.minute, bodyReadIdle: Some(2 * Duration.second)))
        @Expect(wire.dials, 0)
        @Expect(session.receive().getOrThrow().data, "one")
        wire.time.advance(6 * Duration.second)
        @Expect(session.receive().getOrThrow().data, "two")
        @Expect(session.receive().isNone())
        @Expect(wire.readDeadlines.toArray(), [Some(parent - 5 * Duration.second), Some(parent)])
        @Expect(wire.closeBy, Some(parent))
        @Expect(wire.closes, 1)
        wire.time.advance(2 * Duration.second)
        @Expect(session.receive().isNone())
        @Expect(wire.dials, 1)
        @Expect(wire.time.pending, 0)
        session.close()
    }

    @TestCase
    func stoppedBodyReadRetiresBeforeExplicitCloseReturnsAndKeepsClosedDistinctFromEof(): Unit {
        for (resumable in [false, true]) {
            spawnScoped {
                let wire = Wire([sseHead + "Content-Length: 128\r\n\r\n"])
                wire.beforeBody = { opts => wire.waitForStop(opts) }
                let client = HttpClient(HttpRoute(wire))
                let session = if (resumable) { SseSession.eventSource(client, url) }
                    else { SseSession.oneShot(client, url, request) }
                let reading = spawnScoped { @AssertThrows[IOException](session.receive()) }
                try {
                    wire.readStarted.wait()
                    let close = spawnScoped {
                        session.close()
                        if (!wire.readRetired.isOpen()) {
                            throw IllegalStateException("SSE close returned with an active read")
                        }
                        if (wire.aborts != 1) {
                            throw IllegalStateException("SSE close returned before HTTP transport retirement")
                        }
                    }
                    wire.stopObserved.wait()
                    wire.releaseRead.signal()
                    let failure = reading.await()
                    close.await()
                    @Expect(failure.kind, IOErrorKind.Closed)
                    @Expect(failure.transferred, 0)
                    @Expect(refEq(@AssertThrows[IOException](session.receive()), failure))
                    @Expect(wire.aborts, 1)
                    @Expect(wire.closes, 0)
                    @Expect(wire.dials, 1)
                    @Expect(wire.time.pending, 0)
                } finally { wire.releaseRead.signal(); session.close() }
            }.await()
        }
    }

    @TestCase
    func closeBeforeHeaderHandoffRetiresTheExchangeWithoutReadingTheBody(): Unit {
        spawnScoped {
            let wire = Wire([sseHead + "Content-Length: 128\r\n\r\n"])
            wire.completedHeaderReadAfterStop = true
            wire.beforeHead = { opts => wire.pauseUntilStop(opts) }
            let session = SseSession.oneShot(HttpClient(HttpRoute(wire)), url, request)
            let reading = spawnScoped { @AssertThrows[IOException](session.receive()) }
            try {
                wire.readStarted.wait()
                let closing = spawnScoped {
                    session.close()
                    if (wire.aborts != 1) { throw IllegalStateException("Unpublished SSE exchange not retired") }
                }
                wire.stopObserved.wait()
                wire.releaseRead.signal()
                @Expect(reading.await().kind, IOErrorKind.Closed)
                closing.await()
                @Expect(wire.readDeadlines.isEmpty())
                @Expect(wire.closes, 0)
                @Expect(wire.aborts, 1)
            } finally { wire.releaseRead.signal(); session.close() }
        }.await()
    }

    @TestCase
    func closeAfterHttpReturnsButBeforeAdapterHandoffAbortsItsResponse(): Unit {
        spawnScoped {
            // Without checking stop on handoff, the 204 path would use normal close.
            let wire = Wire(["HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n"])
            let client = HttpClient(HttpRoute(wire))
            let open = { opts: IOOptions =>
                let response = client.request(url, request, options: opts)
                wire.pauseUntilStop(opts)
                response
            }
            let lifetime = IOOptions().withTimeout(Duration.minute, wire.time)
            let session = SseSession.withHttpResponse(wire.time, open, lifetime, SseSessionPolicy(), SseLimits(), 256)
            let reading = spawnScoped { @AssertThrows[IOException](session.receive()) }
            try {
                wire.readStarted.wait() // Set only after HttpClient returned a response.
                let closing = spawnScoped {
                    session.close()
                    if (wire.aborts != 1) { throw IllegalStateException("SSE close returned before adapter aborted its response") }
                }
                wire.stopObserved.wait()
                wire.releaseRead.signal()
                @Expect(reading.await().kind, IOErrorKind.Closed)
                closing.await()
                @Expect(wire.readDeadlines.isEmpty())
                @Expect(wire.closes, 0)
                @Expect(wire.aborts, 1)
            } finally { wire.releaseRead.signal(); session.close() }
        }.await()
    }

    @TestCase
    func aFailedHandoffAbortDoesNotReplaceTheReceiveFailureOrReportCleanClose(): Unit {
        let wire = Wire(["HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 1\r\n\r\n"])
        let retirement = IOException(IOErrorKind.Other, 0, nativeStatus: 77)
        wire.abortFailure = Some(retirement)
        let session = SseSession.oneShot(HttpClient(HttpRoute(wire)), url, request)
        let failure = @AssertThrows[SseException](session.receive())
        @Expect(failure.code == SseErrorCode.InvalidResponse)
        @Expect(refEq(@AssertThrows[SseException](session.receive()), failure))
        @Expect(refEq(@AssertThrows[IOException](session.close()), retirement))
        @Expect(refEq(@AssertThrows[IOException](session.close()), retirement))
        @Expect(!wire.isClosed())
        @Expect(wire.aborts, 1)
        @Expect(wire.closes, 0)
        @Expect(wire.dials, 1)
        @Expect(wire.readDeadlines.isEmpty())
    }

    @TestCase
    func exchangeAbortFailureBeforeTheResponseRemainsVisibleAfterReceive(): Unit {
        for (resumable in [false, true]) {
            let wire = Wire([])
            let primary = IOException(IOErrorKind.Other, 0, IOFailureReason.SocketReset, nativeStatus: 104)
            let retirement = IOException(IOErrorKind.Other, 0, nativeStatus: 9)
            wire.beforeHead = { _ => throw primary }
            wire.abortFailure = Some(retirement)
            let client = HttpClient(HttpRoute(wire))
            let session = if (resumable) {
                SseSession.eventSource(client, url, policy: SseSessionPolicy(maximumReconnects: 2))
            } else { SseSession.oneShot(client, url, request) }
            @Expect(refEq(@AssertThrows[IOException](session.receive()), primary))
            @Expect(refEq(@AssertThrows[IOException](session.receive()), primary))
            @Expect(refEq(@AssertThrows[IOException](session.close()), retirement))
            @Expect(refEq(@AssertThrows[IOException](session.close()), retirement))
            @Expect(!wire.isClosed())
            @Expect(wire.aborts, 1)
            @Expect(wire.closes, 0)
            @Expect(wire.dials, 1)
            @Expect(session.reconnectCount, 0)
            @Expect(wire.time.pending, 0)
        }
    }

    @TestCase
    func fixedLifetimeStopsAlreadyBufferedEventsWithoutStartingAnotherRead(): Unit {
        let first = "data: first\n\n"
        let second = "data: expired\n\n"
        let wire = Wire([sseHead + "Content-Length: ${first.size + second.size}\r\n\r\n", first + second])
        let session = SseSession.oneShot(HttpClient(HttpRoute(wire)), url, request,
            policy: SseSessionPolicy(maximumDuration: Duration.second, bodyReadIdle: Some(Duration.minute)))
        @Expect(session.receive().getOrThrow().data, "first")
        wire.time.advance(Duration.second)
        let error = @AssertThrows[IOException](session.receive())
        @Expect(error.kind, IOErrorKind.TimedOut)
        @Expect(error.transferred, 0)
        @Expect(refEq(@AssertThrows[IOException](session.receive()), error))
        @Expect(wire.readDeadlines.size, 1)
        session.close()
    }

    @TestCase
    func activeIdleTimeoutRetiresAndParentCancellationNeverAcquiresBody(): Unit {
        spawnScoped {
            let wire = Wire([sseHead + "Content-Length: 128\r\n\r\n"])
            wire.beforeBody = { opts => wire.waitForStop(opts) }
            let session = SseSession.oneShot(HttpClient(HttpRoute(wire)), url, request,
                policy: SseSessionPolicy(bodyReadIdle: Some(Duration.second)))
            let reading = spawnScoped { @AssertThrows[IOException](session.receive()) }
            try {
                wire.readStarted.wait()
                wire.time.advance(Duration.second)
                wire.stopObserved.wait()
                wire.releaseRead.signal()
                @Expect(reading.await().kind, IOErrorKind.TimedOut)
                @Expect(wire.aborts, 1)
                @Expect(wire.time.pending, 0)
            } finally { wire.releaseRead.signal(); session.close() }
        }.await()
        let wire = Wire([])
        let parent = CancellationSource()
        let session = SseSession.oneShot(HttpClient(HttpRoute(wire)), url, request,
            options: IOOptions(token: parent.token))
        parent.cancel()
        @Expect(@AssertThrows[IOException](session.receive()).kind, IOErrorKind.Cancelled)
        @Expect(wire.dials, 0)
        session.close()
    }

    @TestCase
    func rejectedHeaderRebuildUsesTheClientLimitsBeforeTheFirstDial(): Unit {
        let wire = Wire([])
        let client = HttpClient(HttpRoute(wire), limits: HttpLimits(maxHeaderCount: 1))
        let fields = HttpHeaders.builder().add("X-One", "alpha").add("X-Two", "beta").build()
        let get = Http1ClientRequest(HttpMethod("GET"), headers: fields)
        let _ = @AssertThrows[IllegalArgumentException](SseSession.oneShot(client, url, get))
        @Expect(wire.dials, 0)
    }

    @TestCase
    func noContentCloseFailureIsNotPublishedAsEofAndNeverRedials(): Unit {
        let wire = Wire(["HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n"])
        let bad = IOException(IOErrorKind.BrokenPipe, 0)
        wire.closeFailure = Some(bad)
        let session = SseSession.oneShot(HttpClient(HttpRoute(wire)), url, request,
            policy: SseSessionPolicy(maximumDuration: Duration.second))
        @Expect(refEq(@AssertThrows[IOException](session.receive()), bad))
        @Expect(wire.isClosed())
        @Expect(wire.aborts, 1)
        wire.time.advance(2 * Duration.second)
        @Expect(refEq(@AssertThrows[IOException](session.receive()), bad))
        @Expect(wire.closes, 1)
        @Expect(wire.dials, 1)
        @Expect(wire.aborts, 1)
        @Expect(refEq(@AssertThrows[IOException](session.close()), bad))
    }

    @TestCase
    func malformedChunkSizeIsNotAnEventSourceReconnect(): Unit {
        let route = ReconnectRoute()
        let _ = route.add([sseHead + "Transfer-Encoding: chunked\r\n\r\n", "zz\r\n"])
        let _ = route.add([sseHead + "Content-Length: 0\r\n\r\n"])
        let session = SseSession.eventSource(HttpClient(HttpRoute(route)), url,
            policy: SseSessionPolicy(maximumReconnects: 2))
        try {
            let error = @AssertThrows[Http1ChunkException](session.receive())
            @Expect(match (error.code) { case Http1ChunkErrorCode.InvalidChunkSize => true; case _ => false })
            @Expect(session.reconnectCount, 0)
            @Expect(route.dials, 1)
            @Expect(session.isClosed())
        } finally { session.close() }
    }

    @TestCase
    func reconnectResendsParsedCursorWithoutApplicationAcknowledgement(): Unit {
        spawnScoped {
            let route = ReconnectRoute()
            let firstData = "id: 7\ndata: same\n\n"
            let secondData = "id: 7\ndata: same\n\n"
            let first = route.add([sseHead + "Content-Length: ${firstData.size}\r\n\r\n", firstData])
            let second = route.add([sseHead + "Content-Length: ${secondData.size}\r\n\r\n", secondData])
            let policy = SseSessionPolicy(maximumReconnects: 1, initialRetryDelay: 10 * Duration.millisecond,
                minimumRetryDelay: 10 * Duration.millisecond, maximumRetryDelay: 10 * Duration.millisecond,
                jitterPermille: 0)
            let session = SseSession.eventSource(HttpClient(HttpRoute(route)), url, policy: policy)
            try {
                let original = session.receive().getOrThrow()
                @Expect(original.data, "same")
                @Expect(original.lastEventId, "7")
                @Expect(session.lastEventId, "7")
                let duplicate = spawnScoped { session.receive().getOrThrow() }
                let due = route.timing.alarmAt(1)
                route.timing.time.advance(due - route.clock.now())
                let replayed = duplicate.await()
                @Expect(replayed.data, original.data)
                @Expect(replayed.lastEventId, original.lastEventId)
                @Expect(session.reconnectCount, 1)
                @Expect(route.dials, 2)
                let requests = first.outbound.takeArray()
                let replayRequest = second.outbound.takeArray()
                @Expect(!String.fromUtf8(requests).toAsciiLower().contains("last-event-id:"))
                @Expect(String.fromUtf8(replayRequest).toAsciiLower().contains("last-event-id: 7\r\n"))
            } finally { session.close() }
        }.await()
    }

    @TestCase
    func reconnectLimitRetiresEveryResponseWithoutAnExtraGet(): Unit {
        spawnScoped {
            let route = ReconnectRoute()
            let first = route.add([sseHead + "Content-Length: 0\r\n\r\n"])
            let second = route.add([sseHead + "Content-Length: 0\r\n\r\n"])
            let policy = SseSessionPolicy(maximumReconnects: 1, initialRetryDelay: 10 * Duration.millisecond,
                minimumRetryDelay: 10 * Duration.millisecond, maximumRetryDelay: 10 * Duration.millisecond,
                jitterPermille: 0)
            let session = SseSession.eventSource(HttpClient(HttpRoute(route)), url, policy: policy)
            let receiving = spawnScoped {
                @AssertThrows[SseException](session.receive())
            }
            try {
                let due = route.timing.alarmAt(1)
                route.timing.time.advance(due - route.clock.now())
                let error = receiving.await()
                @Expect(error.code, SseErrorCode.ReconnectLimit)
                @Expect(session.reconnectCount, 1)
                @Expect(route.dials, 2)
                @Expect(first.closes, 1)
                @Expect(second.closes, 1)
                @Expect(route.timing.time.pending, 0)
            } finally { session.close() }
        }.await()
    }

    @TestCase
    func oneShotPostReturnsTypedTruncationWithoutReplaying(): Unit {
        let payload = "8\r\ndata:x\n\n\r\n"
        let wire = Wire([sseHead + "Transfer-Encoding: chunked\r\n\r\n", payload, ""])
        let client = HttpClient(HttpRoute(wire))
        let post = Http1ClientRequest(HttpMethod("POST"))
        let session = SseSession.oneShot(client, url, post,
            policy: SseSessionPolicy(maximumReconnects: 3))
        try {
            @Expect(session.receive().getOrThrow().data, "x")
            let error = @AssertThrows[Http1TruncatedMessage](session.receive())
            @Expect(error.kind, IOErrorKind.UnexpectedEof)
            @Expect(error.transferred, 0)
            @Expect(error.causes.size, 1)
            let cause = (error.causes[0] as Http1ChunkException).getOrThrow()
            @Expect(match (cause.code) { case Http1ChunkErrorCode.UnexpectedEof => true; case _ => false })
            @Expect(session.reconnectCount, 0)
            @Expect(wire.dials, 1)
            @Expect(wire.aborts, 1)
            @Expect(wire.closes, 0)
        } finally { session.close() }
    }

    @TestCase
    func failedBodyPrefixCommitsOnlyCompleteBlocksOnEveryFraming(): Unit {
        spawnScoped {
            for ((framing, advance, cursor) in [("fixed", "", "old"), ("chunk", "", "old"),
                ("close", "", "old"), ("fixed", "id: advance\n\n", "advance")]) {
                let route = ReconnectRoute()
                let payload = "id: old\ndata: confirmed\n\n${advance}id:\nretry:0\ndata: partial"
                let head = if (framing == "fixed") { "Content-Length: 500\r\n" }
                    else if (framing == "chunk") { "Transfer-Encoding: chunked\r\n" } else { "" }
                let prefix = if (framing == "chunk") { "100\r\n" + payload } else { payload }
                let first = route.add([sseHead + head + "\r\n", prefix])
                let error = IOException(IOErrorKind.Other, prefix.size, IOFailureReason.SocketReset, nativeStatus: 104)
                first.afterReadFailure = Some(error)
                let following = "\u{FEFF}data: next\n\n"
                let second = route.add([sseHead + "Content-Length: ${following.size}\r\n\r\n", following])
                let policy = SseSessionPolicy(maximumReconnects: 1, jitterPermille: 0)
                let input = HttpHeaders.builder().add("aCcEpT", "text/plain").add("lAsT-eVeNt-Id", "untrusted").build()
                let lifetime = IOOptions().withTimeout(Duration.minute, route.clock)
                let session = SseSession.eventSource(HttpClient(HttpRoute(route)), url, headers: input,
                    policy: policy, options: lifetime)
                try {
                    @Expect(route.dials, 0)
                    let initial = session.receive().getOrThrow()
                    @Expect(initial.data, "confirmed")
                    @Expect(initial.lastEventId, "old")
                    @Expect(first.aborts, 0)
                    let next = spawnScoped { session.receive().getOrThrow() }
                    let due = route.timing.alarmAt(1)
                    @Expect(first.aborts, 1)
                    @Expect(route.dials, 1)
                    @Expect(session.reconnectCount, 0)
                    @Expect(due - route.clock.now(), policy.minimumRetryDelay)
                    route.timing.time.advance(policy.minimumRetryDelay)
                    let received = next.await()
                    @Expect(received.data, "next")
                    @Expect(received.lastEventId, cursor)
                    @Expect(session.lastEventId, cursor)
                    @Expect(session.reconnectCount, 1)
                    let retained = (session.lastFailure.getOrThrow() as IOException).getOrThrow()
                    @Expect(retained.transferred, payload.size)
                    @Expect(retained.failureReason == Some(IOFailureReason.SocketReset))
                    if (framing == "chunk") { @Expect(refEq(retained.causes[0], error)) }
                    else { @Expect(refEq(retained, error)) }
                    let request = "GET /events HTTP/1.1\r\nHost: example.test\r\nAccept: text/event-stream\r\n"
                    @Expect(String.fromUtf8(first.outbound.takeArray()), request + "\r\n")
                    @Expect(String.fromUtf8(second.outbound.takeArray()), request + "Last-Event-ID: ${cursor}\r\n\r\n")
                    @Expect(route.timing.time.pending, 0)
                } finally { session.close() }
            }
        }.await()
    }

    @TestCase
    func noBackoffStartsBeforeAbortRetiresAndCancellationPreventsAnotherGet(): Unit {
        spawnScoped {
            let route = ReconnectRoute()
            let first = route.add([sseHead + "Content-Length: 10\r\n\r\n", ""])
            let entered = SseTestBoundary()
            let allow = SseTestBoundary()
            first.beforeAbort = { => entered.signal(); allow.wait() }
            let stop = CancellationSource()
            let session = SseSession.eventSource(HttpClient(HttpRoute(route)), url,
                policy: SseSessionPolicy(maximumReconnects: 2, jitterPermille: 0), options: IOOptions(token: stop.token))
            let receiving = spawnScoped { @AssertThrows[IOException](session.receive()) }
            try {
                entered.wait()
                @Expect(route.timing.time.pending, 0)
                @Expect(route.dials, 1)
                stop.cancel()
                allow.signal()
                @Expect(receiving.await().kind, IOErrorKind.Cancelled)
                @Expect(session.reconnectCount, 0)
                @Expect(route.dials, 1)
                @Expect(first.isClosed())
                @Expect(route.timing.time.pending, 0)
            } finally { allow.signal(); session.close() }
        }.await()
    }

    @TestCase
    func earlierAbsoluteBudgetWinsWhenBackoffAndDeadlineAreDueTogether(): Unit {
        spawnScoped {
            let route = ReconnectRoute()
            let first = route.add([sseHead + "Content-Length: 0\r\n\r\n"])
            let policy = SseSessionPolicy(maximumReconnects: 2, jitterPermille: 0)
            let due = route.clock.now() + policy.initialRetryDelay
            let session = SseSession.eventSource(HttpClient(HttpRoute(route)), url,
                policy: policy, options: IOOptions(deadline: Some(due)))
            let receiving = spawnScoped { @AssertThrows[IOException](session.receive()) }
            try {
                @Expect(route.timing.alarmAt(0), due)
                @Expect(route.timing.alarmAt(1), due)
                @Expect(first.isClosed())
                @Expect(first.closes, 1)
                route.timing.time.advance(policy.initialRetryDelay)
                @Expect(receiving.await().kind, IOErrorKind.TimedOut)
                @Expect(session.reconnectCount, 0)
                @Expect(route.dials, 1)
                @Expect(route.timing.time.pending, 0)
            } finally { session.close() }
        }.await()
    }

    @TestCase
    func parentDeadlineRetiresAStillArmedLongerBackoff(): Unit {
        spawnScoped {
            let route = ReconnectRoute()
            let first = route.add([sseHead + "Content-Length: 0\r\n\r\n"])
            let step = Duration.second
            let policy = SseSessionPolicy(maximumReconnects: 5, maximumDuration: step, initialRetryDelay: step,
                minimumRetryDelay: step, maximumRetryDelay: step, jitterPermille: 0)
            let now = route.clock.now()
            let budget = 100 * Duration.millisecond
            let due = now + budget
            let client = HttpClient(HttpRoute(route))
            let session = SseSession.eventSource(client, url, policy: policy, options: IOOptions(deadline: Some(due)))
            let receiving = spawnScoped { @AssertThrows[IOException](session.receive()) }
            try {
                @Expect(route.timing.alarmAt(0), due)
                @Expect(route.timing.alarmAt(1), now + step)
                @Expect(first.isClosed() && route.dials == 1)
                route.timing.time.advance(budget)
                let failure = receiving.await()
                @Expect(failure.kind == IOErrorKind.TimedOut && failure.transferred == 0)
                @Expect(route.dials == 1 && session.reconnectCount == 0 && route.timing.time.pending == 0)
                let snapshot = client.observationSnapshot()
                @Expect(snapshot.leasedConnections == 0 && snapshot.drainingConnections == 0 &&
                    snapshot.queuedRequests == 0)
            } finally { session.close(); client.close() }
        }.await()
    }

    @TestCase
    func replacementCleanupWithSocketReasonDoesNotPermitAnyRetry(): Unit {
        let route = ReconnectRoute()
        let old = route.add(["HTTP/1.1 204 No Content\r\n\r\n"])
        let unused = route.add([])
        let client = HttpClient(HttpRoute(route))
        client.request("http://old.example.test/", request).close()
        let error = IOException(IOErrorKind.Other, 0, IOFailureReason.SocketReset, nativeStatus: 104)
        old.abortFailure = Some(error)
        let session = SseSession.eventSource(client, url, policy: SseSessionPolicy(maximumReconnects: 1, jitterPermille: 0))
        @Expect(refEq(@AssertThrows[IOException](session.receive()), error))
        @Expect(route.dials, 2)
        @Expect(old.aborts, 1)
        @Expect(unused.aborts, 1)
        @Expect(unused.outbound.length, 0)
        @Expect(route.timing.time.pending, 0)
        @Expect(session.reconnectCount, 0)
        session.close()
    }

    @TestCase
    func backoffJitterIsSymmetricAndCannotExceedEitherPolicyBound(): Unit {
        let ms = Duration.millisecond
        let policy = SseSessionPolicy(minimumRetryDelay: 50 * ms, initialRetryDelay: 100 * ms,
            maximumRetryDelay: 120 * ms, jitterPermille: 500)
        @Expect(sseJitteredDelay(100 * ms, policy, { _ => 0u64 }), 50 * ms)
        @Expect(sseJitteredDelay(100 * ms, policy, { upper => upper - 1u64 }), 120 * ms)
        @Expect(sseJitteredDelay(100 * ms, policy, { upper => upper / 2u64 }), 100 * ms)
        @Expect(sseDelayHint(UInt64.Max, policy), 120 * ms)
        @Expect(sseDelayHint(0, policy), 50 * ms)
    }

    @TestCase
    func retryHintAppliesOnceAndSubsequentBackoffDoublesToTheCap(): Unit {
        spawnScoped {
            let route = ReconnectRoute()
            let hint = "id: committed\nretry:9\n"
            let first = route.add([sseHead + "Content-Length: ${hint.size}\r\n\r\n", hint])
            let second = route.add([sseHead + "Content-Length: 0\r\n\r\n"])
            let third = route.add([sseHead + "Content-Length: 0\r\n\r\n"])
            let finish = route.add(["HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n"])
            let ms = Duration.millisecond
            let policy = SseSessionPolicy(maximumReconnects: 3, minimumRetryDelay: 5 * ms,
                initialRetryDelay: 6 * ms, maximumRetryDelay: 30 * ms, jitterPermille: 0)
            let due = route.clock.now() + Duration.minute
            let session = SseSession.eventSource(HttpClient(HttpRoute(route)), url,
                policy: policy, options: IOOptions(deadline: Some(due)))
            let reading = spawnScoped { session.receive() }
            try {
                for (i in 0..3) {
                    @Expect(route.timing.alarmAt(2 * i), due)
                    let duration = [9, 18, 30][i] * ms
                    @Expect(route.timing.alarmAt(2 * i + 1) - route.clock.now(), duration)
                    @Expect(route.dials, i + 1)
                    @Expect(session.reconnectCount, i)
                    route.timing.time.advance(duration)
                }
                @Expect(reading.await().isNone())
                @Expect(session.reconnectCount, 3)
                @Expect(session.retryMilliseconds, Some(9u64))
                @Expect(session.lastEventId, "")
                for (wire in [first, second, third, finish]) {
                    @Expect(!String.fromUtf8(wire.outbound.takeArray()).toAsciiLower().contains("last-event-id:"))
                }
                @Expect(route.timing.time.pending, 0)
            } finally { session.close() }
        }.await()
    }

    @TestCase
    func stopAfterFirstEventDoesNotPublishAnotherEventFromAFailedRead(): Unit {
        let body = "data: visible\n\ndata: masked\n\n"
        let wire = Wire([sseHead + "Content-Length: 1000\r\n\r\n", body])
        wire.afterReadFailure = Some(IOException(IOErrorKind.Other, body.size, IOFailureReason.SocketReset, nativeStatus: 104))
        let stop = CancellationSource()
        let session = SseSession.eventSource(HttpClient(HttpRoute(wire)), url,
            policy: SseSessionPolicy(maximumReconnects: 2), options: IOOptions(token: stop.token))
        @Expect(session.receive().getOrThrow().data, "visible")
        stop.cancel()
        @Expect(@AssertThrows[IOException](session.receive()).kind, IOErrorKind.Cancelled)
        @Expect(wire.aborts, 1)
        @Expect(wire.dials, 1)
        @Expect(wire.time.pending, 0)
        session.close()
    }

    @TestCase
    func closeDelimitedCeilingProbeNeverAddsScratchBytesToSseProgress(): Unit {
        let body = "data: complete\n\n"
        let wire = Wire([sseHead + "\r\n", body, "x"])
        let probeFailure = IOException(IOErrorKind.Other, 1, IOFailureReason.SocketReset, nativeStatus: 104)
        wire.afterReadFailure = Some(probeFailure)
        let client = HttpClient(HttpRoute(wire), limits: HttpLimits(maxBodyBytes: body.size))
        let session = SseSession.eventSource(client, url)
        @Expect(session.receive().getOrThrow().data, "complete")
        let limit = @AssertThrows[SseException](session.receive())
        @Expect(limit.code == SseErrorCode.ReconnectLimit)
        let delivery = (limit.cause.getOrThrow() as IOException).getOrThrow()
        @Expect(delivery.transferred, 0)
        @Expect(refEq(delivery.causes[0], probeFailure))
        @Expect(session.reconnectCount, 0)
        @Expect(wire.dials, 1)
        session.close()
    }

    @TestCase
    func writeHeadSocketFailureCanRetryButNeverProvidesSseInput(): Unit {
        spawnScoped {
            let route = ReconnectRoute()
            let first = route.add([])
            let failed = IOException(IOErrorKind.Other, 3, IOFailureReason.SocketBrokenPipe, nativeStatus: 32)
            first.writeFailure = Some(failed)
            let second = route.add(["HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n"])
            let policy = SseSessionPolicy(maximumReconnects: 1, jitterPermille: 0)
            let session = SseSession.eventSource(HttpClient(HttpRoute(route)), url, policy: policy)
            let read = spawnScoped { session.receive() }
            try {
                let due = route.timing.alarmAt(1)
                @Expect(first.aborts, 1)
                @Expect(String.fromUtf8(first.outbound.takeArray()), "GET")
                @Expect(first.readDeadlines.isEmpty())
                @Expect(route.dials, 1)
                route.timing.time.advance(due - route.clock.now())
                @Expect(read.await().isNone())
                let reported = (session.lastFailure.getOrThrow() as IOException).getOrThrow()
                @Expect(reported.transferred, 0)
                @Expect(refEq(reported.causes[0], failed))
                @Expect(String.fromUtf8(second.outbound.takeArray()),
                    "GET /events HTTP/1.1\r\nHost: example.test\r\nAccept: text/event-stream\r\n\r\n")
                @Expect(session.reconnectCount, 1)
                @Expect(route.timing.time.pending, 0)
            } finally { session.close() }
        }.await()
    }

    @TestCase
    func invalidFramingInAResetPrefixDoesNotAuthorizeReplayOrReplaceTheIoFailure(): Unit {
        for ((heads, prefix) in [
            (Array<String>(), "HTTP/1.1 200 OK\r\nBad header\r\n"),
            (Array<String>(), "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nBad header"),
            (Array<String>(), "HTTP/1.1 200 OK\r\nContent-Length: 1\r\nTransfer-Encoding: chunked\r\n"),
            ([sseHead + "Transfer-Encoding: chunked\r\n\r\n"], "Z\r"),
            ([sseHead + "Transfer-Encoding: chunked\r\n\r\n"], "Z\r\n"),
            ([sseHead + "Transfer-Encoding: chunked\r\n\r\n"], "4;=bad"),
            ([sseHead + "Transfer-Encoding: chunked\r\n\r\n"], "4;foo=;bar"),
            ([sseHead + "Transfer-Encoding: chunked\r\n\r\n"], "11;ext=\""),
            ([sseHead + "Transfer-Encoding: chunked\r\n\r\n"], "0\r\nBad header"),
            ([sseHead + "Transfer-Encoding: chunked\r\n\r\n"], "0\r\ncOnTeNt-LeNgTh: 4\r\n")
        ]) {
            let wire = Wire(if (heads.isEmpty()) { [prefix] } else { [heads[0], prefix] })
            let reset = IOException(IOErrorKind.Other, prefix.size, IOFailureReason.SocketReset, nativeStatus: 104)
            wire.afterReadFailure = Some(reset)
            let client = HttpClient(HttpRoute(wire), limits: HttpLimits(maxBodyBytes: 16))
            let session = SseSession.eventSource(client, url,
                policy: SseSessionPolicy(maximumReconnects: 1, jitterPermille: 0))
            try {
                let received = @AssertThrows[IOException](session.receive())
                @Expect(received.transferred, 0)
                @Expect(received.failureReason == Some(IOFailureReason.SocketReset))
                @Expect(refEq(received.causes[0], reset))
                @Expect(wire.aborts, 1)
                @Expect(wire.dials, 1)
                @Expect(session.reconnectCount, 0)
                @Expect(wire.time.pending, 0)
            } finally { session.close() }
        }
    }

    @TestCase
    func aVerifiedButIncompleteResponseHeadCanFollowTheSameResetPolicy(): Unit {
        spawnScoped {
            let route = ReconnectRoute()
            let prefix = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n"
            let wire = route.add([prefix])
            let reset = IOException(IOErrorKind.Other, prefix.size, IOFailureReason.SocketReset, nativeStatus: 104)
            wire.afterReadFailure = Some(reset)
            let done = route.add(["HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n"])
            let session = SseSession.eventSource(HttpClient(HttpRoute(route)), url,
                policy: SseSessionPolicy(maximumReconnects: 1, jitterPermille: 0))
            let read = spawnScoped { session.receive() }
            try {
                let at = route.timing.alarmAt(1)
                @Expect(wire.aborts, 1)
                @Expect(route.dials, 1)
                route.timing.time.advance(at - route.clock.now())
                @Expect(read.await().isNone())
                let reported = (session.lastFailure.getOrThrow() as IOException).getOrThrow()
                @Expect(reported.transferred, 0)
                @Expect(refEq(reported.causes[0], reset))
                @Expect(done.dials, 1)
                @Expect(session.reconnectCount, 1)
            } finally { session.close() }
        }.await()
    }

    @TestCase
    func anUnfinishedButValidChunkExtensionDoesNotTurnResetIntoProtocolFailure(): Unit {
        spawnScoped {
            let route = ReconnectRoute()
            let prefix = "4;name=\"part\\"
            let wire = route.add([sseHead + "Transfer-Encoding: chunked\r\n\r\n", prefix])
            let reset = IOException(IOErrorKind.Other, prefix.size, IOFailureReason.SocketReset, nativeStatus: 104)
            wire.afterReadFailure = Some(reset)
            let done = route.add(["HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n"])
            let session = SseSession.eventSource(HttpClient(HttpRoute(route)), url,
                policy: SseSessionPolicy(maximumReconnects: 1, jitterPermille: 0))
            let read = spawnScoped { session.receive() }
            try {
                let due = route.timing.alarmAt(1)
                @Expect(wire.aborts, 1)
                @Expect(route.dials, 1)
                route.timing.time.advance(due - route.clock.now())
                @Expect(read.await().isNone())
                let reported = (session.lastFailure.getOrThrow() as IOException).getOrThrow()
                @Expect(refEq(reported.causes[0], reset))
                @Expect(done.dials, 1)
                @Expect(session.reconnectCount, 1)
            } finally { session.close() }
        }.await()
    }

    @TestCase
    func wireBytesWithoutAnEventRemainBoundedAcrossResponses(): Unit {
        spawnScoped {
            let route = ReconnectRoute()
            let first = route.add([sseHead + "Content-Length: 5\r\n\r\n", ":abc\n"])
            let second = route.add([sseHead + "Content-Length: 3\r\n\r\n", ":d\n"])
            let session = SseSession.eventSource(HttpClient(HttpRoute(route)), url,
                limits: SseLimits(maximumBytesWithoutEvent: 6),
                policy: SseSessionPolicy(maximumReconnects: 3, jitterPermille: 0))
            let read = spawnScoped { @AssertThrows[SseException](session.receive()) }
            try {
                let due = route.timing.alarmAt(1)
                @Expect(first.isClosed())
                route.timing.time.advance(due - route.clock.now())
                @Expect(read.await().code == SseErrorCode.NoProgress)
                @Expect(second.isClosed())
                @Expect(session.reconnectCount, 1)
                @Expect(route.dials, 2)
                @Expect(route.timing.time.pending, 0)
            } finally { session.close() }
        }.await()
    }

    @TestCase
    func cancellationOfAnArmedBackoffDisarmsBothWakesWithoutAnotherGet(): Unit {
        for (duringRegistration in [false, true]) {
            spawnScoped {
                let route = ReconnectRoute()
                let wire = route.add([sseHead + "Content-Length: 0\r\n\r\n"])
                let stop = CancellationSource()
                let started = route.clock.now()
                let policy = SseSessionPolicy(maximumReconnects: 2, jitterPermille: 0)
                let due = started + policy.initialRetryDelay
                let options = IOOptions(token: stop.token, deadline: Some(started + Duration.minute))
                let entering = SseTestBoundary()
                let proceed = SseTestBoundary()
                if (duringRegistration) {
                    route.timing.beforeWake = { at => if (at == due) { entering.signal(); proceed.wait() } }
                }
                let session = SseSession.eventSource(HttpClient(HttpRoute(route)), url, policy: policy, options: options)
                let read = spawnScoped { @AssertThrows[IOException](session.receive()) }
                try {
                    if (duringRegistration) {
                        entering.wait()
                        @Expect(route.timing.time.pending, 1)
                    } else {
                        @Expect(route.timing.alarmAt(1), due)
                        @Expect(route.timing.time.pending, 2)
                    }
                    @Expect(wire.closes, 1)
                    stop.cancel()
                    proceed.signal()
                    let error = read.await()
                    @Expect(error.kind, IOErrorKind.Cancelled)
                    @Expect(error.transferred, 0)
                    @Expect(route.clock.now(), started)
                    @Expect(session.reconnectCount, 0)
                    @Expect(route.dials, 1)
                    @Expect(route.timing.time.pending, 0)
                } finally { proceed.signal(); session.close() }
            }.await()
        }
    }

    @TestCase
    func activeIdleStopRetainsItsExactBodyProgressWithoutDispatchingTheEvent(): Unit {
        let prefix = "data: too late\n\n"
        let wire = Wire([sseHead + "Content-Length: 64\r\n\r\n", prefix])
        let timeout = IOException(IOErrorKind.TimedOut, prefix.size)
        wire.afterReadFailure = Some(timeout)
        wire.beforeReadFailure = { options =>
            let due = options.deadline.getOrThrow()
            wire.time.advance(due - wire.clock.now())
        }
        let session = SseSession.eventSource(HttpClient(HttpRoute(wire)), url,
            policy: SseSessionPolicy(maximumReconnects: 1, bodyReadIdle: Some(Duration.second)))
        try {
            let failure = @AssertThrows[IOException](session.receive())
            @Expect(refEq(failure, timeout))
            @Expect(failure.transferred, prefix.size)
            @Expect(session.reconnectCount, 0)
            @Expect(wire.dials, 1)
            @Expect(wire.aborts, 1)
            @Expect(wire.time.pending, 0)
        } finally { session.close() }
    }
}
