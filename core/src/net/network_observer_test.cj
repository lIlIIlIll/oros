package oros.net

@When[test]
import oros.concurrent.CancellationSource
@When[test]
import oros.io.{IOException, IOOptions, IOErrorKind}
@When[test]
import oros.testing.ManualClock
@When[test]
import oros.time.{Clock, MonotonicInstant, WakeToken}
@When[test]
import std.net.IPSocketAddress
@When[test]
import std.unittest.testmacro.*

@When[test]
private class ObservedPeer <: Resolver & TcpDialer {
    let timer: Clock
    let result: (Int64) -> Unit
    var calls: Int64 = 0
    init(timer: Clock, result: (Int64) -> Unit) { this.timer = timer; this.result = result }
    public prop clock: Clock { get() { timer } }
    public func resolve(host: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        calls++; result(calls); [IPSocketAddress("192.0.2.1", port)]
    }
    public func connect(peer: IPSocketAddress, options!: IOOptions): TcpConnection {
        calls++; result(calls); throw IllegalStateException("Fixture expected a dial failure")
    }
}

@When[test]
private class ThrowingObserver <: NetworkEventSink {
    var calls: Int64 = 0
    public func emit(event: NetworkEvent): Unit { calls++; throw IllegalStateException("sink unavailable") }
}

@When[test]
private class InaccessibleClock <: Clock {
    public func now(): MonotonicInstant { throw IllegalStateException("Observation clock failed") }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        throw IllegalStateException("Unexpected alarm")
    }
}

@When[test]
@Test
class NetworkObserverTest {
    @TestCase
    func onlyActualLookupsAndDialsEmitCorrelatedPairs(): Unit {
        let fifo = NetworkEventBuffer()
        let o = NetworkObserver(fifo, requestId: Some(11), trace: Some(NetworkTraceContext("trace")))
        let clock = ManualClock()
        let err = IOException(IOErrorKind.Other, 0, nativeStatus: 15)
        let peer = ObservedPeer(clock, { n => if (n != 1) { throw err } })
        let unused = resolveEndpoints("192.0.2.1", 80, Some<Resolver>(peer), NetworkTimeoutPolicy(), observer: Some(o))
        let eps = resolveEndpoints("peer.example.test", 80, Some<Resolver>(peer), NetworkTimeoutPolicy(), observer: Some(o))
        let thrown = @AssertThrows[IOException](connectResolved(peer, [unused[0], eps[0]], observer: Some(o)))
        @Expect(thrown.nativeStatus, 15)
        @Expect(refEq(thrown.causes[0], err) && refEq(thrown.causes[1], err))
        let stop = CancellationSource(); stop.cancel()
        let _ = @AssertThrows[IOException](connectResolved(peer, eps, options: IOOptions(token: stop.token), observer: Some(o)))
        @Expect(peer.calls, 3)
        let e = fifo.drain()
        @Assert(e.size, 7)
        let literal = e[0]
        @Expect(match ((literal.kind, literal.outcome, literal.phase, literal.stage)) {
            case (DnsCompleted, NotExecuted, Some(Dns), Some(Dns)) => true
            case _ => false
        })
        @Expect(literal.attemptId == Some(1) && literal.errorCode.isNone() && literal.connectionAttemptIndex.isNone())
        @Expect(literal.requestId == Some(11) && literal.trace.getOrThrow().traceId == "trace")
        for (i in 0..3) {
            let a = e[2 * i + 1]; let b = e[2 * i + 2]
            @Expect(a.attemptId == Some(i + 2) && b.attemptId == a.attemptId)
            @Expect(b.requestId == Some(11) && b.trace.getOrThrow().traceId == "trace")
            @Expect(b.occurredAt == Some(clock.now()))
            if (i == 0) {
                @Expect(match ((a.kind, b.kind)) { case (DnsStarted, DnsCompleted) => true; case _ => false })
                @Expect(b.connectionAttemptIndex.isNone() && b.errorCode.isNone())
            } else {
                @Expect(match ((a.kind, b.kind)) { case (ConnectAttemptStarted, ConnectAttemptCompleted) => true; case _ => false })
                @Expect(b.connectionAttemptIndex == Some(i) && b.errorCode.isSome())
            }
        }
    }

    @TestCase
    func literalObservationDoesNotConsultResolverOrValidateItsDeadlineDomain(): Unit {
        let fifo = NetworkEventBuffer()
        let resolverClock = ManualClock()
        let deadlineClock = ManualClock()
        let peer = ObservedPeer(resolverClock, { _ => throw IllegalStateException("literal touched resolver") })
        let endpoint = resolveEndpoints("192.0.2.1", 80, Some<Resolver>(peer), NetworkTimeoutPolicy(),
            options: IOOptions(deadline: Some(deadlineClock.now())), observer: Some(NetworkObserver(fifo)))[0]
        @Expect(endpoint == IPSocketAddress("192.0.2.1", 80) && peer.calls == 0)
        let observations = fifo.drain()
        @Assert(observations.size, 1)
        @Expect(observations[0].occurredAt == Some(resolverClock.now()))
        @Expect(match (observations[0].outcome) { case NotExecuted => true; case _ => false })
    }

