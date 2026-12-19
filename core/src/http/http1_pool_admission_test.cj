package oros.http

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.{CancellationSource, spawnScoped}
@When[test]
import oros.io.{AdmittedRequest, AttachedProvider, CapabilitySet, Completion, DirectMemoryStream, DirectReader,
    DirectResource, DirectWriter, EngineLimits, IOErrorKind, IOException, IOOptions, ProviderBinding, ProviderEngine,
    ProviderHost, ProviderStreamRetirement}
@When[test]
import oros.net.NetworkConnectionPoolSnapshot
@When[test]
import oros.testing.ManualClock
@When[test]
import oros.time.{Clock, MonotonicInstant, WakeToken}
@When[test]
import std.collection.ArrayList
@When[test]
import std.sync.{AtomicBool, AtomicInt64, Monitor}
@When[test]
import std.time.MonoTime
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private class PoolWitness {
    private let gate = Monitor()
    private var count: Int64 = 0
    func mark(): Unit { synchronized(gate) { count++; gate.notifyAll() } }
    func awaitCount(required!: Int64 = 1): Unit {
        let end = MonoTime.now() + 5 * Duration.second
        synchronized(gate) {
            while (count < required) {
                let remaining = end - MonoTime.now()
                if (remaining <= Duration.Zero) { throw IllegalStateException("missing pool witness") }
                gate.wait(timeout: remaining)
            }
        }
    }
}

@When[test]
private class PoolAlarm <: WakeToken {
    private let inner: WakeToken
    private let beforeDetach: () -> Unit
    init(inner: WakeToken, beforeDetach: () -> Unit) { this.inner = inner; this.beforeDetach = beforeDetach }
    public func cancelWake(): Unit {
        try { beforeDetach() } finally { inner.cancelWake() }
    }
}

@When[test]
private class PoolClock <: Clock {
    let manual = ManualClock()
    var beforeDetach: () -> Unit = { => () }
    var beforeNow: () -> Unit = { => () }
    var overrideSample: ?MonotonicInstant = None
    public func now(): MonotonicInstant {
        beforeNow()
        if (let Some(sample) <- overrideSample) { sample } else { manual.now() }
    }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        PoolAlarm(manual.scheduleWake(at, onDue), beforeDetach)
    }
}

@When[test]
private class PoolWire <: DirectReader & DirectWriter & DirectResource {
    let origin: HttpOrigin
    private let time: Clock
    private let request = DirectMemoryStream()
    private let responses: DirectMemoryStream
    let attempts = AtomicInt64(0)
    let retired = PoolWitness()
    private let done = AtomicBool(false)
    var beforeAbort: () -> Unit = { => () }
    var beforeClose: () -> Unit = { => () }

    init(origin: HttpOrigin, time: Clock, response!: String = "HTTP/1.1 204 No Content\r\n\r\n" * 12) {
        this.origin = origin
        this.time = time
        responses = DirectMemoryStream.fromBytes(ByteView(response))
    }
    public prop clock: Clock { get() { time } }
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        options.checkActive(time)
        responses.read(destination)
    }
    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        options.checkActive(time)
        request.write(source)
    }
    public func close(options!: IOOptions = IOOptions()): Unit { options.checkActive(time); beforeClose(); end() }
    public func abort(): Unit { beforeAbort(); end() }
    public func isClosed(): Bool { done.load() }
    func requestText(): String { String.fromUtf8(request.toArray()) }
    private func end(): Unit { attempts.fetchAdd(1); done.store(true); retired.mark() }
}

@When[test]
private class PoolRoute <: HttpConnectionAssembly {
    private let time: Clock
    private let used = ArrayList<PoolWire>()
    private let gate = Monitor()
    init(time: Clock) { this.time = time }
    var beforeAssembly: () -> Unit = { => () }
    public prop clock: Clock { get() { time } }
    public func assemble(origin: HttpOrigin, options!: IOOptions = IOOptions()): HttpDuplex {
        options.checkActive(time)
        beforeAssembly()
        let wire = PoolWire(origin, time)
        synchronized(gate) { used.add(wire) }
        HttpDuplex(wire, wire, wire)
    }
    func count(): Int64 { synchronized(gate) { used.size } }
    func wire(index: Int64): PoolWire { synchronized(gate) { used[index] } }
}

@When[test]
private class AdmissionPoolClock <: Clock {
    let manual = ManualClock()
    private let registrations = PoolWitness()
    public func now(): MonotonicInstant { manual.now() }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        let wake = manual.scheduleWake(at, onDue)
        registrations.mark()
        wake
    }
    func awaitRegistrations(required: Int64): Unit { registrations.awaitCount(required: required) }
}

@When[test]
private class UnconfirmedProviderClose <: ProviderBinding & AttachedProvider {
    private var host: ?ProviderHost = None
    var closes = 0
    var reportReceipt = false
    var afterShutdown: () -> Unit = { => () }
    public func attach(port: ProviderHost): AttachedProvider { host = Some(port); this }
    public func invoke(request: AdmittedRequest): Unit {
        if (let Close <- request.request) {
            closes++
            host.getOrThrow().publish(request.admission, Completion.forIOFailure(IOErrorKind.Faulted.statusCode, 0,
                nativeStatus: 5), true)
        } else { throw IllegalStateException("expected terminal request only") }
    }
    public func shutdown(): Unit {
        if (reportReceipt) { (host.getOrThrow() as ProviderStreamRetirement).getOrThrow().confirmStreamEndpointReleased() }
        afterShutdown()
    }
}

@When[test]
private class UnconfirmedProviderRoute <: HttpConnectionAssembly {
    private let terminal: DirectResource
    var dials = 0
    var beforeReturn: () -> Unit = { => () }
    var wireClock: ?Clock = None
    init(terminal: DirectResource) { this.terminal = terminal }
    public prop clock: Clock { get() { terminal.clock } }
    public func assemble(origin: HttpOrigin, options!: IOOptions = IOOptions()): HttpDuplex {
        dials++
        let time = if (let Some(value) <- wireClock) { value } else { clock }
        let wire = PoolWire(origin, time, response: "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n")
        beforeReturn()
        HttpDuplex(wire, wire, terminal)
    }
}

@When[test]
@Test
func anAlreadyClosedStreamWithoutPhysicalEvidenceDoesNotRefundThePoolSlot(): Unit {
    spawnScoped {
        let engine = ProviderEngine(EngineLimits(4096, 2, 1), ManualClock())
        try {
            let binding = UnconfirmedProviderClose()
            let capabilities = CapabilitySet(CapabilitySet.StreamDuplexOperations, 4096, 4096)
            let stream = engine.bindStream(binding, capabilities).direct
            let route = UnconfirmedProviderRoute(stream)
            let client = HttpClient(HttpRoute(route), poolPolicy: Some(Http1PoolPolicy(maximumConnections: 1,
                maximumConnectionsPerOrigin: 1, maximumIdleConnections: 1, maximumWaiters: 0)))
            let response = requestPool(client, "http://example.test/")
            let fault = @AssertThrows[IOException](response.release())
            @Expect(fault.kind == IOErrorKind.Faulted && fault.nativeStatus == 5)
            @Expect(stream.isClosed() && !stream.endpointRetirementConfirmed())
            let unavailable = @AssertThrows[HttpAssemblyException](requestPool(client, "http://other.example.test/"))
            @Expect(unavailable.code == HttpAssemblyErrorCode.MessageFailed)
            @Expect(refEq(@AssertThrows[IOException](client.close()), fault))
            @Expect(route.dials, 1)
            @Expect(binding.closes, 1)
        } finally { engine.shutdown() }
    }.await()
}

