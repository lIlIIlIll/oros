package oros.http

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.{CancellationSource, RetirementRegistration, TaskScope, spawnScoped}
@When[test]
import oros.io.{AdmittedRequest, AttachedProvider, CapabilitySet, Completion, DirectMemoryStream, DirectResource,
    EngineLimits, IOErrorKind, IOException, IOOptions, ProviderBinding, ProviderEngine, ProviderHost, ProviderStreamRetirement}
@When[test]
import oros.net.{ConnectRaceFailure, Resolver, TcpConnection, TcpConnector, TcpDialer, TcpDialRetirement, TcpRacePolicy}
@When[test]
import oros.testing.ManualClock
@When[test]
import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}
@When[test]
import std.net.IPSocketAddress
@When[test]
import std.sync.{AtomicBool, AtomicInt64, Monitor}
@When[test]
import std.time.MonoTime
@When[test]
import std.unittest.testmacro.*

@When[test]
private class ResolverCutSignal {
    private let gate = Monitor()
    private var ready = false
    func open(): Unit { synchronized(gate) { ready = true; gate.notifyAll() } }
    func wait(): Unit {
        let deadline = MonoTime.now() + 5 * Duration.second
        synchronized(gate) {
            while (!ready) {
                let remaining = deadline - MonoTime.now()
                if (remaining <= Duration.Zero) { throw IllegalStateException("resolver cutoff signal not reached") }
                gate.wait(timeout: remaining)
            }
        }
    }
}

@When[test]
private class ResolverTestStream <: ProviderBinding & AttachedProvider {
    private let inbound: ByteView
    private var offset: Int64 = 0
    private var host: ?ProviderHost = None
    let written = DirectMemoryStream()
    let closes = AtomicInt64(0)
    var beforeRead: () -> Unit = { => () }
    var failClose = false
    var endpointReleased = false

    init(reply: String) { inbound = ByteView(reply) }
    public func attach(host: ProviderHost): AttachedProvider { this.host = Some(host); this }
    public func invoke(call: AdmittedRequest): Unit {
        let result = match (call.request) {
            case ReadSeq(destination, capacity) =>
                beforeRead()
                let n = min(capacity, inbound.size - offset)
                for (i in 0..n) { destination[i] = inbound[offset + i] }
                offset += n
                Completion(0, transferred: n, value: n)
            case WriteSeq(source) =>
                let n = written.write(source)
                Completion(0, transferred: n, value: n)
            case Close =>
                closes.fetchAdd(1)
                if (failClose) { Completion.forIOFailure(IOErrorKind.Faulted.statusCode, 0, nativeStatus: 5) }
                else { Completion(0) }
            case _ => throw IllegalStateException("unexpected resolver test stream operation")
        }
        host.getOrThrow().publish(call.admission, result, true)
    }
    public func shutdown(): Unit {
        if (endpointReleased) {
            (host.getOrThrow() as ProviderStreamRetirement).getOrThrow().confirmStreamEndpointReleased()
        }
    }
}

@When[test]
private class ResolverTestDialer <: TcpDialer & Resolver {
    ResolverTestDialer(private let engine: ProviderEngine, private let time: Clock,
        private let binding: ResolverTestStream) {}
    var beforeAnswer: () -> Unit = { => () }
    var duringResolve: (IOOptions) -> Unit = { _ => () }
    var afterDial: (TcpConnection) -> Unit = { _ => () }
    let dials = AtomicInt64(0)
    public prop clock: Clock { get() { time } }
    public func resolve(_: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        options.checkActive(clock)
        duringResolve(options)
        beforeAnswer()
        [IPSocketAddress("192.0.2.4", port)]
    }
    public func connect(peer: IPSocketAddress, options!: IOOptions): TcpConnection {
        options.checkActive(clock)
        dials.fetchAdd(1)
        let caps = CapabilitySet(CapabilitySet.StreamDuplexOperations, 64, 4096)
        let wire = TcpConnection(peer, peer, engine.bindStream(binding, caps))
        afterDial(wire)
        wire
    }
}

@When[test]
private func resolverTestClient(route: HttpRoute, readSize!: Int64 = 8192): HttpClient {
    HttpClient(route, readSize: readSize, poolPolicy: Some(Http1PoolPolicy(maximumConnections: 1,
        maximumConnectionsPerOrigin: 1, maximumIdleConnections: 1, maximumWaiters: 0)))
}

