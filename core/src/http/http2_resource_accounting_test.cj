package oros.http

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.{CancellationSource, spawnScoped}
@When[test]
import oros.io.{AdmittedRequest, AttachedProvider, CapabilitySet, Completion, DirectPipeReader,
    DirectPipeWriter, EngineLimits, IOErrorKind, IOException, IOOptions, ProviderBinding, ProviderEngine, ProviderHost,
    ProviderStreamRetirement, StreamViews, pipeDirectOnClock, readExactDirect}
@When[test]
import oros.net.{TcpConnection, TcpDialer}
@When[test]
import oros.time.{Clock, SystemClock}
@When[test]
import std.collection.ArrayList
@When[test]
import std.net.IPSocketAddress
@When[test]
import std.sync.{AtomicInt64, Monitor}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*
@When[test]
import oros.http.h2.{Http2Setting, Http2SettingId, encodeHttp2Settings, http2ClientPreface, serializeHttp2Frame}

@When[test]
private class MeteredTcpBinding <: ProviderBinding & AttachedProvider {
    private let clientInput: DirectPipeReader
    private let clientOutput: DirectPipeWriter
    private let gate = Monitor()
    private var host: ?ProviderHost = None
    private var shutdownStarted = false
    let closes = AtomicInt64(0)
    let aborts = AtomicInt64(0)
    private var released = false

    init(clientInput: DirectPipeReader, clientOutput: DirectPipeWriter) {
        this.clientInput = clientInput
        this.clientOutput = clientOutput
    }

    public func attach(host: ProviderHost): AttachedProvider {
        synchronized(gate) { this.host = Some(host) }
        this
    }

    public func invoke(admitted: AdmittedRequest): Unit {
        let completion = match (admitted.request) {
            case ReadSeq(destination, capacity) =>
                let stop = CancellationSource()
                let token = admitted.context.stop.register({ => stop.cancel(); () })
                try {
                    let count = clientInput.read(destination[0..capacity], options: IOOptions(token: stop.token))
                    Completion(0, transferred: count, value: count)
                } catch (error: IOException) {
                    Completion.forIOFailure(error.kind.statusCode, error.transferred)
                } finally { admitted.context.stop.unregister(token) }
            case WriteSeq(source) =>
                try {
                    let count = clientOutput.write(source, options: IOOptions())
                    Completion(0, transferred: count, value: count)
                } catch (error: IOException) {
                    Completion.forIOFailure(error.kind.statusCode, error.transferred)
                }
            case Close =>
                closes.fetchAdd(1)
                if (admitted.context.stop.state().forbidsDrain) { aborts.fetchAdd(1) }
                Completion(0, transferred: 0, value: 0)
            case _ => throw IllegalStateException("unexpected metered TCP operation")
        }
        let destination = synchronized(gate) { host.getOrThrow() }
        destination.publish(admitted.admission, completion, true)
    }

    public func shutdown(): Unit {
        let (destination, first) = synchronized(gate) {
            if (shutdownStarted) { (host, false) }
            else {
                shutdownStarted = true
                (host, true)
            }
        }
        if (!first) { return }
        // Provider shutdown is not a managed caller. Join both pipe terminals
        // before reporting release of the emulated transport endpoint.
        spawnScoped { try { clientOutput.abort() } finally { clientInput.abort() } }.await()
        if (let Some(owner) <- destination) {
            (owner as ProviderStreamRetirement).getOrThrow().confirmStreamEndpointReleased()
            synchronized(gate) { released = true }
        }
    }

    func isRetired(): Bool { synchronized(gate) { released } }
}

@When[test]
private class MeteredTcpWire {
    private let peerInput: DirectPipeReader
    private let peerOutput: DirectPipeWriter
    private let binding: MeteredTcpBinding
    let views: StreamViews

