/*
 * D-037 logical request admission over SSE sessions.
 *
 * Reference: Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/sse/native_session_test.cj (`unadmittableBufferFailsWithoutWaiterOrRequest`,
 * `managedBufferAdmissionCancellationReleasesRealWaiterWithoutSending`,
 * `cancellationInterruptsBackoffWithoutAnotherSubmission`), Apache-2.0, and the
 * Oros D-037 complete-request ledger.
 *
 * Changed for Oros: the resource being admitted is the logical HTTP request
 * that carries the event stream, not Wirestack's managed decoder buffer. Each
 * `oneShot` response holds exactly one lease until the session is closed; every
 * EventSource resubmission takes a fresh lease and the previous response must
 * return its row before the backoff begins. These cases pin that boundary:
 * an SSE GET this client cannot admit never dials, a cancelled waiter sends
 * nothing, and a reconnect neither double-charges nor leaks the first row.
 */

package oros.http.sse

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.{CancellationSource, spawnScoped}
@When[test]
import oros.http.{Http1ClientRequest, Http1PoolPolicy, Http1Release, HttpAdmissionGroup, HttpClient,
    HttpConnectionAssembly, HttpDuplex, HttpMethod, HttpBufferBudget, HttpOrigin, HttpRequestPolicy, HttpRoute}
@When[test]
import oros.io.{DirectReader, DirectResource, DirectWriter, IOErrorKind, IOException, IOOptions}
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
private let quotaSseHead = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n"

/* Manual time plus a record of every registered wake, so the test can advance
 * to the exact reconnect instant instead of sleeping. */
@When[test]
private class QuotaClock <: Clock {
    let time = ManualClock()
    private let gate = Monitor()
    private let scheduled = ArrayList<MonotonicInstant>()

    public func now(): MonotonicInstant { time.now() }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        let alarm = time.scheduleWake(at, onDue)
        synchronized(gate) { scheduled.add(at); gate.notifyAll() }
        alarm
    }

    /* Waits until at least `count` wakes have been registered and returns the
     * most recent one. Registration is the only observable proof that a waiter
     * or a backoff really armed its timer. */
    func awaitScheduled(count: Int64): MonotonicInstant {
        let system = SystemClock()
        let limit = system.now() + 4 * Duration.second
        synchronized(gate) {
            while (scheduled.size < count) {
                let left = limit - system.now()
                if (left <= Duration.Zero) {
                    throw IllegalStateException("SSE quota fixture saw no clock registration")
                }
                let _ = gate.wait(timeout: left)
            }
            scheduled[scheduled.size - 1]
        }
    }
}

/* One scripted HTTP/1.1 exchange. Only the parts this suite hands back are
 * readable; the connection is close-marked so a release never reuses it. */
@When[test]
private class QuotaWire <: DirectReader & DirectWriter & DirectResource & HttpConnectionAssembly {
    let time: QuotaClock
    private let parts: Array<Array<Byte>>
    private var index = 0
    var dials = 0
    var closes = 0
    var aborts = 0
    private var retired = false

    init(parts: Array<String>, time: QuotaClock) {
        this.parts = Array(parts.size, { i => parts[i].toArray() })
        this.time = time
    }

    public prop clock: Clock { get() { time } }

    public func assemble(_: HttpOrigin, options!: IOOptions): HttpDuplex {
        options.checkActive(time)
        dials++
        HttpDuplex(this, this, this)
    }

    public func read(destination: Array<Byte>, options!: IOOptions): Int64 {
        options.checkActive(time)
        if (index >= parts.size) { return 0 }
        let bytes = parts[index]
        if (bytes.size > destination.size) { throw IllegalStateException("SSE quota fixture short read window") }
        for (offset in 0..bytes.size) { destination[offset] = bytes[offset] }
        index++
        bytes.size
    }

    public func write(source: ByteView, options!: IOOptions): Int64 {
        options.checkActive(time)
        source.size
    }

    /* Close and abort are resource retirement, not reads: they must still work
     * after the caller's stop has already won. */
    public func close(options!: IOOptions): Unit {
        closes++
        retired = true
    }

    public func abort(): Unit {
        aborts++
        retired = true
    }