@When[test]
@Test
func selectedDnsCutBeatsFormedButUnpublishedConnectEvenBeforeNotification(): Unit {
    let clock = ManualClock()
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
    let terminal = ResolverTestStream("HTTP/1.1 200 Connection Established\r\n\r\nundelivered")
    let endpoints = ResolverTestDialer(engine, clock, terminal)
    let client = resolverTestClient(HttpRoute(HttpCleartextAssembly(endpoints, resolver: Some<Resolver>(endpoints))))
    let formed = ResolverCutSignal()
    let publish = ResolverCutSignal()
    let resume = ResolverCutSignal()
    let deliver = ResolverCutSignal()
    client.testPoolBoundary { at =>
        if (at == "transfer") { formed.open(); resume.wait() }
        if (at == "resolver-revoke") { publish.open(); deliver.wait() }
    }
    try {
        let pending = spawnScoped { @AssertThrows[IOException](client.connect("http://old.example.test/")) }
        formed.wait()
        let replacement = spawnScoped { client.rotateResolver(endpoints, side: HttpDnsRoute.Origin,
            mode: HttpPoolRetirementMode.SecurityReplacement) }
        let failure = try {
            publish.wait()
            resume.open()
            pending.await()
        } finally { resume.open(); deliver.open() }
        @Expect(failure.kind == IOErrorKind.Closed && failure.transferred == 0)
        let change = replacement.await()
        change.checkCleanup()
        change.previous.awaitRetired()
        @Expect(terminal.closes.load() == 1 && endpoints.dials.load() == 1)
        @Expect(String.fromUtf8(terminal.written.toArray()).startsWith("CONNECT old.example.test:80 HTTP/1.1\r\n"))
    } finally { resume.open(); deliver.open(); try { client.close() } finally { engine.shutdown() } }
}

@When[test]
@Test
func resolverSecurityRejectsOnlyTheSelectedBodyCallbackBeforePublishing(): Unit {
    spawnScoped {
        let head = "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\n"
        let clock = ManualClock()
        let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
        let wire = ResolverTestStream(head + "one")
        let resolver = ResolverTestDialer(engine, clock, wire)
        let assembly = HttpCleartextAssembly(resolver, resolver: Some<Resolver>(resolver))
        let proxy = HttpProxyConfig(HttpProxyEndpoint.hostname("proxy.example.test", 8888),
            noProxy: NoProxyPolicy(["old.example.test"]))
        let client = resolverTestClient(HttpRoute(assembly, proxy: Some(proxy)), readSize: head.size)
        try {
            let response = client.request("http://old.example.test/", Http1ClientRequest(HttpMethod("GET")))
            try {
                wire.beforeRead = { =>
                    let _ = @AssertThrows[IllegalStateException](client.rotateResolver(resolver, side: HttpDnsRoute.Origin,
                        mode: HttpPoolRetirementMode.SecurityReplacement))
                    let other = client.rotateResolver(resolver, side: HttpDnsRoute.Proxy,
                        mode: HttpPoolRetirementMode.SecurityReplacement)
                    @Expect(other.generation, 2u64)
                    other.checkCleanup()
                    other.previous.awaitRetired()
                }
                let output = Array<Byte>(3, repeat: 0)
                @Expect(response.body.read(output), 3)
                @Expect(String.fromUtf8(output), "one")
                @Expect(wire.closes.load() == 0 && resolver.dials.load() == 1)
            } finally { response.close() }
        } finally { try { client.close() } finally { engine.shutdown() } }
    }.await()
}

@When[test]
private class ResolverRaceFaultClock <: Clock {
    private let base = ManualClock()
    private let owner = Thread.currentThread.id
    let trigger = AtomicBool(false)
    let primary = IllegalStateException("race coordinator clock")
    public func now(): MonotonicInstant {
        if (Thread.currentThread.id == owner && trigger.load()) {
            trigger.store(false)
            throw primary
        }
        base.now()
    }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken { base.scheduleWake(at, onDue) }
}

@When[test]
@Test
func resolverRetainsOnlyActuallyUnconfirmedTcpDisposalWithoutReplacingThePrimary(): Unit {
    for ((ioStop, alreadyClosed, endpointReleased) in [
        (true, false, false), (false, false, false), (true, true, false), (true, false, true)
    ]) {
        spawnScoped { verifyResolverDisposal(ioStop, alreadyClosed, endpointReleased) }.await()
        spawnScoped { verifyResolverDisposal(ioStop, alreadyClosed, endpointReleased, metered: true) }.await()
    }
    spawnScoped { verifyNoWireResolverFailure() }.await()
}

@When[test]
private func resolverRacingClient(dialer: ResolverTestDialer): HttpClient {
    resolverTestClient(HttpRoute(HttpCleartextAssembly(dialer, resolver: Some<Resolver>(dialer),
        race: Some(TcpRacePolicy()))))
}

