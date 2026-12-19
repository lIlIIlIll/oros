package oros.http

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.io.{DirectBytesReader, DirectReader, DirectResource, DirectWriter, IOErrorKind, IOException, IOOptions}
@When[test]
import oros.net.{NetworkErrorCode, NetworkEvent, NetworkEventKind, NetworkEventOutcome, NetworkEventSink, NetworkEventBuffer,
    NetworkIOException, NetworkObserver, NetworkPhase}
@When[test]
import oros.testing.ManualClock
@When[test]
import oros.time.{Clock, MonotonicInstant, WakeToken}
@When[test]
import std.collection.ArrayList
@When[test]
import std.sync.Monitor
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private class AdmissionWire <: DirectReader & DirectWriter & DirectResource {
    private let input: DirectBytesReader
    private var closed = false
    private let time: Clock

    private let onExhausted: (Int64) -> Int64

    init(reply: String, time: Clock, onExhausted: (Int64) -> Int64) {
        this.time = time
        this.onExhausted = onExhausted
        input = DirectBytesReader(ByteView(reply))
    }

    public prop clock: Clock { get() { time } }
    public func read(destination: Array<Byte>, options!: IOOptions): Int64 {
        options.checkActive(time)
        let count = input.read(destination)
        if (count == 0 && destination.size != 0) { onExhausted(destination.size) } else { count }
    }
    public func write(source: ByteView, options!: IOOptions): Int64 {
        options.checkActive(time)
        source.size
    }
    public func isClosed(): Bool { closed }
    public func close(options!: IOOptions): Unit { options.checkActive(time); closed = true }
    public func abort(): Unit { closed = true }
}

/* Successive dials consume the scripted steps in order; a step may fail the
 * dial, which is what makes the retry path observable. */
@When[test]
private class AdmissionRoute <: HttpConnectionAssembly {
    private let time: Clock
    private let steps: Array<(String, ?IOException)>
    private let gate = Monitor()
    private var next = 0
    let dials: ArrayList<String> = ArrayList<String>()

    init(steps: Array<(String, ?IOException)>, clock!: Clock = ManualClock()) {
        time = clock
        this.steps = steps
    }

    public prop clock: Clock { get() { time } }
    var beforeDial: () -> Unit = { => () }
    var onExhausted: (Int64) -> Int64 = { _ => 0 }
    var lastWire: ?AdmissionWire = None
    public func assemble(origin: HttpOrigin, options!: IOOptions): HttpDuplex {
        options.checkActive(clock)
        beforeDial()
        let selected = synchronized(gate) {
            if (next >= steps.size) { throw IllegalStateException("no scripted step left") }
            let step = steps[next]
            next++
            dials.add(origin.requestTarget)
            step
        }
        if (let Some(failure) <- selected[1]) { throw failure }
        let wire = AdmissionWire(selected[0], time, onExhausted)
        synchronized(gate) { lastWire = Some(wire) }
        HttpDuplex(wire, wire, wire)
    }
}

@When[test]
private class ReentrantEntryClock <: Clock {
    let time = ManualClock()
    var sample: ?() -> Unit = None
    var refused = false
    public func now(): MonotonicInstant {
        if (let Some(action) <- sample) {
            sample = None
            try { action() } catch (_: IllegalStateException) { refused = true }
        }
        time.now()
    }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        time.scheduleWake(at, onDue)
    }
}

@When[test]
private let admissionUrl = "http://example.test/admit"

@When[test]
private let admissionClosed = "Connection: close\r\n"

@When[test]
private func admissionPolicy(events: NetworkEventSink, maximumRequests!: Int64 = 4,
    maximumOwners!: Int64 = 4): Http1PoolPolicy {
    Http1PoolPolicy(HttpRequestPolicy(maximumRequests: maximumRequests,
        maximumRequestsPerOrigin: maximumRequests, maximumOwners: maximumOwners, maximumWaiters: 4,
        observer: Some(NetworkObserver(events))),
        base: Http1PoolPolicy(maximumConnections: 4, maximumConnectionsPerOrigin: 4,
            maximumIdleConnections: 4, maximumWaiters: 4))
}

