/* Wirestack d496a242 src/net/{dns_client,dns_observation}_test.cj (Apache-2.0).
 * The independent peer withholds its first UDP reply until a second lookup
 * has entered the queue. Its separate control channel carries no DNS data. */
package oros_dns_loopback

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.{DirectStream, IOOptions, readExactDirect, writeAllDirect}
import oros.net.{DnsClient, DnsClientConfig, DnsError, DnsRecordType, DnsResolveReason}
import oros.time.{Clock, MonotonicInstant, WakeToken}
import oros_linux.net.{LinuxDnsTransactionIds, LinuxNetworkEngine}
import std.net.IPSocketAddress
import std.sync.Monitor

private class QueueClock <: Clock {
    private let base: Clock
    private let gate = Monitor()
    private var queued = false
    var client: ?DnsClient = None

    init(base: Clock) { this.base = base }
    public func now(): MonotonicInstant {
        // Sampling from an injected clock must never enter a held resolver lock.
        if (let Some(owner) <- client && owner.resourceSnapshot().queuedQueries == 1) {
            synchronized(gate) { queued = true; gate.notifyAll() }
        }
        base.now()
    }
    public func scheduleWake(at: MonotonicInstant, action: () -> Unit): WakeToken {
        base.scheduleWake(at, action)
    }
    func awaitQueue(): Unit {
        let until = base.now() + 3 * Duration.second
        synchronized(gate) {
            while (!queued) {
                let remaining = until - base.now()
                if (remaining <= Duration.Zero) { throw IllegalStateException("DNS waiter never registered") }
                gate.wait(timeout: remaining)
            }
        }
    }
}

private func checkSample(ok: Bool): Unit {
    if (!ok) { throw IllegalStateException("unexpected resolver resource sample") }
}

private func waitForQuestion(control: DirectStream, options: IOOptions): Unit {
    let marker = [0u8]
    readExactDirect(control.reader.getOrThrow(), marker, options: options)
    checkSample(marker[0] == b'Q')
}

private func requireStopped(client: DnsClient, options: IOOptions): DnsResolveReason {
    try {
        let _ = client.query("peer.example.test", DnsRecordType.A, options: options)
        throw IllegalStateException("a stopped query returned an answer")
    } catch (error: DnsError) { error.reason }
}

func verifyQueryCache(client: DnsClient, endpoint: IPSocketAddress, options: IOOptions): Unit {
    let packet = client.query("Peer.Example.Test.", DnsRecordType.A, options: options)
    checkSample(packet.answerCount == 1 && packet.records[0].data() == [192u8, 0u8, 2u8, 44u8])
    let live = client.resolveName("peer.example.test", options: options)
    checkSample(!live.servedFromCache && live.nameserver == Some(endpoint) && live.expiresAt.isSome())
    checkSample(live.addresses.size == 2 && live.addresses[0].toString() == "192.0.2.44" &&
        live.addresses[1].toString() == "2001:db8::44")
    let cached = client.resolveName("peer.example.test", options: options)
    checkSample(cached.servedFromCache && cached.nameserver.isNone() && cached.expiresAt == live.expiresAt &&
        cached.addresses == live.addresses)
}

private func cancelActiveQuery(client: DnsClient, control: DirectStream, options: IOOptions): Unit {
    let stop = CancellationSource()
    let active = spawnScoped { requireStopped(client, IOOptions(token: stop.token, deadline: options.deadline)) }
    try {
        waitForQuestion(control, options)
        checkSample(client.resourceSnapshot().runningWork == 1)
        stop.cancel()
        checkSample(match (active.await()) { case Cancelled => true; case _ => false })
        let idle = client.resourceSnapshot()
        checkSample(idle.isLive && idle.activeQueries == 0 && idle.cacheEntries == 0)
    } finally { stop.cancel() }
}