@When[test]
@Test
func providerShutdownBeforeHttpCloseOrAbortCannotReturnAnUnconfirmedPoolSlot(): Unit {
    for (abort in [false, true]) {
        spawnScoped {
            let engine = ProviderEngine(EngineLimits(4096, 2, 1), ManualClock())
            let binding = UnconfirmedProviderClose()
            let capabilities = CapabilitySet(CapabilitySet.StreamDuplexOperations, 4096, 4096)
            let stream = engine.bindStream(binding, capabilities).direct
            let route = UnconfirmedProviderRoute(stream)
            let client = HttpClient(HttpRoute(route), poolPolicy: Some(Http1PoolPolicy(maximumConnections: 1,
                maximumConnectionsPerOrigin: 1, maximumIdleConnections: 1, maximumWaiters: 0)))
            let response = requestPool(client, "http://example.test/")
            engine.shutdown()
            @Expect(stream.isClosed() && !stream.endpointRetirementConfirmed())
            let fault = @AssertThrows[HttpAssemblyException](
                if (abort) { response.abort() } else { response.close() })
            @Expect(fault.code == HttpAssemblyErrorCode.MessageFailed)
            let unavailable = @AssertThrows[HttpAssemblyException](requestPool(client, "http://other.example.test/"))
            @Expect(unavailable.code == HttpAssemblyErrorCode.MessageFailed)
            @Expect(refEq(@AssertThrows[HttpAssemblyException](client.close()), fault))
            @Expect(route.dials, 1)
            @Expect(binding.closes, 1)
        }.await()
    }
}

@When[test]
@Test
func cancelledAssemblyStillChargesAPreclosedStreamWithoutARetirementReceipt(): Unit {
    spawnScoped {
        let engine = ProviderEngine(EngineLimits(4096, 2, 1), ManualClock())
        let binding = UnconfirmedProviderClose()
        let capabilities = CapabilitySet(CapabilitySet.StreamDuplexOperations, 4096, 4096)
        let stream = engine.bindStream(binding, capabilities).direct
        let stop = CancellationSource()
        let route = UnconfirmedProviderRoute(stream)
        route.beforeReturn = { => engine.shutdown(); stop.cancel() }
        let client = HttpClient(HttpRoute(route), poolPolicy: Some(Http1PoolPolicy(maximumConnections: 1,
            maximumConnectionsPerOrigin: 1, maximumIdleConnections: 1, maximumWaiters: 0)))
        let cancelled = @AssertThrows[IOException](
            requestPool(client, "http://example.test/", options: IOOptions(token: stop.token)))
        @Expect(cancelled.kind == IOErrorKind.Cancelled && cancelled.transferred == 0)
        @Expect(!stream.endpointRetirementConfirmed())
        let unavailable = @AssertThrows[HttpAssemblyException](requestPool(client, "http://other.example.test/"))
        @Expect(unavailable.code == HttpAssemblyErrorCode.MessageFailed)
        let fault = @AssertThrows[HttpAssemblyException](client.close())
        @Expect(fault.code == HttpAssemblyErrorCode.MessageFailed)
        @Expect(route.dials, 1)
        @Expect(binding.closes, 1)
    }.await()
}

@When[test]
private class RefusingH2HealthClock <: Clock {
    let original = IllegalStateException("The H2 health clock refused its first sample")
    public func now(): MonotonicInstant { throw original }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken { throw original }
}

@When[test]
@Test
func unprovedPreclosedStreamRemainsChargedAfterEitherH2StartupFailure(): Unit {
    for (constructing in [false, true]) {
        spawnScoped {
            let engine = ProviderEngine(EngineLimits(4096, 2, 1), ManualClock())
            let binding = UnconfirmedProviderClose()
            let stream = engine.bindStream(binding, CapabilitySet(CapabilitySet.StreamDuplexOperations, 4096, 4096)).direct
            let route = UnconfirmedProviderRoute(stream)
            let stop = CancellationSource()
            let broken = RefusingH2HealthClock()
            if (constructing) { route.wireClock = Some(broken) }
            route.beforeReturn = { =>
                engine.shutdown()
                if (!constructing) { stop.cancel() }
            }
            let client = Http2Client(HttpRoute(route), policy: Http2PoolPolicy(maximumConnections: 1,
                maximumConnectionsPerOrigin: 1, maximumWaiters: 0),
                healthPolicy: if (constructing) { Some(Http2HealthPolicy()) } else { None })
            let options = IOOptions(token: stop.token)
            if (constructing) {
                let failure = @AssertThrows[IllegalStateException](client.openRequest("http://example.test/", "GET", options: options))
                @Expect(refEq(failure, broken.original))
            } else {
                let failure = @AssertThrows[IOException](client.openRequest("http://example.test/", "GET", options: options))
                @Expect(failure.kind == IOErrorKind.Cancelled && failure.transferred == 0)
            }
            @Expect(client.observationSnapshot().quarantined, 1)
            let busy = @AssertThrows[IOException](client.openRequest("http://other.example.test/", "GET"))
            @Expect(busy.kind == IOErrorKind.Busy && busy.transferred == 0)
            @Expect(@AssertThrows[HttpAssemblyException](client.close()).code == HttpAssemblyErrorCode.MessageFailed)
            @Expect(!client.isClosed() && route.dials == 1 && binding.closes == 1)
        }.await()
    }
}

@When[test]
@Test
func failedH2ConstructionKeepsItsPrimaryAndRefundsOnlyTheProvenWire(): Unit {
    spawnScoped {
        let engine = ProviderEngine(EngineLimits(4096, 2, 1), ManualClock())
        try {
            let binding = UnconfirmedProviderClose()
            binding.reportReceipt = true
            let stream = engine.bindStream(binding, CapabilitySet(CapabilitySet.StreamDuplexOperations, 4096, 4096)).direct
            let route = UnconfirmedProviderRoute(stream)
            let broken = RefusingH2HealthClock()
            route.wireClock = Some(broken)
            let client = Http2Client(HttpRoute(route), policy: Http2PoolPolicy(maximumConnections: 1,
                maximumConnectionsPerOrigin: 1, maximumWaiters: 0), healthPolicy: Some(Http2HealthPolicy()))
            for (host in ["example.test", "other.example.test"]) {
                let failure = @AssertThrows[IllegalStateException](client.openRequest("http://${host}/", "GET"))
                @Expect(refEq(failure, broken.original))
                @Expect(client.observationSnapshot().quarantined, 0)
            }
            client.close()
            @Expect(client.isClosed() && route.dials == 2 && binding.closes == 1)
        } finally { engine.shutdown() }
    }.await()
}