@When[test]
private func admissionClient(route: AdmissionRoute, policy: Http1PoolPolicy): HttpClient {
    HttpClient(HttpRoute(route), poolPolicy: Some(policy))
}

@When[test]
@Test
class Http1RequestAdmissionTest {
    // Wirestack d496a242 src/http/message_test.cj and src/internal/http1/response_reader_test.cj
    // (Apache-2.0): Oros keeps the response lease through EOF or failure until release.
    @TestCase
    func repeatedEofAndEarlyCloseSettleTheObservedResponseOnce(): Unit {
        for (complete in [true, false]) {
            let data = if (complete) { "ok" } else { "remaining" }
            let route = AdmissionRoute([("HTTP/1.1 200 OK\r\nContent-Length: ${data.size}\r\n\r\n${data}", None)])
            let events = NetworkEventBuffer()
            let client = admissionClient(route, admissionPolicy(events))
            try {
                let reply = client.request(admissionUrl, Http1ClientRequest(HttpMethod("GET")))
                if (complete) {
                    let bytes = Array<Byte>(8, repeat: 0u8)
                    @Expect(reply.read(bytes), 2)
                    @Expect(bytes[..2], "ok".toArray())
                    @Expect(reply.read(bytes), 0)
                    @Expect(reply.read(bytes), 0)
                }
                @Expect(reply.body.isComplete == complete)
                checkObservedRelease(client, reply, events, complete)
                @Expect(route.lastWire.getOrThrow().isClosed() == !complete)
            } finally { client.close() }
        }
    }

    @TestCase
    func failedOrInvalidReadDiscardsTheObservedResponseWithoutInventingProgress(): Unit {
        let cause = IOException(IOErrorKind.Faulted, 0, nativeStatus: 5)
        for (invalid in [false, true]) {
            let route = AdmissionRoute([("HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\n", None)])
            route.onExhausted = { size => if (invalid) { size + 1 } else { throw cause } }
            let events = NetworkEventBuffer()
            let client = admissionClient(route, admissionPolicy(events))
            try {
                let reply = client.request(admissionUrl, Http1ClientRequest(HttpMethod("GET")))
                let byte = [0x58u8]
                if (invalid) {
                    let _ = @AssertThrows[IllegalStateException](reply.read(byte))
                } else {
                    let failure = @AssertThrows[IOException](reply.read(byte))
                    @Expect(refEq(failure, cause))
                }
                @Expect(byte == [0x58u8] && reply.body.bodyBytesRead == 0 && !reply.isReusable)
                checkObservedRelease(client, reply, events, false)
                @Expect(route.lastWire.getOrThrow().isClosed())
            } finally { client.close() }
        }
    }

    @TestCase
    func truncatedFixedResponseRetainsItsPrefixAndOneDiscardEvent(): Unit {
        let route = AdmissionRoute([("HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nno", None)])
        let events = NetworkEventBuffer()
        let client = admissionClient(route, admissionPolicy(events))
        try {
            let reply = client.request(admissionUrl, Http1ClientRequest(HttpMethod("GET")))
            let bytes = [0u8, 0u8, 0x58u8]
            @Expect(reply.read(bytes), 2)
            let failure = @AssertThrows[Http1TruncatedMessage](reply.read(bytes[2..]))
            @Expect(failure.kind == IOErrorKind.UnexpectedEof && failure.transferred == 0)
            @Expect(bytes == [b'n', b'o', 0x58u8] && reply.body.bodyBytesRead == 2)
            checkObservedRelease(client, reply, events, false)
            @Expect(route.lastWire.getOrThrow().isClosed())
        } finally { client.close() }
    }