private func closeWithQueue(client: DnsClient, clock: QueueClock, control: DirectStream, options: IOOptions): Unit {
    let first = spawnScoped { requireStopped(client, options) }
    waitForQuestion(control, options)
    let second = spawnScoped { requireStopped(client, options) }
    clock.awaitQueue()
    let live = client.resourceSnapshot()
    checkSample(live.isLive && live.activeQueries == 2 && live.runningWork == 1 && live.queuedQueries == 1)
    client.close()
    let frozen = client.resourceSnapshot()
    checkSample(client.isClosed() && !frozen.isLive && frozen.ownerId == live.ownerId && frozen.activeQueries == 0 &&
        frozen.runningWork == 0 && frozen.queuedQueries == 0 && frozen.cacheEntries == 0 && frozen.rejectedQueries == 0)
    checkSample(match ((first.await(), second.await())) { case (Cancelled, Closed) => true; case _ => false })
    checkSample(match (requireStopped(client, options)) { case Closed => true; case _ => false })
    client.close()
    checkSample(client.resourceSnapshot().sampledAt == frozen.sampledAt)
}

private func observeCache(client: DnsClient, clock: QueueClock, control: DirectStream, options: IOOptions): Unit {
    let lookup = { => client.resolveName("peer.example.test", options: options) }
    let first = spawnScoped { lookup() }
    waitForQuestion(control, options)
    let initial = client.resourceSnapshot()
    checkSample(initial.isLive && initial.activeQueries == 1 && initial.runningWork == 1 && initial.queuedQueries == 0)
    let second = spawnScoped { lookup() }
    clock.awaitQueue()
    let queued = client.resourceSnapshot()
    checkSample(queued.activeQueries == 2 && queued.queuedQueries == 1 && queued.runningWork == 1)
    let refused = try { let _ = lookup(); false } catch (failure: DnsError) {
        match (failure.reason) { case TemporaryFailure => true; case _ => false }
    }
    checkSample(refused && client.resourceSnapshot().rejectedQueries == 1)
    writeAllDirect(control.writer.getOrThrow(), ByteView("R"), options: options)
    let answer = first.await()
    let resumed = second.await()
    checkSample(answer.expiresAt.isSome() && answer.expiresAt == resumed.expiresAt && answer.addresses == resumed.addresses)
    let idle = client.resourceSnapshot()
    checkSample(idle.activeQueries == 0 && idle.runningWork == 0 && idle.queuedQueries == 0 &&
        idle.cacheEntries == 1 && idle.sampledAt >= queued.sampledAt && lookup().expiresAt == answer.expiresAt)
    client.close()
    let last = client.resourceSnapshot()
    checkSample(!last.isLive && last.ownerId == initial.ownerId && last.cacheEntries == 0 && last.activeQueries == 0 &&
        last.runningWork == 0 && last.queuedQueries == 0 && last.rejectedQueries == 1 && last.sampledAt >= idle.sampledAt)
    client.close()
    let closed = try { let _ = lookup(); false } catch (failure: DnsError) {
        match (failure.reason) { case Closed => true; case _ => false }
    }
    checkSample(closed && match (requireStopped(client, options)) { case Closed => true; case _ => false })
    let historical = client.resourceSnapshot()
    checkSample(!historical.isLive && historical.ownerId == last.ownerId && historical.sampledAt == last.sampledAt)
    checkSample(historical.activeQueries == last.activeQueries && historical.queuedQueries == last.queuedQueries &&
        historical.runningWork == last.runningWork && historical.cacheEntries == last.cacheEntries &&
        historical.rejectedQueries == last.rejectedQueries)
}

func verifyObservation(net: LinuxNetworkEngine, endpoint: IPSocketAddress, mode: String, options: IOOptions): Unit {
    let clock = QueueClock(net.clock)
    let client = DnsClient(config: DnsClientConfig(nameservers: [endpoint], attempts: 1),
        udp: { local => net.bindDatagram(local) }, tcp: net, ids: LinuxDnsTransactionIds(), clock: clock,
        workerCount: 1, queueCapacity: 1)
    clock.client = Some(client)
    try {
        let control = net.connect(endpoint, options: options).views.direct
        try {
            if (mode == "snapshot-close") { closeWithQueue(client, clock, control, options) }
            else if (mode == "caller-cancel") { cancelActiveQuery(client, control, options) }
            else { observeCache(client, clock, control, options) }
        } finally { control.close(options: options) }
    } finally { client.close() }
}