    public func isClosed(): Bool { retired }
}

@When[test]
private class QuotaRoute <: HttpConnectionAssembly {
    let timing = QuotaClock()
    private let wires = ArrayList<QuotaWire>()
    var dials = 0

    public prop clock: Clock { get() { timing } }

    func add(parts: Array<String>): QuotaWire {
        let wire = QuotaWire(parts, timing)
        wires.add(wire)
        wire
    }

    public func assemble(origin: HttpOrigin, options!: IOOptions): HttpDuplex {
        if (dials >= wires.size) { throw IllegalStateException("unexpected extra SSE HTTP dial") }
        let wire = wires[dials]
        dials++
        wire.assemble(origin, options: options)
    }
}

@When[test]
private func quotaClient(route: QuotaRoute, maximumWaiters!: Int64 = 0): HttpClient {
    let capacity = HttpRequestPolicy(maximumRequests: 1, maximumRequestsPerOrigin: 1, maximumOwners: 1,
        maximumWaiters: maximumWaiters)
    let physical = Http1PoolPolicy(maximumConnections: 4, maximumConnectionsPerOrigin: 4,
        maximumIdleConnections: 0, maximumWaiters: 4)
    HttpClient(HttpRoute(route), poolPolicy: Some(Http1PoolPolicy(capacity, base: physical)))
}

@When[test]
private func quotaSseBody(text: String): Array<String> {
    [quotaSseHead + "Content-Length: ${text.size}\r\n\r\n", text]
}

@When[test]
@Test
class SseRequestQuotaTest {
    private let url = "http://example.test/events"
    private let request = Http1ClientRequest(HttpMethod("GET"))

    @TestCase
    func unadmittableBufferFailsWithoutWaiterOrRequest(): Unit {
        let route = QuotaRoute()
        let client = quotaClient(route)
        let budget = HttpBufferBudget(8u64 * 1024u64 * 1024u64, maximumWaiters: 1)
        try {
            for (bytes in [0u64, UInt64.Max]) {
                let _ = @AssertThrows[IllegalArgumentException](budget.reserve(bytes, route.clock))
            }
            let tiny = HttpBufferBudget(SseLimits().maximumRetainedBytes, maximumWaiters: 1)
            let session = SseSession.oneShot(client, url, request, policy: SseSessionPolicy(tiny), readBufferBytes: 1)
            let _ = @AssertThrows[IllegalArgumentException](session.receive())
            @Expect(session.isClosed() && route.dials == 0)
            @Expect(budget.snapshot().reservedBytes == 0u64 && budget.snapshot().waiting == 0)
            @Expect(tiny.snapshot().reservedBytes == 0u64 && tiny.snapshot().waiting == 0)
        } finally { client.close() }
    }

    @TestCase
    func managedBufferAdmissionCancellationReleasesRealWaiterWithoutSending(): Unit {
        for (localClose in [false, true]) {
            let route = QuotaRoute()
            let client = quotaClient(route)
            let budget = HttpBufferBudget(8u64 * 1024u64 * 1024u64, maximumWaiters: 1)
            let held = budget.reserve(6u64 * 1024u64 * 1024u64, route.clock)
            let stop = CancellationSource()
            let session = SseSession.eventSource(client, url, policy: SseSessionPolicy(budget),
                options: IOOptions(token: stop.token))
            try {
                let receiving = spawnScoped { @AssertThrows[IOException](session.receive()) }
                let _ = route.timing.awaitScheduled(1)
                @Expect(budget.snapshot().waiting == 1 && client.requestSnapshot().getOrThrow().activeRequests == 0)
                if (localClose) { session.close() } else { stop.cancel() }
                let failure = receiving.await()
                @Expect(failure.kind, if (localClose) { IOErrorKind.Closed } else { IOErrorKind.Cancelled })
                @Expect(failure.transferred == 0 && route.dials == 0 && route.timing.time.pending == 0)
                @Expect(budget.snapshot().waiting, 0)
                @Expect(budget.snapshot().reservedBytes, 6u64 * 1024u64 * 1024u64)
                held.close()
                held.close()
                @Expect(budget.snapshot().reservedBytes, 0u64)
            } finally { budget.close(); held.close(); session.close(); client.close() }
        }
    }

