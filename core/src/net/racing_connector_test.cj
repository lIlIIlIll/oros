package oros.net

@When[test]
import oros.concurrent.{CancellationSource, spawnScoped}
@When[test]
import oros.io.{AdmittedRequest, AttachedProvider, CapabilitySet, Completion, EngineLimits, IOErrorKind, IOException,
    IOOptions, ProviderBinding, ProviderEngine, ProviderHost}
@When[test]
import oros.testing.{ManualClock, ScriptedRetirementBinding}
@When[test]
import oros.time.Clock
@When[test]
import std.net.IPSocketAddress
@When[test]
import std.sync.{AtomicBool, AtomicInt64, Monitor}
@When[test]
import std.unittest.testmacro.*

@When[test]
private class RaceDialProbe <: TcpDialer {
    private let time: Clock
    private let action: (IPSocketAddress, IOOptions) -> TcpConnection
    init(time: Clock, action: (IPSocketAddress, IOOptions) -> TcpConnection) { this.time = time; this.action = action }
    public prop clock: Clock { get() { time } }
    public func connect(peer: IPSocketAddress, options!: IOOptions): TcpConnection { action(peer, options) }
}

@When[test]
private func raceBound(engine: ProviderEngine, binding: ProviderBinding, ep: IPSocketAddress): TcpConnection {
    TcpConnection(ep, ep, engine.bindStream(binding, CapabilitySet(CapabilitySet.StreamDuplexOperations, 64, 4096)))
}

@When[test]
private class RaceCloseFailure <: ProviderBinding & AttachedProvider {
    let count = AtomicInt64(0)
    let error = IOException(IOErrorKind.Other, 0, nativeStatus: 19)
    private var host: ?ProviderHost = None
    public func attach(channel: ProviderHost): AttachedProvider { host = Some(channel); this }
    public func invoke(request: AdmittedRequest): Unit {
        count.fetchAdd(1)
        host.getOrThrow().publish(request.admission, Completion(0, raised: Some(error)), true)
    }
    public func shutdown(): Unit { () }
}

@When[test]
@Test
class RacingConnectorTest {
    @TestCase
    func cancellationStaysPrimaryWhenDiscardingTheNativeSuccessFails(): Unit {
        let clock = ManualClock()
        let ep = IPSocketAddress("192.0.2.4", 23)
        let stop = CancellationSource()
        let binding = RaceCloseFailure()
        let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
        let dialer = RaceDialProbe(clock, { _, _ =>
            let offered = raceBound(engine, binding, ep)
            stop.cancel()
            offered
        })
        try {
            let failure = spawnScoped {
                @AssertThrows[ConnectRaceFailure](connectRacing(dialer, buildAttemptPlan([ep]), options: IOOptions(token: stop.token)))
            }.await()
            @Expect(failure.kind == IOErrorKind.Cancelled)
            @Expect(!failure.allCandidatesFailed)
            @Expect(failure.cleanupError.isNone())
            @Assert(failure.causes.size, 2)
            let terminal = (failure.causes[1] as IOException).getOrThrow()
            @Expect(terminal.nativeStatus, 19)
            @Assert(terminal.causes.size, 1)
            @Expect(refEq(terminal.causes[0], binding.error))
            @Expect(binding.count.load(), 1)
        } finally { engine.shutdown() }
    }

