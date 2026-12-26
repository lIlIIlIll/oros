package oros.net

@When[test]
import oros.concurrent.spawnScoped
@When[test]
import oros.io.{IOErrorKind, IOException, IOOptions}
@When[test]
import oros.testing.ManualClock
@When[test]
import oros.time.Clock
@When[test]
import std.net.IPSocketAddress
@When[test]
import std.unittest.testmacro.*

@When[test]
private class FailingDialer <: TcpDialer {
    private let action: (IPSocketAddress) -> IOException
    private let timer: Clock
    init(timer: Clock, action: (IPSocketAddress) -> IOException) { this.timer = timer; this.action = action }
    public prop clock: Clock { get() { timer } }
    public func connect(peer: IPSocketAddress, options!: IOOptions): TcpConnection { throw action(peer) }
}

@When[test]
@Test
class NetworkIOExceptionTest {
    private let firstAddress = IPSocketAddress("192.0.2.1", 80)
    private let secondAddress = IPSocketAddress("192.0.2.2", 80)
    private let first = NetworkIOException(NetworkPhase.TcpConnect, NetworkErrorCode.HostUnreachable, IOErrorKind.Other,
        0, nativeStatus: 113)
    private let last = NetworkIOException(NetworkPhase.TcpConnect, NetworkErrorCode.ConnectRefused, IOErrorKind.Other,
        0, nativeStatus: 111)

    @TestCase
    func classifiedDialCausesRetainPrimaryIdentityOrderAndEventAttribution(): Unit {
        let clock = ManualClock()
        let fallback = IOException(IOErrorKind.Other, 0, nativeStatus: 111, causes: [last])
        let endpoints = [firstAddress, secondAddress]
        let fifo = NetworkEventBuffer()
        let observer = NetworkObserver(fifo)
        let single = FailingDialer(clock, { _ => last })
        @Expect(refEq(@AssertThrows[NetworkIOException](connectResolved(single, [firstAddress])), last))
        let ordered = FailingDialer(clock, { ep => if (ep == firstAddress) { first } else { last } })
        let failure = @AssertThrows[NetworkIOException](connectResolved(ordered, endpoints, observer: Some(observer)))
        @Expect(match ((failure.phase, failure.code)) { case (TcpConnect, ConnectRefused) => true; case _ => false })
        @Expect(failure.kind == IOErrorKind.Other && failure.transferred == 0 && failure.nativeStatus == 111)
        let causes = failure.causes
        @Assert(causes.size, 2)
        @Expect(refEq(causes[0], last) && refEq(causes[1], first))
        let opaque = FailingDialer(clock, { _ => fallback })
        @Expect(refEq(@AssertThrows[IOException](connectResolved(opaque, [firstAddress], observer: Some(observer))), fallback))
        let events = fifo.drain()
        @Assert(events.size, 6)
        @Expect(match ((events[1].errorCode, events[3].errorCode, events[5].errorCode)) {
            case (Some(HostUnreachable), Some(ConnectRefused), Some(SystemFailure)) => true
            case _ => false
        })
    }

    @TestCase
    func socketTimeoutNeverAcquiresAnElapsedBudgetAsItsCause(): Unit {
        for (kind in [IOErrorKind.Other, IOErrorKind.TimedOut]) {
            let clock = ManualClock()
            let until = clock.now() + Duration.second
            let socketTimeout = NetworkIOException(NetworkPhase.TcpConnect, NetworkErrorCode.TimedOut, kind,
                0, nativeStatus: 110)
            let fifo = NetworkEventBuffer()
            let dialer = FailingDialer(clock, { _ => clock.advance(2 * Duration.second); socketTimeout })
            @Expect(refEq(socketTimeout, @AssertThrows[NetworkIOException](connectResolved(dialer, [firstAddress],
                options: IOOptions(deadline: Some(until)), observer: Some(NetworkObserver(fifo))))))
            let batch = fifo.drain()
            @Assert(batch.size, 2)
            @Expect(match (batch[1].errorCode) { case Some(TimedOut) => true; case _ => false })
            @Expect(batch[1].timeoutStage.isNone() && batch[1].timeoutReason.isNone())
        }
    }

    @TestCase
    func stoppedOrderedDialDoesNotPromoteAnEarlierClassifiedFailure(): Unit {
        let stopped = IOException(IOErrorKind.TimedOut, 0, nativeStatus: 111)
        let dialer = FailingDialer(ManualClock(), { ep =>
            if (ep == firstAddress) { first }
            else if (ep == secondAddress) { stopped }
            else { throw IllegalStateException("stop allowed a successor attempt") }
        })
        let failure = @AssertThrows[IOException](connectResolved(dialer,
            [firstAddress, secondAddress, IPSocketAddress("192.0.2.3", 80)]))
        @Expect(!(failure is NetworkIOException) && failure.kind == IOErrorKind.TimedOut && failure.nativeStatus == 111)
        let causes = failure.causes
        @Assert(causes.size, 2)
        @Expect(refEq(causes[0], stopped) && refEq(causes[1], first))
    }

    @TestCase
    func raceExposesEachClassifiedAttemptWithoutAssigningAnAggregateReason(): Unit {
        let dialer = FailingDialer(ManualClock(), { ep => if (ep == firstAddress) { first } else { last } })
        let attempts = buildAttemptPlan([firstAddress, secondAddress], attemptDelay: Duration.Zero)
        let failure = spawnScoped { @AssertThrows[ConnectRaceFailure](connectRacing(dialer, attempts)) }.await()
        @Expect(failure.allCandidatesFailed)
        @Expect(failure.cleanupError.isNone())
        let reports = failure.attempts
        @Assert(reports.size, 2)
        @Expect(refEq(reports[0].error.getOrThrow(), first) && refEq(reports[1].error.getOrThrow(), last))
        let aggregate: IOException = failure
        @Expect(!(aggregate is NetworkIOException) && aggregate.nativeStatus == 0)
    }
}
