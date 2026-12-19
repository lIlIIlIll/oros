/* Adapted from Wirestack d496a242 src/internal/http_resource_budget_test.cj (Apache-2.0). */
package oros.http

@When[test]
import oros.concurrent.{CancellationSource, spawnScoped}
@When[test]
import oros.io.{IOErrorKind, IOException, IOOptions}
@When[test]
import oros.testing.ManualClock
@When[test]
import oros.time.{Clock, MonotonicInstant, WakeToken}
@When[test]
import std.sync.Monitor
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private class GroupRegistrationClock <: Clock {
    let time = ManualClock()
    private let gate = Monitor()
    private var installed = 0
    public func now(): MonotonicInstant { time.now() }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        let token = time.scheduleWake(at, onDue)
        synchronized(gate) { installed++; gate.notifyAll() }
        token
    }
    func awaitCount(count: Int64): Unit {
        synchronized(gate) { while (installed < count) { gate.wait() } }
    }
}

@When[test]
@Test
class HttpAdmissionGroupTest {
    private let origin = HttpOrigin.parse("https://example.test/")

    @TestCase
    func groupsPreservePolicyCompositionAndRejectRebinding(): Unit {
        for (limit in [-1, 65537]) {
            let _ = @AssertThrows[IllegalArgumentException](HttpAdmissionGroup(limit))
        }
        let group = HttpAdmissionGroup(65536)
        let requests = HttpRequestPolicy()
        let h1 = Http1PoolPolicy(group, base: Http1PoolPolicy(requests))
        let h2 = Http2PoolPolicy(requests, base: Http2PoolPolicy(group))
        @Expect(refEq(h1.requests.getOrThrow(), requests) && refEq(h2.requests.getOrThrow(), requests))
        let _ = @AssertThrows[IllegalArgumentException](Http1PoolPolicy(group, base: h1))
        let _ = @AssertThrows[IllegalArgumentException](Http2PoolPolicy(group, base: h2))
    }

    @TestCase
    func cancelledRequestYieldsItsOnlyGroupSlotToContent(): Unit {
        let clock = GroupRegistrationClock()
        let group = HttpAdmissionGroup(1)
        let policy = HttpRequestPolicy(maximumRequests: 1, maximumRequestsPerOrigin: 1)
        let ledger = HttpRequestLedger(policy, Monitor(), clock, group: Some(group))
        let held = ledger.acquire(origin, IOOptions())
        let budget = HttpBufferBudget(group, 1u64, maximumWaiters: 2)
        let bytes = budget.reserve(1u64, clock)
        let stop = CancellationSource()
        let due = Some(clock.now() + Duration.second)
        let pending = spawnScoped { ledger.acquire(origin, IOOptions(token: stop.token, deadline: due)) }
        clock.awaitCount(1)
        try {
            @Expect(group.snapshot().waiting, 1)
            @Expect(@AssertThrows[IOException](budget.reserve(1u64, clock)).kind, IOErrorKind.Busy)
            @Expect(@AssertThrows[IOException](ledger.acquire(origin, IOOptions())).kind, IOErrorKind.Busy)
            @Expect(ledger.snapshot().rejectedRequests, 1)
            stop.cancel()
            @Expect(@AssertThrows[IOException](pending.await()).kind, IOErrorKind.Cancelled)
            @Expect(group.snapshot().waiting, 0)
            let blocked = spawnScoped { budget.reserve(1u64, clock, options: IOOptions(deadline: due)) }
            clock.awaitCount(2)
            clock.time.advance(Duration.second)
            @Expect(@AssertThrows[IOException](blocked.await()).kind, IOErrorKind.TimedOut)
            @Expect(group.snapshot().waiting, 0)
            @Expect(group.snapshot().highWaterWaiters, 1)
        } finally { group.seal(); held.finish(true); bytes.close() }
        @Expect(clock.time.pending, 0)
    }

    @TestCase
    func groupSealWakesBothOwnersWithoutRevokingHeldResources(): Unit {
        let clock = GroupRegistrationClock()
        let group = HttpAdmissionGroup(2)
        let ledger = HttpRequestLedger(HttpRequestPolicy(maximumRequests: 1, maximumRequestsPerOrigin: 1),
            Monitor(), clock, group: Some(group))
        let held = ledger.acquire(origin, IOOptions())
        let budget = HttpBufferBudget(group, 4u64, maximumWaiters: 1)
        let bytes = budget.reserve(4u64, clock)
        let options = IOOptions(deadline: Some(clock.now() + Duration.second))
        let request = spawnScoped { ledger.acquire(origin, options) }
        let content = spawnScoped { budget.reserve(1u64, clock, options: options) }
        clock.awaitCount(2)
        @Expect(group.snapshot().waiting, 2)
        let other = spawnScoped { group.seal() }
        group.seal()
        other.await()
        @Expect(@AssertThrows[IOException](request.await()).kind, IOErrorKind.Closed)
        @Expect(@AssertThrows[IOException](content.await()).kind, IOErrorKind.Closed)
        @Expect(group.snapshot().isSealed && group.snapshot().waiting == 0)
        @Expect(ledger.snapshot().activeRequests, 1)
        @Expect(budget.snapshot().reservedBytes, 4u64)
        held.finish(true)
        bytes.close()
        @Expect(ledger.snapshot().owners, 0)
        @Expect(budget.snapshot().reservedBytes, 0u64)
        @Expect(@AssertThrows[IOException](ledger.acquire(origin, IOOptions())).kind, IOErrorKind.Closed)
        let independent = HttpBufferBudget(HttpAdmissionGroup(0), 1u64)
        let lease = independent.reserve(1u64, clock)
        @Expect(independent.snapshot().reservedBytes, 1u64)
        lease.close()
        @Expect(clock.time.pending, 0)
    }
}
