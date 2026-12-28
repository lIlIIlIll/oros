package oros.pool

import oros.concurrent.{CancellationSource, spawnScoped}
import oros.testing.ManualClock
import std.sync.{AtomicInt64, SyncCounter}
import std.unittest.*
import std.unittest.testmacro.*

@Test
func poolLimitsReuseAndOneTerminalWinner(): Unit {
    let created = AtomicInt64(0)
    let released = AtomicInt64(0)
    let make = { => created.fetchAdd(1) }
    let destroy = { _: Int64 => released.fetchAdd(1); () }
    @ExpectThrows[IllegalArgumentException](ResourcePool<Int64>(0, make, destroy))
    @ExpectThrows[IllegalArgumentException](ResourcePool<Int64>(1, make, destroy, maxWaiters: 0))
    @ExpectThrows[IllegalArgumentException](ResourcePool<Int64>(1, make, destroy, idleTimeout: Some(Duration.Zero)))
    let pool = ResourcePool<Int64>(1, make, destroy)
    @ExpectThrows[IllegalStateException](pool.awaitDrained())
    let first = pool.borrow()
    @Expect(first.value, 0)
    @Expect(pool.tryBorrow().isNone())
    @Expect(created.load(), 1)
    first.close()
    @Expect(first.isClosed())
    @ExpectThrows[IllegalStateException](first.value)
    let reused = pool.borrow()
    first.discard()
    @Expect(reused.value, 0)
    let left = spawnScoped { reused.discard() }
    let right = spawnScoped { reused.discard() }
    left.await()
    right.await()
    @Expect(released.load(), 1)
    @Expect(pool.snapshot().owned, 0)
    let next = pool.borrow()
    @Expect(next.value, 1)
    pool.close()
    @Expect(next.value, 1)
    @Expect(released.load(), 1)
    next.close()
    pool.awaitDrained()
    @Expect(released.load(), 2)
}

@Test
func firstReturnedItemIsReusedFirst(): Unit {
    let ids = AtomicInt64(0)
    let pool = ResourcePool<Int64>(2, { => ids.fetchAdd(1) }, { _ => () })
    let a = pool.borrow()
    let b = pool.borrow()
    b.close()
    a.close()
    let first = pool.borrow()
    let second = pool.borrow()
    @Expect(first.value, 1)
    @Expect(second.value, 0)
    first.close()
    second.close()
    pool.close()
    pool.awaitDrained()
}

@Test
func admittedFactoryOutlivesItsWaitLimit(): Unit {
    for (cancel in [false, true]) {
        let time = ManualClock()
        let stop = CancellationSource()
        let entered = SyncCounter(1)
        let resume = SyncCounter(1)
        let pool = ResourcePool<Int64>(1, { =>
            entered.dec()
            resume.waitUntilZero()
            19
        }, { _ => () }, clock: time)
        let due = Some(time.now() + Duration.second)
        let pending = spawnScoped { pool.borrow(token: stop.token, deadline: due) }
        entered.waitUntilZero()
        if (cancel) { stop.cancel() } else { time.advance(Duration.second) }
        resume.dec()
        let lease = pending.await()
        @Expect(lease.value, 19)
        lease.close()
        pool.close()
        pool.awaitDrained()
    }
}

@Test
func idleExpiresFromReturnNotCreation(): Unit {
    let time = ManualClock()
    let created = AtomicInt64(0)
    let disposed = AtomicInt64(0)
    let pool = ResourcePool<Int64>(1, { => created.fetchAdd(1) }, { value => disposed.fetchAdd(value + 1); () },
        idleTimeout: Some(2 * Duration.second), clock: time)
    let first = pool.borrow()
    time.advance(Duration.minute)
    first.close()
    time.advance(Duration.second)
    let live = pool.borrow()
    @Expect(live.value, 0)
    live.close()
    time.advance(2 * Duration.second)
    let fresh = pool.borrow()
    @Expect(fresh.value, 1)
    @Expect(disposed.load(), 1)
    fresh.close()
    pool.close()
    pool.awaitDrained()
    @Expect(disposed.load(), 3)
    @Expect(time.pending, 0)
}

@Test
func failedFactoryRestoresCapacityAndInFlightFactoryKeepsItsGrant(): Unit {
    let failed = IllegalStateException("factory")
    let attempts = AtomicInt64(0)
    let active = SyncCounter(1)
    let allow = SyncCounter(1)
    let destroyed = AtomicInt64(0)
    let pool = ResourcePool<Int64>(1, { =>
        if (attempts.fetchAdd(1) == 0) { throw failed }
        active.dec()
        allow.waitUntilZero()
        7
    }, { n => destroyed.fetchAdd(n); () })
    @Expect(refEq(@AssertThrows[IllegalStateException](pool.borrow()), failed))
    @Expect(pool.snapshot().owned, 0)
    let pending = spawnScoped { pool.borrow() }
    active.waitUntilZero()
    @Expect(pool.tryBorrow().isNone())
    pool.close()
    @Expect(pool.snapshot().owned, 1)
    allow.dec()
    let lease = pending.await()
    @Expect(lease.value, 7)
    lease.close()
    pool.awaitDrained()
    @Expect(destroyed.load(), 7)
}

