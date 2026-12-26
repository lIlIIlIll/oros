package oros.pool

import oros.concurrent.{CancellationSource, spawnScoped}
import oros.testing.ManualClock
import oros.time.{Clock, MonotonicInstant, WakeToken}
import std.sync.{AtomicBool, Condition, Mutex, SyncCounter}
import std.unittest.*
import std.unittest.testmacro.*

// Registration happens only after the FIFO node or drain observer has been admitted.
private class QueueClock <: Clock {
    let time = ManualClock()
    private let gate = Mutex()
    private let changed: Condition
    private var armed: Int64 = 0
    var detached: () -> Unit = { => () }

    init() { changed = synchronized(gate) { gate.condition() } }
    let pauseNext = AtomicBool(false)
    let sampled = SyncCounter(1)
    let resume = SyncCounter(1)
    let rejectSample = AtomicBool(false)
    let rejectWake = AtomicBool(false)

    public func now(): MonotonicInstant {
        if (rejectSample.load()) { throw IllegalStateException("Stopped operation sampled again") }
        let at = time.now()
        if (pauseNext.swap(false)) {
            sampled.dec()
            resume.waitUntilZero()
        }
        at
    }

    public func scheduleWake(at: MonotonicInstant, callback: () -> Unit): WakeToken {
        if (rejectWake.load()) { throw IllegalArgumentException("Wake registration failed") }
        let alarm = time.scheduleWake(at, callback)
        synchronized(gate) {
            armed++
            changed.notifyAll()
        }
        ObservedWake(alarm, detached)
    }

    func awaitArmed(n: Int64): Unit {
        synchronized(gate) { while (armed < n) { changed.wait() } }
    }
}

private class ObservedWake <: WakeToken {
    private let inner: WakeToken
    private let detached: () -> Unit
    init(inner: WakeToken, detached: () -> Unit) {
        this.inner = inner
        this.detached = detached
    }
    public func cancelWake(): Unit {
        inner.cancelWake()
        detached()
    }
}

@Test
func boundedQueueCannotBeBypassed(): Unit {
    let clock = QueueClock()
    let pool = ResourcePool<Int64>(1, { => 42 }, { _ => () }, maxWaiters: 2, clock: clock)
    let held = pool.borrow()
    let deadline = Some(clock.now() + Duration.minute)
    let head = spawnScoped { pool.borrow(deadline: deadline) }
    clock.awaitArmed(1)
    let tail = spawnScoped { pool.borrow(deadline: deadline) }
    clock.awaitArmed(2)
    @Expect(pool.snapshot().waiting, 2)
    @Expect(@AssertThrows[PoolException](pool.borrow()).reason, PoolFailure.QueueFull)
    held.close()
    @Expect(pool.tryBorrow().isNone())
    let first = head.await()
    @Expect(tail.tryAwait().isNone())
    @Expect(pool.snapshot().waiting, 1)
    first.close()
    let last = tail.await()
    @Expect(last.value, 42)
    last.close()
    pool.close()
    pool.awaitDrained()
    @Expect(clock.time.pending, 0)
}

@Test
func queuedHeadKeepsItsPlaceWhileDetachingAndDrainWaitsForWithdrawal(): Unit {
    for (seal in [false, true]) {
        let clock = QueueClock()
        let pool = ResourcePool<Int64>(1, { => 23 }, { _ => () }, maxWaiters: 1, clock: clock)
        let held = pool.borrow()
        let paused = SyncCounter(1)
        let resume = SyncCounter(1)
        let first = AtomicBool(true)
        clock.detached = { =>
            if (first.swap(false)) {
                paused.dec()
                resume.waitUntilZero()
            }
        }
        let deadline = Some(clock.now() + Duration.minute)
        let head = spawnScoped { pool.borrow(deadline: deadline) }
        clock.awaitArmed(1)
        held.close()
        paused.waitUntilZero()
        @Expect(pool.snapshot().idle, 1)
        @Expect(pool.tryBorrow().isNone())
        if (seal) {
            pool.close()
            @Expect(pool.snapshot().owned, 0)
            @Expect(pool.snapshot().waiting, 1)
            let drain = spawnScoped { pool.awaitDrained(deadline: deadline) }
            clock.awaitArmed(2)
            @Expect(drain.tryAwait().isNone())
            resume.dec()
            @Expect(@AssertThrows[PoolException](head.await()).reason, PoolFailure.Closed)
            drain.await()
        } else {
            resume.dec()
            let loan = head.await()
            @Expect(pool.snapshot().waiting, 0)
            loan.close()
            pool.close()
            pool.awaitDrained()
        }
        @Expect(clock.time.pending, 0)
    }
}