    private func checkObservedRelease(client: HttpClient, reply: Http1Response, events: NetworkEventBuffer,
        complete: Bool): Unit {
        let initial = events.drain()
        @Assert(initial.size, 5)
        @Expect(match (initial[4].kind) { case BodyStarted => true; case _ => false })
        @Expect(!reply.isClosed() && client.requestSnapshot().getOrThrow().activeRequests == 1)
        reply.close()
        reply.close()
        @Expect(reply.isClosed() && client.requestSnapshot().getOrThrow().activeRequests == 0)
        let closed = @AssertThrows[IOException](reply.read([0u8]))
        @Expect(closed.kind == IOErrorKind.Closed && closed.transferred == 0)
        let ending = events.drain()
        @Assert(ending.size, 1)
        @Expect(ending[0].requestId == Some(initial[0].requestId.getOrThrow()))
        @Expect(match ((ending[0].kind, ending[0].outcome)) {
            case (BodyCompleted, Succeeded) => complete
            case (BodyCompleted, Discarded) => !complete
            case _ => false
        })
    }

    @TestCase
    func boundedDrainReportsExactlyOneFinalBodyOutcomeOnRelease(): Unit {
        for ((data, limit, complete) in [("data", 4, true), ("remaining", 3, false)]) {
            let events = NetworkEventBuffer()
            let route = AdmissionRoute([("HTTP/1.1 200 OK\r\nContent-Length: ${data.size}\r\n\r\n${data}", None)])
            let client = admissionClient(route, admissionPolicy(events))
            try {
                let reply = client.request(admissionUrl, Http1ClientRequest(HttpMethod("GET")))
                let started = events.drain()
                @Assert(started.size, 5)
                let requestId = started[0].requestId.getOrThrow()
                drainHttp1Body(reply.body, limit, IOOptions())
                @Expect(reply.body.bodyBytesRead, limit)
                @Expect(reply.body.isComplete == complete)
                @Expect(client.requestSnapshot().getOrThrow().activeRequests, 1)
                let result = reply.release()
                @Expect(result == (if (complete) { Http1Release.Reusable } else { Http1Release.Discarded }))
                reply.close()
                @Expect(reply.isClosed() && client.requestSnapshot().getOrThrow().activeRequests == 0)
                let tail = events.drain()
                @Assert(tail.size, 1)
                @Expect(tail[0].requestId == Some(requestId))
                @Expect(match ((tail[0].kind, tail[0].outcome)) {
                    case (BodyCompleted, Succeeded) => complete
                    case (BodyCompleted, Discarded) => !complete
                    case _ => false
                })
            } finally { client.close() }
        }
    }
    /* One lease spans a redirect hop and a retry: three physical attempts, one
     * logical request identity, one grant until the final response is out. */
    @TestCase
    func oneLeaseSpansARedirectHopAndARetryAndReturnsOnFinalRelease(): Unit {
        let events = NetworkEventBuffer()
        let route = AdmissionRoute([
            ("HTTP/1.1 302 Found\r\nLocation: /next\r\nContent-Length: 0\r\n${admissionClosed}\r\n", None),
            ("", Some(NetworkIOException(NetworkPhase.TcpConnect, NetworkErrorCode.ConnectRefused,
                IOErrorKind.Other, 0))),
            ("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n", None)])
        let client = admissionClient(route, admissionPolicy(events))
        try {
            let request = Http1ClientRequest(HttpMethod("GET"))
            let response = client.requestFollowingRedirects(admissionUrl, request,
                retry: Some(HttpRetryPolicy(maximumAttempts: 2)))
            let started = client.requestSnapshot().getOrThrow()
            @Expect(started.activeRequests == 1 && started.owners == 1)
            @Expect(started.rejectedRequests == 0 && !started.isSealed)
            /* Redirect hop, refused dial, retried final exchange. */
            @Expect(route.dials.size == 3)
            let seen = events.drain()
            @Assert(seen.size, 9)
            let id = seen[0].requestId.getOrThrow()
            @Expect(seen.all({ e => e.requestId == Some(id) }))
            @Expect(match (seen[0].kind) { case RequestStarted => true; case _ => false })
            for (i in [1, 3, 5]) {
                @Expect(match ((seen[i].kind, seen[i + 1].kind)) {
                    case (AttemptStarted, AttemptCompleted) => true
                    case _ => false
                })
                @Expect(seen[i].attemptId.isSome() && seen[i].attemptId == seen[i + 1].attemptId)
            }
            @Expect(seen[1].attemptId != seen[3].attemptId && seen[3].attemptId != seen[5].attemptId &&
                seen[1].attemptId != seen[5].attemptId)
            @Expect(match ((seen[7].kind, seen[8].kind)) {
                case (RequestCompleted, BodyStarted) => true
                case _ => false
            })
            /* Releasing the delivered response returns the one quota. */
            @Expect(response.release() == Http1Release.Reusable)
            let done = client.requestSnapshot().getOrThrow()
            @Expect(done.activeRequests == 0 && done.owners == 0 && done.queuedRequests == 0)
            let tail = events.drain()
            @Assert(tail.size, 1)
            @Expect(tail[0].requestId == Some(id))
            @Expect(match (tail[0].kind) { case BodyCompleted => true; case _ => false })
            /* A repeat release is refused by the response, not the ledger. */
            let _ = @AssertThrows[IllegalStateException](response.release())
            @Expect(client.requestSnapshot().getOrThrow().activeRequests == 0)
        } finally { client.close() }
    }