@When[test]
@Test
func guardedAndGracefulH2ShutdownCannotRetireAnUnprovedPreclosedStream(): Unit {
    spawnScoped {
        let time = ManualClock()
        let engine = ProviderEngine(EngineLimits(4096, 2, 1), time)
        let binding = UnconfirmedProviderClose()
        let stream = engine.bindStream(binding, CapabilitySet(CapabilitySet.StreamDuplexOperations, 4096, 4096)).direct
        engine.shutdown()
        let guarded = HttpAssemblyRetirement(trackOpeningAbort: true)
        guarded.bind(stream)
        let unconfirmed = @AssertThrows[HttpAssemblyException](guarded.abort())
        @Expect(refEq(@AssertThrows[HttpAssemblyException](guarded.abandon()), unconfirmed))
        let sink = PoolWire(HttpOrigin.parse("http://example.test/"), time)
        let writer = Http2WriteScheduler(sink, terminal: Some(stream))
        writer.close()
        writer.run()
        let failure = @AssertThrows[HttpAssemblyException](writer.finishTransport())
        @Expect(failure.code == HttpAssemblyErrorCode.MessageFailed)
        @Expect(!writer.transportRetired() && binding.closes == 1)
    }.await()
}

@When[test]
private class LateDirectSelection <: HttpAdaptiveSecuringAssembly {
    private let result: HttpDuplex
    private let stop: CancellationSource
    init(result: HttpDuplex, stop: CancellationSource) { this.result = result; this.stop = stop }
    public func authenticateAdaptive(origin: HttpOrigin, wire: HttpDuplex,
        registerRetirementCheck: (() -> Unit) -> Unit, options: IOOptions): HttpAuthenticatedSelection {
        registerRetirementCheck({ => () })
        stop.cancel()
        HttpAuthenticatedSelection.Http1(result)
    }
}

@When[test]
@Test
func cancelledAdaptiveSelectionCannotRefundItsUnprovedPreclosedStream(): Unit {
    spawnScoped {
        let time = ManualClock()
        let engine = ProviderEngine(EngineLimits(4096, 2, 1), time)
        let binding = UnconfirmedProviderClose()
        let stream = engine.bindStream(binding, CapabilitySet(CapabilitySet.StreamDuplexOperations, 4096, 4096)).direct
        engine.shutdown()
        let stop = CancellationSource()
        let raw = PoolRoute(time)
        let adapter = LateDirectSelection(HttpDuplex.of(stream), stop)
        let client = HttpAdaptiveClient(HttpRoute(raw, adaptive: Some(adapter)),
            policy: Http2PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1, maximumWaiters: 0))
        let request = Http1ClientRequest(HttpMethod("GET"))
        let error = @AssertThrows[HttpProtocolAcquisitionFailure](
            client.request("https://example.test/", request, options: IOOptions(token: stop.token)))
        let stopped = (error.primary as IOException).getOrThrow()
        @Expect(stopped.kind == IOErrorKind.Cancelled && stopped.transferred == 0)
        error.checkTransportRetirement()
        let selectionFault = @AssertThrows[HttpAssemblyException](error.checkSecurityRetirement())
        @Expect(selectionFault.code == HttpAssemblyErrorCode.MessageFailed)
        @Expect(client.observationSnapshot().quarantined, 1)
        let busy = @AssertThrows[IOException](client.request("https://other.example.test/", request))
        @Expect(busy.kind == IOErrorKind.Busy && busy.transferred == 0)
        @Expect(@AssertThrows[HttpAssemblyException](client.close()).code == HttpAssemblyErrorCode.MessageFailed)
        @Expect(!client.isClosed() && raw.count() == 1 && raw.wire(0).attempts.load() == 1 && binding.closes == 1)
    }.await()
}

@When[test]
private class HeldH2Reader <: DirectReader {
    private let time: Clock
    private let gate = Monitor()
    private var entered = false
    private var released = false
    init(time: Clock) { this.time = time }
    public prop clock: Clock { get() { time } }
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        synchronized(gate) {
            entered = true
            gate.notifyAll()
            while (!released) { gate.wait() }
        }
        0
    }
    func waitUntilRead() { synchronized(gate) { while (!entered) { gate.wait() } } }
    func release() { synchronized(gate) { released = true; gate.notifyAll() } }
}

@When[test]
@Test
func sameH2CloseDiagnosticJoinsTheReaderOnlyWithPhysicalReceipt(): Unit {
    for (confirmed in [false, true]) {
        spawnScoped {
            let time = ManualClock()
            let engine = ProviderEngine(EngineLimits(4096, 2, 1), time)
            let binding = UnconfirmedProviderClose()
            binding.reportReceipt = confirmed
            let shutdownReached = PoolWitness()
            binding.afterShutdown = { => shutdownReached.mark() }
            let stream = engine.bindStream(binding, CapabilitySet(CapabilitySet.StreamDuplexOperations, 4096, 4096)).direct
            let reader = HeldH2Reader(time)
            let sink = PoolWire(HttpOrigin.parse("http://example.test/"), time)
            let connection = Http2Connection.client(HttpDuplex(reader, sink, stream))
            try {
                connection.start()
                reader.waitUntilRead()
                let finishing = spawnScoped { connection.finish() }
                shutdownReached.awaitCount()
                @Expect(!connection.retirementConfirmed())
                if (confirmed) { reader.release() }
                let failure = @AssertThrows[IOException](finishing.await())
                @Expect(failure.kind == IOErrorKind.Faulted && failure.nativeStatus == 5 && failure.transferred == 0)
                @Expect(connection.retirementConfirmed(), confirmed)
                let again = @AssertThrows[IOException](connection.finish())
                @Expect(refEq(failure, again) && binding.closes == 1)
            } finally {
                reader.release()
                engine.shutdown()
            }
        }.await()
    }
}

@When[test]
private func smallPool(route: PoolRoute, waiters!: Int64 = 3, idle!: Int64 = 1, age!: Duration = 90 * Duration.second): HttpClient {
    HttpClient(HttpRoute(route), poolPolicy: Some(Http1PoolPolicy(maximumConnections: 1,
        maximumConnectionsPerOrigin: 1, maximumIdleConnections: idle, maximumWaiters: waiters, idleTimeout: age)))
}

@When[test]
private func requestPool(client: HttpClient, url: String, options!: IOOptions = IOOptions()): Http1Response {
    client.request(url, Http1ClientRequest(HttpMethod("GET")), options: options)
}

