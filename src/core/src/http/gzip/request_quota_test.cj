/*
 * D-037 logical request admission through the gzip client.
 *
 * Reference: Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/gzip/native_test.cj (`dataAdmissionUsesSameRequestTimeoutAndParentCancellationBeforeSend`,
 * `http1UnreadWideBodyAbandonsConnectionWithoutDrainingUnboundedInput`), Apache-2.0,
 * and the Oros D-037 complete-request ledger.
 *
 * Changed for Oros: the admitted resource is the complete HTTP request the
 * decoder wrapper sends, not a global managed-buffer reservation. These cases
 * pin the boundary the previous disposition left open: a gzip GET this client
 * cannot admit never dials and counts as one refusal, a cancelled waiter sends
 * nothing and leaves no registration, and an unverified wide body returns its
 * row by aborting instead of draining the declared length.
 */

package oros.http.gzip

@When[test]
import oros.bytes.{ByteBuffer, ByteView}
@When[test]
import oros.concurrent.{CancellationSource, spawnScoped}
@When[test]
import oros.http.{Http1ClientRequest, Http1PoolPolicy, Http1Release, HttpAdmissionGroup, HttpClient,
    HttpConnectionAssembly, HttpDuplex, HttpBufferBudget, HttpMethod, HttpOrigin, HttpRequestPolicy, HttpRoute}
@When[test]
import oros.io.{DirectReader, DirectResource, DirectWriter, IOErrorKind, IOException, IOOptions}
@When[test]
import oros.testing.ManualClock
@When[test]
import oros.time.{Clock, MonotonicInstant, WakeToken}
@When[test]
import std.sync.{AtomicBool, Monitor}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

/* A clock whose only use here is registering a waiter's stop check, so the
 * test can observe queue registration deterministically. */
@When[test]
private class GzipQuotaClock <: Clock {
    let time = ManualClock()
    private let gate = Monitor()
    private var registrations = 0

    public func now(): MonotonicInstant { time.now() }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        let alarm = time.scheduleWake(at, onDue)
        synchronized(gate) { registrations++; gate.notifyAll() }
        alarm
    }

    func awaitRegistrations(count: Int64): Unit {
        synchronized(gate) { while (registrations < count) { gate.wait() } }
    }
}

/* One scripted HTTP/1.1 exchange. `declared` may exceed the bytes actually
 * offered, which is how an unbounded wide body is represented without
 * allocating it. */
@When[test]
private class GzipQuotaWire <: DirectReader & DirectWriter & DirectResource & HttpConnectionAssembly {
    private let clockTime: GzipQuotaClock
    private let head: Array<Byte>
    private let body: Array<Byte>
    private let requests = ByteBuffer()
    private var headSent = false
    private var bodyOffset: Int64 = 0
    private var retired = false
    var dials = 0
    var reads = 0
    var closes = 0
    var aborts = 0
    var onAbort: () -> Unit = { => () }

    init(time: GzipQuotaClock, status: String, fields: Array<(String, String)>, body: Array<Byte>) {
        clockTime = time
        let text = (status + "\r\n" + gzipQuotaFields(fields) + "Connection: close\r\n\r\n").toArray()
        head = text
        this.body = body
    }

    public prop clock: Clock { get() { clockTime } }

    /* Bytes of the message this fixture has already handed out. A drain would
     * move it; an abort leaves it untouched. */
    prop consumedBytes: Int64 { get() { (if (headSent) { head.size } else { 0 }) + bodyOffset } }

    func requestText(): String { String.fromUtf8(requests.toArray()) }

    public func assemble(_: HttpOrigin, options!: IOOptions): HttpDuplex {
        options.checkActive(clockTime)
        dials++
        HttpDuplex(this, this, this)
    }

    public func read(destination: Array<Byte>, options!: IOOptions): Int64 {
        options.checkActive(clockTime)
        reads++
        let source = if (!headSent) { head } else { body }
        let offset = if (!headSent) { 0 } else { bodyOffset }
        let count = min(destination.size, source.size - offset)
        for (index in 0..count) { destination[index] = source[offset + index] }
        if (!headSent) { headSent = true } else { bodyOffset += count }
        count
    }

    public func write(source: ByteView, options!: IOOptions): Int64 {
        options.checkActive(clockTime)
        requests.append(source)
        source.size
    }

    /* Retirement is not a read: both entries must work after a caller stop. */
    public func close(options!: IOOptions): Unit {
        closes++
        retired = true
    }