    /* `requestAttempt` returns the SSE-visible failure value; that value must
     * release the quota, and the original error identity must survive. */
    @TestCase
    func requestAttemptFailureValueReleasesTheQuotaAndKeepsItsIdentity(): Unit {
        let events = NetworkEventBuffer()
        let refusal = NetworkIOException(NetworkPhase.TcpConnect, NetworkErrorCode.ConnectRefused,
            IOErrorKind.Other, 0)
        let route = AdmissionRoute([("", Some(refusal))])
        let client = admissionClient(route, admissionPolicy(events))
        try {
            let attempt = client.requestAttempt(HttpOrigin.parse(admissionUrl), Http1ClientRequest(HttpMethod("GET")))
            let failure = match (attempt) {
                case Http1RequestAttempt.Failed(error, _) => error
                case Http1RequestAttempt.Response(_) => throw IllegalStateException("the dial was scripted to fail")
            }
            @Expect(refEq(failure, refusal))
            let after = client.requestSnapshot().getOrThrow()
            @Expect(after.activeRequests == 0 && after.owners == 0)
            let seen = events.drain()
            @Assert(seen.size, 4)
            @Expect(match ((seen[3].kind, seen[3].outcome)) {
                case (RequestCompleted, Failed) => true
                case _ => false
            })
        } finally { client.close() }
    }

    /* A failed call leaves no row of its own; a response that is still held
     * keeps its row across that failure until it is released. */
    @TestCase
    func aFailedCallLeavesNoRowWhileAHeldResponseKeepsItsOwn(): Unit {
        let events = NetworkEventBuffer()
        let route = AdmissionRoute([
            ("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n${admissionClosed}\r\n", None),
            ("", Some(IOException(IOErrorKind.TimedOut, 0))),
            ("HTTP/1.1 204 No Content\r\n${admissionClosed}\r\n", None)])
        let client = admissionClient(route, admissionPolicy(events))
        try {
            let held = client.request(admissionUrl, Http1ClientRequest(HttpMethod("GET")))
            @Expect(client.requestSnapshot().getOrThrow().highWaterRequests == 1)
            let failure = @AssertThrows[IOException](client.request(admissionUrl,
                Http1ClientRequest(HttpMethod("GET"))))
            @Expect(failure.kind == IOErrorKind.TimedOut)
            /* Only the held response's row remains. */
            let mid = client.requestSnapshot().getOrThrow()
            @Expect(mid.activeRequests == 1 && mid.owners == 1)
            @Expect(route.dials.size == 2)
            @Expect(held.release() == Http1Release.Discarded)
            @Expect(client.requestSnapshot().getOrThrow().activeRequests == 0)
            let next = client.request(admissionUrl, Http1ClientRequest(HttpMethod("GET")))
            @Expect(next.head.status == 204)
            @Expect(next.release() == Http1Release.Discarded)
            @Expect(client.requestSnapshot().getOrThrow().activeRequests == 0)
        } finally { client.close() }
    }

