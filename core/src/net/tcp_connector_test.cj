package oros.net

@When[test]
import oros.concurrent.{CancellationSource, spawnScoped}
@When[test]
import oros.io.{CapabilitySet, EngineLimits, IOErrorKind, IOException, IOOptions, ProviderEngine}
@When[test]
import oros.testing.{ManualClock, ScriptedRetirementBinding}
@When[test]
import oros.time.Clock
@When[test]
import std.net.IPSocketAddress
@When[test]
import std.sync.AtomicBool
@When[test]
import std.unittest.testmacro.*

@When[test]
private class ConnectorPeer <: Resolver & TcpDialer {
    private let engine: ProviderEngine
    private let time: ManualClock
    var resolutions = 0
    var dials = 0
    var resolvePlan: () -> Unit = { => () }

    init(engine: ProviderEngine, clock: ManualClock) { this.engine = engine; time = clock }
    public prop clock: Clock { get() { time } }

    public func resolve(host: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        resolutions++
        if (host != "peer.example.test" || options.deadline != Some(time.now() + Duration.second)) {
            throw IllegalStateException("wrong resolver input or DNS-stage budget")
        }
        resolvePlan()
        time.advance(Duration.millisecond)
        [IPSocketAddress("192.0.2.8", port)]
    }

    public func connect(peer: IPSocketAddress, options!: IOOptions): TcpConnection {
        dials++
        if (options.deadline != Some(time.now() + 4 * Duration.second)) {
            throw IllegalStateException("TCP did not start with its independent stage budget")
        }
        let views = engine.bindStream(ScriptedRetirementBinding([]),
            CapabilitySet(CapabilitySet.StreamDuplexOperations, 64, 4096))
        TcpConnection(peer, peer, views)
    }
}

@When[test]
@Test
func hostnameLookupAndTcpTransferShareOneReservedRouteIdentity(): Unit {
    spawnScoped {
        let clock = ManualClock()
        let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
        try {
            let peer = ConnectorPeer(engine, clock)
            let originalResolver = ConnectorPeer(engine, clock)
            let events = NetworkEventBuffer()
            let observer = NetworkObserver(events, trace: Some(NetworkTraceContext("named")), requestId: Some(52))
            let policy = NetworkTimeoutPolicy(dns: Some(Duration.second), tcpConnect: Some(4 * Duration.second))
            let connector = TcpConnector(peer, resolver: Some<Resolver>(originalResolver),
                observer: Some(observer), timeouts: policy)
            let connection = connector.withResolver(peer).connect("peer.example.test", 443)
            try {
                @Expect(connection.remoteAddress == IPSocketAddress("192.0.2.8", 443))
                @Expect(peer.resolutions == 1 && peer.dials == 1)
                @Expect(originalResolver.resolutions, 0)
                let batch = events.drain()
                @Assert(batch.size, 5)
                @Expect(match ((batch[0].kind, batch[0].outcome, batch[1].kind, batch[1].outcome)) {
                    case (DnsStarted, Started, DnsCompleted, Succeeded) => true
                    case _ => false
                })
                assertRouteTransfer(batch, 2, "named")
            } finally { connection.views.direct.abort() }
            let previous = connector.connect("peer.example.test", 443)
            try {
                @Expect(peer.resolutions == 1 && peer.dials == 2 && originalResolver.resolutions == 1)
                let originalTrace = events.drain()
                @Assert(originalTrace.size, 5)
                assertRouteTransfer(originalTrace, 2, "named")
            } finally { previous.views.direct.abort() }
        } finally { engine.shutdown() }
    }.await()
}

@When[test]
@Test
func numericRoutesUseTheDialerClockAndDoNotNeedAResolver(): Unit {
    spawnScoped {
        let clock = ManualClock()
        let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
        try {
            let peer = ConnectorPeer(engine, clock)
            let events = NetworkEventBuffer()
            let observer = NetworkObserver(events, trace: Some(NetworkTraceContext("literal")), requestId: Some(52))
            let policy = NetworkTimeoutPolicy(tcpConnect: Some(4 * Duration.second))
            var last: ?Int64 = None
            for ((host, resolver) in [("192.0.2.8", Some<Resolver>(peer)), ("2001:db8::8", None<Resolver>)]) {
                let connector = TcpConnector(peer, resolver: resolver, observer: Some(observer), timeouts: policy)
                let connection = connector.connect(host, 8443)
                try {
                    @Expect(connection.remoteAddress == IPSocketAddress(host, 8443) && peer.resolutions == 0)
                    let batch = events.drain()
                    @Assert(batch.size, 4)
                    @Expect(match ((batch[0].kind, batch[0].outcome, batch[0].phase, batch[0].stage)) {
                        case (DnsCompleted, NotExecuted, Some(Dns), Some(Dns)) => true
                        case _ => false
                    })
                    @Expect(batch[0].occurredAt == Some(clock.now()))
                    assertRouteTransfer(batch, 1, "literal")
                    @Expect(batch[0].connectionId != last)
                    last = batch[0].connectionId
                } finally { connection.views.direct.abort() }
            }
            @Expect(peer.dials, 2)
        } finally { engine.shutdown() }
    }.await()
}