    public func abort(): Unit {
        aborts++
        onAbort()
        retired = true
    }

    public func isClosed(): Bool { retired }
}

@When[test]
private func gzipQuotaFields(fields: Array<(String, String)>): String {
    var text = ""
    for (field in fields) { text = text + field[0] + ": " + field[1] + "\r\n" }
    text
}

@When[test]
private class GzipQuotaRoute <: HttpConnectionAssembly {
    let timing: GzipQuotaClock
    private let wires: Array<GzipQuotaWire>

    init(wires: Array<GzipQuotaWire>, timing!: GzipQuotaClock = GzipQuotaClock()) {
        this.wires = wires
        this.timing = timing
    }

    public prop clock: Clock { get() { timing } }

    public func assemble(origin: HttpOrigin, options!: IOOptions): HttpDuplex {
        options.checkActive(timing)
        for (wire in wires) {
            if (wire.dials == 0 && !wire.isClosed()) { return wire.assemble(origin, options: options) }
        }
        throw IllegalStateException("unexpected extra gzip HTTP dial")
    }
}

@When[test]
private func gzipQuotaClient(route: GzipQuotaRoute, maximumWaiters!: Int64 = 0): HttpClient {
    let capacity = HttpRequestPolicy(maximumRequests: 1, maximumRequestsPerOrigin: 1, maximumOwners: 1,
        maximumWaiters: maximumWaiters)
    let physical = Http1PoolPolicy(maximumConnections: 4, maximumConnectionsPerOrigin: 4,
        maximumIdleConnections: 0, maximumWaiters: 4)
    HttpClient(HttpRoute(route), poolPolicy: Some(Http1PoolPolicy(capacity, base: physical)))
}

/* One member decoding to "hello gzip"; verified against CPython zlib. */
@When[test]
private let gzipQuotaMember: Array<Byte> = [
    0x1fu8, 0x8bu8, 0x08u8, 0x00u8, 0x00u8, 0x00u8, 0x00u8, 0x00u8, 0x00u8, 0xffu8,
    0xcbu8, 0x48u8, 0xcdu8, 0xc9u8, 0xc9u8, 0x57u8, 0x48u8, 0xafu8, 0xcau8, 0x2cu8,
    0x00u8, 0x00u8, 0x19u8, 0x6au8, 0xd2u8, 0xdfu8, 0x0au8, 0x00u8, 0x00u8, 0x00u8
]

@When[test]
private func gzipQuotaMemberWire(time: GzipQuotaClock): GzipQuotaWire {
    GzipQuotaWire(time, "HTTP/1.1 200 OK",
        [("Content-Encoding", "gzip"), ("Content-Length", gzipQuotaMember.size.toString())], gzipQuotaMember)
}

@When[test]
@Test
class GzipRequestQuotaTest {
    private let url = "http://example.test/resource"
    private let request = Http1ClientRequest(HttpMethod("GET"))

    @TestCase
    func dataAdmissionUsesSameRequestTimeoutAndParentCancellationBeforeSend(): Unit {
        for (cancel in [false, true]) {
            let wire = gzipQuotaMemberWire(GzipQuotaClock())
            let route = GzipQuotaRoute([wire])
            let client = gzipQuotaClient(route)
            let bytes = GzipLimits().maximumRetainedBytes
            let budget = HttpBufferBudget(bytes, maximumWaiters: 1)
            let held = budget.reserve(bytes, route.clock)
            let gzip = GzipClient(client, buffers: Some(budget))
            let stop = CancellationSource()
            let options = IOOptions(token: stop.token, deadline: Some(route.clock.now() + Duration.second))
            try {
                let sending = spawnScoped { @AssertThrows[IOException](gzip.request(url, request, options: options)) }
                route.timing.awaitRegistrations(1)
                @Expect(budget.snapshot().waiting == 1 && client.requestSnapshot().getOrThrow().activeRequests == 0)
                if (cancel) { stop.cancel() } else { route.timing.time.advance(Duration.second) }
                let failure = sending.await()
                @Expect(failure.kind, if (cancel) { IOErrorKind.Cancelled } else { IOErrorKind.TimedOut })
                @Expect(failure.transferred == 0 && wire.dials == 0 && wire.requestText().isEmpty())
                @Expect(budget.snapshot().waiting == 0 && budget.snapshot().reservedBytes == bytes)
                @Expect(route.timing.time.pending, 0)
                held.close()
                let response = gzip.request(url, request)
                try {
                    @Expect(budget.snapshot().reservedBytes, bytes)
                    @Expect(String.fromUtf8(gzipQuotaDrain(response)), "hello gzip")
                    @Expect(budget.snapshot().reservedBytes, 0u64)
                } finally { response.close() }
            } finally { held.close(); budget.close(); client.close() }
        }
    }