@When[test]
@Test
class Http1ConfiguredPoolTest {
    @TestCase
    func rotatesOriginsAfterGrantWithoutReorderingTheSameOriginsClaims(): Unit {
        spawnScoped {
            let route = PoolRoute(ManualClock())
            let client = smallPool(route)
            let registered = PoolWitness()
            client.testPoolBoundary({ step => if (step == "register") { registered.mark() } })
            let first = requestPool(client, "http://example.test/original")
            let a1 = spawnScoped { requestPool(client, "http://EXAMPLE.test:80/a1") }
            registered.awaitCount()
            let a2 = spawnScoped { requestPool(client, "http://example.test/a2") }
            registered.awaitCount(required: 2)
            let b1 = spawnScoped { requestPool(client, "http://example.test:81/b1") }
            registered.awaitCount(required: 3)
            try {
                @Expect(route.count(), 1)
                @Expect(first.release() == Http1Release.Reusable)
                let next = a1.await()
                @Expect(route.count(), 1)
                @Expect(route.wire(0).requestText().contains("GET /a1 HTTP/1.1\r\n"))
                @Expect(!route.wire(0).requestText().contains("GET /a2 "))
                next.release()
                let other = b1.await()
                @Expect(route.count(), 2)
                @Expect(route.wire(0).isClosed() && route.wire(0).attempts.load() == 1)
                @Expect(route.wire(1).origin.port, 81)
                @Expect(route.wire(1).requestText().contains("GET /b1 HTTP/1.1\r\n"))
                other.release()
                a2.await().release()
                @Expect(route.count(), 3)
                @Expect(route.wire(2).requestText().contains("GET /a2 HTTP/1.1\r\n"))
            } finally { client.close() }
        }.await()
    }

    @TestCase
    func cancellationWithdrawsTheOnlyWaiterAndRetainsTheHealthyConnection(): Unit {
        spawnScoped {
            let route = PoolRoute(ManualClock())
            let client = smallPool(route, waiters: 1)
            let parked = PoolWitness()
            client.testPoolBoundary({ step => if (step == "park") { parked.mark() } })
            let active = requestPool(client, "http://example.test/one")
            let stop = CancellationSource()
            let waiting = spawnScoped { @AssertThrows[IOException](requestPool(client, "http://example.test/stopped",
                options: IOOptions(token: stop.token))) }
            try {
                parked.awaitCount()
                let overflow = @AssertThrows[HttpAssemblyException](requestPool(client, "http://other.example.test/overflow"))
                @Expect(overflow.code == HttpAssemblyErrorCode.MessageFailed)
                stop.cancel()
                let error = waiting.await()
                @Expect(error.kind == IOErrorKind.Cancelled && error.transferred == 0)
                let snapshot = client.observationSnapshot()
                @Expect(snapshot.queuedRequests == 0 && snapshot.leasedConnections == 1)
                @Expect(route.count(), 1)
                active.release()
                requestPool(client, "http://example.test/two").release()
                @Expect(route.count(), 1)
                let seen = route.wire(0).requestText()
                @Expect(seen.contains("GET /two ") && !seen.contains("GET /stopped ") && !seen.contains("GET /overflow "))
            } finally { client.close() }
        }.await()
    }

    @TestCase
    func deadlineWinsBeforeSleepEvenAfterCapacityReturns(): Unit {
        spawnScoped {
            let clock = ManualClock()
            let route = PoolRoute(clock)
            let client = smallPool(route, waiters: 1)
            let parked = PoolWitness()
            let resume = PoolWitness()
            client.testPoolBoundary({ step => if (step == "park") { parked.mark(); resume.awaitCount() } })
            let active = requestPool(client, "http://example.test/active")
            let budget = IOOptions(deadline: Some(clock.now() + Duration.second))
            let waiting = spawnScoped { @AssertThrows[IOException](requestPool(client, "http://example.test/expired", options: budget)) }
            try {
                parked.awaitCount()
                @Expect(clock.pending, 1)
                clock.advance(Duration.second)
                @Expect(active.release() == Http1Release.Reusable)
                resume.mark()
                let stopped = waiting.await()
                @Expect(stopped.kind == IOErrorKind.TimedOut && stopped.transferred == 0)
                @Expect(clock.pending, 0)
                @Expect(route.count(), 1)
                @Expect(!route.wire(0).requestText().contains("GET /expired "))
            } finally { resume.mark(); client.close() }
        }.await()
    }

    @TestCase
    func idleTimeoutAndAbsoluteReuseAgeHaveSeparateInclusiveBoundaries(): Unit {
        spawnScoped {
            for (absolute in [false, true]) {
                let clock = ManualClock()
                let route = PoolRoute(clock)
                let client = smallPool(route, age: (if (absolute) { 1000 } else { 90 }) * Duration.second)
                let url = "http://example.test/"
                try {
                    @Expect(requestPool(client, url).release() == Http1Release.Reusable)
                    clock.advance((if (absolute) { 599 } else { 89 }) * Duration.second)
                    let last = requestPool(client, url)
                    @Expect(route.count(), 1)
                    if (absolute) { last.release() }
                    clock.advance(Duration.second)
                    if (!absolute) {
                        /* Reusing resets idle age; hold the lease across the
                         * old idle deadline and idle it for a fresh 90s. */
                        @Expect(last.release() == Http1Release.Reusable)
                        clock.advance(90 * Duration.second)
                    }
                    requestPool(client, url).release()
                    @Expect(route.count(), 2)
                    @Expect(route.wire(0).isClosed() && route.wire(0).attempts.load() == 1)
                } finally { client.close() }
            }
        }.await()
    }

    @TestCase
    func activeConnectionsConsumePerOriginAndTotalLimitsAndZeroIdleReallyRetires(): Unit {
        spawnScoped {
            let route = PoolRoute(ManualClock())
            let policy = Http1PoolPolicy(maximumConnections: 2, maximumConnectionsPerOrigin: 1,
                maximumIdleConnections: 0, maximumWaiters: 0)
            let client = HttpClient(HttpRoute(route), poolPolicy: Some(policy))
            try {
                let first = requestPool(client, "http://example.test/")
                let _ = @AssertThrows[HttpAssemblyException](requestPool(client, "http://example.test:80/two"))
                let other = requestPool(client, "http://example.test:81/")
                let _ = @AssertThrows[HttpAssemblyException](requestPool(client, "http://example.test:82/three"))
                @Expect(route.count(), 2)
                @Expect(first.release() == Http1Release.Discarded)
                @Expect(route.wire(0).isClosed() && route.wire(0).attempts.load() == 1)
                @Expect(requestPool(client, "http://example.test:82/three").release() == Http1Release.Discarded)
                @Expect(route.count(), 3)
                @Expect(other.release() == Http1Release.Discarded)
            } finally { client.close() }
        }.await()
    }

    @TestCase
    func hardLimitRetainsTheVictimsChargeUntilActualAbort(): Unit {
        spawnScoped {
            let clock = ManualClock()
            let route = PoolRoute(clock)
            let client = smallPool(route, waiters: 0)
            let entered = PoolWitness()
            let resume = PoolWitness()
            requestPool(client, "http://example.test/old").release()
            route.wire(0).beforeAbort = { => entered.mark(); resume.awaitCount() }
            let budget = IOOptions(deadline: Some(clock.now() + Duration.second))
            let waiting = spawnScoped { @AssertThrows[IOException](requestPool(client, "http://other.example.test/never", options: budget)) }
            try {
                entered.awaitCount()
                @Expect(!route.wire(0).isClosed())
                let _ = @AssertThrows[HttpAssemblyException](requestPool(client, "http://example.test/no-early-credit"))
                @Expect(route.count(), 1)
                clock.advance(Duration.second)
                resume.mark()
                let stopped = waiting.await()
                @Expect(stopped.kind == IOErrorKind.TimedOut && stopped.transferred == 0)
                @Expect(route.count(), 1)
                @Expect(route.wire(0).isClosed() && route.wire(0).attempts.load() == 1)
                requestPool(client, "http://other.example.test/after-retirement").release()
                @Expect(route.count(), 2)
            } finally { resume.mark(); client.close() }
        }.await()
    }

