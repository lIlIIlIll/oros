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
class BufferClock <: Clock {
    let time = ManualClock()
    private let gate = Monitor()
    private var registrations = 0
    var sampled: () -> Unit = { => () }
    var armed: () -> Unit = { => () }
    var detached: () -> Unit = { => () }

    public func now(): MonotonicInstant {
        let at = time.now()
        sampled()
        at
    }
    public func scheduleWake(at: MonotonicInstant, wake: () -> Unit): WakeToken {
        armed()
        let token = time.scheduleWake(at, wake)
        synchronized(gate) { registrations++; gate.notifyAll() }
        BufferWake(token, detached)
    }
    func awaitWaiters(count: Int64): Unit {
        synchronized(gate) { while (registrations < count) { gate.wait() } }
    }
}

@When[test]
private class BufferWake <: WakeToken {
    private let inner: WakeToken
    private let detached: () -> Unit
    init(inner: WakeToken, detached: () -> Unit) { this.inner = inner; this.detached = detached }
    public func cancelWake(): Unit { inner.cancelWake(); detached() }
}

@When[test]
@Test
class HttpBufferBudgetTest {
    @TestCase
    func invalidBoundsAndMaximumChargeCannotWrap(): Unit {
        let _ = @AssertThrows[IllegalArgumentException](HttpBufferBudget(0u64))
        for (limit in [-1, 65537]) {
            let _ = @AssertThrows[IllegalArgumentException](HttpBufferBudget(1u64, maximumWaiters: limit))
        }
        let group = HttpAdmissionGroup(1)
        let _ = @AssertThrows[IllegalArgumentException](HttpBufferBudget(group, 0u64))
        for (limit in [-1, 65537]) {
            let _ = @AssertThrows[IllegalArgumentException](HttpBufferBudget(group, 1u64, maximumWaiters: limit))
        }
        let clock = ManualClock()
        let budget = HttpBufferBudget(UInt64.Max)
        let held = budget.reserve(UInt64.Max, clock)
        @Expect(@AssertThrows[IOException](budget.reserve(1u64, clock)).kind, IOErrorKind.Busy)
        @Expect(budget.snapshot().reservedBytes, UInt64.Max)
        let a = spawnScoped { held.close() }
        let b = spawnScoped { held.close() }
        a.await()
        b.await()
        @Expect(budget.snapshot().reservedBytes == 0u64 && budget.snapshot().highWaterBytes == UInt64.Max)
        let last = budget.reserve(1u64, clock)
        budget.close()
        budget.close()
        @Expect(budget.snapshot().isClosed && budget.snapshot().reservedBytes == 1u64)
        @Expect(@AssertThrows[IOException](budget.reserve(1u64, clock)).kind, IOErrorKind.Closed)
        last.close()
        @Expect(budget.snapshot().reservedBytes, 0u64)
    }

    @TestCase
    func aReleaseAfterExpiryCannotUseTheEarlierClockSample(): Unit {
        let clock = BufferClock()
        let budget = HttpBufferBudget(1u64)
        let held = budget.reserve(1u64, clock)
        let options = IOOptions(deadline: Some(clock.now() + Duration.second))
        clock.sampled = { =>
            clock.sampled = { => () }
            clock.time.advance(Duration.second)
            held.close()
        }
        let failure = @AssertThrows[IOException](budget.reserve(1u64, clock, options: options))
        @Expect(failure.kind == IOErrorKind.TimedOut && failure.transferred == 0)
        @Expect(budget.snapshot().reservedBytes == 0u64 && budget.snapshot().waiting == 0)
    }

    @TestCase
    func closingTheBudgetWakesWaitersWithoutRevokingAnActiveLease(): Unit {
        let clock = BufferClock()
        let budget = HttpBufferBudget(1u64, maximumWaiters: 1)
        let held = budget.reserve(1u64, clock)
        let options = IOOptions(deadline: Some(clock.now() + Duration.minute))
        let waiting = spawnScoped { budget.reserve(1u64, clock, options: options) }
        clock.awaitWaiters(1)
        budget.close()
        @Expect(@AssertThrows[IOException](waiting.await()).kind, IOErrorKind.Closed)
        @Expect(clock.time.pending == 0 && budget.snapshot().waiting == 0 && budget.snapshot().reservedBytes == 1u64)
        held.close()
        @Expect(budget.snapshot().reservedBytes, 0u64)
    }

    @TestCase
    func cancellingTheLargeHeadLetsOnlyTheNextWaiterThrough(): Unit {
        let budget = HttpBufferBudget(8u64, maximumWaiters: 2)
        let clock = BufferClock()
        let stop = CancellationSource()
        let held = budget.reserve(6u64, clock)
        let deadline = Some(clock.now() + Duration.minute)
        let head = spawnScoped {
            let options = IOOptions(token: stop.token, deadline: deadline)
            @AssertThrows[IOException](budget.reserve(4u64, clock, options: options))
        }
        clock.awaitWaiters(1)
        let next = spawnScoped { budget.reserve(2u64, clock, options: IOOptions(deadline: deadline)) }
        clock.awaitWaiters(2)
        @Expect(budget.snapshot().waiting == 2 && next.tryAwait().isNone())
        @Expect(@AssertThrows[IOException](budget.reserve(1u64, clock)).kind, IOErrorKind.Busy)
        stop.cancel()
        @Expect(head.await().kind, IOErrorKind.Cancelled)
        let small = next.await()
        @Expect(budget.snapshot().reservedBytes == 8u64 && budget.snapshot().waiting == 0)
        @Expect(clock.time.pending, 0)
        held.close()
        small.close()
        @Expect(budget.snapshot().reservedBytes, 0u64)
    }