    @TestCase
    func groupedH1GzipReservationStillQueuesBeforeSending(): Unit {
        let clock = GzipQuotaClock()
        let wire = gzipQuotaMemberWire(clock)
        let route = GzipQuotaRoute([wire], timing: clock)
        let client = gzipQuotaClient(route)
        let bytes = GzipLimits().maximumRetainedBytes
        let group = HttpAdmissionGroup(1)
        let budget = HttpBufferBudget(group, bytes, maximumWaiters: 1)
        let held = budget.reserve(bytes, route.clock)
        let gzip = GzipClient(client, buffers: Some(budget))
        try {
            let options = IOOptions(deadline: Some(route.clock.now() + Duration.minute))
            let sending = spawnScoped { gzip.request(url, request, options: options) }
            route.timing.awaitRegistrations(1)
            @Expect(budget.snapshot().waiting == 1 && group.snapshot().waiting == 1)
            @Expect(wire.dials == 0 && wire.requestText().isEmpty())
            held.close()
            let response = sending.await()
            try {
                @Expect(response.isDecoded)
                @Expect(budget.snapshot().reservedBytes == bytes && group.snapshot().waiting == 0)
                @Expect(String.fromUtf8(gzipQuotaDrain(response)), "hello gzip")
            } finally { response.close() }
            @Expect(budget.snapshot().reservedBytes, 0u64)
        } finally { held.close(); budget.close(); client.close() }
    }

    @TestCase
    func codingRejectionReturnsBytesBeforeTheTransportAbort(): Unit {
        let wire = GzipQuotaWire(GzipQuotaClock(), "HTTP/1.1 200 OK",
            [("Content-Encoding", "other"), ("Content-Length", "1")], [1u8])
        let route = GzipQuotaRoute([wire])
        let client = gzipQuotaClient(route)
        let bytes = GzipLimits().maximumRetainedBytes
        let budget = HttpBufferBudget(bytes)
        let reused = AtomicBool(false)
        wire.onAbort = { =>
            let lease = budget.reserve(bytes, route.clock)
            reused.store(true)
            lease.close()
        }
        try {
            let error = @AssertThrows[GzipException](GzipClient(client, buffers: Some(budget)).request(url, request))
            @Expect(error.code, GzipErrorCode.UnsupportedCoding)
            @Expect(reused.load() && wire.aborts == 1 && budget.snapshot().reservedBytes == 0u64)
        } finally { client.close() }
    }

    @TestCase
    func failedRequestAndUnverifiedCloseReleaseTheirContentCharge(): Unit {
        let wire = gzipQuotaMemberWire(GzipQuotaClock())
        let route = GzipQuotaRoute([wire])
        let client = gzipQuotaClient(route)
        let bytes = GzipLimits().maximumRetainedBytes
        let budget = HttpBufferBudget(bytes)
        let gzip = GzipClient(client, buffers: Some(budget))
        try {
            let response = gzip.request(url, request)
            @Expect(response.read([0u8]), 1)
            @Expect(budget.snapshot().reservedBytes, bytes)
            response.close()
            response.close()
            @Expect(budget.snapshot().reservedBytes, 0u64)
            client.close()
            @Expect(@AssertThrows[IOException](gzip.request(url, request)).kind, IOErrorKind.Closed)
            @Expect(budget.snapshot().reservedBytes == 0u64 && budget.snapshot().highWaterBytes == bytes)
        } finally { client.close() }
    }

    /* A held response owns the only row. The wrapped GET is refused with the
     * existing Busy classification before any dial, its offer is never sent,
     * and the refusal is counted once. */
    @TestCase
    func exhaustedQuotaRefusesTheGzipGetBeforeAnyDialAndNeverSendsTheOffer(): Unit {
        let heldWire = GzipQuotaWire(GzipQuotaClock(), "HTTP/1.1 200 OK", [("Content-Length", "0")], Array<Byte>())
        let streamWire = gzipQuotaMemberWire(GzipQuotaClock())
        let route = GzipQuotaRoute([heldWire, streamWire])
        let client = gzipQuotaClient(route)
        try {
            let held = client.request(url, Http1ClientRequest(HttpMethod("GET")))
            let failure = @AssertThrows[IOException](GzipClient(client).request(url, request))
            @Expect(failure.kind == IOErrorKind.Busy && failure.transferred == 0)
            @Expect(heldWire.dials, 1)
            @Expect(streamWire.dials, 0)
            @Expect(streamWire.requestText().isEmpty())
            let refused = client.requestSnapshot().getOrThrow()
            @Expect(refused.activeRequests == 1 && refused.owners == 1 && refused.queuedRequests == 0)
            @Expect(refused.rejectedRequests, 1)
            @Expect(held.release() == Http1Release.Discarded)
            @Expect(client.requestSnapshot().getOrThrow().activeRequests, 0)
        } finally { client.close() }
    }