    @TestCase
    func closeDoesNotReturnUntilTheWaitersDeadlineRegistrationHasDetached(): Unit {
        spawnScoped {
            let clock = PoolClock()
            let route = PoolRoute(clock)
            let client = smallPool(route)
            let parked = PoolWitness()
            let retiring = PoolWitness()
            let allow = PoolWitness()
            let closeReturned = AtomicBool(false)
            client.testPoolBoundary({ step => if (step == "park") { parked.mark() } })
            clock.beforeDetach = { => retiring.mark(); allow.awaitCount() }
            let body = requestPool(client, "http://example.test/active")
            let opts = IOOptions(deadline: Some(clock.now() + Duration.minute))
            let waiting = spawnScoped { @AssertThrows[HttpAssemblyException](requestPool(client, "http://example.test/closed", options: opts)) }
            try {
                parked.awaitCount()
                let closing = spawnScoped { client.close(); closeReturned.store(true) }
                retiring.awaitCount()
                route.wire(0).retired.awaitCount()
                @Expect(clock.manual.pending, 1)
                @Expect(!closeReturned.load())
                allow.mark()
                @Expect(waiting.await().code == HttpAssemblyErrorCode.MessageFailed)
                closing.await()
                @Expect(closeReturned.load() && clock.manual.pending == 0)
                @Expect(route.count(), 1)
                @Expect(body.release() == Http1Release.Discarded)
            } finally { allow.mark(); client.close() }
        }.await()
    }

    @TestCase
    func aGrantDelayedByStopDetachCannotStartTheFactoryAfterClose(): Unit {
        spawnScoped {
            let clock = PoolClock()
            let route = PoolRoute(clock)
            let client = smallPool(route, idle: 0)
            let parked = PoolWitness()
            let detaching = PoolWitness()
            let resumeDetach = PoolWitness()
            let sealing = PoolWitness()
            let resumeClose = PoolWitness()
            clock.beforeDetach = { => detaching.mark(); resumeDetach.awaitCount() }
            client.testPoolBoundary({ step =>
                if (step == "park") { parked.mark() }
                if (step == "close") { sealing.mark(); resumeClose.awaitCount() }
            })
            let active = requestPool(client, "http://example.test/active")
            let opts = IOOptions(deadline: Some(clock.now() + Duration.minute))
            let waiting = spawnScoped { @AssertThrows[HttpAssemblyException](requestPool(client, "http://other.example.test/late", options: opts)) }
            try {
                parked.awaitCount()
                @Expect(active.release() == Http1Release.Discarded)
                detaching.awaitCount()
                let closing = spawnScoped { client.close() }
                sealing.awaitCount()
                resumeDetach.mark()
                @Expect(waiting.await().code == HttpAssemblyErrorCode.MessageFailed)
                @Expect(route.count(), 1)
                @Expect(clock.manual.pending, 0)
                resumeClose.mark()
                closing.await()
            } finally { resumeDetach.mark(); resumeClose.mark(); client.close() }
        }.await()
    }

    @TestCase
    func failedWaitDetachRollsBackItsGrantAndKeepsTheOriginalFailure(): Unit {
        spawnScoped {
            let clock = PoolClock()
            let route = PoolRoute(clock)
            let client = smallPool(route, waiters: 1, idle: 0)
            let parked = PoolWitness()
            let failure = IllegalStateException("wait notification detach failed")
            clock.beforeDetach = { => throw failure }
            client.testPoolBoundary({ step => if (step == "park") { parked.mark() } })
            let active = requestPool(client, "http://example.test/active")
            let opts = IOOptions(deadline: Some(clock.now() + Duration.minute))
            let waiting = spawnScoped { @AssertThrows[IllegalStateException](requestPool(client, "http://other.example.test/failed", options: opts)) }
            try {
                parked.awaitCount()
                @Expect(active.release() == Http1Release.Discarded)
                @Expect(refEq(waiting.await(), failure))
                @Expect(route.count(), 1)
                @Expect(clock.manual.pending, 0)
                @Expect(requestPool(client, "http://other.example.test/retry").release() == Http1Release.Discarded)
                @Expect(route.count(), 2)
                @Expect(route.wire(1).requestText().contains("GET /retry "))
            } finally { client.close() }
        }.await()
    }

    @TestCase
    func aLeaseReachingMaximumAgeRetiresOnReturnEvenWithIdleRoom(): Unit {
        spawnScoped {
            let clock = ManualClock()
            let route = PoolRoute(clock)
            let client = smallPool(route, age: 1000 * Duration.second)
            try {
                let active = requestPool(client, "http://example.test/")
                clock.advance(600 * Duration.second)
                @Expect(!route.wire(0).isClosed())
                @Expect(active.release() == Http1Release.Discarded)
                @Expect(route.wire(0).isClosed() && route.wire(0).attempts.load() == 1)
                requestPool(client, "http://example.test/renewed").release()
                @Expect(route.count(), 2)
            } finally { client.close() }
        }.await()
    }

    @TestCase
    func maximumIdleCountsDifferentOriginsAndDisposesTheAdditionalReturn(): Unit {
        spawnScoped {
            let route = PoolRoute(ManualClock())
            let policy = Http1PoolPolicy(maximumConnections: 2, maximumConnectionsPerOrigin: 1,
                maximumIdleConnections: 1, maximumWaiters: 0)
            let client = HttpClient(HttpRoute(route), poolPolicy: Some(policy))
            try {
                let a = requestPool(client, "http://example.test/")
                let b = requestPool(client, "http://other.example.test/")
                @Expect(a.release() == Http1Release.Reusable)
                @Expect(b.release() == Http1Release.Discarded)
                @Expect(!route.wire(0).isClosed() && route.wire(1).isClosed())
                @Expect(route.wire(1).attempts.load(), 1)
                @Expect(requestPool(client, "http://EXAMPLE.test:80/next").release() == Http1Release.Reusable)
                @Expect(route.count(), 2)
            } finally { client.close() }
        }.await()
    }

