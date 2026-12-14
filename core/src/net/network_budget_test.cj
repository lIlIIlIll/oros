package oros.net

@When[test]
import oros.concurrent.CancellationSource
@When[test]
import oros.io.{IOErrorKind, IOException, IOOptions}
@When[test]
import oros.testing.ManualClock
@When[test]
import std.unittest.testmacro.*

/* Adapted from Wirestack src/internal/transport/{operation_context,deadline,
 * network_observation}_test.cj at d496a242fec98cc3271f8f71b5a79a3aba60feea.
 * Exercise the real Oros clock domain, token and options (Apache-2.0). */
@When[test]
@Test
class NetworkBudgetTest {
    @TestCase
    func childCapsKeepAbsoluteOwnerAndCancellation(): Unit {
        let clock = ManualClock()
        let start = clock.now()
        let source = CancellationSource()
        let parent = IOOptions(token: source.token, deadline: Some(start + 3 * Duration.second))
        let policy = NetworkTimeoutPolicy(dns: Some(Duration.second), tcpConnect: Some(2 * Duration.second))
        let root = NetworkBudget(clock, options: parent, policy: policy)
        let dns = root.forStage(NetworkStage.Dns)
        let tcp = root.forStage(NetworkStage.TcpConnect)
        @Expect(dns.options.deadline.getOrThrow() == start + Duration.second)
        @Expect(tcp.options.deadline.getOrThrow() == start + 2 * Duration.second)
        clock.advance(250 * Duration.millisecond)
        let nested = dns.forStage(NetworkStage.TcpConnect)
        @Expect(nested.options.deadline.getOrThrow() == dns.options.deadline.getOrThrow())
        @Expect(match (nested.deadlineStage) { case Some(NetworkStage.Dns) => true; case _ => false })
        @Expect(root.forStage(NetworkStage.Dns).options.deadline.getOrThrow() == clock.now() + Duration.second)
        clock.advance(3 * Duration.second)
        let expired = root.forStage(NetworkStage.Dns)
        @Expect(expired.options.deadline.getOrThrow() == parent.deadline.getOrThrow())
        @Expect(expired.deadlineStage.isNone())
        source.cancel()
        @Expect(nested.options.token.isCancellationRequested)
        @Expect(tcp.options.token.isCancellationRequested)
    }

    @TestCase
    func equalLimitsDoNotTransferOwnershipOrExtendDeadline(): Unit {
        let clock = ManualClock()
        let parent = IOOptions(deadline: Some(clock.now() + Duration.second))
        let policy = NetworkTimeoutPolicy(tlsHandshake: Some(Duration.second))
        let stage = NetworkBudget(clock, options: parent, policy: policy).forStage(NetworkStage.TlsHandshake)
        @Expect(stage.deadlineStage.isNone())
        @Expect(stage.options.withEarlierDeadline(clock.now() + 2 * Duration.second).deadline == parent.deadline)
        let earlier = clock.now() + Duration.millisecond
        @Expect(parent.withEarlierDeadline(earlier).deadline == Some(earlier))
        @Expect(NetworkBudget(clock).forStage(NetworkStage.BodyReadIdle).options.deadline.isNone())
    }

    @TestCase
    func invalidBudgetsAndForeignDeadlinesAreRejected(): Unit {
        let a = ManualClock()
        let b = ManualClock()
        let options = IOOptions(deadline: Some(a.now()))
        @AssertThrows[IllegalArgumentException](NetworkTimeoutPolicy(bodyReadIdle: Some(Duration.Zero)))
        @AssertThrows[IllegalArgumentException](NetworkTimeoutPolicy(streamReadIdle: Some(Duration.Zero - Duration.second)))
        @AssertThrows[IllegalArgumentException](NetworkBudget(b, options: options))
        @AssertThrows[IllegalArgumentException](options.withEarlierDeadline(b.now()))
    }

    @TestCase
    func protocolWaitUsesTheInjectedClockAndRejectsForeignDomainBeforeRegistration(): Unit {
        let clock = ManualClock()
        let foreignClock = ManualClock()
        let source = CancellationSource()
        source.cancel()
        let invalid = IOOptions(token: source.token, deadline: Some(foreignClock.now()))
        let wakes = Array<Int64>(1, repeat: 0)
        let entered = Array<Bool>(1, repeat: false)
        let _ = @AssertThrows[IllegalArgumentException](invalid.withStopNotifications(clock,
            { => wakes[0]++ }, { => entered[0] = true }))
        @Expect(!entered[0] && wakes[0] == 0)
        let due = IOOptions(deadline: Some(clock.now() + Duration.second))
        due.withStopNotifications(clock, { => wakes[0]++ }, { =>
            clock.advance(999 * Duration.millisecond)
            @Expect(wakes[0], 0)
            clock.advance(Duration.millisecond)
            @Expect(wakes[0], 1)
            let err = @AssertThrows[IOException](due.checkActive(clock))
            @Expect(err.kind == IOErrorKind.TimedOut)
        })
    }
}