    init(engine: ProviderEngine, clock: Clock) {
        let (peerInput, clientOutput) = pipeDirectOnClock(65536, clock)
        let (clientInput, peerOutput) = pipeDirectOnClock(65536, clock)
        this.peerInput = peerInput
        this.peerOutput = peerOutput
        binding = MeteredTcpBinding(clientInput, clientOutput)
        views = engine.bindStream(binding,
            CapabilitySet(CapabilitySet.StreamDuplexOperations, 65536, 65536))
    }

    func isRetired(): Bool { binding.isRetired() }
    prop closes: Int64 { get() { binding.closes.load() } }
    prop aborts: Int64 { get() { binding.aborts.load() } }

    func consumeClientPreface(): Unit {
        let actual = Array<Byte>(http2ClientPreface().size, repeat: 0u8)
        spawnScoped { readExactDirect(peerInput, actual) }.await()
        let expected = http2ClientPreface()
        for (index in 0..expected.size) { @Expect(actual[index], expected[index]) }
    }

    func sendHttp2Settings(): Unit {
        writePeer(ByteView(serializeHttp2Frame(encodeHttp2Settings([]))))
    }

    func setPeerCapacity(maximum: UInt32): Unit {
        consumeClientPreface()
        let settings = [Http2Setting(Http2SettingId.MaxConcurrentStreams, maximum)]
        writePeer(ByteView(serializeHttp2Frame(encodeHttp2Settings(settings))))
    }

    func readHttp1RequestHead(): String {
        let bytes = ArrayList<Byte>()
        while (true) {
            let chunk = Array<Byte>(1024, repeat: 0u8)
            let count = spawnScoped { peerInput.read(chunk, options: IOOptions()) }.await()
            if (count <= 0) { throw IllegalStateException("TCP peer closed before the HTTP/1 request head") }
            for (index in 0..count) { bytes.add(chunk[index]) }
            if (bytes.size >= 4 && bytes[bytes.size - 4] == 13u8 && bytes[bytes.size - 3] == 10u8 &&
                bytes[bytes.size - 2] == 13u8 && bytes[bytes.size - 1] == 10u8) {
                return String.fromUtf8(bytes.toArray())
            }
        }
        throw IllegalStateException("unreachable HTTP/1 request-head read")
    }

    func writePeer(bytes: ByteView): Unit {
        var offset: Int64 = 0
        while (offset < bytes.size) {
            let remaining = bytes.slice(offset, bytes.size - offset)
            let count = spawnScoped { peerOutput.write(remaining, options: IOOptions()) }.await()
            if (count <= 0) { throw IllegalStateException("TCP peer could not write its response") }
            offset += count
        }
    }

    func closePeer(): Unit {
        spawnScoped { try { peerOutput.abort() } finally { peerInput.abort() } }.await()
    }
}

@When[test]
private class MeteredTcpDialer <: TcpDialer {
    private let time: Clock
    private let engine: ProviderEngine
    init(clock!: Clock = SystemClock()) {
        time = clock
        // Two full-duplex physical bindings can each reserve 65536 bytes.
        // A pending reader on each must leave both SETTINGS writers runnable.
        engine = ProviderEngine(EngineLimits(2 * 65536, 4, 2), time)
    }
    private let gate = Monitor()
    private let wires = ArrayList<MeteredTcpWire>()
    private var dialedBeforePriorRetirement = false
    let dials = AtomicInt64(0)

    public prop clock: Clock { get() { time } }

    public func connect(peer: IPSocketAddress, options!: IOOptions): TcpConnection {
        options.checkActive(clock)
        let wire = MeteredTcpWire(engine, clock)
        synchronized(gate) {
            if (!wires.isEmpty() && !wires[wires.size - 1].isRetired()) { dialedBeforePriorRetirement = true }
            wires.add(wire)
            let _ = dials.fetchAdd(1)
            gate.notifyAll()
        }
        TcpConnection(peer, peer, wire.views)
    }

    func awaitWire(index!: Int64 = 0): MeteredTcpWire {
        synchronized(gate) {
            while (wires.size <= index) { gate.wait() }
            wires[index]
        }
    }

