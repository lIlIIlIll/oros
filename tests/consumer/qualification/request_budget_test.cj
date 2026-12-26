/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/gzip/native_test.cj. The peer records every request and sends a whole
 * compressed member. No wall clock decides a deadline. */
package oros_dns_loopback

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.http.{Http1ClientRequest, Http1MessageBody, Http1PoolPolicy, HttpBufferBudget, HttpCleartextAssembly,
    HttpClient, HttpMethod, HttpRequestPolicy, HttpRoute}
import oros.http.gzip.{GzipClient, GzipLimits, GzipResponse}
import oros.io.{DirectBytesReader, IOErrorKind, IOException, IOOptions}
import oros.testing.ManualClock
import oros.time.{Clock, MonotonicInstant, WakeToken}
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.env.getVariable
import std.sync.{AtomicBool, SyncCounter}
import std.unittest.*
import std.unittest.testmacro.*

// Qualification stream observes a real EAGAIN, then resumes before the
// deadline is advanced. No managed pointer crosses the observation boundary.
foreign {
    func ol_test_stream_read_barrier_arm_point(point: Int32): Int32
    func ol_test_stream_read_barrier_wait(timeout: Int32): Int32
    func ol_test_stream_read_barrier_bytes(): Int64
    func ol_test_stream_read_barrier_resume(): Int32
}

private class RequestClock <: Clock {
    let time = ManualClock()
    let registered = SyncCounter(1)
    private let firstWake = AtomicBool(true)
    private let output = ThreadLocal<Array<Byte>>()

    public func now(): MonotonicInstant {
        // Only the decoding task may observe its own destination. The clock
        // advances exactly once, at a checkpoint after real output appears.
        if (let Some(bytes) <- output.get() && bytes[0] != 0xff) {
            output.set(None<Array<Byte>>)
            time.advance(400 * Duration.millisecond)
        }
        time.now()
    }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        let alarm = time.scheduleWake(at, onDue)
        if (firstWake.swap(false)) { registered.dec() }
        alarm
    }

    func expireOnOutput(bytes: Array<Byte>): Unit { output.set(Some(bytes)) }
}

private func withRequestClient(run: (HttpClient, RequestClock, String) -> Unit): Unit {
    let base = getVariable("OROS_BUDGET_URL") ?? throw IllegalStateException("Missing peer")
    let clock = RequestClock()
    let streams = LinuxStreamEngine(clock: clock)
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            spawnScoped {
                let route = HttpRoute(HttpCleartextAssembly(net))
                let client = HttpClient(route, poolPolicy: Some(Http1PoolPolicy(HttpRequestPolicy())))
                try { run(client, clock, base) } finally { client.close() }
            }.await()
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
}

private func recoverBudget(client: HttpClient, clock: RequestClock, base: String, budget: HttpBufferBudget): Unit {
    @Expect(budget.snapshot().reservedBytes == 0 && budget.snapshot().waiting == 0)
    @Expect(client.requestSnapshot().getOrThrow().activeRequests, 0)
    let reader = DirectBytesReader(ByteView("ok"))
    let body = Http1MessageBody.bounded(2, { => reader })
    let post = Http1ClientRequest(HttpMethod("POST"), body: Some(body))
    let response = GzipClient(client, buffers: Some(budget)).request(base + "/recover", post)
    try {
        clock.time.advance(10 * Duration.second)
        let bytes = [0u8, 0u8]
        @Expect(response.read(bytes), 2)
        @Expect(bytes, "ok".toArray())
        @Expect(response.read(bytes), 0)
    } finally { response.close() }
    @Expect(budget.snapshot().reservedBytes == 0 && clock.time.pending == 0)
}