@Test
func destructionAttemptsEveryItemAndReplaysTheFirstFailure(): Unit {
    let original = IllegalArgumentException("first")
    let count = AtomicInt64(0)
    let pool = ResourcePool<Int64>(2, { => 1 }, { _ =>
        if (count.fetchAdd(1) == 0) { throw original }
        throw IllegalStateException("second")
    })
    let first = pool.borrow()
    let second = pool.borrow()
    first.close()
    second.close()
    @Expect(refEq(@AssertThrows[IllegalArgumentException](pool.close()), original))
    pool.close()
    @Expect(count.load(), 2)
    @Expect(pool.snapshot().owned, 0)
    @Expect(refEq(@AssertThrows[IllegalArgumentException](pool.awaitDrained()), original))
}

@Test
func failedIdleReplacementReleasesCapacityAndPreservesTheCause(): Unit {
    for (failDispose in [true, false]) {
        let clock = ManualClock()
        let failure = IllegalArgumentException("replacement")
        let created = AtomicInt64(0)
        let disposed = AtomicInt64(0)
        let pool = ResourcePool<Int64>(1, { =>
            let id = created.fetchAdd(1)
            if (!failDispose && id == 1) { throw failure }
            id
        }, { _ =>
            if (disposed.fetchAdd(1) == 0 && failDispose) { throw failure }
        }, idleTimeout: Some(Duration.second), clock: clock)
        pool.borrow().close()
        clock.advance(Duration.second)
        @Expect(refEq(@AssertThrows[IllegalArgumentException](pool.borrow()), failure))
        @Expect(pool.snapshot().owned, 0)
        @Expect(disposed.load(), 1)
        let next = pool.borrow()
        @Expect(next.value, if (failDispose) { 1 } else { 2 })
        next.close()
        pool.close()
        if (failDispose) {
            @Expect(refEq(@AssertThrows[IllegalArgumentException](pool.awaitDrained()), failure))
        } else {
            pool.awaitDrained()
        }
        @Expect(disposed.load(), 2)
    }
}

@Test
func destructionErrorTakesPriorityWithoutSkippingLaterItems(): Unit {
    let fatal = try {
        let _ = blackBox(Array<Byte>(Int64.Max, repeat: 0))
        throw IllegalStateException("Expected allocation refusal")
    } catch (failure: OutOfMemoryError) { failure }
    let calls = AtomicInt64(0)
    let pool = ResourcePool<Int64>(3, { => 1 }, { _ =>
        match (calls.fetchAdd(1)) {
            case 0 => throw IllegalArgumentException("earlier failure")
            case 1 => throw fatal
            case _ => ()
        }
    })
    let leases = Array<PoolLease<Int64>>(3, { _ => pool.borrow() })
    for (lease in leases) { lease.close() }
    @Expect(refEq(@AssertThrows[OutOfMemoryError](pool.close()), fatal))
    @Expect(calls.load(), 3)
    @Expect(pool.snapshot().owned, 0)
    @Expect(refEq(@AssertThrows[OutOfMemoryError](pool.awaitDrained()), fatal))
}

private class SelfWaitingDisposer {
    var owner: ?ResourcePool<Int64> = None

    func create(): Int64 {
        if (let Some(active) <- owner) { active.borrow().close() }
        1
    }

    func destroy(): Unit {
        if (let Some(active) <- owner) { active.awaitDrained() }
    }
}

@Test
func factoryCannotQueueBehindItself(): Unit {
    let callback = SelfWaitingDisposer()
    let pool = ResourcePool<Int64>(1, { => callback.create() }, { _ => () })
    callback.owner = Some(pool)
    @ExpectThrows[IllegalStateException](pool.borrow())
    @Expect(pool.snapshot().owned, 0)
    @Expect(pool.snapshot().waiting, 0)
    pool.close()
    pool.awaitDrained()
}

@Test
func disposalCannotWaitForItsOwnSlot(): Unit {
    let disposer = SelfWaitingDisposer()
    let pool = ResourcePool<Int64>(1, { => 1 }, { _ => disposer.destroy() })
    disposer.owner = Some(pool)
    let lease = pool.borrow()
    pool.close()
    @ExpectThrows[IllegalStateException](lease.close())
    @Expect(pool.snapshot().owned, 0)
    @ExpectThrows[IllegalStateException](pool.awaitDrained())
}