@When[test]
private func verifyResolverDisposal(ioStop: Bool, alreadyClosed: Bool, endpointReleased: Bool,
    metered!: Bool = false): Unit {
    let clock = ResolverRaceFaultClock()
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
    let wire = ResolverTestStream("")
    wire.failClose = true
    wire.endpointReleased = endpointReleased
    let dialer = ResolverTestDialer(engine, clock, wire)
    let source = CancellationSource()
    dialer.afterDial = { connected =>
        if (alreadyClosed) {
            let result = @AssertThrows[IOException](connected.views.direct.abort())
            @Expect(result.nativeStatus, 5)
            @Expect(connected.views.direct.isClosed())
        }
        if (ioStop) { source.cancel() } else { clock.trigger.store(true) }
    }
    let caps = HttpResourceCaps(1, 1, 1)
    let group = HttpAdmissionGroup(HttpResourcePolicy(caps, caps, caps, 1), 0)
    let client = if (metered) {
        let route = HttpRoute(HttpCleartextAssembly(dialer, resolver: Some<Resolver>(dialer),
            race: Some(TcpRacePolicy())))
        HttpClient(route, poolPolicy: Some(Http1PoolPolicy(group, base: Http1PoolPolicy(HttpRequestPolicy()))))
    } else { resolverRacingClient(dialer) }
    let options = IOOptions(token: source.token, deadline: Some(clock.now() + Duration.second))
    try {
        if (ioStop) {
            let failure = @AssertThrows[ConnectRaceFailure](client.connect("http://old.example.test/", options: options))
            @Expect(failure.kind == IOErrorKind.Cancelled && failure.transferred == 0)
        } else {
            let failure = @AssertThrows[IllegalStateException](client.connect("http://old.example.test/", options: options))
            @Expect(refEq(failure, clock.primary))
        }
        @Expect(wire.closes.load() == 1 && dialer.dials.load() == 1)
        let change = client.rotateResolver(dialer, side: HttpDnsRoute.Origin, mode: HttpPoolRetirementMode.SecurityReplacement)
        @Expect(change.previous.isRetired == endpointReleased)
        if (metered) {
            let snapshot = group.resourceSnapshot().getOrThrow()
            @Expect(snapshot.total.reservedConnections, if (endpointReleased) { 0 } else { 1 })
            @Expect(snapshot.total.activeConnections + snapshot.total.activeRequests, 0)
            @Expect(snapshot.routes.isEmpty() == endpointReleased)
        }
        if (endpointReleased) {
            @Expect(client.observationSnapshot().drainingConnections, 0)
            change.previous.awaitRetired()
            client.close()
        } else {
            @Expect(client.observationSnapshot().drainingConnections, 1)
            @AssertThrows[IllegalStateException](client.close())
            @Expect(!change.previous.isRetired)
        }
        @Expect(wire.closes.load(), 1)
    } finally { engine.shutdown() }
}

@When[test]
private func verifyNoWireResolverFailure(): Unit {
    let clock = ManualClock()
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
    let unused = ResolverTestStream("")
    let dialer = ResolverTestDialer(engine, clock, unused)
    let primary = IllegalStateException("resolver failed before creating a wire")
    dialer.beforeAnswer = { => throw primary }
    let client = resolverRacingClient(dialer)
    try {
        let failure = @AssertThrows[IllegalStateException](client.connect("http://old.example.test/"))
        @Expect(refEq(failure, primary))
        let change = client.rotateResolver(dialer, side: HttpDnsRoute.Origin, mode: HttpPoolRetirementMode.SecurityReplacement)
        change.previous.awaitRetired()
        @Expect(dialer.dials.load() == 0 && unused.closes.load() == 0)
    } finally { try { client.close() } finally { engine.shutdown() } }
}

@When[test]
@Test
func selectedRaceWorkerCanPublishButCannotWaitForItsOwnResolverReceipt(): Unit {
    let clock = ManualClock()
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
    let wire = ResolverTestStream("")
    let dialer = ResolverTestDialer(engine, clock, wire)
    let client = resolverRacingClient(dialer)
    let refused = AtomicBool(false)
    dialer.afterDial = { _ =>
        let cut = client.rotateResolver(dialer, side: HttpDnsRoute.Origin, mode: HttpPoolRetirementMode.SecurityReplacement)
        @Expect(!cut.previous.isRetired)
        @AssertThrows[IllegalStateException](cut.previous.awaitRetired())
        refused.store(true)
    }
    try {
        let result = spawnScoped { @AssertThrows[IOException](client.connect("http://old.example.test/")) }.await()
        @Expect(result.kind == IOErrorKind.Cancelled && result.transferred == 0)
        @Expect(refused.load() && dialer.dials.load() == 1 && wire.closes.load() == 1)
        @Expect(client.observationSnapshot().drainingConnections, 0)
    } finally { try { client.close() } finally { engine.shutdown() } }
}

@When[test]
private class ResolverDrainRegistration {
    var value: ?RetirementRegistration = None
}