    func retiredBeforeNextDial(): Bool { synchronized(gate) { !dialedBeforePriorRetirement } }

    func closePeers(): Unit {
        let all = synchronized(gate) { wires.toArray() }
        for (wire in all) { wire.closePeer() }
        engine.shutdown()
    }
}

@When[test]
private class H1AlpnFallback <: HttpAdaptiveSecuringAssembly {
    let selections = AtomicInt64(0)

    public func authenticateAdaptive(_: HttpOrigin, wire: HttpDuplex,
        registerRetirementCheck: (() -> Unit) -> Unit, _: IOOptions): HttpAuthenticatedSelection {
        registerRetirementCheck({ => () })
        let _ = selections.fetchAdd(1)
        HttpAuthenticatedSelection.Http1(wire)
    }
}

@When[test]
private func meteredH2Policy(group: HttpAdmissionGroup): Http2PoolPolicy {
    let physical = Http2PoolPolicy(maximumConnections: 4, maximumConnectionsPerOrigin: 4,
        maximumWaiters: 4)
    let logical = Http2PoolPolicy(HttpRequestPolicy(maximumRequests: 4,
        maximumRequestsPerOrigin: 4, maximumOwners: 4), base: physical)
    Http2PoolPolicy(group, base: logical)
}

@When[test]
private func meteredGroup(maximumOwners: Int64): HttpAdmissionGroup {
    let connections = HttpResourceCaps(4, 4, 4)
    let requests = HttpResourceCaps(4, 4, 4)
    let streams = HttpResourceCaps(4, 4, 4)
    HttpAdmissionGroup(HttpResourcePolicy(connections, requests, streams, maximumOwners), 4)
}

@When[test]
private func resourceOriginCount(snapshot: HttpResourceSnapshot, origin: String): Int64 {
    var count: Int64 = 0
    for (row in snapshot.routes) { if (row.origin == origin) { count = row.counts.activeConnections + row.counts.reservedConnections } }
    count
}

@When[test]
@Test
class Http2ResourceAccountingTest {
    // Wirestack d496a242 src/internal/http1/http2_connection_pool_test.cj (Apache-2.0).
    // The peer advertises the limit on the wire; the group permits both dials.
    @TestCase
    func eleventhStreamDialsOnlyAfterTenPeerSlotsAreLeased(): Unit {
        let caps = HttpResourceCaps(11, 11, 11)
        let group = HttpAdmissionGroup(HttpResourcePolicy(caps, caps, caps, 1), 0)
        let dialer = MeteredTcpDialer()
        let client = Http2Client(HttpRoute(HttpCleartextAssembly(dialer)), policy: meteredH2Policy(group))
        let url = "http://192.0.2.33/held"
        try {
            let first = spawnScoped { client.openRequest(url, "GET") }
            dialer.awaitWire().setPeerCapacity(10u32)
            let held = ArrayList<Http2Stream>()
            held.add(first.await())
            for (_ in 1..10) { held.add(spawnScoped { client.openRequest(url, "GET") }.await()) }
            let full = client.observationSnapshot()
            @Expect(dialer.dials.load() == 1 && full.streamLeases == 10 && full.availableStreams == 0)
            @Expect(group.resourceSnapshot().getOrThrow().total.activeStreams, 10)
            let last = spawnScoped { client.openRequest(url, "GET") }
            dialer.awaitWire(index: 1).setPeerCapacity(10u32)
            held.add(last.await())
            @Expect(held[0].id.value == 1u32 && held[9].id.value == 19u32 && held[10].id.value == 1u32)
            @Expect(dialer.dials.load() == 2 && client.observationSnapshot().streamLeases == 11)
            let usage = group.resourceSnapshot().getOrThrow().total
            @Expect(usage.activeConnections == 2 && usage.activeStreams == 11 && usage.reservedStreams == 0)
            spawnScoped { for (stream in held) { stream.close() } }.await()
            @Expect(client.observationSnapshot().streamLeases, 0)
            @Expect(group.resourceSnapshot().getOrThrow().total.activeStreams, 0)
        } finally {
            try { spawnScoped { client.close() }.await() }
            finally { spawnScoped { dialer.closePeers() }.await() }
        }
        @Expect(group.resourceSnapshot().getOrThrow().routes.isEmpty())
    }

