package oros_http_loopback_example

import oros.http.{CookieJar, Http1ClientRequest, Http1PoolPolicy, HttpAssemblyErrorCode, HttpAssemblyException,
    HttpCleartextAssembly, HttpClient, HttpDnsRoute, HttpHeadersBuilder, HttpMethod, HttpOrigin, HttpProxyConfig,
    HttpProxyEndpoint, HttpRoute, HttpVersion, NoProxyPolicy}
import oros.concurrent.spawnScoped
import oros.io.IOOptions
import oros.net.Resolver
import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.convert.Parsable
import std.net.IPSocketAddress
import std.sync.Monitor

class RotationClock <: Clock {
    private let base = SystemClock()
    var onSample: ?() -> Unit = None
    var rejectedSelfWait = false

    public func now(): MonotonicInstant {
        if (let Some(action) <- onSample) {
            onSample = None
            action()
        }
        base.now()
    }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken { base.scheduleWake(at, onDue) }
}

class RotationResolver <: Resolver {
    private let destination: IPSocketAddress
    private let time: Clock
    private let authority: String
    private let service: UInt16
    var calls: Int64 = 0
    var beforeAnswer: (IOOptions) -> Unit = { _ => () }

    init(destination: IPSocketAddress, time: Clock, authority!: String = "authority.example.test",
        service!: UInt16 = 80u16) {
        this.destination = destination
        this.time = time
        this.authority = authority
        this.service = service
    }

    public prop clock: Clock { get() { time } }

    public func resolve(host: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        options.checkActive(time)
        requireFixture("resolver got a different authority", host == authority && port == service)
        calls++
        beforeAnswer(options)
        [destination]
    }
}

private func verifyResolverPublication(net: LinuxNetworkEngine, clock: RotationClock, oldPort: UInt16,
    freshPort: UInt16, width: Int64, timed!: Bool = false): Unit {
    let initial = RotationResolver(IPSocketAddress("127.0.0.1", oldPort), net.clock)
    let replacement = RotationResolver(IPSocketAddress("127.0.0.1", freshPort), net.clock)
    let route = HttpRoute(HttpCleartextAssembly(net, resolver: Some(initial)))
    let pool = Http1PoolPolicy(maximumConnections: width, maximumConnectionsPerOrigin: width,
        maximumIdleConnections: 1, maximumWaiters: 0)
    let client = HttpClient(route, poolPolicy: Some(pool))
    let request = Http1ClientRequest(HttpMethod("GET"))
    let options = boundedOptions(net.clock, budget: 8 * Duration.second)
    let base = "http://authority.example.test"
    try {
        let old = client.request(base + "/old", request, options: options)
        let updated = client.rotateResolver(replacement, side: HttpDnsRoute.Origin, options: options)
        updated.checkCleanup()
        requireFixture("the old body lost its original charge", updated.generation == 2 && !updated.previous.isRetired &&
            client.observationSnapshot().drainingConnections == 1)
        if (width == 1) {
            let refused = try { let _ = client.request(base + "/new", request, options: options); false }
                catch (error: HttpAssemblyException) { error.code == HttpAssemblyErrorCode.MessageFailed }
            requireFixture("replacement bypassed the existing physical limit", refused && replacement.calls == 0)
        } else {
            readReplacement(client, base, request, options)
            requireFixture("new response removed an old owner's charge", !updated.previous.isRetired)
        }
        requireFixture("old response lost its original payload", String.fromUtf8(readAll(old.body, options)) == "old-data")
        if (width == 2) {
            clock.onSample = Some({ =>
                try { updated.previous.awaitRetired(options: options) }
                catch (_: IllegalStateException) { clock.rejectedSelfWait = true }
            })
        }
        let releaseOptions = if (timed) { options } else { IOOptions() }
        requireFixture("old connection returned to the idle pool", !isReusableRelease(old.release(options: releaseOptions)))
        if (width == 2) {
            requireFixture("response-return callback could wait for its own retirement", clock.rejectedSelfWait)
        }
        updated.previous.awaitRetired(options: options)
        if (width == 1) { readReplacement(client, base, request, options) }
        requireFixture("route resolved more than once per attempt", initial.calls == 1 && replacement.calls == 1)
    } finally { client.close(options: options) }
}

private func readReplacement(client: HttpClient, base: String, request: Http1ClientRequest, options: IOOptions): Unit {
    let fresh = client.request(base + "/new", request, options: options)
    requireFixture("new request returned to the wrong origin", String.fromUtf8(readAll(fresh.body, options)) == "new-data")
    let _ = fresh.release(options: options)
}

