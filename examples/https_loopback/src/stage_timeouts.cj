package oros_https_loopback_example

import oros.concurrent.spawnScoped
import oros.http.{Http1ClientRequest, Http1MessageBody, Http1StageTimeout, HttpCleartextAssembly,
    HttpClient, HttpHeaders, HttpMethod, HttpOrigin, HttpRoute}
import oros.http.secure.HttpsAssembly
import oros.io.{DirectReader, IOOptions}
import oros.net.{DnsHostsFile, HostsFileResolver, NetworkStage, NetworkTimeoutPolicy}
import oros.testing.ManualClock
import oros.time.{Clock, MonotonicInstant, WakeToken}
import oros_awslc.openAwsLcProvider
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.env.{getStdIn, getStdOut}
import std.sync.Monitor

private class StagePeerClock <: Clock {
    private let base = ManualClock()
    private let gate = Monitor()
    private var armed = false
    public func now(): MonotonicInstant { base.now() }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        let wake = base.scheduleWake(at, onDue)
        synchronized(gate) { armed = true; gate.notifyAll() }
        wake
    }

    func expire(): Unit {
        synchronized(gate) { while (!armed) { gate.wait() } }
        base.advance(2 * Duration.second)
    }
}

private class StagePeerBody <: DirectReader {
    private let time: Clock
    private let gate = Monitor()
    private var sent = false
    private var waiting = false

    init(clock: Clock) { time = clock }
    public prop clock: Clock { get() { time } }

    public func read(destination: Array<Byte>, options!: IOOptions): Int64 {
        options.checkActive(clock)
        if (!sent) {
            sent = true
            destination[0] = b'd'; destination[1] = b'a'
            return 2
        }
        options.withStopNotifications(clock, { => synchronized(gate) { gate.notifyAll() } }, { =>
            synchronized(gate) {
                waiting = true
                gate.notifyAll()
                while (true) { options.checkActive(clock); gate.wait() }
            }
        })
        throw IllegalStateException("held stage body returned without a stop")
    }

    func awaitHeld(): Unit { synchronized(gate) { while (!waiting) { gate.wait() } } }
}

func runHttp1Stages(url: String, roots: String, hosts: String): Unit {
    let clock = StagePeerClock()
    let streams = LinuxStreamEngine(clock: clock)
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            let resolver = HostsFileResolver(DnsHostsFile.load(path: hosts), clock: net.clock)
            let clear = HttpCleartextAssembly(net, resolver: Some(resolver))
            if (!HttpOrigin.parse(url).isSecure) { verifyStagePeer(HttpRoute(clear), url, clock); return }
            let provider = openAwsLcProvider()
            try {
                let context = clientContext(provider, trustPolicy(roots, "der", None<String>), ["http/1.1"])
                let secure = HttpsAssembly(provider, context, net, resolver: Some(resolver))
                verifyStagePeer(HttpRoute(clear, secure: Some(secure)), url, clock)
            } finally { provider.close() }
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
}

private func verifyStagePeer(route: HttpRoute, url: String, clock: StagePeerClock): Unit {
    let target = HttpOrigin.parse(url).requestTarget
    let upload = target != "/headers"
    let writes = target == "/write"
    let body = if (upload) { Some(StagePeerBody(clock)) } else { None<StagePeerBody> }
    let headers = HttpHeaders.builder()
    if (upload && !writes) { headers.add("Expect", "100-continue") }
    let cap = Some(2 * Duration.second)
    let timeouts = if (writes) { NetworkTimeoutPolicy(requestWrite: cap) }
        else { NetworkTimeoutPolicy(responseHeaders: cap) }
    let request = Http1ClientRequest(HttpMethod(if (upload) { "POST" } else { "GET" }), timeouts,
        continueWait: 5 * Duration.second, headers: headers.build(),
        body: body.map { source => Http1MessageBody(Some(4), { => source }) })
    let client = HttpClient(route)
    try {
        let exchange = spawnScoped {
            try {
                let response = client.request(url, request)
                response.release()
                throw IllegalStateException("peer did not send a final head")
            } catch (failure: Http1StageTimeout) { failure }
        }
        let permit = Array<Byte>(1, repeat: 0)
        if (getStdIn().read(permit) != 1 || permit[0] != b'1') { throw IllegalStateException("missing peer permit") }
        if (let Some(source) <- body) { source.awaitHeld() }
        clock.expire()
        verifyStageOutcome(exchange.await(), writes, upload)
        let snapshot = client.observationSnapshot()
        if (snapshot.connectingConnections + snapshot.idleConnections + snapshot.leasedConnections +
            snapshot.drainingConnections != 0) { throw IllegalStateException("HTTP pool retained the failed connection") }
        getStdOut().write("PASS stage=${target}\n".toArray())
    } finally { client.close() }
}

private func verifyStageOutcome(result: Http1StageTimeout, writes: Bool, upload: Bool): Unit {
    match (result.stage) {
        case NetworkStage.RequestWrite where writes =>
            if (result.transferred == 2 && result.interruptedUploadBytes.isNone()) { return }
        case NetworkStage.ResponseHeaders where !writes =>
            let expected = if (upload) { Some(2) } else { None<Int64> }
            if (result.transferred == 0 && result.interruptedUploadBytes == expected) { return }
        case _ => ()
    }
    throw result
}