    @TestCase
    func groupedH1SseReservationStillQueuesBeforeOpeningRequest(): Unit {
        let route = QuotaRoute()
        let event = "data: one\n\n"
        let wire = route.add(quotaSseBody(event))
        let client = quotaClient(route)
        let bytes = SseLimits().maximumRetainedBytes + UInt64(event.size)
        let group = HttpAdmissionGroup(1)
        let budget = HttpBufferBudget(group, bytes, maximumWaiters: 1)
        let held = budget.reserve(bytes, route.clock)
        let options = IOOptions(deadline: Some(route.clock.now() + Duration.minute))
        let session = SseSession.oneShot(client, url, request, policy: SseSessionPolicy(budget),
            readBufferBytes: event.size, options: options)
        try {
            let receiving = spawnScoped { session.receive().getOrThrow() }
            let _ = route.timing.awaitScheduled(1)
            @Expect(budget.snapshot().waiting == 1 && group.snapshot().waiting == 1)
            @Expect(route.dials == 0 && wire.dials == 0)
            held.close()
            @Expect(receiving.await().data, "one")
            @Expect(budget.snapshot().reservedBytes == bytes && group.snapshot().waiting == 0)
            session.close()
            @Expect(budget.snapshot().reservedBytes, 0u64)
        } finally { held.close(); budget.close(); session.close(); client.close() }
    }

    /* A held response owns the only row. The SSE GET is refused with the
     * existing Busy classification, never dials, and is counted; releasing the
     * held response lets the very next session through. */
    @TestCase
    func exhaustedQuotaRefusesTheSseGetBeforeAnyDialAndRecyclesTheRow(): Unit {
        let route = QuotaRoute()
        let heldWire = route.add(["HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"])
        let streamWire = route.add(quotaSseBody("data: one\n\n"))
        let client = quotaClient(route)
        try {
            let held = client.request(url, Http1ClientRequest(HttpMethod("GET")))
            let blocked = SseSession.oneShot(client, url, request)
            try {
                let failure = @AssertThrows[IOException](blocked.receive())
                @Expect(failure.kind == IOErrorKind.Busy && failure.transferred == 0)
            } finally { blocked.close() }
            @Expect(route.dials, 1)
            @Expect(heldWire.dials, 1)
            @Expect(streamWire.dials, 0)
            let refused = client.requestSnapshot().getOrThrow()
            @Expect(refused.activeRequests == 1 && refused.owners == 1 && refused.queuedRequests == 0)
            @Expect(refused.rejectedRequests, 1)
            @Expect(held.release() == Http1Release.Discarded)
            @Expect(client.requestSnapshot().getOrThrow().activeRequests, 0)
            let admitted = SseSession.oneShot(client, url, request)
            try {
                @Expect(admitted.receive().getOrThrow().data, "one")
                @Expect(client.requestSnapshot().getOrThrow().activeRequests, 1)
            } finally { admitted.close() }
            @Expect(client.requestSnapshot().getOrThrow().activeRequests, 0)
            @Expect(streamWire.dials, 1)
        } finally { client.close() }
    }

