/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/internal/http1/automatic_tls_client_pipeline_test.cj and src/http/facade_test.cj. The same origin
 * negotiates HTTP/1.1 and h2 on different connections. No protocol is forced
 * in the client, and the peer counts actual handshakes and request streams. */
package oros_https_loopback_example

import oros.concurrent.{ScopeTask, spawnScoped}
import oros.http.{Http1ClientRequest, Http2ConnectionLimits, Http2PoolPolicy, Http2ResponsePolicy,
    HttpAdaptiveClient, HttpAdaptiveResponse, HttpAdmissionGroup, HttpCleartextAssembly, HttpMethod,
    HttpRequestPolicy, HttpResourceCaps, HttpResourcePolicy, HttpRoute}
import oros.http.secure.HttpTlsRouteProfile
import oros.io.{DirectReader, IOOptions, readExactDirect}
import oros.net.{DnsHostsFile, HostsFileResolver}
import oros_awslc.openAwsLcProvider
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.env.getVariable
import std.unittest.*
import std.unittest.testmacro.*

private class AdaptiveWire {
    let options: IOOptions
    let get = Http1ClientRequest(HttpMethod("GET"))
    AdaptiveWire(private let client: HttpAdaptiveClient, private let origin: String) {
        options = IOOptions().withTimeout(15 * Duration.second, client.clock)
    }

    private func consume(response: HttpAdaptiveResponse, reader: DirectReader, path: String): Unit {
        let before = response.metadata().getOrThrow()
        @Expect(before.head.status == 200 && before.head.declaredContentLength == Some(path.size))
        @Expect(before.informationalCount, 1)
        @Expect(before.interim.getOrThrow()[0].status, 103u16)
        @Expect(before.head.headers.getFirst("x-path"), Some(path))
        let bytes = Array<Byte>(path.size, repeat: 0)
        readExactDirect(reader, bytes, options: options)
        @Expect(bytes, path.toArray())
        @Expect(reader.read([0u8], options: options), 0)
    }

    private func readHttp2(response: HttpAdaptiveResponse, path: String): Unit {
        match (response) {
            case HttpAdaptiveResponse.Http2(stream) =>
                try {
                    consume(response, stream.reader(), path)
                    let end = response.metadata().getOrThrow()
                    @Expect(end.trailer.getOrThrow().headers.getFirst("x-end"), Some(path))
                } finally { stream.close(options: options) }
            case HttpAdaptiveResponse.Http1(message) =>
                message.abort()
                throw IllegalStateException("Expected HTTP/2")
        }
    }

    func overlap(group: ?HttpAdmissionGroup): Unit {
        let first = client.request(origin + "/one", get, options: options)
        let message = match (first) {
            case HttpAdaptiveResponse.Http1(value) => value
            case HttpAdaptiveResponse.Http2(stream) => stream.close(); throw IllegalStateException("Expected HTTP/1.1")
        }
        try {
            let second = client.request(origin + "/two", get, options: options)
            readHttp2(second, "/two")
            @Expect(client.observationSnapshot().streamLeases, 1)
            consume(first, message, "/one")
        } finally { message.release(options: options) }
        let state = client.observationSnapshot()
        @Expect(state.reusable == 2 && state.streamLeases == 0 && state.waiting == 0)
        if (let Some(owner) <- group) {
            let snapshot = owner.resourceSnapshot().getOrThrow()
            @Expect(snapshot.total.activeConnections, 2)
            @Expect(snapshot.total.activeRequests == 0 && snapshot.total.activeStreams == 0)
            @Expect(snapshot.total.reservedConnections + snapshot.total.reservedStreams + snapshot.waiting, 0)
            @Assert(snapshot.routes.size, 1)
            let route = snapshot.routes[0]
            @Expect(route.origin == origin && route.proxy.isNone())
            @Expect(route.counts.activeConnections == 2 && route.counts.highWaterRequests == 2)
            @Expect(route.counts.activeRequests == 0 && route.counts.activeStreams == 0)
        }
    }

    private func readSmall(path: String): Unit {
        let response = client.request(origin + path, get, options: options)
        match (response) {
            case HttpAdaptiveResponse.Http2(stream) =>
                try {
                    @Expect(response.metadata().getOrThrow().head.status, 200u16)
                    let bytes = [0u8, 0u8]
                    readExactDirect(stream.reader(), bytes, options: options)
                    @Expect(bytes, "ok".toArray())
                    @Expect(stream.reader().read([0u8], options: options), 0)
                } finally { stream.close(options: options) }
            case HttpAdaptiveResponse.Http1(message) =>
                message.abort()
                throw IllegalStateException("Unexpected HTTP/1.1 fallback")
        }
    }