    @TestCase
    func allFailuresAreJoinedAndRetainedAsDiagnostics(): Unit {
        let clock = ManualClock()
        let a = IPSocketAddress("192.0.2.2", 23)
        let b = IPSocketAddress("2001:db8::2", 23)
        let errors = [IOException(IOErrorKind.Other, 0, nativeStatus: 19), IOException(IOErrorKind.Other, 0, nativeStatus: 5)]
        let absolute = clock.now() + Duration.second
        let dialer = RaceDialProbe(clock, { ep, child =>
            if (child.deadline != Some(absolute)) { throw IllegalStateException("attempt restarted its deadline") }
            throw errors[if (ep == a) { 0 } else { 1 }]
        })
        // The first refusal leaves no live attempt. Do not wait the nominal
        // hour for the second candidate: the manual clock never advances.
        let plan = buildAttemptPlan([a, b], attemptDelay: Duration.hour)
        @AssertThrows[IllegalStateException](connectRacing(dialer, plan))
        let err = spawnScoped {
            @AssertThrows[ConnectRaceFailure](connectRacing(dialer, plan, options: IOOptions(deadline: Some(absolute))))
        }.await()
        @Assert(err.attempts.size, 2)
        @Expect(err.allCandidatesFailed)
        @Expect(err.cleanupError.isNone())
        for (i in 0..2) {
            @Expect(err.attempts[i].candidate.ordinal, i)
            @Expect(refEq(err.attempts[i].error.getOrThrow(), errors[i]))
            @Expect(refEq(err.causes[i], errors[i]))
        }
        @Expect(clock.pending, 0)
    }

    @TestCase
    func resolvedRaceCapsTheFinalCandidatePlanWithoutChangingEntryRefusal(): Unit {
        let clock = ManualClock()
        let a = IPSocketAddress("192.0.2.2", 23)
        let b = IPSocketAddress("192.0.2.3", 23)
        let v6 = IPSocketAddress("2001:db8::2", 23)
        let started = AtomicInt64(0)
        let dialer = RaceDialProbe(clock, { _, _ =>
            let ordinal = started.fetchAdd(1)
            throw IOException(IOErrorKind.Other, 0, nativeStatus: Int32(20 + ordinal))
        })
        let race = Some(TcpRacePolicy(attemptDelay: Duration.hour, maximumAttempts: 2))
        for (selection in [None<TcpRacePolicy>, race]) {
            let empty = @AssertThrows[IOException](connectResolved(dialer, [], race: selection))
            @Expect(empty.kind, IOErrorKind.Other)
            @Expect(empty.transferred, 0)
            @Expect(empty.message.endsWith(": No address to connect"))
        }
        @AssertThrows[IllegalStateException](connectResolved(dialer, [a, b], race: race))
        @Expect(started.load(), 0)
        let failure = spawnScoped {
            @AssertThrows[ConnectRaceFailure](connectResolved(dialer, [a, a, b, v6], race: race))
        }.await()
        @Assert(failure.attempts.size, 2)
        @Expect(failure.attempts[0].candidate.endpoint, a)
        @Expect(failure.attempts[1].candidate.endpoint, v6)
        @Expect(started.load(), 2)
        @Expect((failure.causes[0] as IOException).getOrThrow().nativeStatus, 20)
        @Expect((failure.causes[1] as IOException).getOrThrow().nativeStatus, 21)
        started.store(0)
        let ordered = [a, a, b, v6]
        let sequential = RaceDialProbe(clock, { endpoint, _ =>
            let ordinal = started.fetchAdd(1)
            if (endpoint != ordered[ordinal]) { throw IllegalStateException("default TCP order changed") }
            throw IOException(IOErrorKind.Other, 0, nativeStatus: Int32(20 + ordinal))
        })
        let serial = @AssertThrows[IOException](connectResolved(sequential, ordered, race: None<TcpRacePolicy>))
        @Expect(serial.nativeStatus, 23)
        @Expect(started.load(), 4)
        @AssertThrows[IllegalArgumentException](TcpRacePolicy(maximumAttempts: 0))
        @AssertThrows[IllegalArgumentException](TcpRacePolicy(maximumAttempts: AttemptPlan.MaximumLimit + 1))
        @AssertThrows[IllegalArgumentException](TcpRacePolicy(attemptDelay: Duration.Zero - Duration.second))
    }

