package oros_delivery_bench

import oros.concurrent.{ScopeTask, spawnScoped}
import oros.http.{Http1BodyFraming, Http1ClientRequest, Http1PoolPolicy, Http1Release, Http1ServerRequest,
    Http1ServerResponse, HttpCleartextAssembly, HttpClient, HttpMethod, HttpRoute, HttpVersion}
import oros.http.secure.{HttpServer, HttpServerHandlers}
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.net.{NetworkConnectionPoolSnapshot, TcpConnection, TcpDialer, TcpListener}
import oros.time.Clock
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.convert.Parsable
import std.net.IPSocketAddress
import std.sync.AtomicInt64
import std.time.MonoTime

/*
 * Independent Oros implementation of the Wirestack M5-030 `keep_alive_small`
 * workload shape (`src/internal/http1/benchmark_harness_test.cj` at
 * d496a242fec98cc3271f8f71b5a79a3aba60feea). It is not the historical harness:
 * the transport is one real IPv4 loopback TCP connection, the server is the
 * public plaintext `HttpServer`, and the client is the public `HttpClient` with
 * a single-slot pool. Every request is `GET /small`; every answer is
 * `HTTP/1.1 200` with `Content-Length: 0` and zero body bytes.
 *
 * Per run: 200 untimed warm-up exchanges, then the measured count (default
 * 2,000) of exchanges through the same accepted socket. The measured status sum
 * is therefore `200 * measured`. The timer covers only request through response
 * release: setup, warm-ups, the final client close, server close and both task
 * joins are outside it. No sleep is used anywhere; one absolute IOOptions
 * deadline bounds the session and a fresh one bounds the cleanup.
 *
 * The row is a functional sample for the formal capture driver, not a local
 * performance claim: it establishes only the workload shape, exact framing and
 * connection reuse counts.
 */
private const KeepAliveWarmups: Int64 = 200
private const KeepAliveDefaultMeasured: Int64 = 2000
private const KeepAliveMaximumMeasured: Int64 = 100000
private let KeepAliveSessionBudget = Duration.second * 120
private let KeepAliveCleanupBudget = Duration.second * 60

/* The measured request loop's actual result: status sum and the client pool
 * state it settled into. The server's live connection count belongs to the
 * server owner and is sampled separately. */
private struct KeepAliveSample {
    let elapsed: Int64
    let checksum: Int64
    let pool: NetworkConnectionPoolSnapshot

    init(elapsed: Int64, checksum: Int64, pool: NetworkConnectionPoolSnapshot) {
        this.elapsed = elapsed
        this.checksum = checksum
        this.pool = pool
    }
}

func http1KeepAliveMode(args: Array<String>): Unit {
    if (args.size < 1 || args.size > 2 || args[0] != "h1-keep-alive") {
        throw IllegalArgumentException("Expected 'h1-keep-alive' with at most one measured request count")
    }
    let measured = if (args.size == 2) { keepAliveCount(args[1]) } else { KeepAliveDefaultMeasured }
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            spawnScoped { keepAliveSession(net, measured) }.await()
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
}

/* Any count other than the default scales this workload for a functional smoke
 * run; it is not the comparable M5 shape and the totals scale with it. */
private func keepAliveCount(text: String): Int64 {
    let count = try { Int64.parse(text) } catch (_: Exception) {
        throw IllegalArgumentException("h1-keep-alive measured count must be an integer")
    }
    if (count < 1 || count > KeepAliveMaximumMeasured) {
        throw IllegalArgumentException("h1-keep-alive measured count must be in 1..${KeepAliveMaximumMeasured}")
    }
    count
}

/* Counts successful dials without changing the HTTP path: the route still
 * assembles its ordinary cleartext transport through this public dialer. */
private class KeepAliveDialer <: TcpDialer {
    private let inner: TcpDialer
    private let dials: AtomicInt64

    init(inner: TcpDialer, dials: AtomicInt64) {
        this.inner = inner
        this.dials = dials
    }

    public prop clock: Clock { get() { inner.clock } }

    public func connect(peer: IPSocketAddress, options!: IOOptions): TcpConnection {
        let connection = inner.connect(peer, options: options)
        dials.fetchAdd(1)
        connection
    }
}

/* Counts kernel accepts for the server's own listener. The server keeps every
 * other lifecycle decision; this wrapper only observes acquisition. */
private class KeepAliveListener <: TcpListener {
    private let inner: TcpListener
    private let accepts: AtomicInt64

    init(inner: TcpListener, accepts: AtomicInt64) {
        this.inner = inner
        this.accepts = accepts
    }

    public prop clock: Clock { get() { inner.clock } }

    public prop localAddress: IPSocketAddress { get() { inner.localAddress } }

    public func accept(options!: IOOptions): TcpConnection {
        let connection = inner.accept(options: options)
        accepts.fetchAdd(1)
        connection
    }

    public func close(): Unit { inner.close() }
}

/* The server answers only the specified shape and records what it actually
 * parsed, so a mismatched target or a stray body fails instead of being
 * counted. The returned response has no body, which the assembly frames as
 * `Content-Length: 0`. */