    @TestCase
    func repeatedPoolCloseAbortsBothFullConnectionsOnce(): Unit {
        let group = meteredGroup(1)
        let dialer = MeteredTcpDialer()
        let client = Http2Client(HttpRoute(HttpCleartextAssembly(dialer)), policy: meteredH2Policy(group))
        try {
            let held = ArrayList<Http2Stream>()
            for (index in 0..2) {
                let opening = spawnScoped { client.openRequest("http://192.0.2.34/full", "GET") }
                dialer.awaitWire(index: index).setPeerCapacity(1u32)
                held.add(opening.await())
                @Expect(held[index].id.value, 1u32)
            }
            @Expect(client.observationSnapshot().streamLeases, 2)
            spawnScoped { client.close(); client.close() }.await()
            @Expect(dialer.dials.load(), 2)
            for (index in 0..2) {
                let wire = dialer.awaitWire(index: index)
                @Expect(wire.isRetired() && wire.closes == 1 && wire.aborts == 1)
            }
            // Physical shutdown does not surrender the two application views.
            let closed = group.resourceSnapshot().getOrThrow().total
            @Expect(closed.activeConnections == 0 && closed.activeStreams == 2)
            spawnScoped { for (stream in held) { stream.close() } }.await()
            @Expect(group.resourceSnapshot().getOrThrow().routes.isEmpty())
        } finally {
            try { spawnScoped { client.close() }.await() }
            finally { spawnScoped { dialer.closePeers() }.await() }
        }
    }