    // Adapted from Wirestack src/internal/transport/operation_context_test.cj
    // (d496a242, Apache-2.0): tracing is explicit and not an IOOptions field.
    @TestCase
    func budgetDerivationPreservesCallerCancellationAndAttachedCorrelation(): Unit {
        let clock = ManualClock()
        let base = IOOptions()
        @Expect(base.deadline.isNone() && !base.token.isCancellationRequested)
        let source = CancellationSource()
        let parent = IOOptions(token: source.token, deadline: Some(clock.now() + 10 * Duration.second))
        let child = parent.withTimeout(Duration.second, clock)
        let trace = NetworkTraceContext("request-1", spanId: "connect")
        let fifo = NetworkEventBuffer()
        let observer = NetworkObserver(fifo, requestId: Some(91), trace: Some(trace))
        let peer = ObservedPeer(clock, { _ => source.cancel() })
        let endpoints = resolveEndpoints("peer.example.test", 443, Some<Resolver>(peer), NetworkTimeoutPolicy(),
            options: child, observer: Some(observer))
        let stopped = @AssertThrows[IOException](connectResolved(peer, endpoints, options: child, observer: Some(observer)))
        @Expect(stopped.kind == IOErrorKind.Cancelled && stopped.transferred == 0)
        @Expect(child.token.isCancellationRequested && parent.token.isCancellationRequested)
        @Expect(parent.deadline == Some(clock.now() + 10 * Duration.second))
        @Expect(child.deadline == Some(clock.now() + Duration.second))
        @Expect(peer.calls, 1)
        let batch = fifo.drain()
        @Assert(batch.size, 2)
        for (event in batch) {
            @Expect(event.requestId, Some(91))
            @Expect(event.trace.getOrThrow().traceId, "request-1")
            @Expect(event.trace.getOrThrow().spanId, "connect")
        }
    }

    @TestCase
    func onlyExpiredEffectiveBudgetAttributesAnActualTimeout(): Unit {
        for ((stageCap, advance, failure, reason) in [
            (1, 1, IOErrorKind.TimedOut, 1), (2, 2, IOErrorKind.TimedOut, 2),
            (3, 1, IOErrorKind.TimedOut, 0), (3, 2, IOErrorKind.TimedOut, 2), (1, 1, IOErrorKind.Other, 0)]) {
            let fifo = NetworkEventBuffer()
            let clock = ManualClock()
            let due = clock.now() + 2 * Duration.second
            let err = IOException(failure, 0)
            let peer = ObservedPeer(clock, { _ => clock.advance(advance * Duration.second); throw err })
            let caps = NetworkTimeoutPolicy(dns: Some(stageCap * Duration.second))
            let actual = @AssertThrows[IOException](resolveEndpoints("peer.example.test", 42, Some<Resolver>(peer), caps,
                options: IOOptions(deadline: Some(due)), observer: Some(NetworkObserver(fifo))))
            @Expect(refEq(actual, err))
            let batch = fifo.drain(); @Assert(batch.size, 2)
            let end = batch[1]
            @Expect(end.occurredAt == Some(clock.now()))
            @Expect(match (end.timeoutReason) {
                case Some(StageLimit) => reason == 1 && (match (end.timeoutStage) { case Some(Dns) => true; case _ => false })
                case Some(TotalDeadline) => reason == 2 && end.timeoutStage.isNone()
                case None => reason == 0 && end.timeoutStage.isNone()
            })
        }
    }

    @TestCase
    func diagnosticClockOrSinkFailureCannotReplaceTheNetworkOutcome(): Unit {
        for (clock in [ManualClock() as Clock, InaccessibleClock() as Clock]) {
            let sink = ThrowingObserver()
            let o = Some(NetworkObserver(sink))
            let expected = IOException(IOErrorKind.Closed, 0)
            let peer = ObservedPeer(clock.getOrThrow(), { n => if (n > 1) { throw expected } })
            let eps = resolveEndpoints("peer.example.test", 42, Some<Resolver>(peer), NetworkTimeoutPolicy(), observer: o)
            @Expect(eps[0].port, 42)
            let error = @AssertThrows[IOException](connectResolved(peer, eps, observer: o))
            @Expect(refEq(error, expected) && peer.calls == 2)
            @Expect(sink.calls, if (clock.getOrThrow() is ManualClock) { 4 } else { 0 })
        }
    }
}