@When[test]
private func assertRouteTransfer(batch: Array<NetworkEvent>, tcp: Int64, trace: String): Unit {
    let opening = batch[tcp]
    let completed = batch[tcp + 1]
    let transfer = batch[tcp + 2]
    @Expect(match ((opening.kind, completed.kind, transfer.kind, transfer.outcome)) {
        case (ConnectAttemptStarted, ConnectAttemptCompleted, TcpConnected, Succeeded) => true
        case _ => false
    })
    @Expect(transfer.connectionId.isSome() && transfer.connectionId != transfer.attemptId)
    @Expect(batch[0].attemptId != opening.attemptId && opening.attemptId == completed.attemptId)
    @Expect(transfer.attemptId == completed.attemptId && transfer.connectionAttemptIndex == Some(1))
    for (event in batch) {
        @Expect(event.connectionId == transfer.connectionId && event.requestId == Some(52))
        @Expect(event.trace.getOrThrow().traceId == trace)
    }
}

@When[test]
@Test
func stoppedRoutesAndForeignDeadlinesDoNotStartDnsOrTcp(): Unit {
    let clock = ManualClock()
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
    try {
        let peer = ConnectorPeer(engine, clock)
        let events = NetworkEventBuffer()
        let caps = NetworkTimeoutPolicy(dns: Some(Duration.second), tcpConnect: Some(4 * Duration.second))
        let connector = TcpConnector(peer, resolver: Some<Resolver>(peer), timeouts: caps,
            observer: Some(NetworkObserver(events)))
        let stop = CancellationSource()
        stop.cancel()
        let rejected = @AssertThrows[IOException](connector.connect("peer.example.test", 443,
            options: IOOptions(token: stop.token)))
        @Expect(rejected.kind == IOErrorKind.Cancelled && rejected.transferred == 0)
        @AssertThrows[IllegalArgumentException](connector.connect("192.0.2.8", 443,
            options: IOOptions(deadline: Some(ManualClock().now()))))
        @Expect(peer.resolutions == 0 && peer.dials == 0 && events.drain().isEmpty())

        let failure = IOException(IOErrorKind.Other, 0, nativeStatus: 5)
        peer.resolvePlan = { => throw failure }
        let fault = @AssertThrows[IOException](connector.connect("peer.example.test", 443))
        @Expect(refEq(fault, failure) && peer.resolutions == 1 && peer.dials == 0)
        let observed = events.drain()
        @Assert(observed.size, 2)
        @Expect(match ((observed[1].kind, observed[1].outcome)) { case (DnsCompleted, Failed) => true; case _ => false })
        @Expect(observed[0].connectionId.isSome() && observed[0].connectionId == observed[1].connectionId)
    } finally { engine.shutdown() }
}

@When[test]
@Test
func originalStopClosesDialDispatchWhileDnsCanStillReturnAndNotificationIsPending(): Unit {
    spawnScoped {
        let clock = ManualClock()
        let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
        try {
            for (race in [None<TcpRacePolicy>, Some(TcpRacePolicy())]) {
                let source = CancellationSource()
                let publication = source.preparePublication()
                let notified = AtomicBool(false)
                let _ = source.token.subscribe { => notified.store(true) }
                let peer = ConnectorPeer(engine, clock)
                peer.resolvePlan = { => let _ = publication.publish() }
                let caps = NetworkTimeoutPolicy(dns: Some(Duration.second), tcpConnect: Some(4 * Duration.second))
                let connector = TcpConnector(peer, resolver: Some(peer), timeouts: caps, race: race)
                try {
                    let failure = @AssertThrows[IOException](connector.withDialCancellation(source.token)
                        .connect("peer.example.test", 443))
                    let stopped = if (let Some(aggregate) <- (failure as ConnectRaceFailure)) {
                        @Expect(aggregate.attempts.size, 1)
                        (aggregate.attempts[0].error.getOrThrow() as IOException).getOrThrow()
                    } else { failure }
                    @Expect(stopped.kind == IOErrorKind.Cancelled && stopped.transferred == 0)
                    @Expect(peer.resolutions == 1 && peer.dials == 0 && !notified.load())
                } finally { if (source.token.isCancellationRequested) { publication.deliver() } }
                @Expect(notified.load())
                peer.resolvePlan = { => () }
                let permitted = connector.connect("peer.example.test", 443)
                try { @Expect(peer.dials == 1 && peer.resolutions == 2) }
                finally { permitted.views.direct.abort() }
            }
        } finally { engine.shutdown() }
    }.await()
}
