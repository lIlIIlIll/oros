package oros_http_loopback_example

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.http.{Http1ClientRequest, Http1PoolPolicy, Http1Release, Http1UpgradeResult, HttpCleartextAssembly,
    HttpClient, HttpMethod, HttpPoolRetirementMode, HttpRoute, HttpUpgradedDuplex}
import oros.io.{DirectResource, IOOptions, readExactDirect, writeAllDirect}
import oros.net.NetworkTimeoutPolicy
import oros.testing.ManualClock
import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.sync.Monitor

/* Marks installation of the successor's queue wait under its distinct deadline. */
private class PoolWaitClock <: Clock {
    private let system = SystemClock()
    private let gate = Monitor()
    private var target: ?MonotonicInstant = None
    private var waiting = false

    public func now(): MonotonicInstant { system.now() }

    func observe(deadline: MonotonicInstant): Unit { synchronized(gate) { target = Some(deadline) } }

    func awaitRegistration(): Unit { synchronized(gate) { while (!waiting) { gate.wait() } } }

    public func scheduleWake(at: MonotonicInstant, action: () -> Unit): WakeToken {
        let result = system.scheduleWake(at, action)
        synchronized(gate) {
            if (target == Some(at)) {
                target = None
                waiting = true
                gate.notifyAll()
            }
        }
        result
    }
}

private func openUpgrade(client: HttpClient, origin: String, options: IOOptions): HttpUpgradedDuplex {
    match (client.upgrade(origin + "/upgrade?q=1", fixtureUpgradeRequest(), options: options)) {
        case Http1UpgradeResult.Upgraded(head, protocol, tunnel, interim) =>
            requireFixture("pooled upgrade lost selected protocol or Early Hints",
                head.status == 101 && protocol == "DemO/3" && interim.size == 1 && interim[0].status == 103)
            tunnel
        case Http1UpgradeResult.Refused(response) =>
            response.abort()
            throw IllegalStateException("expected a real pooled switch")
    }
}

private func cachedGet(client: HttpClient, url: String, options: IOOptions): Unit {
    let response = client.request(url, Http1ClientRequest(HttpMethod("GET")), options: options)
    try {
        requireFixture("real HTTP response was not delivered", response.head.status == 204)
        requireFixture("reusable response was not left in the physical pool", isReusableRelease(response.release(options: options)))
    } finally { response.close(options: options) }
}

private func readPooledPrefix(tunnel: HttpUpgradedDuplex, options: IOOptions): Unit {
    requireFixture("a borrowed direction exposed a transport terminal",
        !(tunnel.duplex.reader is DirectResource) && !(tunnel.duplex.writer is DirectResource))
    let prefix = Array<Byte>(3, repeat: 0)
    readExactDirect(tunnel.duplex.reader, prefix, options: options)
    requireFixture("the pooled duplex reader did not deliver the retained prefix", prefix == [0u8, 0xffu8, b'a'])
    let bounded = tunnel.readerWithStreamReadIdle(policy: NetworkTimeoutPolicy(streamReadIdle: Some(Duration.second)))
    let suffix = Array<Byte>(2, repeat: 0)
    readExactDirect(bounded, suffix, options: options)
    requireFixture("the bounded reader did not share the pooled prefix cursor", suffix == [b'b', b'c'])
}

private func waitForSuccessor(client: HttpClient, tunnel: HttpUpgradedDuplex, clock: PoolWaitClock,
    origin: String, options: IOOptions): Unit {
    let expires = clock.now() + 8 * Duration.second
    clock.observe(expires)
    let successor = spawnScoped { cachedGet(client, origin + "/after-release", IOOptions(deadline: Some(expires))) }
    try {
        clock.awaitRegistration()
        let snapshot = client.observationSnapshot()
        requireFixture("transferred TCP credit left before the successor queued",
            snapshot.drainingConnections == 1 && snapshot.idleConnections == 0 && snapshot.queuedRequests == 1)
        writeAllDirect(tunnel.writer, ByteView("queued"), options: options)
        let permit = Array<Byte>(7, repeat: 0)
        readExactDirect(tunnel.reader, permit, options: options)
        requireFixture("the independent peer did not permit physical settlement", String.fromUtf8(permit) == "release")
        tunnel.duplex.resource.close(options: options)
        successor.await()
    } finally { tunnel.abort() }
}

private func recoverAfterRefusal(client: HttpClient, origin: String, options: IOOptions): Unit {
    match (client.upgrade(origin + "/upgrade?q=1", fixtureUpgradeRequest(), options: options)) {
        case Http1UpgradeResult.Refused(response) =>
            try {
                requireFixture("the pooled refusal lost its HTTP body",
                    response.head.status == 426 && String.fromUtf8(readAll(response, options)) == "denied")
                if (let Http1Release.Discarded <- response.release(options: options)) { return }
            } finally { response.close(options: options) }
        case Http1UpgradeResult.Upgraded(_, _, tunnel, _) => tunnel.abort()
    }
    throw IllegalStateException("the refused upgrade was transferred or reused")
}

private func exercisePooledUpgrade(client: HttpClient, clock: PoolWaitClock, origin: String, options: IOOptions): Unit {
    cachedGet(client, origin + "/warm", options)
    let tunnel = openUpgrade(client, origin, options)
    try {
        let refused = try {
            tunnel.close(options: IOOptions(deadline: Some(ManualClock().now())))
            false
        } catch (_: IllegalArgumentException) { true }
        requireFixture("a foreign deadline claimed the transferred terminal", refused)
        readPooledPrefix(tunnel, options)
        waitForSuccessor(client, tunnel, clock, origin, options)
    } finally { tunnel.abort() }
    recoverAfterRefusal(client, origin, options)
    let finalTunnel = openUpgrade(client, origin, options)
    let retirement = try {
        client.retire(options: options)
        let receipt = client.retireGeneration(HttpPoolRetirementMode.SecurityReplacement, options: options)
        requireFixture("generation falsely retired the transferred connection", !receipt.isRetired)
        client.close(options: options)
        requireFixture("ordinary close refunded the transferred generation charge", !receipt.isRetired)
        readPooledPrefix(finalTunnel, options)
        writeAllDirect(finalTunnel.writer, ByteView("owner"), options: options)
        requireFixture("client shutdown revoked the exported TCP owner", String.fromUtf8(readAll(finalTunnel.reader, options)) == "live")
        receipt
    } finally { finalTunnel.close(options: options) }
    retirement.awaitRetired(options: options)
}

func qualifyPooledHttpUpgrade(origin: String): Int64 {
    let clock = PoolWaitClock()
    let streams = LinuxStreamEngine(clock: clock)
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            let policy = Http1PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1,
                maximumIdleConnections: 1, maximumWaiters: 1)
            let client = HttpClient(HttpRoute(HttpCleartextAssembly(net)), poolPolicy: Some(policy))
            let options = boundedOptions(net.clock, budget: 16 * Duration.second)
            try { exercisePooledUpgrade(client, clock, origin, options) }
            finally { client.close() }
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
    println("PASS http1-pooled-upgrade-interop")
    0
}