    /* The caller's own budget is checked before admission: an expired or
     * cancelled request never dials, never sends the gzip offer, and leaves no
     * row, no queue registration and no refusal count behind. */
    @TestCase
    func stoppedRequestBeforeSendLeavesNoRowDialOrOffer(): Unit {
        let streamWire = gzipQuotaMemberWire(GzipQuotaClock())
        let route = GzipQuotaRoute([streamWire])
        let client = gzipQuotaClient(route, maximumWaiters: 4)
        try {
            let expired = IOOptions(deadline: Some(route.clock.now()))
            @Expect(@AssertThrows[IOException](GzipClient(client).request(url, request,
                options: expired)).kind, IOErrorKind.TimedOut)
            let stop = CancellationSource()
            stop.cancel()
            @Expect(@AssertThrows[IOException](GzipClient(client).request(url, request,
                options: IOOptions(token: stop.token))).kind, IOErrorKind.Cancelled)
            @Expect(streamWire.dials, 0)
            @Expect(streamWire.requestText().isEmpty())
            let snapshot = client.requestSnapshot().getOrThrow()
            @Expect(snapshot.activeRequests == 0 && snapshot.owners == 0 && snapshot.queuedRequests == 0)
            @Expect(snapshot.rejectedRequests, 0)
            @Expect(route.timing.time.pending, 0)
            /* The same client still admits a real request afterwards. */
            let response = GzipClient(client).request(url, request)
            try { @Expect(String.fromUtf8(gzipQuotaDrain(response)), "hello gzip") } finally { response.close() }
            @Expect(streamWire.dials, 1)
            @Expect(client.requestSnapshot().getOrThrow().activeRequests, 0)
        } finally { client.close() }
    }

    /* A partial plaintext read is not a release: the row stays charged while
     * bytes remain unverified. Finishing the verified member returns the row
     * exactly once, so the next request is admitted without an extra close. */
    @TestCase
    func partialReadKeepsTheRowAndVerifiedCompletionReturnsItExactlyOnce(): Unit {
        let first = gzipQuotaMemberWire(GzipQuotaClock())
        let second = gzipQuotaMemberWire(GzipQuotaClock())
        let route = GzipQuotaRoute([first, second])
        let client = gzipQuotaClient(route)
        try {
            let response = GzipClient(client, limits: GzipLimits(maximumReadBytes: 1)).request(url, request)
            @Expect(response.isDecoded)
            @Expect(response.read(Array<Byte>(1, repeat: 0u8)), 1)
            @Expect(!response.integrityVerified)
            let during = client.requestSnapshot().getOrThrow()
            @Expect(during.activeRequests == 1 && during.highWaterRequests == 1)
            @Expect(@AssertThrows[IOException](GzipClient(client).request(url, request)).kind, IOErrorKind.Busy)
            @Expect(client.requestSnapshot().getOrThrow().rejectedRequests, 1)
            @Expect(String.fromUtf8(gzipQuotaDrain(response)), "ello gzip")
            @Expect(response.integrityVerified)
            @Expect(client.requestSnapshot().getOrThrow().activeRequests, 0)
            response.close()
            let settled = client.requestSnapshot().getOrThrow()
            @Expect(settled.activeRequests == 0 && settled.rejectedRequests == 1)
            let next = GzipClient(client).request(url, request)
            try {
                @Expect(String.fromUtf8(gzipQuotaDrain(next)), "hello gzip")
                @Expect(client.requestSnapshot().getOrThrow().activeRequests, 0)
            } finally { next.close() }
            @Expect(first.dials, 1)
            @Expect(second.dials, 1)
        } finally { client.close() }
    }