    @TestCase
    func blackholedFirstCandidateIsCancelledAndJoinedBeforeReturn(): Unit {
        let clock = ManualClock()
        let a = IPSocketAddress("2001:db8::2", 23)
        let b = IPSocketAddress("192.0.2.2", 23)
        let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
        let late = ScriptedRetirementBinding([])
        let binding = ScriptedRetirementBinding([])
        let parentStop = CancellationSource()
        let gate = Monitor()
        let entered = AtomicBool(false)
        let retired = AtomicBool(false)
        let events = NetworkEventBuffer()
        let dialer = RaceDialProbe(clock, { ep, child =>
            if (ep == a) {
                child.withStopNotifications(clock, { => synchronized(gate) { gate.notifyAll() } }, { =>
                    synchronized(gate) {
                        entered.store(true); gate.notifyAll()
                        while (!child.token.isCancellationRequested) { gate.wait() }
                    }
                })
                retired.store(true)
                parentStop.cancel() // The winner has been claimed; join must not revoke it.
                // Native acquisition completed just as the loser was stopped.
                raceBound(engine, late, ep)
            } else { raceBound(engine, binding, ep) }
        })
        try {
            let task = spawnScoped { connectRacing(dialer, buildAttemptPlan([a, b], attemptDelay: Duration.second),
                options: IOOptions(token: parentStop.token),
                observer: Some(NetworkObserver(events, requestId: Some(44), trace: Some(NetworkTraceContext("retained"))))) }
            synchronized(gate) { while (!entered.load()) { gate.wait() } }
            clock.advance(Duration.second)
            let win = task.await()
            try {
                @Expect(win.connection.remoteAddress, b)
                @Expect(retired.load() && late.closeInvocations == 1 && binding.closeInvocations == 0)
                @Expect(match (win.attempts[0].disposition) { case LateSuccess => true; case _ => false })
                @Expect(match (win.attempts[1].disposition) { case Winner => true; case _ => false })
                let observed = events.drain()
                @Assert(observed.size, 5)
                let transferred = observed[4]
                @Expect(match ((observed[2].kind, transferred.kind, transferred.outcome)) {
                    case (ConnectAttemptCompleted, TcpConnected, Succeeded) => true
                    case _ => false
                })
                @Expect(transferred.connectionAttemptIndex == Some(2) && transferred.attemptId == observed[2].attemptId)
                @Expect(transferred.connectionId == transferred.attemptId && transferred.requestId == Some(44))
                @Expect(transferred.trace.getOrThrow().traceId == "retained")
            } finally { spawnScoped { win.connection.views.direct.abort() }.await() }
            @Expect(clock.pending, 0)
        } finally { engine.shutdown() }
    }

    @TestCase
    func stopAtSuccessfulDialBoundaryCannotTransferTheConnection(): Unit {
        for (useDeadline in [false, true]) {
            let clock = ManualClock()
            let ep = IPSocketAddress("192.0.2.2", 23)
            let stop = CancellationSource()
            let binding = ScriptedRetirementBinding([])
            let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
            let started = AtomicInt64(0)
            let dialer = RaceDialProbe(clock, { _, _ =>
                started.fetchAdd(1)
                let connection = raceBound(engine, binding, ep)
                if (useDeadline) { clock.advance(Duration.second) } else { stop.cancel() }
                connection
            })
            let opts = IOOptions(token: stop.token, deadline: Some(clock.now() + Duration.second))
            let events = NetworkEventBuffer()
            try {
                let failure = spawnScoped {
                    @AssertThrows[ConnectRaceFailure](connectRacing(dialer, buildAttemptPlan([ep]), options: opts,
                        observer: Some(NetworkObserver(events))))
                }.await()
                @Expect(failure.causes.size, 1)
                @Expect(failure.attempts.size, 1)
                @Expect(match (failure.attempts[0].disposition) { case LateSuccess => true; case _ => false })
                @Expect(failure.kind == if (useDeadline) { IOErrorKind.TimedOut } else { IOErrorKind.Cancelled })
                @Expect(binding.closeInvocations, 1)
                @AssertThrows[IOException](connectRacing(dialer, buildAttemptPlan([ep]), options: opts))
                @Expect(started.load(), 1)
                let observed = events.drain()
                @Assert(observed.size, 2)
                @Expect(match ((observed[0].kind, observed[1].kind)) {
                    case (ConnectAttemptStarted, ConnectAttemptCompleted) => true
                    case _ => false
                })
                @Expect(clock.pending, 0)
            } finally { engine.shutdown() }
        }
    }