func qualifyResolverRotation(oldPort: String, freshPort: String, width: String): Int64 {
    withRotationNetwork({ net, clock =>
        let old = UInt16.parse(oldPort)
        let fresh = UInt16.parse(freshPort)
        if (width == "late") { verifyLateResolver(net, old, fresh) }
        else if (width == "idle") { verifyIdleRotations(net, old) }
        else if (width == "timed") { verifyResolverPublication(net, clock, old, fresh, 2, timed: true) }
        else { verifyResolverPublication(net, clock, old, fresh, Int64.parse(width)) }
    })
    println("PASS http1-rotate-resolver-${width}")
    0
}

func withRotationNetwork(verify: (LinuxNetworkEngine, RotationClock) -> Unit): Unit {
    let clock = RotationClock()
    let streams = LinuxStreamEngine(clock: clock)
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try { verify(net, clock) } finally { net.shutdown() }
    } finally { streams.shutdown() }
}

class ResolverOpening {
    private let gate = Monitor()
    private var entered = false
    private var allowed = false

    func enter(clock: Clock, options: IOOptions): Unit {
        options.withStopNotifications(clock, { => synchronized(gate) { gate.notifyAll() } }, { =>
            synchronized(gate) {
                entered = true
                gate.notifyAll()
                while (!allowed) {
                    options.checkActive(clock)
                    gate.wait()
                }
            }
        })
    }

    func awaitEntry(clock: Clock, options: IOOptions): Unit { awaitCondition({ => entered }, clock, options) }

    func awaitPermit(clock: Clock, options: IOOptions): Unit { awaitCondition({ => allowed }, clock, options) }

    private func awaitCondition(ready: () -> Bool, clock: Clock, options: IOOptions): Unit {
        options.withStopNotifications(clock, { => synchronized(gate) { gate.notifyAll() } }, { =>
            synchronized(gate) {
                while (!ready()) {
                    options.checkActive(clock)
                    gate.wait()
                }
            }
        })
    }

    func release(): Unit { synchronized(gate) { allowed = true; gate.notifyAll() } }
}

private func verifyLateResolver(net: LinuxNetworkEngine, oldPort: UInt16, freshPort: UInt16): Unit {
    let opening = ResolverOpening()
    let initial = RotationResolver(IPSocketAddress("127.0.0.1", oldPort), net.clock)
    let replacement = RotationResolver(IPSocketAddress("127.0.0.1", freshPort), net.clock)
    initial.beforeAnswer = { options => opening.enter(net.clock, options) }
    let pool = Http1PoolPolicy(maximumConnections: 2, maximumConnectionsPerOrigin: 2, maximumIdleConnections: 1)
    let client = HttpClient(HttpRoute(HttpCleartextAssembly(net, resolver: Some(initial))), poolPolicy: Some(pool))
    let options = boundedOptions(net.clock, budget: 8 * Duration.second)
    let request = Http1ClientRequest(HttpMethod("GET"))
    let base = "http://authority.example.test"
    try {
        let held = spawnScoped {
            let old = client.request(base + "/old", request, options: options)
            requireFixture("late DNS request changed destination", String.fromUtf8(readAll(old.body, options)) == "old-data")
            requireFixture("late dial opened a reusable obsolete wire", !isReusableRelease(old.release(options: options)))
        }
        let publication = try {
            opening.awaitEntry(net.clock, options)
            let latest = client.rotateResolver(replacement, side: HttpDnsRoute.Origin, options: options)
            readReplacement(client, base, request, options)
            requireFixture("pending old DNS lost its reservation", !latest.previous.isRetired)
            latest
        } finally { opening.release() }
        held.await()
        publication.checkCleanup()
        publication.previous.awaitRetired(options: options)
        requireFixture("late DNS was replayed", initial.calls == 1 && replacement.calls == 1)
    } finally { client.close(options: options) }
}

func qualifyProxyResolverRotation(oldPort: String, freshPort: String, bypassPort: String): Int64 {
    withRotationNetwork({ net, _ =>
        let bypass = RotationResolver(IPSocketAddress("127.0.0.1", UInt16.parse(bypassPort)), net.clock,
            authority: "bypass.example.test")
        let old = proxyRotationResolver(net.clock, oldPort)
        let next = proxyRotationResolver(net.clock, freshPort)
        let cleartext = HttpCleartextAssembly(net, resolver: Some(bypass))
        let config = HttpProxyConfig(HttpProxyEndpoint.hostname("proxy.example.test", 8781),
            noProxy: NoProxyPolicy(["bypass.example.test"]))
        let client = HttpClient(HttpRoute(cleartext, proxy: Some(config)).withResolver(old, side: HttpDnsRoute.Proxy),
            poolPolicy: Some(Http1PoolPolicy()))
        let options = boundedOptions(net.clock, budget: 8 * Duration.second)
        try {
            checkRotationResponse(client, "http://bypass.example.test/before", "before", options)
            checkRotationResponse(client, "http://authority.example.test/old", "old", options)
            let latest = client.rotateResolver(next, side: HttpDnsRoute.Proxy, options: options)
            latest.checkCleanup()
            latest.previous.awaitRetired(options: options)
            checkRotationResponse(client, "http://authority.example.test/fresh", "fresh", options)
            checkRotationResponse(client, "http://bypass.example.test/after", "after", options)
            requireFixture("proxy rotation changed direct DNS or reused the old proxy",
                bypass.calls == 1 && old.calls == 1 && next.calls == 1)
        } finally { client.close(options: options) }
    })
    println("PASS http1-rotate-proxy-resolver")
    0
}