    @TestCase
    func stopSealAndDetachFailureCannotPublishTheGrant(): Unit {
        for (mode in 0..4) {
            let clock = BufferClock()
            let budget = HttpBufferBudget(1u64, maximumWaiters: 1)
            let held = budget.reserve(1u64, clock)
            let stop = CancellationSource()
            let options = IOOptions(token: stop.token, deadline: Some(clock.now() + Duration.second))
            let fault = IllegalArgumentException("detach")
            clock.detached = { =>
                @Expect(budget.snapshot().waiting == 1 && budget.snapshot().reservedBytes == 0u64)
                match (mode) {
                    case 0 => stop.cancel(); ()
                    case 1 => clock.time.advance(Duration.second)
                    case 2 => budget.close()
                    case _ => throw fault
                }
            }
            let task = spawnScoped { budget.reserve(1u64, clock, options: options) }
            clock.awaitWaiters(1)
            held.close()
            if (mode == 3) {
                @Expect(refEq(@AssertThrows[IllegalArgumentException](task.await()), fault))
            } else {
                let failed = @AssertThrows[IOException](task.await())
                let kinds = [IOErrorKind.Cancelled, IOErrorKind.TimedOut, IOErrorKind.Closed]
                @Expect(failed.kind == kinds[mode] && failed.transferred == 0)
            }
            @Expect(clock.time.pending == 0 && budget.snapshot().waiting == 0 && budget.snapshot().reservedBytes == 0u64)
            if (mode != 2) { budget.reserve(1u64, clock).close() }
        }
    }

    @TestCase
    func stoppedReservationLeavesGroupBeforeClockDetach(): Unit {
        let group = HttpAdmissionGroup(1)
        let clock = BufferClock()
        let budget = HttpBufferBudget(group, 1u64, maximumWaiters: 1)
        let held = budget.reserve(1u64, clock)
        let counts = [-1]
        clock.detached = { => counts[0] = group.snapshot().waiting }
        let stop = CancellationSource()
        let options = IOOptions(token: stop.token, deadline: Some(clock.now() + Duration.minute))
        let task = spawnScoped { budget.reserve(1u64, clock, options: options) }
        try {
            clock.awaitWaiters(1)
            stop.cancel()
            @Expect(@AssertThrows[IOException](task.await()).kind, IOErrorKind.Cancelled)
            @Expect(counts[0], 0)
        } finally { held.close() }
    }

    @TestCase
    func sealingGroupWakesItsWaiterButKeepsAnExistingLease(): Unit {
        let clock = BufferClock()
        let group = HttpAdmissionGroup(1)
        let budget = HttpBufferBudget(group, 1u64, maximumWaiters: 1)
        let held = budget.reserve(1u64, clock)
        try {
            let options = IOOptions(deadline: Some(clock.now() + Duration.minute))
            let waiting = spawnScoped { budget.reserve(1u64, clock, options: options) }
            clock.awaitWaiters(1)
            @Expect(budget.snapshot().waiting == 1 && group.snapshot().waiting == 1)
            group.seal()
            let failure = @AssertThrows[IOException](waiting.await())
            @Expect(failure.kind == IOErrorKind.Closed && failure.transferred == 0)
            @Expect(budget.snapshot().waiting == 0 && budget.snapshot().reservedBytes == 1u64)
            @Expect(group.snapshot().isSealed && group.snapshot().waiting == 0)
            @Expect(@AssertThrows[IOException](budget.reserve(1u64, clock)).kind, IOErrorKind.Closed)
        } finally { held.close() }
        @Expect(budget.snapshot().reservedBytes, 0u64)
    }

    @TestCase
    func clockCallbacksCannotQueueBehindTheirOwnReservation(): Unit {
        let budget = HttpBufferBudget(1u64, maximumWaiters: 1)
        let clock = BufferClock()
        let held = budget.reserve(1u64, clock)
        let options = IOOptions(deadline: Some(clock.now() + Duration.minute))
        let probe = { => let _ = @AssertThrows[IllegalStateException](budget.reserve(1u64, clock)); () }
        clock.sampled = probe
        clock.armed = { => probe(); held.close() }
        clock.detached = probe
        let lease = budget.reserve(1u64, clock, options: options)
        @Expect(budget.snapshot().reservedBytes == 1u64 && budget.snapshot().waiting == 0)
        lease.close()
        @Expect(clock.time.pending, 0)
    }
}