    @TestCase
    func retirementEvictsIdleAndDrainsPublishedWorkWithoutReusingEither(): Unit {
        spawnScoped {
            let clock = ManualClock()
            let route = PoolRoute(clock)
            let policy = Http1PoolPolicy(maximumConnections: 2, maximumConnectionsPerOrigin: 2,
                maximumIdleConnections: 2)
            let client = HttpClient(HttpRoute(route), poolPolicy: Some(policy))
            try {
                let active = requestPool(client, "http://example.test/active")
                let idle = requestPool(client, "http://example.test/idle")
                idle.release()
                let before = client.observationSnapshot()
                @Expect(before.leasedConnections, 1)
                @Expect(before.idleConnections, 1)
                @Expect(before.drainingConnections, 0)
                @Expect(before.activeStreams + before.reservedStreams, 0)
                client.retire()
                let draining = client.observationSnapshot()
                @Expect(draining.leasedConnections, 1)
                @Expect(draining.idleConnections, 0)
                @Expect(draining.drainingConnections, 1)
                @Expect(!route.wire(0).isClosed() && route.wire(1).isClosed())
                let _ = @AssertThrows[HttpAssemblyException](requestPool(client, "http://example.test/refused"))
                @Expect(route.count(), 2)
                @Expect(active.release() == Http1Release.Discarded)
                let _ = @AssertThrows[IllegalStateException](active.release())
                @Expect(route.wire(0).attempts.load(), 1)
                @Expect(route.wire(1).attempts.load(), 1)
                @Expect(client.observationSnapshot().drainingConnections, 0)
            } finally { client.close() }
        }.await()
    }

    @TestCase
    func authorizedFactoryCanDeliverAfterRetirementButNotAfterStrictClose(): Unit {
        spawnScoped {
            for (strict in [false, true]) {
                let route = PoolRoute(ManualClock())
                let client = smallPool(route)
                let entered = PoolWitness()
                let resume = PoolWitness()
                let sealing = PoolWitness()
                route.beforeAssembly = { => entered.mark(); resume.awaitCount() }
                client.testPoolBoundary({ step => if (step == "close") { sealing.mark() } })
                let pending = spawnScoped {
                    try { Some(requestPool(client, "http://example.test/in-flight")) }
                    catch (_: HttpAssemblyException) { None<Http1Response> }
                }
                try {
                    entered.awaitCount()
                    let before = client.observationSnapshot()
                    @Expect(before.connectingConnections, 1)
                    @Expect(before.leasedConnections, 0)
                    if (strict) {
                        let closing = spawnScoped { client.close() }
                        sealing.awaitCount()
                        @Expect(client.observationSnapshot().drainingConnections, 1)
                        resume.mark()
                        @Expect(pending.await().isNone())
                        closing.await()
                        @Expect(!route.wire(0).requestText().contains("GET /in-flight "))
                    } else {
                        client.retire()
                        @Expect(client.observationSnapshot().drainingConnections, 1)
                        resume.mark()
                        let granted = pending.await().getOrThrow()
                        @Expect(route.wire(0).requestText().contains("GET /in-flight "))
                        @Expect(!route.wire(0).isClosed())
                        @Expect(granted.release() == Http1Release.Discarded)
                    }
                    @Expect(route.wire(0).isClosed() && route.wire(0).attempts.load() == 1)
                    let after = client.observationSnapshot()
                    @Expect(after.connectingConnections + after.drainingConnections + after.leasedConnections, 0)
                } finally { resume.mark(); client.close() }
            }
        }.await()
    }

    @TestCase
    func strictCloseJoinsThePhysicalIdleRetirementAlreadyClaimedByAnotherCaller(): Unit {
        spawnScoped {
            let route = PoolRoute(ManualClock())
            let client = smallPool(route)
            requestPool(client, "http://example.test/").release()
            let inClose = PoolWitness()
            let sealing = PoolWitness()
            let resume = PoolWitness()
            let returned = AtomicBool(false)
            route.wire(0).beforeClose = { => inClose.mark(); resume.awaitCount() }
            client.testPoolBoundary({ step => if (step == "close") { sealing.mark() } })
            let draining = spawnScoped { client.retire() }
            try {
                inClose.awaitCount()
                @Expect(client.observationSnapshot().drainingConnections, 1)
                let closing = spawnScoped { client.close(); returned.store(true) }
                sealing.awaitCount()
                @Expect(!returned.load() && !route.wire(0).isClosed())
                resume.mark()
                draining.await()
                closing.await()
                @Expect(returned.load() && route.wire(0).attempts.load() == 1)
                @Expect(client.observationSnapshot().drainingConnections, 0)
            } finally { resume.mark(); client.close() }
        }.await()
    }

    @TestCase
    func snapshotRetriesIfCountersChangeDuringTheClockSampleAndCannotMixClockDomains(): Unit {
        spawnScoped {
            let clock = PoolClock()
            let route = PoolRoute(clock)
            let client = smallPool(route)
            let a = requestPool(client, "http://example.test/")
            let parked = PoolWitness()
            let expose = PoolWitness()
            let attempts = AtomicInt64(0)
            try {
                let sample = spawnScoped {
                    let thread = Thread.currentThread.id
                    clock.beforeNow = { =>
                        if (Thread.currentThread.id == thread && attempts.fetchAdd(1) == 0) {
                            parked.mark()
                            expose.awaitCount()
                        }
                    }
                    client.observationSnapshot()
                }
                parked.awaitCount()
                a.release()
                clock.manual.advance(Duration.second)
                expose.mark()
                let observed = sample.await()
                @Expect(attempts.load(), 2)
                @Expect(observed.idleConnections, 1)
                @Expect(observed.leasedConnections, 0)
                @Expect(observed.sampledAt - clock.now(), Duration.Zero)
                let unrelated = NetworkConnectionPoolSnapshot(ManualClock().now(), leasedConnections: 1)
                let _ = @AssertThrows[IllegalArgumentException](observed.combinedWith(unrelated))
                let later = NetworkConnectionPoolSnapshot(clock.now() + Duration.second, activeStreams: 2)
                let aggregate = observed.combinedWith(later)
                @Expect(aggregate.idleConnections, 1)
                @Expect(aggregate.activeStreams, 2)
                @Expect(aggregate.sampledAt - observed.sampledAt, Duration.second)
            } finally { expose.mark(); client.close() }
        }.await()
    }

    @TestCase
    func retireSealsWaitersWithoutCancellingThePublishedExchangeOrWaitingForTheirTimers(): Unit {
        spawnScoped {
            let clock = PoolClock()
            let route = PoolRoute(clock)
            let client = smallPool(route)
            let parked = PoolWitness()
            let detaching = PoolWitness()
            let resume = PoolWitness()
            clock.beforeDetach = { => detaching.mark(); resume.awaitCount() }
            client.testPoolBoundary({ step => if (step == "park") { parked.mark() } })
            let active = requestPool(client, "http://example.test/live")
            let opts = IOOptions(deadline: Some(clock.now() + Duration.minute))
            let waiting = spawnScoped { @AssertThrows[HttpAssemblyException](requestPool(client, "http://example.test/queued", options: opts)) }
            try {
                parked.awaitCount()
                @Expect(client.observationSnapshot().queuedRequests, 1)
                client.retire()
                detaching.awaitCount()
                let drained = client.observationSnapshot()
                @Expect(drained.queuedRequests, 0)
                @Expect(drained.leasedConnections, 1)
                @Expect(drained.drainingConnections, 1)
                @Expect(clock.manual.pending, 1)
                @Expect(!route.wire(0).isClosed())
                resume.mark()
                @Expect(waiting.await().code == HttpAssemblyErrorCode.MessageFailed)
                @Expect(active.release() == Http1Release.Discarded)
                @Expect(route.wire(0).requestText().contains("GET /live "))
                @Expect(!route.wire(0).requestText().contains("GET /queued "))
                @Expect(clock.manual.pending, 0)
            } finally { resume.mark(); client.close() }
        }.await()
    }