@When[test]
@Test
func tcpDialProofKeepsTheActualRacerVisibleDuringScopeStopThenDropsItAfterJoin(): Unit {
    let clock = ManualClock()
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
    let terminal = ResolverTestStream("")
    let dialer = ResolverTestDialer(engine, clock, terminal)
    let witness = TcpDialRetirement()
    let holder = ResolverDrainRegistration()
    let observed = AtomicBool(false)
    dialer.afterDial = { _ =>
        holder.value = Some(TaskScope.current().getOrThrow().registerRetirement({ =>
            observed.store(witness.isCurrentDialWorker())
            // It is not legal to unsubscribe from within its own callback.
            let _ = spawnScoped { holder.value.getOrThrow().retired() }
        }))
    }
    let connector = TcpConnector(dialer, race: Some(TcpRacePolicy()))
    try {
        spawnScoped {
            let result = connector.connect("192.0.2.4", 80u16, witness)
            try {
                @Expect(observed.load() && !witness.isCurrentDialWorker())
            } finally { result.views.direct.abort() }
        }.await()
        @Expect(terminal.closes.load(), 1)
    } finally { engine.shutdown() }
}

@When[test]
private class ExhaustedResolverRace <: TcpDialer {
    ExhaustedResolverRace(private let time: Clock) {}
    public prop clock: Clock { get() { time } }
    public func connect(_: IPSocketAddress, options!: IOOptions): TcpConnection {
        throw IOException(IOErrorKind.Other, 0, nativeStatus: 111)
    }
}

@When[test]
@Test
func nestedRaceFailureFromScopeStopCannotLoseTheOuterProposal(): Unit {
    let clock = ManualClock()
    let inner = TcpConnector(ExhaustedResolverRace(clock), race: Some(TcpRacePolicy()))
    let primary = spawnScoped { @AssertThrows[ConnectRaceFailure](inner.connect("192.0.2.7", 80u16)) }.await()
    @Assert(primary.allCandidatesFailed)
    for (abortReportsFailure in [false, true]) {
        verifyNestedRaceProposal(clock, primary, abortReportsFailure)
    }
}

@When[test]
private func verifyNestedRaceProposal(clock: Clock, primary: ConnectRaceFailure, abortReportsFailure: Bool): Unit {
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
    let terminal = ResolverTestStream("")
    terminal.failClose = abortReportsFailure
    let outer = ResolverTestDialer(engine, clock, terminal)
    let holder = ResolverDrainRegistration()
    outer.afterDial = { _ =>
        holder.value = Some(TaskScope.current().getOrThrow().registerRetirement({ =>
            let _ = spawnScoped { holder.value.getOrThrow().retired() }
            throw primary
        }))
    }
    let observed = TcpDialRetirement()
    let connector = TcpConnector(outer, race: Some(TcpRacePolicy()))
    try {
        let failure = spawnScoped {
            @AssertThrows[ConnectRaceFailure](connector.connect("192.0.2.4", 80u16, observed))
        }.await()
        @Expect(!failure.allCandidatesFailed)
        @Expect(failure.causes.size, if (abortReportsFailure) { 2 } else { 1 })
        @Expect(refEq(failure.causes[0], primary))
        if (abortReportsFailure) {
            let cleanup = (failure.causes[1] as IOException).getOrThrow()
            @Expect(cleanup.kind == IOErrorKind.Faulted && cleanup.nativeStatus == 5)
        }
        @Expect(terminal.closes.load(), 1)
        @Expect(observed.hasUnconfirmedDisposal == abortReportsFailure)
    } finally { engine.shutdown() }
}

@When[test]
private class ResolverProxyCutClock <: Clock {
    private let base = ManualClock()
    private let gate = Monitor()
    private var next: ?() -> Unit = None
    func onNext(action: () -> Unit): Unit { synchronized(gate) { next = Some(action) } }
    public func now(): MonotonicInstant {
        let action = synchronized(gate) {
            let pending = next
            next = None
            pending
        }
        if (let Some(run) <- action) { run() }
        base.now()
    }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken { base.scheduleWake(at, onDue) }
}

@When[test]
private class RejectedProxySecurity <: HttpTunnelSecuringAssembly {
    RejectedProxySecurity(private let time: Clock) {}
    let calls = AtomicInt64(0)
    public prop negotiatedProtocol: String { get() { "http/1.1" } }
    public prop clock: Clock { get() { time } }
    public func assemble(_: HttpOrigin, options!: IOOptions): HttpDuplex {
        throw IllegalStateException("direct security used for a proxied request")
    }
    public func authenticateTunnel(_: HttpOrigin, _: HttpDuplex, _: (() -> Unit) -> Unit, _: IOOptions): HttpDuplex {
        calls.fetchAdd(1)
        throw IllegalStateException("revoked CONNECT started the TLS factory")
    }
}

@When[test]
@Test
func guardedProxyCutWithholdsConnectUntilAfterCutAndSettlesOnlyActualRawRetirement(): Unit {
    for (endpointReleased in [true, false]) { verifyGuardedProxyCut(endpointReleased) }
}