    /* Exhausted request quota with no queueing allowance is refused with the
     * existing busy classification and counted; it never dials. */
    @TestCase
    func exhaustedQuotaIsRefusedWithoutQueueingAndCounted(): Unit {
        let events = NetworkEventBuffer()
        let route = AdmissionRoute([
            ("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n${admissionClosed}\r\n", None),
            ("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n${admissionClosed}\r\n", None)])
        let capacity = HttpRequestPolicy(maximumRequests: 1, maximumRequestsPerOrigin: 1, maximumOwners: 1,
            maximumWaiters: 0, observer: Some(NetworkObserver(events)))
        let policy = Http1PoolPolicy(capacity, base: Http1PoolPolicy(maximumConnections: 4,
            maximumConnectionsPerOrigin: 4, maximumIdleConnections: 4, maximumWaiters: 4))
        let client = HttpClient(HttpRoute(route), poolPolicy: Some(policy))
        try {
            let held = client.request(admissionUrl, Http1ClientRequest(HttpMethod("GET")))
            @Expect(client.requestSnapshot().getOrThrow().activeRequests == 1)
            let _ = events.drain()
            let invalid = @AssertThrows[HttpAssemblyException](client.request("https://example.test/",
                Http1ClientRequest(HttpMethod("GET"))))
            @Expect(match (invalid.code) { case SecureRouteUnavailable => true; case _ => false })
            @Expect(events.drain().isEmpty())
            let refused = @AssertThrows[IOException](client.request(admissionUrl,
                Http1ClientRequest(HttpMethod("GET"))))
            @Expect(refused.kind == IOErrorKind.Busy && refused.transferred == 0)
            @Expect(route.dials.size == 1)
            @Expect(client.requestSnapshot().getOrThrow().rejectedRequests == 1)
            /* Owner rows are separate from the request count. */
            @Expect(client.requestSnapshot().getOrThrow().owners == 1)
            @Expect(held.release() == Http1Release.Discarded)
            @Expect(client.requestSnapshot().getOrThrow().activeRequests == 0)
            let next = client.request(admissionUrl, Http1ClientRequest(HttpMethod("GET")))
            @Expect(next.release() == Http1Release.Discarded)
        } finally { client.close() }
    }

    /* A sealed client grants no new logical quota, reports it, and does not take
     * back a response that is still held. */
    @TestCase
    func sealingStopsNewGrantsWithoutRevokingAHeldResponse(): Unit {
        let events = NetworkEventBuffer()
        let route = AdmissionRoute([("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok", None)])
        let client = admissionClient(route, admissionPolicy(events))
        try {
            let held = client.request(admissionUrl, Http1ClientRequest(HttpMethod("GET")))
            client.retire()
            let sealed = client.requestSnapshot().getOrThrow()
            @Expect(sealed.isSealed && sealed.activeRequests == 1)
            let refused = @AssertThrows[IOException](client.request(admissionUrl,
                Http1ClientRequest(HttpMethod("GET"))))
            @Expect(refused.kind == IOErrorKind.Closed)
            @Expect(held.release() == Http1Release.Discarded)
            @Expect(client.requestSnapshot().getOrThrow().activeRequests == 0)
        } finally { client.close() }
    }

