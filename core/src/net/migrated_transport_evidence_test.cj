/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/internal/transport/{network_error,network_observation}_test.cj and
 * src/internal/connector/happy_eyeballs_test.cj. Observe selection separately
 * from the dialer's own result. No retry authorization is inferred. */
package oros.net

import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.{CapabilitySet, EngineLimits, IOErrorKind, IOException, IOOptions, ProviderEngine}
import oros.testing.{ManualClock, ScriptedRetirementBinding}
import oros.time.Clock
import std.net.{IPAddress, IPSocketAddress}
import std.unittest.*
import std.unittest.testmacro.*

private class EvidenceDialer <: TcpDialer {
    EvidenceDialer(private let time: Clock, private let open: (IPSocketAddress) -> TcpConnection) {}
    public prop clock: Clock { get() { time } }
    public func connect(peer: IPSocketAddress, options!: IOOptions): TcpConnection {
        options.checkActive(clock)
        open(peer)
    }
}

@Test
func refusedAttemptPreservesTheTargetWithoutGrantingARetry(): Unit {
    let peer = IPSocketAddress("192.0.2.1", 443)
    let endpoints = SocketEndpointEvidence(attemptedRemote: Some(SocketEndpoint.Internet(peer)))
    let refused = NetworkIOException((NetworkPhase.TcpConnect, NetworkErrorCode.ConnectRefused),
        IOErrorKind.Other, 0, Some(endpoints), nativeStatus: 111)
    let events = NetworkEventBuffer()
    let dialer = EvidenceDialer(ManualClock(), { _ => throw refused })
    let failure = @AssertThrows[NetworkIOException](connectResolved(dialer, [peer],
        observer: Some(NetworkObserver(events))))
    @Expect(refEq(failure, refused))
    @Expect(failure.nativeStatus == 111 && failure.transferred == 0 && failure.kind == IOErrorKind.Other)
    @Expect(match ((failure.phase, failure.code)) { case (TcpConnect, ConnectRefused) => true; case _ => false })
    let details = failure.endpoints ?? throw IllegalStateException("Missing endpoint")
    @Expect(details.observedLocal.isNone() && details.observedRemote.isNone() && details.attemptedLocal.isNone())
    @Expect(match (details.attemptedRemote) {
        case Some(SocketEndpoint.Internet(endpoint)) => endpoint == peer
        case _ => false
    })
    let batch = events.drain()
    @Assert(batch.size, 2)
    @Expect(match ((batch[1].kind, batch[1].outcome, batch[1].errorCode)) {
        case (ConnectAttemptCompleted, Failed, Some(ConnectRefused)) => true
        case _ => false
    })
}

@Test
func literalDialStopDiscardsARealProposalBeforePublishingConnected(): Unit {
    let clock = ManualClock()
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
    let source = CancellationSource()
    let events = NetworkEventBuffer()
    let binding = ScriptedRetirementBinding([])
    let dialer = EvidenceDialer(clock, { peer =>
        let views = engine.bindStream(binding, CapabilitySet(CapabilitySet.StreamDuplexOperations, 64, 4096))
        source.cancel()
        TcpConnection(peer, peer, views)
    })
    try {
        let connector = TcpConnector(dialer, race: Some(TcpRacePolicy()), observer: Some(NetworkObserver(events)))
        let failure = spawnScoped {
            @AssertThrows[ConnectRaceFailure](connector.connect("192.0.2.2", 443, options: IOOptions(token: source.token)))
        }.await()
        @Expect(failure.kind == IOErrorKind.Cancelled && failure.transferred == 0)
        @Assert(failure.attempts.size, 1)
        @Expect(match (failure.attempts[0].disposition) { case LateSuccess => true; case _ => false })
        @Expect(binding.closeInvocations, 1)
        let batch = events.drain()
        @Assert(batch.size, 3)
        @Expect(match ((batch[0].kind, batch[0].outcome)) { case (DnsCompleted, NotExecuted) => true; case _ => false })
        @Expect(match ((batch[1].kind, batch[2].kind, batch[2].outcome)) {
            case (ConnectAttemptStarted, ConnectAttemptCompleted, Succeeded) => true
            case _ => false
        })
        @Expect(batch[2].attemptId == batch[1].attemptId && batch[1].attemptId.isSome())
        @Expect(clock.pending, 0)
    } finally { engine.shutdown() }
}

@Test
func nestedTcpTimeoutReportsTheShorterDnsOwnerInTheActualEvent(): Unit {
    let clock = ManualClock()
    let policy = NetworkTimeoutPolicy(dns: Some(Duration.second), tcpConnect: Some(5 * Duration.second))
    let root = NetworkBudget(clock, options: IOOptions(deadline: Some(clock.now() + 60 * Duration.second)), policy: policy)
    let nested = root.forStage(NetworkStage.Dns).forStage(NetworkStage.TcpConnect)
    let sink = NetworkEventBuffer(capacity: 4)
    let timed = @AssertThrows[IOException](observeNetworkCall<Unit>(NetworkObserver(sink), Some(1), clock,
        nested, { => clock.advance(2 * Duration.second); nested.options.checkActive(clock) }))
    @Expect(timed.kind == IOErrorKind.TimedOut && timed.transferred == 0)
    let events = sink.drain()
    @Assert(events.size, 2)
    let failure = events[1]
    @Expect(match ((failure.stage, failure.timeoutReason, failure.timeoutStage, failure.errorCode)) {
        case (Some(TcpConnect), Some(StageLimit), Some(Dns), Some(TimedOut)) => true
        case _ => false
    })
    @Expect(failure.attemptId.isSome() && failure.attemptId == events[0].attemptId)
}

@Test
func directNameserverScopesAreValidatedBeforeAnyQuery(): Unit {
    for (zone in ["eth0", "4294967296"]) {
        @Expect(IPAddress.tryParse("fe80::1%${zone}").isNone())
    }
    for ((written, expected) in [("fe80::1%0001", "fe80::1%1"), ("fe80::1%000", "fe80::1")]) {
        let config = DnsClientConfig(nameservers: [IPSocketAddress(written, 53)])
        @Expect(config.nameservers, [IPSocketAddress(expected, 53)])
    }
}