private class KeepAliveWitness {
    let requests = AtomicInt64(0)

    func answer(request: Http1ServerRequest, options: IOOptions): Http1ServerResponse {
        if (request.head.method.value != "GET") {
            throw IllegalStateException("h1-keep-alive server received a non-GET request")
        }
        if (request.head.target != "/small") {
            throw IllegalStateException("h1-keep-alive server received target ${request.head.target}")
        }
        match (request.head.version) {
            case HttpVersion.Http11 => ()
        }
        match (request.head.framing) {
            case Http1BodyFraming.Empty => ()
            case _ => throw IllegalStateException("h1-keep-alive request was not framed empty")
        }
        let probe = Array<Byte>(1, repeat: 0)
        if (request.body.read(probe, options: options) != 0) {
            throw IllegalStateException("h1-keep-alive request carried a body")
        }
        if (request.body.bodyBytesRead != 0) {
            throw IllegalStateException("h1-keep-alive request delivered body bytes")
        }
        requests.fetchAdd(1)
        Http1ServerResponse(200, reason: "OK")
    }
}

private func keepAliveExchange(client: HttpClient, url: String, request: Http1ClientRequest,
    options: IOOptions): Int64 {
    let response = client.request(url, request, options: options)
    if (response.head.status != 200) {
        throw IllegalStateException("h1-keep-alive response status ${response.head.status}")
    }
    match (response.head.framing) {
        case Http1BodyFraming.Empty => ()
        case _ => throw IllegalStateException("h1-keep-alive response was not framed empty")
    }
    let declared = match (response.head.headers.getFirst("content-length")) {
        case Some(value) => value
        case None => throw IllegalStateException("h1-keep-alive response omitted Content-Length")
    }
    if (declared != "0") { throw IllegalStateException("h1-keep-alive response declared ${declared} body bytes") }
    if (response.body.bodyBytesRead != 0) {
        throw IllegalStateException("h1-keep-alive response delivered body bytes")
    }
    if (!response.body.isComplete) {
        throw IllegalStateException("h1-keep-alive empty response body was not complete")
    }
    match (response.release(options: options)) {
        case Http1Release.Reusable => ()
        case Http1Release.Discarded =>
            throw IllegalStateException("h1-keep-alive response did not return its socket to the pool")
    }
    Int64(response.head.status)
}

/* The only measured span: 200 untimed warm-ups, then request through release
 * for every measured exchange, then one client pool snapshot. */
private func keepAliveMeasure(client: HttpClient, url: String, request: Http1ClientRequest, measured: Int64,
    options: IOOptions): KeepAliveSample {
    for (_ in 0..KeepAliveWarmups) { let _ = keepAliveExchange(client, url, request, options) }
    let start = MonoTime.now()
    var checksum: Int64 = 0
    for (_ in 0..measured) { checksum += keepAliveExchange(client, url, request, options) }
    let elapsed = (MonoTime.now() - start).toNanoseconds()
    KeepAliveSample(elapsed, checksum, client.observationSnapshot())
}

/* Deterministic terminal: the client retires its idle socket, the server stops
 * and joins, then the serving task is joined. A fresh cleanup budget is
 * evaluated inside the guarded client close, so a failing expression still
 * leaves the server close and join reachable. The workload's own failure is
 * thrown by the caller after this returns; a cleanup failure is returned only
 * when nothing else failed. */
private func keepAliveRetire(client: HttpClient, server: HttpServer, serving: ScopeTask<Unit>,
    clock: Clock): ?Exception {
    var failure: ?Exception = None
    var fatal: ?Error = None
    try {
        let cleanup = IOOptions(deadline: Some(clock.now() + KeepAliveCleanupBudget))
        client.close(options: cleanup)
    } catch (caught: Exception) {
        failure = Some(caught)
    } catch (caught: Error) {
        fatal = Some(caught)
    }
    try { server.close() } catch (caught: Exception) {
        if (failure.isNone()) { failure = Some(caught) }
    } catch (caught: Error) {
        if (fatal.isNone()) { fatal = Some(caught) }
    }
    try { serving.await() } catch (caught: IOException) {
        if (caught.kind != IOErrorKind.Closed && failure.isNone()) { failure = Some(caught) }
    } catch (caught: Exception) {
        if (failure.isNone()) { failure = Some(caught) }
    } catch (caught: Error) {
        if (fatal.isNone()) { fatal = Some(caught) }
    }
    if (let Some(caught) <- fatal) { throw caught }
    failure
}

private func keepAliveRequireCounts(dials: AtomicInt64, accepts: AtomicInt64, witness: KeepAliveWitness,
    measured: Int64): Unit {
    let requests = KeepAliveWarmups + measured
    if (dials.load() != 1) { throw IllegalStateException("h1-keep-alive dialed ${dials.load()} sockets") }
    if (accepts.load() != 1) { throw IllegalStateException("h1-keep-alive accepted ${accepts.load()} sockets") }
    if (witness.requests.load() != requests) {
        throw IllegalStateException(
            "h1-keep-alive server parsed ${witness.requests.load()} requests, expected ${requests}")
    }
}