    @TestCase
    func firstDeadlineSampleCannotReenterBeforeLogicalAdmission(): Unit {
        let time = ReentrantEntryClock()
        let route = AdmissionRoute([("HTTP/1.1 204 No Content\r\n\r\n", None)], clock: time)
        let events = NetworkEventBuffer()
        let client = admissionClient(route, admissionPolicy(events, maximumRequests: 1))
        let request = Http1ClientRequest(HttpMethod("GET"))
        time.sample = Some({ => client.request(admissionUrl, request).close() })
        try {
            let expired = IOOptions(deadline: Some(time.time.now()))
            let failure = @AssertThrows[IOException](client.request(admissionUrl, request, options: expired))
            @Expect(failure.kind, IOErrorKind.TimedOut)
            @Expect(time.refused && route.dials.isEmpty() && events.drain().isEmpty())
            client.request(admissionUrl, request).close()
            @Expect(client.requestSnapshot().getOrThrow().activeRequests, 0)
        } finally { client.close() }
    }

    @TestCase
    func aDialCannotQueueBehindItsOwnLogicalRequest(): Unit {
        let route = AdmissionRoute([("HTTP/1.1 204 No Content\r\n\r\n", None)])
        let client = admissionClient(route, admissionPolicy(NetworkEventBuffer(), maximumRequests: 1))
        let request = Http1ClientRequest(HttpMethod("GET"))
        let guard = ArrayList<Bool>()
        route.beforeDial = { =>
            try { let _ = client.request(admissionUrl, request) }
            catch (_: IllegalStateException) { guard.add(true) }
        }
        try {
            let response = client.request(admissionUrl, request)
            @Expect(guard.size, 1)
            @Expect(client.requestSnapshot().getOrThrow().queuedRequests, 0)
            let _ = response.release()
            @Expect(client.requestSnapshot().getOrThrow().activeRequests, 0)
        } finally { client.close() }
    }

    @TestCase
    func nestedBodyEventPreservesTheOuterObserverGuard(): Unit {
        let route = AdmissionRoute([("HTTP/1.1 204 No Content\r\n${admissionClosed}\r\n", None),
            ("HTTP/1.1 204 No Content\r\n\r\n", None)])
        let sink = NestedAdmissionEvents()
        let client = admissionClient(route, admissionPolicy(sink, maximumRequests: 2))
        let request = Http1ClientRequest(HttpMethod("GET"))
        try {
            let held = client.request(admissionUrl, request)
            sink.nested = Some({ =>
                held.close()
                try { let _ = client.request(admissionUrl, request) }
                catch (_: IllegalStateException) { sink.denied = true }
            })
            client.request(admissionUrl, request).close()
            @Expect(sink.denied && sink.starts == 2)
            @Expect(client.requestSnapshot().getOrThrow().activeRequests, 0)
        } finally { client.close() }
    }

    @TestCase
    func observerFailuresCannotBreakTheOneReturn(): Unit {
        let route = AdmissionRoute([("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n", None)])
        let observer = ThrowingAdmissionEvents()
        let client = HttpClient(HttpRoute(route), poolPolicy: Some(admissionPolicy(observer)))
        observer.inspect = { => client.requestSnapshot().getOrThrow().activeRequests }
        try {
            let response = client.request(admissionUrl, Http1ClientRequest(HttpMethod("GET")))
            @Expect(response.head.status == 200)
            @Expect(response.release() == Http1Release.Reusable)
            @Expect(client.requestSnapshot().getOrThrow().activeRequests == 0)
            @Expect(observer.active.toArray(), [0, 1, 1, 1, 1, 0])
        } finally { client.close() }
    }
}

@When[test]
private class NestedAdmissionEvents <: NetworkEventSink {
    var starts = 0
    var denied = false
    var nested: ?() -> Unit = None
    public func emit(event: NetworkEvent): Unit {
        if (let NetworkEventKind.RequestStarted <- event.kind) { starts++ }
        if (let NetworkEventKind.AttemptStarted <- event.kind && let Some(action) <- nested) {
            nested = None
            action()
        }
    }
}

@When[test]
private class ThrowingAdmissionEvents <: NetworkEventSink {
    let active = ArrayList<Int64>()
    var inspect: () -> Int64 = { => throw IllegalStateException("no client") }
    public func emit(_: NetworkEvent): Unit {
        active.add(inspect())
        throw IllegalStateException("observer must not change results")
    }
}
