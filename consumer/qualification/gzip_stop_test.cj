/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/gzip/native_test.cj. Only the test stream worker exposes the point at
 * which the kernel has returned EAGAIN. No peer sends the missing payload. */
package oros_https_loopback_example

import oros.concurrent.{CancellationSource, spawnScoped}
import oros.http.{Http1ClientRequest, Http1PoolPolicy, HttpBufferBudget, HttpCleartextAssembly, HttpClient,
    HttpMethod, HttpRequestPolicy, HttpRoute}
import oros.http.gzip.{GzipClient, GzipLimits}
import oros.http.secure.HttpTlsRouteProfile
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.testing.ManualClock
import oros_awslc.openAwsLcProvider
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.env.getVariable
import std.unittest.*
import std.unittest.testmacro.*

// Isolated OL_TEST_PROBES archive, scalar observations only. Always resume
// before joining the application call or closing the response.
foreign {
    func ol_test_stream_read_barrier_arm_point(point: Int32): Int32
    func ol_test_stream_read_barrier_wait(timeout: Int32): Int32
    func ol_test_stream_read_barrier_bytes(): Int64
    func ol_test_stream_read_barrier_resume(): Int32
}

private class StalledGzip {
    private let limit = GzipLimits()
    private let budget = HttpBufferBudget(limit.maximumRetainedBytes)
    private let gzip: GzipClient
    private let get = Http1ClientRequest(HttpMethod("GET"))

    StalledGzip(private let client: HttpClient, private let base: String, private let time: ManualClock) {
        gzip = GzipClient(client, limits: limit, buffers: Some(budget))
    }

    private func verifyReleased(): Unit {
        @Expect(budget.snapshot().reservedBytes, 0u64)
        let requests = client.requestSnapshot().getOrThrow()
        @Expect(requests.activeRequests == 0 && requests.queuedRequests == 0)
        let pool = client.observationSnapshot()
        @Expect(pool.leasedConnections + pool.connectingConnections + pool.idleConnections + pool.drainingConnections, 0)
        @Expect(time.pending, 0)
    }

    func pending(kind: IOErrorKind): Unit {
        let stop = CancellationSource()
        let options = IOOptions(token: stop.token, deadline: Some(time.now() + Duration.second))
        let response = gzip.request(base + "/stall", get, options: options)
        try {
            // Consume part of the parent budget before the first pull.
            time.advance(600 * Duration.millisecond)
            let output = [77u8]
            @Assert(unsafe { ol_test_stream_read_barrier_arm_point(2) }, 0)
            let reading = spawnScoped { @AssertThrows[IOException](response.read(output)) }
            try {
                @Assert(unsafe { ol_test_stream_read_barrier_wait(5000) }, 1)
                @Assert(unsafe { ol_test_stream_read_barrier_bytes() }, -11)
                @Expect(reading.tryAwait().isNone())
                @Expect(client.requestSnapshot().getOrThrow().activeRequests, 1)
                @Expect(budget.snapshot().reservedBytes, limit.maximumRetainedBytes)
            } finally { @Assert(unsafe { ol_test_stream_read_barrier_resume() }, 0) }
            if (kind == IOErrorKind.Cancelled) { stop.cancel() }
            else if (kind == IOErrorKind.TimedOut) { time.advance(400 * Duration.millisecond) }
            else { response.close() }
            let failure = reading.await()
            @Expect(failure.kind == kind && failure.transferred == 0)
            @Expect(output[0] == 77 && !response.integrityVerified && response.decodedBytes == 0)
            @Expect(response.encodedBytesRead, 10)
            verifyReleased()
        } finally { response.close() }
    }

    func beforeRead(): Unit {
        let options = IOOptions(deadline: Some(time.now() + Duration.second))
        let response = gzip.request(base + "/large", get, options: options)
        try {
            @Expect(budget.snapshot().reservedBytes, limit.maximumRetainedBytes)
            time.advance(Duration.second)
            let error = @AssertThrows[IOException](response.read([0u8]))
            @Expect(error.kind == IOErrorKind.TimedOut && error.transferred == 0)
            @Expect(response.decodedBytes == 0 && response.encodedBytesRead == 0 && !response.integrityVerified)
            verifyReleased()
        } finally { response.close() }
    }

    func exercise(): Unit {
        try {
            pending(IOErrorKind.Cancelled)
            pending(IOErrorKind.Closed)
            pending(IOErrorKind.TimedOut)
            beforeRead()
        } finally { budget.close() }
    }
}

private func runGzipStop(net: LinuxNetworkEngine, time: ManualClock, secure: Bool): Unit {
    let route = HttpRoute(HttpCleartextAssembly(net))
    let policy = Http1PoolPolicy(HttpRequestPolicy(), base: Http1PoolPolicy(maximumConnections: 1,
        maximumConnectionsPerOrigin: 1, maximumIdleConnections: 1, maximumWaiters: 0))
    let provider = openAwsLcProvider()
    try {
        let client = if (secure) {
            let leaf = getVariable("OROS_TLS_TEST_MATERIAL").getOrThrow() + "/leaf.der"
            let profile = HttpTlsRouteProfile.prepareHttp11(provider, trustPolicy(leaf, "der", None))
            HttpClient(route, profile.prepareBinding(), poolPolicy: Some(policy))
        } else { HttpClient(route, poolPolicy: Some(policy)) }
        try {
            let key = if (secure) { "OROS_GZIP_HTTPS" } else { "OROS_GZIP_HTTP" }
            StalledGzip(client, getVariable(key).getOrThrow(), time).exercise()
        } finally { client.close() }
    } finally { provider.close() }
}

@Test
func nativeGzipReadStopsReleaseDecoderAndConnectionOnBothRoutes(): Unit {
    spawnScoped {
        let time = ManualClock()
        let streams = LinuxStreamEngine(clock: time)
        try {
            let network = LinuxNetworkEngine(streams: streams)
            try { for (secure in [false, true]) { runGzipStop(network, time, secure) } }
            finally { network.shutdown() }
        } finally { streams.shutdown() }
    }.await()
}