@Test
func callerAndWrapperShareTheEarlierAdmissionDeadline(): Unit {
    for ((parent, cancel) in [(10, false), (1, false), (10, true)]) {
        withRequestClient { client, clock, base =>
            @AssertThrows[IllegalArgumentException](GzipClient(client, Duration.Zero))
            @AssertThrows[IllegalArgumentException](GzipClient(client, -1 * Duration.second))
            let bytes = GzipLimits().maximumRetainedBytes
            let budget = HttpBufferBudget(bytes, maximumWaiters: 1)
            let held = budget.reserve(bytes, clock)
            try {
                let gzip = GzipClient(client, 2 * Duration.second, buffers: Some(budget))
                let stop = CancellationSource()
                let options = IOOptions(token: stop.token, deadline: Some(clock.now() + parent * Duration.second))
                let request = Http1ClientRequest(HttpMethod("GET"))
                let waiting = spawnScoped {
                    @AssertThrows[IOException](gzip.request(base + "/forbidden", request, options: options))
                }
                clock.registered.waitUntilZero(timeout: 5 * Duration.second)
                @Expect(budget.snapshot().waiting == 1 && waiting.tryAwait().isNone())
                if (cancel) { stop.cancel() } else { clock.time.advance(min(parent, 2) * Duration.second) }
                let failure = waiting.await()
                @Expect(failure.kind, if (cancel) { IOErrorKind.Cancelled } else { IOErrorKind.TimedOut })
                @Expect(failure.transferred == 0 && client.requestSnapshot().getOrThrow().highWaterRequests == 0)
                @Expect(budget.snapshot().waiting == 0 && budget.snapshot().reservedBytes == bytes)
                @Expect(clock.time.pending, 0)
                held.close()
                recoverBudget(client, clock, base, budget)
            } finally { held.close(); budget.close() }
        }
    }
}

@Test
func networkReadSharesTheOriginalGzipDeadline(): Unit {
    withRequestClient { client, clock, base =>
        let budget = HttpBufferBudget(GzipLimits().maximumRetainedBytes)
        let gzip = GzipClient(client, Duration.second, buffers: Some(budget))
        let parent = IOOptions(deadline: Some(clock.now() + 10 * Duration.second))
        let response = gzip.request(base + "/stall", Http1ClientRequest(HttpMethod("GET")), options: parent)
        try {
            clock.time.advance(600 * Duration.millisecond)
            @Assert(unsafe { ol_test_stream_read_barrier_arm_point(2) }, 0)
            let reading = spawnScoped { @AssertThrows[IOException](response.read([0u8])) }
            try {
                @Assert(unsafe { ol_test_stream_read_barrier_wait(5000) }, 1)
                @Assert(unsafe { ol_test_stream_read_barrier_bytes() }, -11)
            } finally { @Assert(unsafe { ol_test_stream_read_barrier_resume() }, 0) }
            clock.time.advance(400 * Duration.millisecond)
            let failure = reading.await()
            @Expect(failure.kind == IOErrorKind.TimedOut && failure.transferred == 0)
            @Expect(response.encodedBytesRead == 10 && !response.integrityVerified)
            @Expect(clock.now() < parent.deadline.getOrThrow())
            recoverBudget(client, clock, base, budget)
        } finally { response.close(); budget.close() }
    }
}

private func expireBuffered(response: GzipResponse, clock: RequestClock): Unit {
    let first = [0u8]
    @Assert(response.read(first), 1)
    @Assert(first[0], b'a')
    @Assert(Some(response.encodedBytesRead), response.wireContentLength)
    let output = Array<Byte>(65536, repeat: 0xff)
    clock.expireOnOutput(output)
    let error = @AssertThrows[IOException](response.read(output))
    @Expect(error.kind, IOErrorKind.TimedOut)
    @Assert(error.transferred > 0 && error.transferred <= 512)
    @Expect(response.decodedBytes == error.transferred + 1 && !response.integrityVerified)
    @Expect(output[error.transferred], 0xffu8)
    for (i in 0..error.transferred) { @Expect(output[i], b'a') }
}

@Test
func decoderSpendsOnlyTheBudgetLeftAfterAdmission(): Unit {
    withRequestClient { client, clock, base =>
        let limits = GzipLimits(maximumReadBytes: 65536)
        let budget = HttpBufferBudget(limits.maximumRetainedBytes, maximumWaiters: 1)
        let held = budget.reserve(limits.maximumRetainedBytes, clock)
        try {
            let gzip = GzipClient(client, Duration.second, limits: limits, buffers: Some(budget))
            let deadline = clock.now() + 10 * Duration.second
            let waiting = spawnScoped {
                gzip.request(base + "/large", Http1ClientRequest(HttpMethod("GET")),
                    options: IOOptions(deadline: Some(deadline)))
            }
            clock.registered.waitUntilZero(timeout: 5 * Duration.second)
            @Expect(budget.snapshot().waiting, 1)
            clock.time.advance(600 * Duration.millisecond)
            held.close()
            let response = waiting.await()
            try {
                expireBuffered(response, clock)
                @Expect(clock.now() + 9 * Duration.second == deadline)
                @Expect(budget.snapshot().reservedBytes, 0u64)
                @Expect(client.requestSnapshot().getOrThrow().activeRequests, 0)
            } finally { response.close() }
            recoverBudget(client, clock, base, budget)
        } finally { held.close(); budget.close() }
    }
}
