package oros_h2_loopback

import oros.concurrent.{CancellationSource, spawnScoped}
import oros.http.{Http1ClientRequest, Http1MessageBody, Http2Client, Http2PoolPolicy, HttpBodyOwnership,
    HttpCleartextAssembly, HttpDnsRoute, HttpMethod, HttpPoolRetirement, HttpRetryPolicy, HttpRoute}
import oros.io.{DirectReader, IOErrorKind, IOException, IOOptions}
import oros.net.NetworkTimeoutPolicy
import oros.testing.ManualClock
import oros.time.Clock
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.env.getStdOut
import std.sync.Monitor

private class ResolverUploadBody <: DirectReader {
    private let time: Clock
    private let gate = Monitor()
    private var entered = false
    private var sent = false
    private var deliveries: Int64 = 0
    private var rejected = false
    private var receipt: ?HttpPoolRetirement = None

    init(clock: Clock) { time = clock }

    public prop clock: Clock { get() { time } }

    func awaitRead(): Unit { synchronized(gate) { while (!entered) { gate.wait() } } }

    func observe(retirement: HttpPoolRetirement): Unit { synchronized(gate) { receipt = Some(retirement) } }

    func verifyCallback(): Unit {
        synchronized(gate) {
            if (deliveries != 1 || !rejected) {
                throw IllegalStateException("producer stop did not reject its own DNS retirement wait exactly once")
            }
        }
    }

    private func onStop(): Unit {
        let current = synchronized(gate) { receipt }
        let waitOnly = CancellationSource()
        waitOnly.cancel()
        let denied = if (let Some(retirement) <- current) {
            try { retirement.awaitRetired(options: IOOptions(token: waitOnly.token)); false }
            catch (_: IllegalStateException) { true }
            catch (_: IOException) { false }
        } else { false }
        synchronized(gate) { deliveries++; rejected = denied; gate.notifyAll() }
    }

    public func read(target: Array<Byte>, options!: IOOptions): Int64 {
        if (!sent) { sent = true; target[0] = b'a'; return 1 }
        let subscription = options.token.subscribe(onStop)
        try {
            synchronized(gate) {
                entered = true
                gate.notifyAll()
                while (deliveries == 0) { gate.wait() }
            }
        } finally { subscription.unsubscribe() }
        options.checkActive(clock)
        throw IllegalStateException("borrowed read resumed without a stop")
    }
}

func runResolverUploadCase(port: UInt16, mode: String): Unit {
    let time = ManualClock()
    let streams = LinuxStreamEngine(clock: time)
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            let old = H2FixtureResolver(port, net.clock)
            let next = H2FixtureResolver(port, net.clock)
            let client = Http2Client(HttpRoute(HttpCleartextAssembly(net, resolver: Some(old))),
                policy: Http2PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1))
            try { qualifyUploadStop(client, next, time, mode) }
            finally { client.close() }
            if (old.calls != 1 || next.calls != 0) { throw IllegalStateException("stopped upload was retried") }
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
}

private func qualifyUploadStop(client: Http2Client, resolver: H2FixtureResolver, time: ManualClock, mode: String): Unit {
    let producer = ResolverUploadBody(time)
    let caller = CancellationSource()
    let budget = if (mode == "deadline" || mode == "token-capped") { Some(Duration.second) } else { None<Duration> }
    let body = Http1MessageBody(Some(3), { => producer }, ownership: HttpBodyOwnership.Replayable)
    let request = Http1ClientRequest(HttpMethod("PUT"), NetworkTimeoutPolicy(requestWrite: budget), body: Some(body))
    let pending = spawnScoped {
        client.request("http://authority.example.test/borrowed", request, options: IOOptions(token: caller.token),
            retry: Some(HttpRetryPolicy()))
    }
    producer.awaitRead()
    let change = client.rotateResolver(resolver, side: HttpDnsRoute.Origin)
    change.checkCleanup()
    if (change.previous.isRetired) { throw IllegalStateException("original producer did not hold its DNS generation") }
    producer.observe(change.previous)
    getStdOut().write("H2 DNS UPLOAD SEALED\n".toArray())
    getStdOut().flush()
    if (mode == "deadline") { time.advance(Duration.second) }
    else if (mode == "token" || mode == "token-capped") { caller.cancel() }
    let expected = if (mode == "deadline") { IOErrorKind.TimedOut }
        else if (mode == "peer") { IOErrorKind.BrokenPipe } else { IOErrorKind.Cancelled }
    try {
        let unexpected = pending.await()
        unexpected.abort()
        throw IllegalStateException("stopped upload was delivered")
    } catch (failure: IOException) {
        if (failure.kind != expected || failure.transferred != 1) { throw failure }
    }
    producer.verifyCallback()
    change.previous.awaitRetired()
}