    func paired(): Unit {
        readSmall("/warm")
        let first = spawnScoped { readSmall("/barrier") }
        let second = spawnScoped { readSmall("/barrier") }
        first.await()
        second.await()
        let state = client.observationSnapshot()
        @Expect(state.reusable == 1 && state.streamLeases == 0 && state.waiting == 0)
    }

    func reuse(): Unit {
        for (path in ["/one", "/two"]) {
            let response = client.request(origin + path, get, options: options)
            match (response) {
                case HttpAdaptiveResponse.Http1(message) =>
                    try { consume(response, message, path) } finally { message.release(options: options) }
                case HttpAdaptiveResponse.Http2(stream) =>
                    stream.close()
                    throw IllegalStateException("Expected HTTP/1.1 fallback")
            }
            let state = client.observationSnapshot()
            @Expect(state.reusable == 1 && state.availableStreams == 1 && state.streamLeases == 0)
        }
    }

    func multiplex(): Unit {
        // The independent peer sends no response until all ten requests ended.
        let tasks = Array<ScopeTask<Unit>>(10, { index => spawnScoped {
            let path = "/${index}"
            readHttp2(client.request(origin + path, get, options: options), path)
        } })
        for (task in tasks) { task.await() }
        let state = client.observationSnapshot()
        @Expect(state.reusable == 1 && state.streamLeases == 0 && state.waiting == 0)
        @Expect(state.connecting + state.draining + state.quarantined, 0)
    }
}

private func exerciseAdaptive(network: LinuxNetworkEngine, group: ?HttpAdmissionGroup,
    cap: Int64, exercise: (AdaptiveWire) -> Unit): Unit {
    let work = getVariable("OROS_ADAPTIVE_WORK").getOrThrow()
    let origin = getVariable("OROS_ADAPTIVE_ORIGIN").getOrThrow()
    let hosts = HostsFileResolver(DnsHostsFile.load(path: work + "/hosts"), clock: network.clock)
    let route = HttpRoute(HttpCleartextAssembly(network, resolver: Some(hosts)))
    let physical = Http2PoolPolicy(maximumConnections: cap, maximumConnectionsPerOrigin: cap, maximumWaiters: 16)
    let policy = if (let Some(owner) <- group) {
        Http2PoolPolicy(owner, base: Http2PoolPolicy(HttpRequestPolicy(), base: physical))
    } else { physical }
    let limits = Http2ConnectionLimits(Http2ResponsePolicy(retainInformational: true))
    let provider = openAwsLcProvider()
    try {
        let profile = HttpTlsRouteProfile.prepareAdaptive(provider, trustPolicy(work + "/root.der", "der", None))
        let client = HttpAdaptiveClient(route, profile.prepareBinding(), policy: policy, connectionLimits: limits)
        try {
            let run = AdaptiveWire(client, origin)
            exercise(run)
            client.retire(options: run.options)
        } finally { client.close(options: IOOptions().withTimeout(5 * Duration.second, network.clock)) }
        @Expect(profile.isRetired)
        if (let Some(owner) <- group) {
            let finalState = owner.resourceSnapshot().getOrThrow()
            @Expect(finalState.total.activeConnections == 0 && finalState.routes.isEmpty() && finalState.origins.isEmpty())
        }
    } finally { provider.close() }
}

private func runAdaptiveWire(group: ?HttpAdmissionGroup, cap: Int64, exercise: (AdaptiveWire) -> Unit): Unit {
    spawnScoped {
        let streams = LinuxStreamEngine()
        try {
            let net = LinuxNetworkEngine(streams: streams)
            try { exerciseAdaptive(net, group, cap, exercise) } finally { net.shutdown() }
        } finally { streams.shutdown() }
    }.await()
}

@Test
func negotiatedHttp2SharesTheOriginWithAHeldHttp1Lease(): Unit { runAdaptiveWire(None, 2, { run => run.overlap(None) }) }

@Test
func negotiatedHttp2SharesTheResourceLedgerWithAHeldHttp1Lease(): Unit {
    let caps = HttpResourceCaps(2, 2, 2)
    let group = Some(HttpAdmissionGroup(HttpResourcePolicy(caps, caps, caps, 1), 4))
    runAdaptiveWire(group, 2, { run => run.overlap(group) })
}

@Test
func tenResponsesShareOneAuthenticatedMultiplexedWire(): Unit { runAdaptiveWire(None, 1, { run => run.multiplex() }) }

@Test
func twoOverlappingBodiesCompleteOnTheWarmedConnection(): Unit { runAdaptiveWire(None, 1, { run => run.paired() }) }

@Test
func fallbackReusesTheAdoptedHttp1Wire(): Unit { runAdaptiveWire(None, 1, { run => run.reuse() }) }