    @TestCase
    func changingOriginReclaimsOnlyTheIdleConnectionBeforeRedial(): Unit {
        let dialer = MeteredTcpDialer()
        let policy = Http2PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1, maximumWaiters: 1)
        let client = Http2Client(HttpRoute(HttpCleartextAssembly(dialer)), policy: policy)
        try {
            let first = spawnScoped { client.openRequest("http://192.0.2.31/first", "GET") }
            let wire = dialer.awaitWire()
            wire.setPeerCapacity(1u32)
            let held = first.await()
            spawnScoped { held.close() }.await()
            @Expect(!wire.isRetired() && client.observationSnapshot().streamLeases == 0)
            let next = spawnScoped { client.openRequest("http://192.0.2.32/next", "GET",
                options: IOOptions(deadline: Some(client.clock.now() + Duration.second))) }
            let second = dialer.awaitWire(index: 1)
            @Expect(wire.isRetired() && wire.closes == 1 && wire.aborts == 0 && dialer.retiredBeforeNextDial())
            second.setPeerCapacity(1u32)
            let replacement = next.await()
            @Expect(dialer.dials.load() == 2 && client.observationSnapshot().reusable == 1)
            spawnScoped { replacement.close() }.await()
        } finally {
            try { spawnScoped { client.close() }.await() }
            finally { spawnScoped { dialer.closePeers() }.await() }
        }
    }

    @TestCase
    func strictH2ReservesBeforeSettingsAndActivatesAfterThePeerSettingsAckIsQueued(): Unit {
        let group = meteredGroup(4)
        let dialer = MeteredTcpDialer()
        let client = Http2Client(HttpRoute(HttpCleartextAssembly(dialer)), policy: meteredH2Policy(group))
        try {
            let opening = spawnScoped { client.openRequest("http://192.0.2.30/strict", "GET") }
            let wire = dialer.awaitWire()
            wire.consumeClientPreface()
            let reserved = group.resourceSnapshot().getOrThrow()
            @Expect(reserved.total.reservedConnections, 1)
            @Expect(reserved.total.activeConnections, 0)
            wire.sendHttp2Settings()
            let stream = opening.await()
            let active = group.resourceSnapshot().getOrThrow()
            @Expect(active.total.reservedConnections, 0)
            @Expect(active.total.activeConnections, 1)
            @Expect(resourceOriginCount(active, "http://192.0.2.30:80"), 1)
            let reusedOpening = spawnScoped { client.openRequest("http://192.0.2.30/reused", "GET") }
            let reused = reusedOpening.await()
            @Expect(dialer.dials.load(), 1)
            @Expect(group.resourceSnapshot().getOrThrow().total.activeConnections, 1)
            spawnScoped { stream.close() }.await()
            spawnScoped { reused.close() }.await()
            spawnScoped { client.close() }.await()
            let retired = group.resourceSnapshot().getOrThrow()
            @Expect(retired.total.activeConnections, 0)
            @Expect(retired.routes.isEmpty())
        } finally {
            try { spawnScoped { client.close() }.await() }
            finally { spawnScoped { dialer.closePeers() }.await() }
        }
    }

    @TestCase
    func failedInitialSettingsRetiresTheReservedPhysicalCharge(): Unit {
        let group = meteredGroup(4)
        let dialer = MeteredTcpDialer()
        let client = Http2Client(HttpRoute(HttpCleartextAssembly(dialer)), policy: meteredH2Policy(group))
        try {
            let opening = spawnScoped { client.openRequest("http://192.0.2.30:80/failed", "GET") }
            let wire = dialer.awaitWire()
            wire.consumeClientPreface()
            @Expect(group.resourceSnapshot().getOrThrow().total.reservedConnections, 1)
            wire.closePeer()
            let _ = @AssertThrows[IOException](opening.await())
            let retired = group.resourceSnapshot().getOrThrow()
            @Expect(retired.total.reservedConnections, 0)
            @Expect(retired.total.activeConnections, 0)
            @Expect(retired.routes.isEmpty())
        } finally {
            try { spawnScoped { client.close() }.await() }
            finally { spawnScoped { dialer.closePeers() }.await() }
        }
    }

    @TestCase
    func sharedOwnerLimitReclaimsTheSamePoolsIdleH2ConnectionBeforeReplacementDial(): Unit {
        let group = meteredGroup(1)
        let dialer = MeteredTcpDialer()
        let policy = Http2PoolPolicy(group,
            base: Http2PoolPolicy(HttpRequestPolicy(maximumRequests: 4,
                maximumRequestsPerOrigin: 4, maximumOwners: 4),
                base: Http2PoolPolicy(maximumConnections: 2, maximumConnectionsPerOrigin: 2,
                    maximumWaiters: 2)))
        let client = Http2Client(HttpRoute(HttpCleartextAssembly(dialer)), policy: policy)
        try {
            let firstOpening = spawnScoped { client.openRequest("http://192.0.2.31/first", "GET") }
            let firstWire = dialer.awaitWire()
            firstWire.consumeClientPreface()
            firstWire.sendHttp2Settings()
            let firstStream = firstOpening.await()
            spawnScoped { firstStream.close() }.await()
            let idle = group.resourceSnapshot().getOrThrow()
            @Expect(idle.total.activeConnections, 1)
            @Expect(idle.total.activeStreams, 0)
            @Expect(idle.routes.size, 1)

            let secondOpening = spawnScoped { client.openRequest("http://192.0.2.32/second", "GET") }
            let secondWire = dialer.awaitWire(index: 1)
            @Expect(firstWire.isRetired())
            @Expect(dialer.retiredBeforeNextDial())
            let whileReserved = group.resourceSnapshot().getOrThrow()
            @Expect(whileReserved.routes.size, 1)
            @Expect(resourceOriginCount(whileReserved, "http://192.0.2.31:80"), 0)
            @Expect(resourceOriginCount(whileReserved, "http://192.0.2.32:80"), 1)
            @Expect(whileReserved.total.reservedConnections, 1)
            secondWire.consumeClientPreface()
            secondWire.sendHttp2Settings()
            let secondStream = secondOpening.await()
            @Expect(group.resourceSnapshot().getOrThrow().total.activeConnections, 1)
            spawnScoped { secondStream.close() }.await()
            spawnScoped { client.close() }.await()
            @Expect(group.resourceSnapshot().getOrThrow().routes.isEmpty())
        } finally {
            try { spawnScoped { client.close() }.await() }
            finally { spawnScoped { dialer.closePeers() }.await() }
        }
    }

    @TestCase
    func cancellationDuringPhysicalReclaimDetachImmediatelyFreesGroupCapacity(): Unit {
        let clock = BufferClock()
        let dialer = MeteredTcpDialer(clock: clock)
        let group = meteredGroup(2)
        let physical = Http2PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1)
        let policy = Http2PoolPolicy(group, base: Http2PoolPolicy(HttpRequestPolicy(), base: physical))
        let client = Http2Client(HttpRoute(HttpCleartextAssembly(dialer)), policy: policy)
        let stop = CancellationSource()
        let seen = [-1]
        try {
            let opening = spawnScoped { client.openRequest("http://192.0.2.31/first", "GET") }
            let wire = dialer.awaitWire()
            wire.consumeClientPreface()
            wire.sendHttp2Settings()
            let first = opening.await()
            clock.detached = { =>
                if (!stop.token.isCancellationRequested) {
                    stop.cancel()
                    seen[0] = group.snapshot().waiting
                }
            }
            let pending = spawnScoped {
                client.openRequest("http://192.0.2.32/next", "GET",
                    options: IOOptions(token: stop.token, deadline: Some(clock.now() + Duration.minute)))
            }
            client.awaitWaitersForTest(1)
            @Expect(group.snapshot().waiting, 1)
            spawnScoped { first.close() }.await()
            @Expect(@AssertThrows[IOException](pending.await()).kind, IOErrorKind.Cancelled)
            @Expect(seen[0], 0)
            @Expect(dialer.dials.load(), 1)
            @Expect(clock.time.pending, 0)
        } finally {
            try { spawnScoped { client.close() }.await() }
            finally { spawnScoped { dialer.closePeers() }.await() }
        }
    }

    @TestCase
    func adaptiveAlpnH1FallbackActivatesTheSamePhysicalChargeAfterSelection(): Unit {
        let group = meteredGroup(4)
        let dialer = MeteredTcpDialer()
        let fallback = H1AlpnFallback()
        let route = HttpRoute(HttpCleartextAssembly(dialer), adaptive: Some(fallback))
        let client = HttpAdaptiveClient(route, policy: meteredH2Policy(group))
        try {
            let opening = spawnScoped {
                client.request("https://192.0.2.33/adaptive", Http1ClientRequest(HttpMethod("GET")))
            }
            let wire = dialer.awaitWire()
            let head = wire.readHttp1RequestHead()
            @Expect(fallback.selections.load(), 1)
            @Expect(head.contains("GET /adaptive HTTP/1.1"))
            let active = group.resourceSnapshot().getOrThrow()
            @Expect(active.total.reservedConnections, 0)
            @Expect(active.total.activeConnections, 1)
            @Expect(resourceOriginCount(active, "https://192.0.2.33:443"), 1)
            wire.writePeer(ByteView("HTTP/1.1 204 No Content\r\n\r\n"))
            let response = opening.await()
            match (response) {
                case HttpAdaptiveResponse.Http1(message) =>
                    @Expect(message.head.status, 204u16)
                    spawnScoped { message.close() }.await()
                    @Expect(group.resourceSnapshot().getOrThrow().total.activeConnections, 1)
                case _ => throw IllegalStateException("adaptive ALPN fixture did not select HTTP/1.1")
            }
            spawnScoped { client.close() }.await()
            @Expect(group.resourceSnapshot().getOrThrow().routes.isEmpty())
        } finally {
            try { spawnScoped { client.close() }.await() }
            finally { spawnScoped { dialer.closePeers() }.await() }
        }
    }
}