private func proxyRotationResolver(clock: Clock, physicalPort: String): RotationResolver {
    RotationResolver(IPSocketAddress("127.0.0.1", UInt16.parse(physicalPort)), clock,
        authority: "proxy.example.test", service: 8781u16)
}

func checkRotationResponse(client: HttpClient, url: String, expected: String, options: IOOptions): Unit {
    let response = client.request(url, Http1ClientRequest(HttpMethod("GET")), options: options)
    requireFixture("request selected the wrong resolver leg", String.fromUtf8(readAll(response.body, options)) == expected)
    requireFixture("route did not retain the reusable response connection", isReusableRelease(response.release(options: options)))
}

private func verifyIdleRotations(net: LinuxNetworkEngine, port: UInt16): Unit {
    let address = IPSocketAddress("127.0.0.1", port)
    let initial = RotationResolver(address, net.clock)
    let counters = Counters()
    let dialer = CountingDialer(net, counters)
    let pool = Http1PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1,
        maximumIdleConnections: 1, maximumWaiters: 0)
    let client = HttpClient(HttpRoute(HttpCleartextAssembly(dialer, resolver: Some(initial))), poolPolicy: Some(pool))
    let jar = CookieJar()
    let options = boundedOptions(net.clock, budget: 15 * Duration.second)
    try {
        checkIdleCookieExchange(client, jar, "/seed", "none", options)
        requireFixture("initial DNS count differs", initial.calls == 1)
        for (index in 1..=100) {
            let next = RotationResolver(address, net.clock)
            let cutoff = client.rotateResolver(next, side: HttpDnsRoute.Origin, options: options)
            cutoff.checkCleanup()
            requireFixture("idle retirement did not finish on publication return", cutoff.previous.isRetired)
            let retired = client.observationSnapshot()
            requireFixture("idle predecessor still held the sole pool slot",
                retired.idleConnections == 0 && retired.drainingConnections == 0 && retired.leasedConnections == 0)
            requireFixture("rotation consumed a slot or looked up DNS before admission",
                cutoff.generation == UInt64(index + 1) && next.calls == 0 && counters.connects.load() == index)
            checkIdleCookieExchange(client, jar, "/echo/${index}", "session=rotation", options)
            requireFixture("configured resolver or dialer did not survive rotation",
                next.calls == 1 && counters.connects.load() == index + 1)
        }
    } finally { client.close(options: options) }
    let final = client.observationSnapshot()
    requireFixture("closing the client left a pool charge",
        final.idleConnections == 0 && final.leasedConnections == 0 && final.drainingConnections == 0 &&
        final.connectingConnections == 0 && final.queuedRequests == 0)
}

private func checkIdleCookieExchange(client: HttpClient, jar: CookieJar, path: String, expected: String,
    options: IOOptions): Unit {
    let url = "http://authority.example.test${path}"
    let origin = HttpOrigin.parse(url)
    let headers = HttpHeadersBuilder()
    let cookie = jar.headerFor(origin)
    if (!cookie.isEmpty()) { headers.add("Cookie", cookie) }
    let response = client.request(url, Http1ClientRequest(HttpMethod("GET"), headers: headers.build()), options: options)
    try {
        let leased = client.observationSnapshot()
        requireFixture("request did not take exactly one checkout",
            leased.leasedConnections == 1 && leased.idleConnections == 0 && leased.drainingConnections == 0)
        requireFixture("wrong HTTP/1 response after DNS publication",
            response.head.version == HttpVersion.Http11 && response.head.status == 200 &&
            String.fromUtf8(readAll(response.body, options)) == expected)
        if (path == "/seed") {
            requireFixture("the real Set-Cookie was not retained",
                jar.acceptSetCookie(response.head.headers.getFirst("Set-Cookie").getOrThrow(), origin))
        }
        requireFixture("read response did not return its checkout to idle",
            isReusableRelease(response.release(options: options)))
    } finally { response.close() }
    let idle = client.observationSnapshot()
    requireFixture("response release did not return one idle owner",
        idle.leasedConnections == 0 && idle.idleConnections == 1 && idle.drainingConnections == 0)
}