    @TestCase
    func failedReuseGrantDetachKeepsTheExactFailureAndReturnsTheHealthyCheckout(): Unit {
        spawnScoped {
            let clock = PoolClock()
            let route = PoolRoute(clock)
            let client = smallPool(route, waiters: 1)
            let parked = PoolWitness()
            let failure = IllegalStateException("reuse notification detach failed")
            clock.beforeDetach = { => throw failure }
            client.testPoolBoundary({ step => if (step == "park") { parked.mark() } })
            let first = requestPool(client, "http://example.test/first")
            let opts = IOOptions(deadline: Some(clock.now() + Duration.minute))
            let waiting = spawnScoped { @AssertThrows[IllegalStateException](requestPool(client, "http://example.test/refused", options: opts)) }
            try {
                parked.awaitCount()
                @Expect(first.release() == Http1Release.Reusable)
                @Expect(refEq(waiting.await(), failure))
                let sample = client.observationSnapshot()
                @Expect(sample.idleConnections, 1)
                @Expect(sample.leasedConnections + sample.queuedRequests, 0)
                requestPool(client, "http://example.test/retry").release()
                let seen = route.wire(0).requestText()
                @Expect(seen.contains("GET /retry ") && !seen.contains("GET /refused "))
                @Expect(route.count(), 1)
                @Expect(clock.manual.pending, 0)
            } finally { client.close() }
        }.await()
    }

    @TestCase
    func foreignDeadlineDoesNotTouchThePoolAndMismatchedReturnClockRetiresTheCharge(): Unit {
        spawnScoped {
            let clock = PoolClock()
            let otherClock = ManualClock()
            let route = PoolRoute(clock)
            let client = smallPool(route)
            try {
                let first = requestPool(client, "http://example.test/first")
                let unrelated = IOOptions(deadline: Some(otherClock.now() + Duration.second))
                let _ = @AssertThrows[IllegalArgumentException](requestPool(client, "http://example.test/refused",
                    options: unrelated))
                @Expect(client.observationSnapshot().leasedConnections, 1)
                @Expect(route.count(), 1)
                client.testPoolBoundary({ step =>
                    if (step == "return") { clock.overrideSample = Some(otherClock.now()) }
                })
                let fault = @AssertThrows[IllegalArgumentException](first.release())
                @Expect(fault.message.contains("clock changed domains"))
                client.testPoolBoundary({ _ => () })
                clock.overrideSample = None
                @Expect(route.wire(0).isClosed() && route.wire(0).attempts.load() == 1)
                @Expect(client.observationSnapshot().leasedConnections + client.observationSnapshot().drainingConnections, 0)
                @Expect(requestPool(client, "http://example.test/retry").release() == Http1Release.Reusable)
                @Expect(route.count(), 2)
            } finally { client.close() }
        }.await()
    }
}

@When[test]
private func groupedPool(route: PoolRoute, group: HttpAdmissionGroup, waiters!: Int64 = 1): HttpClient {
    let base = Http1PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1,
        maximumIdleConnections: 1, maximumWaiters: waiters)
    HttpClient(HttpRoute(route), poolPolicy: Some(Http1PoolPolicy(group, base: base)))
}

// The H2 peer has one occupied stream and one waiting checkout in this same group.
@When[test]
func sealWithConnectionRequestAndBufferWaiters(group: HttpAdmissionGroup): Unit {
    let clock = AdmissionPoolClock()
    let route = PoolRoute(clock)
    let physical = groupedPool(route, group)
    let logical = HttpClient(HttpRoute(route), poolPolicy: Some(Http1PoolPolicy(group,
        base: Http1PoolPolicy(HttpRequestPolicy(maximumRequests: 1, maximumRequestsPerOrigin: 1)))))
    let buffer = HttpBufferBudget(group, 8u64, maximumWaiters: 1)
    let held = buffer.reserve(8u64, clock)
    let first = requestPool(physical, "http://example.test/held")
    let second = requestPool(logical, "http://example.test/logical")
    let options = IOOptions(deadline: Some(clock.now() + Duration.second))
    let connection = spawnScoped { requestPool(physical, "http://example.test/next", options: options) }
    let request = spawnScoped { requestPool(logical, "http://example.test/next", options: options) }
    let bytes = spawnScoped { buffer.reserve(1u64, clock, options: options) }
    try {
        clock.awaitRegistrations(3)
        @Expect(group.snapshot().waiting, 4)
        group.seal()
        @Expect(@AssertThrows[IOException](connection.await()).kind, IOErrorKind.Closed)
        @Expect(@AssertThrows[IOException](request.await()).kind, IOErrorKind.Closed)
        @Expect(@AssertThrows[IOException](bytes.await()).kind, IOErrorKind.Closed)
        @Expect(physical.observationSnapshot().leasedConnections, 1)
        @Expect(buffer.snapshot().reservedBytes, 8u64)
        @Expect(logical.requestSnapshot().getOrThrow().activeRequests, 1)
        @Expect(route.count(), 2)
        @Expect(clock.manual.pending, 0)
    } finally {
        group.seal()
        held.close()
        let _ = first.release()
        let _ = second.release()
        physical.close()
        logical.close()
    }
    @Expect(buffer.snapshot().reservedBytes, 0u64)
    let retired = physical.observationSnapshot()
    @Expect(retired.leasedConnections + retired.idleConnections + retired.connectingConnections +
        retired.drainingConnections + retired.queuedRequests, 0)
    let released = logical.requestSnapshot().getOrThrow()
    @Expect(released.activeRequests + released.owners, 0)
    @Expect(group.snapshot().highWaterWaiters, 4)
}

// Adapted from Wirestack d496a242 src/internal/http_resource_budget_test.cj (Apache-2.0).
@When[test]
@Test
func cancelledAdmissionRemovesItsWaiterAndWaiterCapIsHard(): Unit {
    spawnScoped {
        let group = HttpAdmissionGroup(1)
        let route = PoolRoute(ManualClock())
        let client = groupedPool(route, group, waiters: 2)
        let held = requestPool(client, "http://holder.test/")
        let parked = PoolWitness()
        client.testPoolBoundary({ step => if (step == "park") { parked.mark() } })
        let stop = CancellationSource()
        let waiting = spawnScoped {
            requestPool(client, "http://waiter.test/", options: IOOptions(token: stop.token))
        }
        try {
            parked.awaitCount()
            let full = @AssertThrows[IOException](requestPool(client, "http://overflow.test/"))
            @Expect(full.kind == IOErrorKind.Busy && full.transferred == 0)
            @Expect(group.snapshot().waiting, 1)
            stop.cancel()
            @Expect(@AssertThrows[IOException](waiting.await()).kind, IOErrorKind.Cancelled)
            @Expect(group.snapshot().waiting + client.observationSnapshot().queuedRequests, 0)
            @Expect(route.count(), 1)
            let _ = held.release()
            let next = requestPool(client, "http://waiter.test/")
            @Expect(next.head.status, 204u16)
            let _ = next.release()
            @Expect(route.count(), 2)
        } finally { group.seal(); client.close() }
        let retired = client.observationSnapshot()
        @Expect(retired.leasedConnections + retired.idleConnections + retired.connectingConnections +
            retired.drainingConnections + retired.queuedRequests, 0)
        @Expect(group.snapshot().waiting, 0)
    }.await()
}