/* The client status sum is the single metric source; the server proves only
 * that every request was parsed, never a second copy of the sum. */
private func keepAliveRequireSample(sample: KeepAliveSample, serverConnections: Int64, measured: Int64): Unit {
    if (sample.checksum != 200 * measured) {
        throw IllegalStateException("h1-keep-alive client status sum ${sample.checksum}, expected ${200 * measured}")
    }
    let pool = sample.pool
    if (pool.idleConnections != 1 || pool.leasedConnections != 0 || pool.connectingConnections != 0 ||
        pool.queuedRequests != 0 || pool.drainingConnections != 0) {
        throw IllegalStateException("h1-keep-alive pool did not settle to one idle socket: " +
            "idle=${pool.idleConnections} leased=${pool.leasedConnections} " +
            "connecting=${pool.connectingConnections} queued=${pool.queuedRequests} " +
            "draining=${pool.drainingConnections}")
    }
    if (serverConnections != 1) {
        throw IllegalStateException("h1-keep-alive server held ${serverConnections} connections during measurement")
    }
}

private func keepAliveRequireRetired(client: HttpClient, server: HttpServer): Unit {
    let retired = client.observationSnapshot()
    if (retired.idleConnections != 0 || retired.leasedConnections != 0 || retired.connectingConnections != 0 ||
        retired.drainingConnections != 0) {
        throw IllegalStateException("h1-keep-alive idle cleanup retained a pooled socket")
    }
    if (server.resourceSnapshot().connections != 0) {
        throw IllegalStateException("h1-keep-alive server retained connections after close")
    }
}

private func keepAliveReport(listener: TcpListener, witness: KeepAliveWitness, sample: KeepAliveSample,
    measured: Int64): Unit {
    eprintln("[h1-keep-alive] shape=m5-030-keep-alive-small-independent endpoint=${listener.localAddress} " +
        "sockets=1 dials=1 accepts=1 warmups=${KeepAliveWarmups} measured=${measured} " +
        "requests=${witness.requests.load()} response=200 content_length=0 body_bytes=0 framing=empty " +
        "status_sum=${sample.checksum} pool_idle=1 pool_leased=0 setup=excluded warmups=excluded " +
        "close+join=excluded")
    /* Functional row for the formal capture driver; the local elapsed value is
     * retained as a sample only, never a timing claim. */
    println("h1-keep-alive\t${measured}\t${sample.elapsed}\t${sample.checksum}")
}

/*
 * Every fallible client, request, handler and server object is built before the
 * serving task starts. After the spawn, the body contains only the protected
 * measurement and the unconditional terminal that joins both owners.
 */
private func keepAliveSession(net: LinuxNetworkEngine, measured: Int64): Unit {
    let clock = net.clock
    let budget = IOOptions(deadline: Some(clock.now() + KeepAliveSessionBudget))
    let listener = net.listen(IPSocketAddress("127.0.0.1", 0), options: budget)
    try {
        let dials = AtomicInt64(0)
        let accepts = AtomicInt64(0)
        let witness = KeepAliveWitness()
        let handlers = HttpServerHandlers(
            { request, options => witness.answer(request, options) },
            { _, _ => throw IllegalStateException("h1-keep-alive server selected HTTP/2") })
        let server = HttpServer(KeepAliveListener(listener, accepts), handlers, maximumConnections: 1)
        let client = HttpClient(HttpRoute(HttpCleartextAssembly(KeepAliveDialer(net, dials))), readSize: 4096,
            poolPolicy: Some(Http1PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1,
                maximumIdleConnections: 1, maximumWaiters: 1)))
        let url = "http://127.0.0.1:${listener.localAddress.port}/small"
        let request = Http1ClientRequest(HttpMethod("GET"))
        let serving = spawnScoped { server.serve(options: budget) }

        var sample: ?KeepAliveSample = None
        var serverConnections: Int64 = -1
        var primary: ?Exception = None
        var fatal: ?Error = None
        try {
            sample = Some(keepAliveMeasure(client, url, request, measured, budget))
            serverConnections = server.resourceSnapshot().connections
        } catch (caught: Exception) {
            primary = Some(caught)
        } catch (caught: Error) {
            fatal = Some(caught)
        }

        var cleanupFailure: ?Exception = None
        var cleanupFatal: ?Error = None
        try {
            cleanupFailure = keepAliveRetire(client, server, serving, clock)
        } catch (caught: Error) {
            cleanupFatal = Some(caught)
        }

        /* Primary failure first; only a run with no workload failure reports a
         * cleanup failure, and both owners are already joined above. */
        if (let Some(caught) <- fatal) { throw caught }
        if (let Some(caught) <- primary) { throw caught }
        if (let Some(caught) <- cleanupFatal) { throw caught }
        if (let Some(caught) <- cleanupFailure) { throw caught }
        let result = sample.getOrThrow()
        keepAliveRequireCounts(dials, accepts, witness, measured)
        keepAliveRequireSample(result, serverConnections, measured)
        keepAliveRequireRetired(client, server)
        keepAliveReport(listener, witness, result, measured)
    } finally { listener.close() }
}
