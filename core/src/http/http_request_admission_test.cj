/* Adapted from Wirestack src/internal/http_resource_budget_test.cj at
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0). */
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
import std.collection.ArrayList
@When[test]
import std.sync.Monitor
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

// Waiting for timer installation observes queue registration before advancing
// time. Each call supplies its own absolute deadline.
@When[test]
private class AdmissionClock <: Clock {
    let time = ManualClock()
    private let gate = Monitor()
    private var installed = 0
    public func now(): MonotonicInstant { time.now() }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        let token = time.scheduleWake(at, onDue)
        synchronized(gate) { installed++; gate.notifyAll() }
        token
    }
    func awaitRegistrations(count: Int64): Unit {
        synchronized(gate) { while (installed < count) { gate.wait() } }
    }
}

@When[test]
@Test
class HttpRequestLedgerTest {
    private let first = HttpOrigin.parse("http://example.test/one")
    private let same = HttpOrigin.parse("http://EXAMPLE.test:80/two")
    private let other = HttpOrigin.parse("http://other.test/three")

    @TestCase
    func ownerRowsStayWithinConfiguredBoundAndRecycleAfterRelease(): Unit {
        let policy = HttpRequestPolicy(maximumRequests: 3, maximumRequestsPerOrigin: 2, maximumOwners: 1,
            maximumWaiters: 0)
        let ledger = HttpRequestLedger(policy, Monitor(), ManualClock())
        let held = ledger.acquire(first, IOOptions())
        let another = ledger.acquire(same, IOOptions())
        @Expect(ledger.snapshot().owners, 1)
        for (target in [first, other]) {
            let failure = @AssertThrows[IOException](ledger.acquire(target, IOOptions()))
            @Expect(failure.kind == IOErrorKind.Busy && failure.transferred == 0)
        }
        held.finish(true)
        @Expect(ledger.snapshot().owners, 1)
        another.finish(false)
        @Expect(ledger.snapshot().owners, 0)
        let replacement = ledger.acquire(other, IOOptions())
        @Expect(ledger.snapshot().rejectedRequests, 2)
        replacement.finish(true)
        @Expect(ledger.snapshot().activeRequests, 0)
    }

    @TestCase
    func eligibleOtherOwnerPreventsOneBusyOwnerFromStarvingWaiters(): Unit {
        let clock = AdmissionClock()
        let policy = HttpRequestPolicy(maximumRequests: 1, maximumRequestsPerOrigin: 1, maximumWaiters: 3)
        let ledger = HttpRequestLedger(policy, Monitor(), clock)
        let held = ledger.acquire(first, IOOptions())
        let options = IOOptions(deadline: Some(clock.now() + Duration.second))
        let one = spawnScoped { ledger.acquire(first, options) }
        clock.awaitRegistrations(1)
        let two = spawnScoped { ledger.acquire(same, options) }
        clock.awaitRegistrations(2)
        let three = spawnScoped { ledger.acquire(other, options) }
        clock.awaitRegistrations(3)
        @Expect(ledger.snapshot().queuedRequests, 3)
        held.finish(false)
        one.await().finish(false)
        three.await().finish(true)
        two.await().finish(true)
        @Expect(ledger.snapshot().highWaterRequests, 1)
        @Expect(ledger.snapshot().owners + ledger.snapshot().queuedRequests + clock.time.pending, 0)
    }

    @TestCase
    func concurrentRequestStormNeverExceedsAggregateOrOwnerCaps(): Unit {
        let policy = HttpRequestPolicy(maximumRequests: 32, maximumRequestsPerOrigin: 16, maximumWaiters: 0)
        let ledger = HttpRequestLedger(policy, Monitor(), ManualClock())
        let workers = Array(16, { worker =>
            spawnScoped {
                let target = if (worker % 2 == 0) { first } else { other }
                let leases = ArrayList<HttpRequestLease>()
                for (_ in 0..32) {
                    try { leases.add(ledger.acquire(target, IOOptions())) }
                    catch (failure: IOException) {
                        if (failure.kind != IOErrorKind.Busy || failure.transferred != 0) { throw failure }
                    }
                }
                leases
            }
        })
        let counts = [0, 0]
        let held = ArrayList<HttpRequestLease>()
        for (index in 0..workers.size) {
            let leases = workers[index].await()
            counts[index % 2] += leases.size
            for (lease in leases) { held.add(lease) }
        }
        @Expect(counts, [16, 16])
        let full = ledger.snapshot()
        @Expect(full.owners == 2 && full.highWaterRequests == 32 && full.activeRequests == 32)
        @Expect(full.rejectedRequests, 480)
        for (lease in held) { lease.finish(false) }
        @Expect(ledger.snapshot().owners + ledger.snapshot().activeRequests, 0)
    }

    @TestCase
    func grantRacingCancellationCompletesAndReleasesExactlyOnce(): Unit {
        let clock = AdmissionClock()
        let policy = HttpRequestPolicy(maximumRequests: 1, maximumRequestsPerOrigin: 1, maximumWaiters: 1)
        let ledger = HttpRequestLedger(policy, Monitor(), clock)
        for (index in 1..=32) {
            let held = ledger.acquire(first, IOOptions())
            let stop = CancellationSource()
            let options = IOOptions(token: stop.token, deadline: Some(clock.now() + Duration.second))
            let waiter = spawnScoped {
                try {
                    let granted = ledger.acquire(same, options)
                    granted.finish(true)
                } catch (failure: IOException) {
                    if (failure.kind != IOErrorKind.Cancelled || failure.transferred != 0) { throw failure }
                }
            }
            clock.awaitRegistrations(index)
            let release = spawnScoped { held.finish(false) }
            stop.cancel()
            release.await()
            waiter.await()
            let settled = ledger.snapshot()
            @Expect(settled.owners + settled.activeRequests + settled.queuedRequests + clock.time.pending, 0)
            @Expect(settled.highWaterRequests, 1)
        }
    }

    @TestCase
    func stoppedWaitersDoNotStealCapacityOrSurviveSeal(): Unit {
        let clock = AdmissionClock()
        let gate = Monitor()
        let policy = HttpRequestPolicy(maximumRequests: 1, maximumRequestsPerOrigin: 1, maximumWaiters: 1)
        let ledger = HttpRequestLedger(policy, gate, clock)
        let held = ledger.acquire(first, IOOptions())
        for ((index, expected) in [(1, IOErrorKind.Cancelled), (2, IOErrorKind.TimedOut), (3, IOErrorKind.Closed)]) {
            let stop = CancellationSource()
            let options = IOOptions(token: stop.token, deadline: Some(clock.now() + Duration.second))
            let blocked = spawnScoped { ledger.acquire(other, options) }
            clock.awaitRegistrations(index)
            let busy = @AssertThrows[IOException](ledger.acquire(same, IOOptions()))
            @Expect(busy.kind, IOErrorKind.Busy)
            if (index == 1) { stop.cancel() }
            else if (index == 2) { clock.time.advance(Duration.second) }
            else { synchronized(gate) { ledger.sealLocked() } }
            let error = @AssertThrows[IOException](blocked.await())
            @Expect(error.kind == expected && error.transferred == 0)
            @Expect(clock.time.pending, 0)
            @Expect(ledger.snapshot().queuedRequests, 0)
            @Expect(ledger.snapshot().activeRequests, 1)
        }
        @Expect(ledger.snapshot().rejectedRequests, 3)
        held.finish(false)
        @Expect(ledger.snapshot().owners, 0)
    }
}