    /* With one queue slot the wrapped GET waits in the ledger. Cancelling that
     * wait releases the registration without a dial or a charged row. */
    @TestCase
    func cancelledQuotaWaiterNeverSendsTheGzipGetAndLeavesNoRegistration(): Unit {
        let heldWire = GzipQuotaWire(GzipQuotaClock(), "HTTP/1.1 200 OK", [("Content-Length", "0")], Array<Byte>())
        let streamWire = gzipQuotaMemberWire(GzipQuotaClock())
        let route = GzipQuotaRoute([heldWire, streamWire])
        let client = gzipQuotaClient(route, maximumWaiters: 1)
        try {
            let held = client.request(url, Http1ClientRequest(HttpMethod("GET")))
            let stop = CancellationSource()
            let options = IOOptions(token: stop.token, deadline: Some(route.clock.now() + Duration.minute))
            let waiting = spawnScoped {
                try {
                    let _ = GzipClient(client).request(url, request, options: options)
                    throw IllegalStateException("A cancelled gzip quota waiter received a response")
                } catch (error: IOException) { error }
            }
            route.timing.awaitRegistrations(1)
            let queued = client.requestSnapshot().getOrThrow()
            @Expect(queued.activeRequests == 1 && queued.owners == 1 && queued.queuedRequests == 1)
            @Expect(queued.rejectedRequests, 0)
            @Expect(streamWire.dials, 0)
            stop.cancel()
            let failure = waiting.await()
            @Expect(failure.kind == IOErrorKind.Cancelled && failure.transferred == 0)
            let after = client.requestSnapshot().getOrThrow()
            @Expect(after.activeRequests == 1 && after.queuedRequests == 0 && after.rejectedRequests == 0)
            @Expect(route.timing.time.pending, 0)
            @Expect(streamWire.requestText().isEmpty())
            @Expect(held.release() == Http1Release.Discarded)
            @Expect(client.requestSnapshot().getOrThrow().activeRequests, 0)
        } finally { client.close() }
    }

    /* A wide body is never drained. Closing an unverified wrapper aborts
     * once without another read, returns the row, and a repeated close changes
     * none of it. */
    @TestCase
    func unverifiedWideGzipBodyAbortsWithoutDrainingAndReturnsTheOnlyRow(): Unit {
        let filler = Array<Byte>(64 * 1024, repeat: 0x7au8)
        let body = gzipQuotaJoin(gzipQuotaMember, filler)
        let wide = GzipQuotaWire(GzipQuotaClock(), "HTTP/1.1 200 OK",
            [("Content-Encoding", "gzip"), ("Content-Length", body.size.toString())], body)
        let route = GzipQuotaRoute([wide])
        let client = gzipQuotaClient(route)
        try {
            let response = GzipClient(client, limits: GzipLimits(maximumReadBytes: 1)).request(url, request)
            @Expect(response.read(Array<Byte>(1, repeat: 0u8)), 1)
            @Expect(!response.integrityVerified)
            @Expect(client.requestSnapshot().getOrThrow().activeRequests, 1)
            let reads = wide.reads
            let consumed = wide.consumedBytes
            @Expect(consumed < body.size)
            response.close()
            response.close()
            @Expect(wide.reads, reads)
            @Expect(wide.consumedBytes, consumed)
            @Expect(wide.aborts, 1)
            @Expect(wide.closes, 0)
            let done = client.requestSnapshot().getOrThrow()
            @Expect(done.activeRequests == 0 && done.owners == 0 && done.rejectedRequests == 0)
            @Expect(!done.isSealed)
        } finally { client.close() }
    }
}

@When[test]
private func gzipQuotaJoin(first: Array<Byte>, second: Array<Byte>): Array<Byte> {
    let result = Array<Byte>(first.size + second.size, repeat: 0u8)
    for (index in 0..first.size) { result[index] = first[index] }
    for (index in 0..second.size) { result[first.size + index] = second[index] }
    result
}

@When[test]
private func gzipQuotaPrefix(source: Array<Byte>, count: Int64): Array<Byte> {
    let result = Array<Byte>(count, repeat: 0u8)
    for (index in 0..count) { result[index] = source[index] }
    result
}

@When[test]
private func gzipQuotaDrain(response: GzipResponse): Array<Byte> {
    let result = ByteBuffer()
    let buffer = Array<Byte>(32, repeat: 0u8)
    while (true) {
        let count = response.read(buffer)
        if (count == 0) { return result.toArray() }
        result.append(ByteView(buffer.slice(0, count)))
    }
    throw IllegalStateException("gzip quota fixture body did not terminate")
}
