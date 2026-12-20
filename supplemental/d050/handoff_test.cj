package oros.pool

import oros.concurrent.spawnScoped
import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}
import std.sync.{AtomicBool, SyncCounter}
import std.unittest.*
import std.unittest.testmacro.*

// Only the isolated probe calls this after the reservation critical section has unlocked.
private let pause = AtomicBool(true)
private let charged = SyncCounter(1)
private let resume = SyncCounter(1)

func observeHandoff(): Unit {
    if (pause.swap(false)) {
        charged.dec()
        resume.waitUntilZero()
    }
}

private class RegistrationClock <: Clock {
    let armed = SyncCounter(1)
    let decided = SyncCounter(1)
    private let first = AtomicBool(true)
    private let clock = SystemClock()

    public func now(): MonotonicInstant { clock.now() }

    public func scheduleWake(at: MonotonicInstant, wake: () -> Unit): WakeToken {
        let token = clock.scheduleWake(at, wake)
        if (first.swap(false)) { armed.dec() } else { decided.dec() }
        token
    }
}

@Test
func chargedHeadNoLongerOccupiesTheOnlyWaitingSlot(): Unit {
    let clock = RegistrationClock()
    let pool = ResourcePool<Int64>(1, { => 17 }, { _ => () }, maxWaiters: 1, clock: clock)
    let held = pool.borrow()
    let deadline = Some(clock.now() + Duration.minute)
    let head = spawnScoped { pool.borrow(deadline: deadline) }
    clock.armed.waitUntilZero()
    held.close()
    charged.waitUntilZero()
    let atGrant = pool.snapshot()
    let full = AtomicBool(false)
    let next = spawnScoped {
        try {
            let loan = pool.borrow(deadline: deadline)
            let value = loan.value
            loan.close()
            Some(value)
        } catch (error: PoolException) {
            full.store(error.reason == PoolFailure.QueueFull)
            clock.decided.dec()
            None<Int64>
        }
    }
    clock.decided.waitUntilZero()
    resume.dec()
    head.await().close()
    let value = next.await()
    pool.close()
    pool.awaitDrained()
    println("handoff owned=${atGrant.owned} idle=${atGrant.idle} waiting=${atGrant.waiting} full=${full.load()}")
    @Expect(atGrant.owned, 1)
    @Expect(atGrant.idle, 0)
    @Expect(atGrant.waiting, 0)
    @Expect(!full.load())
    @Expect(value, Some(17))
}