@When[test]
private func verifyGuardedProxyCut(endpointReleased: Bool): Unit {
    let clock = ResolverProxyCutClock()
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
    let wire = ResolverTestStream("")
    wire.failClose = true
    wire.endpointReleased = endpointReleased
    let resolver = ResolverTestDialer(engine, clock, wire)
    let security = RejectedProxySecurity(clock)
    let tcp = HttpCleartextAssembly(resolver, resolver: Some<Resolver>(resolver))
    let proxy = HttpProxyConfig(HttpProxyEndpoint.hostname("proxy.example.test", 8888),
        connectTimeout: Some(Duration.second))
    let client = resolverTestClient(HttpRoute(tcp, secure: Some<HttpConnectionAssembly>(security), proxy: Some(proxy)))
    let stage = ResolverCutSignal()
    let resume = ResolverCutSignal()
    let cut = ResolverCutSignal()
    let deliver = ResolverCutSignal()
    resolver.afterDial = { _ => clock.onNext({ => stage.open(); resume.wait() }) }
    client.testPoolBoundary { at => if (at == "resolver-revoke") { cut.open(); deliver.wait() } }
    try {
        let pending = spawnScoped {
            @AssertThrows[Http1ExchangeRetirementFailure](
                client.request("https://old.example.test/", Http1ClientRequest(HttpMethod("GET"))))
        }
        stage.wait()
        let replacing = spawnScoped { client.rotateResolver(resolver, side: HttpDnsRoute.Proxy,
            mode: HttpPoolRetirementMode.SecurityReplacement) }
        try {
            cut.wait()
            resume.open()
            let failure = pending.await()
            let primary = (failure.primary as IOException).getOrThrow()
            let diagnostic = @AssertThrows[IOException](failure.rethrowRetirement())
            @Expect(primary.kind == IOErrorKind.Closed && primary.transferred == 0)
            @Expect(diagnostic.kind == IOErrorKind.Faulted && diagnostic.nativeStatus == 5 && diagnostic.transferred == 0)
            @Expect(wire.written.toArray().isEmpty() && security.calls.load() == 0 && wire.closes.load() == 1)
        } finally { resume.open(); deliver.open() }
        let publication = replacing.await()
        publication.checkCleanup()
        @Expect(publication.previous.isRetired == endpointReleased)
        if (endpointReleased) { publication.previous.awaitRetired(); client.close() }
        else { @AssertThrows[HttpAssemblyException](spawnScoped { client.close() }.await()) }
        @Expect(wire.closes.load(), 1)
    } finally { resume.open(); deliver.open(); engine.shutdown() }
}

@When[test]
@Test
func preparedTlsSecurityPublicationBeforeEngineClaimRefusesTheFactory(): Unit {
    verifyPreparedTlsFactoryOrder(false)
}

@When[test]
@Test
func preparedTlsFactoryClaimBeforePublicationCannotWriteTheOldHttpHead(): Unit {
    verifyPreparedTlsFactoryOrder(true)
}