    @TestCase
    func sequentialTransferEmitsExactlyOneConnectedEventForTheRealWinner(): Unit {
        let clock = ManualClock()
        let refused = IPSocketAddress("192.0.2.1", 23)
        let winner = IPSocketAddress("192.0.2.2", 23)
        let binding = ScriptedRetirementBinding([])
        let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
        let dialer = RaceDialProbe(clock, { ep, _ =>
            if (ep == refused) { throw IOException(IOErrorKind.Other, 0, nativeStatus: 19) }
            raceBound(engine, binding, ep)
        })
        let events = NetworkEventBuffer()
        try {
            spawnScoped {
                let connection = connectResolved(dialer, [refused, winner], observer: Some(NetworkObserver(events)))
                try {
                    @Expect(connection.remoteAddress, winner)
                    let observed = events.drain()
                    @Assert(observed.size, 5)
                    let transfer = observed[4]
                    @Expect(match ((observed[1].outcome, observed[3].outcome, transfer.kind, transfer.outcome)) {
                        case (Failed, Succeeded, TcpConnected, Succeeded) => true
                        case _ => false
                    })
                    @Expect(observed[1].connectionId.isNone() && observed[3].connectionId.isNone())
                    @Expect(transfer.connectionId == Some(2) && transfer.connectionAttemptIndex == Some(2))
                    @Expect(transfer.attemptId == observed[3].attemptId)
                } finally { connection.views.direct.abort() }
            }.await()
        } finally { engine.shutdown() }
    }

    @TestCase
    func ipv6WinnerReportsLaterIpv4AsNotExecutedUnderTheSameRouteIdentity(): Unit {
        let clock = ManualClock()
        let ipv6 = IPSocketAddress("2001:db8::7", 23)
        let ipv4 = IPSocketAddress("192.0.2.7", 23)
        let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
        let events = NetworkEventBuffer()
        let observer = NetworkObserver(events, requestId: Some(17), trace: Some(NetworkTraceContext("skip")))
        let dials = AtomicInt64(0)
        let dialer = RaceDialProbe(clock, { peer, _ =>
            dials.fetchAdd(1)
            @Assert(peer, ipv6)
            raceBound(engine, ScriptedRetirementBinding([]), peer)
        })
        try {
            spawnScoped {
                let won = connectRacing(dialer, buildAttemptPlan([ipv6, ipv4], attemptDelay: Duration.second),
                    observer: Some(observer.forConnection(clock)))
                try {
                    let batch = events.drain()
                    @Assert(batch.size, 4)
                    @Expect(dials.load() == 1 && won.connection.remoteAddress == ipv6)
                    @Expect(match (won.attempts[1].disposition) { case NotStarted => true; case _ => false })
                    @Expect(won.attempts[1].startedAt.isNone() && won.attempts[1].error.isNone())
                    @Expect(match ((batch[0].kind, batch[1].kind, batch[2].outcome, batch[3].kind)) {
                        case (ConnectAttemptStarted, ConnectAttemptCompleted, NotExecuted, TcpConnected) => true
                        case _ => false
                    })
                    @Expect(match (batch[2].kind) { case ConnectAttemptCompleted => true; case _ => false })
                    @Expect(batch[2].connectionAttemptIndex == Some(2) && batch[2].attemptId != batch[0].attemptId)
                    @Expect(batch[0].connectionAttemptIndex == Some(1) && batch[1].attemptId == batch[0].attemptId)
                    @Expect(batch[3].attemptId == batch[0].attemptId && batch[3].connectionId.isSome())
                    for (event in batch) {
                        @Expect(event.connectionId == batch[3].connectionId && event.requestId == Some(17))
                    }
                } finally { won.connection.views.direct.abort() }
            }.await()
        } finally { engine.shutdown() }
    }
}