@Test
func oldCancellationCannotWakeThePoolAfterExit(): Unit {
    for (mode in 0..3) {
        let clock = QueueClock()
        let pool = ResourcePool<Int64>(1, { => 7 }, { _ => () }, clock: clock)
        let held = pool.borrow()
        let stop = CancellationSource()
        let due = Some(clock.now() + Duration.minute)
        if (mode == 1) {
            clock.rejectWake.store(true)
            @ExpectThrows[IllegalArgumentException](pool.borrow(token: stop.token, deadline: due))
            held.close()
        } else {
            if (mode == 2) { clock.detached = { => throw IllegalArgumentException("detach") } }
            let borrower = spawnScoped { pool.borrow(token: stop.token, deadline: due) }
            clock.awaitArmed(1)
            held.close()
            if (mode == 2) {
                @ExpectThrows[IllegalArgumentException](borrower.await())
            } else {
                borrower.await().close()
            }
        }
        // A leaked subscription would invalidate this unrelated admission's clock
        // sample, causing a second clock read and an observable failure.
        clock.pauseNext.store(true)
        let next = spawnScoped { pool.borrow(deadline: due) }
        clock.sampled.waitUntilZero()
        stop.cancel()
        clock.rejectSample.store(true)
        clock.resume.dec()
        let result = next.await()
        clock.rejectSample.store(false)
        @Expect(result.value, 7)
        result.close()
        pool.close()
        pool.awaitDrained()
    }
}

@Test
func cancellationTimeoutAndSealWithdrawWaiters(): Unit {
    let clock = QueueClock()
    let pool = ResourcePool<Int64>(1, { => 7 }, { _ => () }, clock: clock)
    let held = pool.borrow()
    let cancel = CancellationSource()
    let deadline = Some(clock.now() + Duration.second)
    let head = spawnScoped { pool.borrow(token: cancel.token, deadline: deadline) }
    clock.awaitArmed(1)
    let tail = spawnScoped { pool.borrow(deadline: deadline) }
    clock.awaitArmed(2)
    cancel.cancel()
    @Expect(@AssertThrows[PoolException](head.await()).reason, PoolFailure.Cancelled)
    @Expect(clock.time.pending, 1)
    clock.time.advance(Duration.second)
    @Expect(@AssertThrows[PoolException](tail.await()).reason, PoolFailure.TimedOut)
    @Expect(pool.snapshot().waiting, 0)
    let waiting = spawnScoped { pool.borrow(deadline: Some(clock.now() + Duration.minute)) }
    clock.awaitArmed(3)
    pool.close()
    @Expect(@AssertThrows[PoolException](waiting.await()).reason, PoolFailure.Closed)
    @Expect(@AssertThrows[PoolException](pool.tryBorrow()).reason, PoolFailure.Closed)
    @Expect(clock.time.pending, 0)
    held.close()
    pool.awaitDrained()
}

private func waitForTest(pool: ResourcePool<Int64>, drain: Bool, stop: CancellationSource,
    at: MonotonicInstant): Unit {
    if (drain) {
        pool.awaitDrained(token: stop.token, deadline: Some(at))
    } else {
        pool.borrow(token: stop.token, deadline: Some(at)).close()
    }
}

@Test
func occupiedWaiterSlotInvalidatesEarlierDeadlineSample(): Unit {
    for (drain in [false, true]) {
        let clock = QueueClock()
        let pool = ResourcePool<Int64>(1, { => 1 }, { _ => () }, maxWaiters: 1, clock: clock)
        let held = pool.borrow()
        if (drain) { pool.close() }
        let due = clock.time.now() + Duration.second
        clock.pauseNext.store(true)
        let first = spawnScoped { waitForTest(pool, drain, CancellationSource(), due) }
        clock.sampled.waitUntilZero()
        clock.time.advance(Duration.second)
        let stop = CancellationSource()
        let occupying = spawnScoped { waitForTest(pool, drain, stop, due + Duration.minute) }
        clock.awaitArmed(1)
        clock.resume.dec()
        @Expect(@AssertThrows[PoolException](first.await()).reason, PoolFailure.TimedOut)
        stop.cancel()
        @Expect(@AssertThrows[PoolException](occupying.await()).reason, PoolFailure.Cancelled)
        held.close()
        pool.close()
        pool.awaitDrained()
        @Expect(clock.time.pending, 0)
    }
}