@When[test]
@Test
func h1GroupSealWakesQueuedCheckoutWithoutClosingThePool(): Unit {
    spawnScoped {
        let group = HttpAdmissionGroup(1)
        let route = PoolRoute(ManualClock())
        let client = groupedPool(route, group)
        let active = requestPool(client, "http://example.test/active")
        let parked = PoolWitness()
        client.testPoolBoundary({ step => if (step == "park") { parked.mark() } })
        let waiting = spawnScoped {
            @AssertThrows[IOException](requestPool(client, "http://example.test/waiting"))
        }
        try {
            parked.awaitCount()
            @Expect(group.snapshot().waiting, 1)
            group.seal()
            let closed = waiting.await()
            @Expect(closed.kind == IOErrorKind.Closed && closed.transferred == 0)
            let sealed = group.snapshot()
            @Expect(sealed.isSealed && sealed.waiting == 0 && sealed.highWaterWaiters == 1)
            @Expect(route.count(), 1)
            @Expect(client.observationSnapshot().leasedConnections, 1)
            @Expect(active.release() == Http1Release.Reusable)
        } finally { client.close() }
    }.await()
}

@When[test]
@Test
func h1QueueRegistrationFailureReturnsTheSharedTicketForTheNextWaiter(): Unit {
    spawnScoped {
        let group = HttpAdmissionGroup(1)
        let route = PoolRoute(ManualClock())
        let client = groupedPool(route, group)
        let active = requestPool(client, "http://example.test/active")
        let fault = IllegalStateException("injected H1 admission registration failure")
        client.testPoolBoundary({ step => if (step == "register") { throw fault } })
        try {
            let failed = @AssertThrows[IllegalStateException](
                requestPool(client, "http://example.test/failed"))
            @Expect(refEq(failed, fault))
            @Expect(group.snapshot().waiting, 0)

            let parked = PoolWitness()
            client.testPoolBoundary({ step => if (step == "park") { parked.mark() } })
            let waiting = spawnScoped { requestPool(client, "http://example.test/retry") }
            parked.awaitCount()
            @Expect(group.snapshot().waiting, 1)
            @Expect(active.release() == Http1Release.Reusable)
            waiting.await().release()
            let settled = group.snapshot()
            @Expect(settled.waiting == 0 && settled.highWaterWaiters == 1)
            @Expect(route.count(), 1)
        } finally { client.close() }
    }.await()
}

@When[test]
@Test
func h1RequestAndPhysicalWaitsShareTheGroupWhileLocalFullKeepsItsError(): Unit {
    spawnScoped {
        let group = HttpAdmissionGroup(1)
        let clock = AdmissionPoolClock()
        let route = PoolRoute(clock)
        let physical = groupedPool(route, group)
        let requestQuota = HttpRequestPolicy(maximumRequests: 1, maximumRequestsPerOrigin: 1,
            maximumOwners: 1, maximumWaiters: 1)
        let requestBase = Http1PoolPolicy(group, base: Http1PoolPolicy(maximumConnections: 1,
            maximumConnectionsPerOrigin: 1, maximumIdleConnections: 1, maximumWaiters: 1))
        let logical = HttpClient(HttpRoute(route),
            poolPolicy: Some(Http1PoolPolicy(requestQuota, base: requestBase)))
        let noWaiter = groupedPool(route, group, waiters: 0)
        let logicalActive = requestPool(logical, "http://example.test/logical")
        let stopLogical = CancellationSource()
        let logicalWaiting = spawnScoped {
            @AssertThrows[IOException](requestPool(logical, "http://example.test/logical-wait",
                options: IOOptions(token: stopLogical.token,
                    deadline: Some(clock.now() + Duration.second))))
        }
        var physicalActive: ?Http1Response = None
        var noWaiterActive: ?Http1Response = None
        var logicalJoined = false
        try {
            clock.awaitRegistrations(1)
            @Expect(group.snapshot().waiting, 1)
            physicalActive = Some(requestPool(physical, "http://example.test/physical"))

            let stopPhysical = CancellationSource()
            physical.testPoolBoundary({ step => if (step == "register") { stopPhysical.cancel() } })
            let full = @AssertThrows[IOException](requestPool(physical, "http://example.test/physical-wait",
                options: IOOptions(token: stopPhysical.token)))
            @Expect(full.kind == IOErrorKind.Busy && full.transferred == 0)
            @Expect(group.snapshot().waiting, 1)

            noWaiterActive = Some(requestPool(noWaiter, "http://example.test/local-full"))
            let localFull = @AssertThrows[HttpAssemblyException](
                requestPool(noWaiter, "http://example.test/local-full-wait"))
            @Expect(localFull.code == HttpAssemblyErrorCode.MessageFailed)
            @Expect(group.snapshot().waiting, 1)

            stopLogical.cancel()
            let cancelled = logicalWaiting.await()
            logicalJoined = true
            @Expect(cancelled.kind == IOErrorKind.Cancelled && cancelled.transferred == 0)
            @Expect(group.snapshot().waiting, 0)
        } finally {
            stopLogical.cancel()
            if (!logicalJoined) { let _ = logicalWaiting.await() }
            if (let Some(response) <- physicalActive) { let _ = response.release() }
            if (let Some(response) <- noWaiterActive) { let _ = response.release() }
            let _ = logicalActive.release()
            physical.close()
            noWaiter.close()
            logical.close()
        }
    }.await()
}

@When[test]
@Test
func h1GroupTicketSettlesWhenCancellationRacesCheckoutGrant(): Unit {
    spawnScoped {
        let group = HttpAdmissionGroup(1)
        let route = PoolRoute(ManualClock())
        let client = groupedPool(route, group)
        try {
            for (_ in 0..5) {
                let active = requestPool(client, "http://example.test/active")
                let parked = PoolWitness()
                client.testPoolBoundary({ step => if (step == "park") { parked.mark() } })
                let stop = CancellationSource()
                let waiting = spawnScoped {
                    try {
                        requestPool(client, "http://example.test/racing",
                            options: IOOptions(token: stop.token)).release()
                        true
                    } catch (failure: IOException) {
                        if (failure.kind == IOErrorKind.Cancelled && failure.transferred == 0) { false }
                        else { throw failure }
                    }
                }
                parked.awaitCount()
                let returning = spawnScoped { active.release() }
                stop.cancel()
                @Expect(returning.await() == Http1Release.Reusable)
                let _ = waiting.await()
                @Expect(group.snapshot().waiting, 0)
                @Expect(route.count(), 1)
            }
            @Expect(group.snapshot().highWaterWaiters, 1)
        } finally { client.close() }
    }.await()
}