    /* With one queue slot the second SSE GET waits in the ledger. Cancelling
     * that wait releases the registration without a dial or a charged row;
     * the same client then admits a real session once the row comes back. */
    @TestCase
    func cancelledQuotaWaiterNeverSendsTheSseGetAndLeavesNoRegistration(): Unit {
        let route = QuotaRoute()
        let heldWire = route.add(["HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"])
        let streamWire = route.add(quotaSseBody("data: one\n\n"))
        let client = quotaClient(route, maximumWaiters: 1)
        try {
            let held = client.request(url, Http1ClientRequest(HttpMethod("GET")))
            let stop = CancellationSource()
            let options = IOOptions(token: stop.token, deadline: Some(route.clock.now() + Duration.minute))
            let session = SseSession.oneShot(client, url, request, options: options)
            let receiving = spawnScoped {
                try {
                    let _ = session.receive()
                    throw IllegalStateException("A cancelled SSE quota waiter received an event")
                } catch (error: IOException) { error }
            }
            let _ = route.timing.awaitScheduled(1)
            let waiting = client.requestSnapshot().getOrThrow()
            @Expect(waiting.activeRequests == 1 && waiting.owners == 1 && waiting.queuedRequests == 1)
            @Expect(waiting.rejectedRequests, 0)
            @Expect(route.dials, 1)
            stop.cancel()
            let failure = receiving.await()
            @Expect(failure.kind == IOErrorKind.Cancelled && failure.transferred == 0)
            let after = client.requestSnapshot().getOrThrow()
            @Expect(after.activeRequests == 1 && after.queuedRequests == 0 && after.rejectedRequests == 0)
            @Expect(route.timing.time.pending, 0)
            @Expect(streamWire.dials, 0)
            @Expect(held.release() == Http1Release.Discarded)
            @Expect(client.requestSnapshot().getOrThrow().activeRequests, 0)
            let admitted = SseSession.oneShot(client, url, request)
            try { @Expect(admitted.receive().getOrThrow().data, "one") } finally { admitted.close() }
            @Expect(client.requestSnapshot().getOrThrow().activeRequests, 0)
            @Expect(route.dials, 2)
            @Expect(heldWire.dials, 1)
            @Expect(streamWire.dials, 1)
        } finally { client.close() }
    }

    /* A response that fails SSE validation still returns its row: the failed
     * exchange is retired and the next session is admitted without a leak. */
    @TestCase
    func failedResponseValidationReturnsItsRowToTheLedger(): Unit {
        let route = QuotaRoute()
        let plain = route.add(["HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nConnection: close\r\n" +
            "Content-Length: 2\r\n\r\nok"])
        let streamWire = route.add(quotaSseBody("data: one\n\n"))
        let client = quotaClient(route)
        try {
            let budget = HttpBufferBudget(SseLimits().maximumRetainedBytes + 1u64)
            let session = SseSession.oneShot(client, url, request, policy: SseSessionPolicy(budget), readBufferBytes: 1)
            @Expect(budget.snapshot().highWaterBytes, 0u64)
            let failure = @AssertThrows[SseException](session.receive())
            @Expect(budget.snapshot().reservedBytes == 0u64 && budget.snapshot().highWaterBytes > 0u64)
            @Expect(failure.code, SseErrorCode.InvalidResponse)
            @Expect(client.requestSnapshot().getOrThrow().activeRequests, 0)
            @Expect(plain.dials, 1)
            let admitted = SseSession.oneShot(client, url, request)
            try {
                @Expect(admitted.receive().getOrThrow().data, "one")
                @Expect(client.requestSnapshot().getOrThrow().activeRequests, 1)
            } finally { admitted.close() }
            @Expect(client.requestSnapshot().getOrThrow().activeRequests, 0)
            @Expect(streamWire.dials, 1)
        } finally { client.close() }
    }

    /* Delivery is not release: while the session is open its row stays charged,
     * so a second session is refused; closing returns the row and the next
     * session is admitted. */
    @TestCase
    func deliveredEventKeepsItsOnlyRowUntilTheSessionIsClosed(): Unit {
        let route = QuotaRoute()
        let first = route.add(quotaSseBody("data: one\n\n"))
        let second = route.add(quotaSseBody("data: two\n\n"))
        let client = quotaClient(route)
        try {
            let session = SseSession.oneShot(client, url, request)
            @Expect(session.receive().getOrThrow().data, "one")
            let during = client.requestSnapshot().getOrThrow()
            @Expect(during.activeRequests == 1 && during.highWaterRequests == 1)
            let other = SseSession.oneShot(client, url, request)
            try {
                @Expect(@AssertThrows[IOException](other.receive()).kind, IOErrorKind.Busy)
            } finally { other.close() }
            @Expect(client.requestSnapshot().getOrThrow().rejectedRequests, 1)
            @Expect(route.dials, 1)
            session.close()
            @Expect(client.requestSnapshot().getOrThrow().activeRequests, 0)
            let next = SseSession.oneShot(client, url, request)
            try {
                @Expect(next.receive().getOrThrow().data, "two")
                @Expect(client.requestSnapshot().getOrThrow().activeRequests, 1)
            } finally { next.close() }
            @Expect(client.requestSnapshot().getOrThrow().activeRequests, 0)
            @Expect(first.dials, 1)
            @Expect(second.dials, 1)
        } finally { client.close() }
    }