@Test
func stopWinsBeforeRetryAndRegistrationFailureWithdraws(): Unit {
    let clock = QueueClock()
    let pool = ResourcePool<Int64>(1, { => 1 }, { _ => () }, maxWaiters: 1, clock: clock)
    let held = pool.borrow()
    let stop = CancellationSource()
    clock.rejectWake.store(true)
    @ExpectThrows[IllegalArgumentException](pool.borrow(token: stop.token,
        deadline: Some(clock.time.now() + Duration.minute)))
    @Expect(pool.snapshot().waiting, 0)
    clock.rejectWake.store(false)
    clock.pauseNext.store(true)
    let task = spawnScoped { pool.borrow(token: stop.token) }
    clock.sampled.waitUntilZero()
    held.close()
    stop.cancel()
    clock.rejectSample.store(true)
    clock.resume.dec()
    @Expect(@AssertThrows[PoolException](task.await()).reason, PoolFailure.Cancelled)
    clock.rejectSample.store(false)
    pool.borrow().close()
    pool.close()
    pool.awaitDrained()
}

@Test
func stopDuringDetachCannotConsumeCapacity(): Unit {
    for (mode in 0..4) {
        let clock = QueueClock()
        let pool = ResourcePool<Int64>(1, { => 7 }, { _ => () }, clock: clock)
        let held = pool.borrow()
        let cancel = CancellationSource()
        let failure = IllegalArgumentException("detach")
        clock.detached = { =>
            match (mode) {
                case 0 => cancel.cancel()
                case 1 => clock.time.advance(Duration.second)
                case 2 => pool.close()
                case _ => throw failure
            }
        }
        let waiting = spawnScoped {
            pool.borrow(token: cancel.token, deadline: Some(clock.now() + Duration.second))
        }
        clock.awaitArmed(1)
        held.close()
        if (mode == 3) {
            @Expect(refEq(@AssertThrows[IllegalArgumentException](waiting.await()), failure))
        } else {
            let expected = [PoolFailure.Cancelled, PoolFailure.TimedOut, PoolFailure.Closed]
            @Expect(@AssertThrows[PoolException](waiting.await()).reason, expected[mode])
        }
        @Expect(pool.snapshot().waiting, 0)
        @Expect(clock.time.pending, 0)
        if (mode != 2) { pool.borrow().close() }
        pool.close()
        pool.awaitDrained()
    }
}

@Test
func stopBeforeAdmissionDoesNotRunFactory(): Unit {
    let clock = ManualClock()
    let stop = CancellationSource()
    stop.cancel()
    let pool = ResourcePool<Int64>(1, { => throw IllegalStateException("unexpected factory") },
        { _ => () }, clock: clock)
    @ExpectThrows[IllegalArgumentException](pool.borrow(token: stop.token, deadline: Some(ManualClock().now())))
    @Expect(@AssertThrows[PoolException](pool.borrow(token: stop.token)).reason, PoolFailure.Cancelled)
    let both = @AssertThrows[PoolException](pool.borrow(token: stop.token, deadline: Some(clock.now())))
    @Expect(both.reason, PoolFailure.Cancelled)
    @Expect(@AssertThrows[PoolException](pool.borrow(deadline: Some(clock.now()))).reason, PoolFailure.TimedOut)
    @Expect(pool.snapshot().owned, 0)
    pool.close()
    @ExpectThrows[IllegalArgumentException](pool.awaitDrained(deadline: Some(ManualClock().now())))
}

@Test
func drainObservationStopsWithoutReleasingTheDestroyingSlot(): Unit {
    let clock = QueueClock()
    let entered = SyncCounter(1)
    let resume = SyncCounter(1)
    let pool = ResourcePool<Int64>(1, { => 4 }, { _ => entered.dec(); resume.waitUntilZero() },
        maxWaiters: 1, clock: clock)
    let lease = pool.borrow()
    pool.close()
    let release = spawnScoped { lease.close() }
    entered.waitUntilZero()
    // The winning close is still blocked in destruction. A losing discard must not join.
    lease.discard()
    @Expect(lease.isClosed())
    let deadline = Some(clock.now() + Duration.second)
    let stop = CancellationSource()
    let cancelled = spawnScoped { pool.awaitDrained(token: stop.token, deadline: deadline) }
    clock.awaitArmed(1)
    @Expect(@AssertThrows[PoolException](pool.awaitDrained()).reason, PoolFailure.QueueFull)
    stop.cancel()
    @Expect(@AssertThrows[PoolException](cancelled.await()).reason, PoolFailure.Cancelled)
    let expired = spawnScoped { pool.awaitDrained(deadline: deadline) }
    clock.awaitArmed(2)
    clock.time.advance(Duration.second)
    @Expect(@AssertThrows[PoolException](expired.await()).reason, PoolFailure.TimedOut)
    @Expect(pool.snapshot().owned, 1)
    let success = spawnScoped { pool.awaitDrained(deadline: Some(clock.now() + Duration.minute)) }
    clock.awaitArmed(3)
    @Expect(success.tryAwait().isNone())
    resume.dec()
    release.await()
    success.await()
    @Expect(pool.snapshot().owned, 0)
    @Expect(clock.time.pending, 0)
}