@When[test]
private func verifyPreparedTlsFactoryOrder(factoryFirst: Bool): Unit {
    let clock = ManualClock()
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
    let stream = ResolverTestStream("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
    let endpoints = ResolverTestDialer(engine, clock, stream)
    let route = HttpRoute(HttpCleartextAssembly(endpoints, resolver: Some<Resolver>(endpoints)))
    let claim = ResolverCutSignal()
    let resume = ResolverCutSignal()
    let factories = AtomicInt64(0)
    let pin = HttpClientSecurityPins().reserve()
    let old = HttpClientSecurityBinding(HttpClientSecurityRole.Http1, 1u64, pin, pin.release, {
        _, wire, start, _, _ =>
            if (!factoryFirst) { claim.open(); resume.wait() }
            pin.requireActive()
            start.requireOpen()
            factories.fetchAdd(1)
            if (factoryFirst) { claim.open(); resume.wait() }
            HttpAuthenticatedSelection.Http1(wire)
    })
    let next = HttpClientSecurityPins().reserve()
    let replacement = HttpClientSecurityBinding(HttpClientSecurityRole.Http1, 2u64, next, next.release,
        { _, wire, _, _, _ => HttpAuthenticatedSelection.Http1(wire) })
    let client = HttpClient(route, old)
    try {
        let pending = spawnScoped {
            @AssertThrows[IOException](client.request("https://old.example.test/", Http1ClientRequest(HttpMethod("GET"))))
        }
        claim.wait()
        let publication = client.rotateTls(replacement, mode: HttpPoolRetirementMode.SecurityReplacement)
        publication.checkCleanup()
        @Expect(publication.generation == 2u64 && publication.contextVersion == 2u64)
        @Expect(!publication.previous.isRetired && !pin.isReturned && !next.isReturned)
        resume.open()
        let stopped = pending.await()
        @Expect(stopped.kind == IOErrorKind.Closed && stopped.transferred == 0)
        publication.previous.awaitRetired()
        @Expect(pin.isReturned && factories.load() == (if (factoryFirst) { 1 } else { 0 }))
        @Expect(stream.written.toArray().isEmpty() && stream.closes.load() == 1 && endpoints.dials.load() == 1)
    } finally {
        resume.open()
        try { client.close() } finally { replacement.discard(); engine.shutdown() }
    }
    @Expect(next.isReturned)
}

@When[test]
@Test
func preparedTlsCleanupFailureBelongsToItsOwnRetirementReceipt(): Unit {
    let clock = ManualClock()
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
    let endpoints = ResolverTestDialer(engine, clock, ResolverTestStream(""))
    let route = HttpRoute(HttpCleartextAssembly(endpoints, resolver: Some<Resolver>(endpoints)))
    let pin = HttpClientSecurityPins().reserve()
    let failed = IOException(IOErrorKind.Faulted, 0, nativeStatus: 5)
    let auth = { _: HttpOrigin, wire: HttpDuplex, _: HttpClientSecurityStart, _: (() -> Unit) -> Unit, _: IOOptions =>
        HttpAuthenticatedSelection.Http1(wire)
    }
    let client = HttpClient(route, HttpClientSecurityBinding(HttpClientSecurityRole.Http1, 1u64, pin,
        { => throw failed }, auth))
    let middle = HttpClientSecurityPins().reserve()
    let last = HttpClientSecurityPins().reserve()
    try {
        let first = client.rotateTls(HttpClientSecurityBinding(HttpClientSecurityRole.Http1, 2u64, middle,
            middle.release, auth))
        let cleanup = @AssertThrows[IOException](first.checkCleanup())
        let retirement = @AssertThrows[IOException](first.previous.awaitRetired())
        @Expect(refEq(cleanup, failed) && refEq(retirement, failed))
        @Expect(!first.previous.isRetired && !pin.isReturned)
        let second = client.rotateTls(HttpClientSecurityBinding(HttpClientSecurityRole.Http1, 3u64, last,
            last.release, auth))
        second.checkCleanup()
        second.previous.awaitRetired()
        @Expect(second.previous.isRetired && middle.isReturned)
        let finalCleanup = @AssertThrows[IOException](client.close())
        @Expect(refEq(finalCleanup, failed) && last.isReturned && endpoints.dials.load() == 0)
    } finally { pin.release(); middle.release(); last.release(); engine.shutdown() }
}

@When[test]
@Test
func preparedTlsCohortCallbackCannotWaitForAnEarlierGracefulRetirement(): Unit {
    verifyRetiredCohortCallback(retirementTls: true, stop: ResolverCallbackStop.Tls)
}

@When[test]
@Test
func resolverCohortCallbackCannotWaitForAnEarlierGracefulRetirement(): Unit {
    verifyRetiredCohortCallback(retirementTls: false, stop: ResolverCallbackStop.Resolver)
}

@When[test]
@Test
func resolverNotificationCannotWaitForTheOpeningsTlsRetirement(): Unit {
    verifyRetiredCohortCallback(retirementTls: true, stop: ResolverCallbackStop.Resolver)
}

@When[test]
@Test
func tlsNotificationCannotWaitForTheOpeningsResolverRetirement(): Unit {
    verifyRetiredCohortCallback(retirementTls: false, stop: ResolverCallbackStop.Tls)
}

@When[test]
@Test
func wholePoolCloseCallbackCannotWaitForRetirementOfItsTlsOpening(): Unit {
    verifyRetiredCohortCallback(retirementTls: true, stop: ResolverCallbackStop.Close)
}

@When[test]
@Test
func wholePoolRevocationCallbackCannotWaitForRetirementOfItsResolverOpening(): Unit {
    verifyRetiredCohortCallback(retirementTls: false, stop: ResolverCallbackStop.RevokePool)
}

@When[test]
private enum ResolverCallbackStop { | Resolver | Tls | Close | RevokePool }

@When[test]
private class ResolverRetirementSlot {
    private let gate = Monitor()
    private var value: ?HttpPoolRetirement = None
    func set(receipt: HttpPoolRetirement): Unit { synchronized(gate) { value = Some(receipt) } }
    func get(): HttpPoolRetirement { synchronized(gate) { value.getOrThrow() } }
}

@When[test]
private func verifyRetiredCohortCallback(retirementTls!: Bool, stop!: ResolverCallbackStop): Unit {
    let clock = SystemClock()
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
    let endpoints = ResolverTestDialer(engine, clock, ResolverTestStream(""))
    let route = HttpRoute(HttpCleartextAssembly(endpoints, resolver: Some<Resolver>(endpoints)))
    let tls = retirementTls || match (stop) { case ResolverCallbackStop.Tls => true; case _ => false }
    let client = if (tls) { HttpClient(route, inertPreparedTls(1u64)) } else { HttpClient(route) }
    let url = if (tls) { "https://old.example.test/" } else { "http://old.example.test/" }
    let entered = ResolverCutSignal()
    let stopped = ResolverCutSignal()
    let previous = ResolverRetirementSlot()
    let callbackDenied = AtomicBool(false)
    endpoints.duringResolve = { options => options.withStopNotifications(clock, { =>
        try { previous.get().awaitRetired(options: IOOptions().withTimeout(Duration.second, clock)) }
        catch (_: IllegalStateException) { callbackDenied.store(true) }
        finally { stopped.open() }
    }, { =>
        entered.open()
        stopped.wait()
        options.checkActive(clock)
    }) }
    try {
        let opening = spawnScoped {
            @AssertThrows[IOException](client.request(url, Http1ClientRequest(HttpMethod("GET"))))
        }
        entered.wait()
        previous.set(if (retirementTls) { client.rotateTls(inertPreparedTls(2u64)).previous }
            else { client.rotateResolver(endpoints, side: HttpDnsRoute.Origin).previous })
        @Expect(!previous.get().isRetired)
        let revoked = deliverResolverCallbackStop(client, endpoints, stop)
        let _ = opening.await()
        if (let Some(receipt) <- revoked) { receipt.awaitRetired() }
        previous.get().awaitRetired()
        @Expect(callbackDenied.load() && endpoints.dials.load() == 0)
    } finally { stopped.open(); try { client.close() } finally { engine.shutdown() } }
}

@When[test]
private func deliverResolverCallbackStop(client: HttpClient, resolver: Resolver, stop: ResolverCallbackStop):
    ?HttpPoolRetirement {
    let mode = HttpPoolRetirementMode.SecurityReplacement
    match (stop) {
        case ResolverCallbackStop.Resolver =>
            let publication = client.rotateResolver(resolver, side: HttpDnsRoute.Origin, mode: mode)
            publication.checkCleanup()
            Some(publication.previous)
        case ResolverCallbackStop.Tls =>
            let publication = client.rotateTls(inertPreparedTls(3u64), mode: mode)
            publication.checkCleanup()
            Some(publication.previous)
        case ResolverCallbackStop.Close =>
            client.close()
            None
        case ResolverCallbackStop.RevokePool => Some(client.retireGeneration(mode))
    }
}

@When[test]
private func inertPreparedTls(version: UInt64): HttpClientSecurityBinding {
    let pin = HttpClientSecurityPins().reserve()
    HttpClientSecurityBinding(HttpClientSecurityRole.Http1, version, pin, pin.release,
        { _, wire, _, _, _ => HttpAuthenticatedSelection.Http1(wire) })
}

@When[test]
private class DeferredEndpoint <: DirectResource & HttpPhysicalRetirementRecovery {
    DeferredEndpoint(private let terminal: DirectResource, private let allow: AtomicBool,
        private let failure: IOException) {}
    public prop clock: Clock { get() { terminal.clock } }
    public func isClosed(): Bool { terminal.isClosed() }
    public func physicalRetirementConfirmed(): Bool { confirmedHttpStreamRetirement(terminal) }
    public func close(options!: IOOptions = IOOptions()): Unit { abort() }
    public func abort(): Unit {
        if (!retryPhysicalRetirement()) { throw failure }
    }
    public func retryPhysicalRetirement(): Bool {
        if (!allow.load()) { return false }
        terminal.abort()
        physicalRetirementConfirmed()
    }
}

@When[test]
@Test
func preparedTlsRepeatedCloseReturnsTheLastPinAfterTheSameEndpointIsProven(): Unit {
    let clock = ManualClock()
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
    let wire = ResolverTestStream("")
    let endpoints = ResolverTestDialer(engine, clock, wire)
    let route = HttpRoute(HttpCleartextAssembly(endpoints, resolver: Some<Resolver>(endpoints)))
    let pin = HttpClientSecurityPins().reserve()
    let allowed = AtomicBool(false)
    let refusal = IOException(IOErrorKind.Faulted, 0, nativeStatus: 5)
    let assembled = ResolverCutSignal()
    let resume = ResolverCutSignal()
    let binding = HttpClientSecurityBinding(HttpClientSecurityRole.Http1, 1u64, pin, pin.release, {
        _, duplex, _, _, _ => HttpAuthenticatedSelection.Http1(HttpDuplex(duplex.reader, duplex.writer,
            DeferredEndpoint(duplex.resource, allowed, refusal)))
    })
    let client = HttpClient(route, binding)
    client.testPoolBoundary { at => if (at == "checkout") { assembled.open(); resume.wait() } }
    try {
        let opening = spawnScoped {
            let request = Http1ClientRequest(HttpMethod("GET"))
            @AssertThrows[Http1ExchangeRetirementFailure](client.request("https://old.example.test/", request))
        }
        assembled.wait()
        let publication = client.rotateTls(inertPreparedTls(2u64), mode: HttpPoolRetirementMode.SecurityReplacement)
        resume.open()
        let failed = opening.await()
        @Expect((failed.primary as IOException).getOrThrow().kind == IOErrorKind.Closed)
        let cleanup = @AssertThrows[IOException](failed.rethrowRetirement())
        @Expect(refEq(cleanup, refusal))
        let first = @AssertThrows[IOException](client.close())
        @Expect(refEq(first, refusal) && !publication.previous.isRetired && !pin.isReturned)
        @Expect(wire.closes.load() == 0)
        allowed.store(true)
        let again = @AssertThrows[IOException](spawnScoped { client.close() }.await())
        @Expect(refEq(again, first))
        publication.previous.awaitRetired()
        @Expect(pin.isReturned && wire.closes.load() == 1)
    } finally {
        allowed.store(true)
        resume.open()
        let _ = captureHttpRetirementFailure({ => spawnScoped { client.close() }.await() })
        engine.shutdown()
    }
}

@When[test]
@Test
func preparedTlsKeepsTheAbortDiagnosticEvenAfterTheEndpointRetires(): Unit {
    let clock = ManualClock()
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
    let upstream = ResolverTestStream("")
    upstream.failClose = true
    upstream.endpointReleased = true
    let endpoints = ResolverTestDialer(engine, clock, upstream)
    let route = HttpRoute(HttpCleartextAssembly(endpoints, resolver: Some<Resolver>(endpoints)))
    let pin = HttpClientSecurityPins().reserve()
    let rejected = IOException(IOErrorKind.InvalidData, 0)
    let client = HttpClient(route, HttpClientSecurityBinding(HttpClientSecurityRole.Http1, 1u64, pin, pin.release, {
        _, duplex, _, _, _ =>
            let fault = @AssertThrows[IOException](duplex.resource.abort())
            @Expect(fault.kind == IOErrorKind.Faulted && fault.nativeStatus == 5 && fault.transferred == 0)
            throw rejected
    }))
    try {
        spawnScoped {
            let request = Http1ClientRequest(HttpMethod("GET"))
            let failure = @AssertThrows[Http1ExchangeRetirementFailure](client.request("https://old.example.test/", request))
            let diagnostic = @AssertThrows[IOException](failure.rethrowRetirement())
            @Expect(refEq(failure.primary, rejected))
            @Expect(diagnostic.kind == IOErrorKind.Faulted && diagnostic.nativeStatus == 5 && diagnostic.transferred == 0)
            let publication = client.rotateTls(inertPreparedTls(2u64))
            publication.checkCleanup()
            publication.previous.awaitRetired()
            @Expect(pin.isReturned && upstream.closes.load() == 1 && upstream.written.toArray().isEmpty())
        }.await()
    } finally { try { client.close() } finally { engine.shutdown() } }
}

@When[test]
@Test
func preparedTlsCloseBeforeNotificationStillRefusesTheFactory(): Unit {
    let clock = ManualClock()
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
    let wire = ResolverTestStream("")
    let endpoints = ResolverTestDialer(engine, clock, wire)
    let route = HttpRoute(HttpCleartextAssembly(endpoints, resolver: Some<Resolver>(endpoints)))
    let claim = ResolverCutSignal()
    let resume = ResolverCutSignal()
    let published = ResolverCutSignal()
    let notify = ResolverCutSignal()
    let factories = AtomicInt64(0)
    let pin = HttpClientSecurityPins().reserve()
    let client = HttpClient(route, HttpClientSecurityBinding(HttpClientSecurityRole.Http1, 1u64, pin, pin.release, {
        _, duplex, start, _, _ =>
            claim.open()
            resume.wait()
            start.requireOpen()
            factories.fetchAdd(1)
            HttpAuthenticatedSelection.Http1(duplex)
    }))
    client.testPoolBoundary { at => if (at == "close") { published.open(); notify.wait() } }
    try {
        let opening = spawnScoped {
            @AssertThrows[IOException](client.request("https://old.example.test/", Http1ClientRequest(HttpMethod("GET"))))
        }
        claim.wait()
        let closer = spawnScoped { client.close() }
        try {
            published.wait()
            resume.open()
            let stopped = opening.await()
            @Expect(stopped.kind == IOErrorKind.Closed && stopped.transferred == 0)
            @Expect(factories.load() == 0 && wire.written.toArray().isEmpty() && wire.closes.load() == 1)
        } finally { resume.open(); notify.open() }
        closer.await()
        @Expect(pin.isReturned)
    } finally { resume.open(); notify.open(); try { client.close() } finally { engine.shutdown() } }
}