    /* The first response is retired and its row returned before the backoff
     * alarm exists, so cancelling that backoff leaves nothing charged; the same
     * client admits the resumed session afterwards. */
    @TestCase
    func reconnectReturnsItsRowBeforeBackoffSoCancellationLeavesNoneAndRecoverySucceeds(): Unit {
        let route = QuotaRoute()
        let empty = route.add([quotaSseHead + "Content-Length: 0\r\n\r\n"])
        let streamWire = route.add(quotaSseBody("data: two\n\n"))
        let client = quotaClient(route)
        let policy = SseSessionPolicy(maximumReconnects: 1, initialRetryDelay: 10 * Duration.millisecond,
            minimumRetryDelay: 10 * Duration.millisecond, maximumRetryDelay: 10 * Duration.millisecond,
            jitterPermille: 0)
        let stop = CancellationSource()
        let bytes = SseLimits().maximumRetainedBytes + 16384u64
        let budget = HttpBufferBudget(bytes)
        let session = SseSession.eventSource(client, url, policy: SseSessionPolicy(budget, base: policy),
            options: IOOptions(token: stop.token))
        let reading = spawnScoped {
            try {
                let _ = session.receive()
                throw IllegalStateException("A cancelled SSE backoff produced an event")
            } catch (error: IOException) { error }
        }
        try {
            let due = route.timing.awaitScheduled(2)
            @Expect(due - route.clock.now(), policy.initialRetryDelay)
            @Expect(client.requestSnapshot().getOrThrow().activeRequests, 0)
            @Expect(budget.snapshot().reservedBytes, bytes)
            @Expect(empty.closes, 1)
            @Expect(route.dials, 1)
            stop.cancel()
            let failure = reading.await()
            @Expect(failure.kind == IOErrorKind.Cancelled && failure.transferred == 0)
            @Expect(client.requestSnapshot().getOrThrow().activeRequests, 0)
            @Expect(route.timing.time.pending, 0)
            @Expect(route.dials, 1)
        } finally { session.close() }
        @Expect(budget.snapshot().reservedBytes, 0u64)
        let resumed = SseSession.eventSource(client, url, policy: policy)
        try {
            @Expect(resumed.receive().getOrThrow().data, "two")
            @Expect(client.requestSnapshot().getOrThrow().activeRequests, 1)
        } finally { resumed.close() }
        @Expect(client.requestSnapshot().getOrThrow().activeRequests, 0)
        @Expect(streamWire.dials, 1)
        client.close()
    }

    /* A resubmission takes its own lease only after the previous row is back:
     * the peak stays at one even though the client allows exactly one request. */
    @TestCase
    func reconnectResubmissionStaysOneChargedRequestAtATime(): Unit {
        let route = QuotaRoute()
        let _ = route.add([quotaSseHead + "Content-Length: 0\r\n\r\n"])
        let _ = route.add(quotaSseBody("data: two\n\n"))
        let client = quotaClient(route)
        let policy = SseSessionPolicy(maximumReconnects: 1, initialRetryDelay: 10 * Duration.millisecond,
            minimumRetryDelay: 10 * Duration.millisecond, maximumRetryDelay: 10 * Duration.millisecond,
            jitterPermille: 0)
        let session = SseSession.eventSource(client, url, policy: policy)
        try {
            let reading = spawnScoped { session.receive().getOrThrow() }
            let due = route.timing.awaitScheduled(2)
            route.timing.time.advance(due - route.clock.now())
            let event = reading.await()
            @Expect(event.data, "two")
            @Expect(session.reconnectCount, 1)
            @Expect(route.dials, 2)
            let snapshot = client.requestSnapshot().getOrThrow()
            @Expect(snapshot.highWaterRequests, 1)
            @Expect(snapshot.activeRequests, 1)
            @Expect(snapshot.rejectedRequests, 0)
        } finally { session.close() }
        @Expect(client.requestSnapshot().getOrThrow().activeRequests, 0)
        @Expect(route.timing.time.pending, 0)
        client.close()
    }
}
