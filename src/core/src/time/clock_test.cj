package oros.time

import std.core.Duration
import std.sync.{AtomicBool, AtomicInt64, Monitor}
import std.time.MonoTime
import std.unittest.*
import std.unittest.testmacro.*

private class Signal {
    private let gate = Monitor()
    private var signalled = false

    func fire(): Unit {
        synchronized(gate) {
            signalled = true
            gate.notifyAll()
        }
    }

    func await(timeout: Duration): Bool {
        let deadline = MonoTime.now() + timeout
        synchronized(gate) {
            var remaining = deadline - MonoTime.now()
            while (!signalled && remaining > Duration.Zero) {
                gate.wait(timeout: remaining)
                remaining = deadline - MonoTime.now()
            }
            signalled
        }
    }
}

private class TokenBox {
    private let gate = Monitor()
    private var token: Option<WakeToken> = None

    func set(value: WakeToken): Unit {
        synchronized(gate) {
            token = Some(value)
            gate.notifyAll()
        }
    }

    func get(timeout: Duration): Option<WakeToken> {
        let deadline = MonoTime.now() + timeout
        synchronized(gate) {
            var remaining = deadline - MonoTime.now()
            while (token.isNone() && remaining > Duration.Zero) {
                gate.wait(timeout: remaining)
                remaining = deadline - MonoTime.now()
            }
            token
        }
    }
}

@Test
class SystemClockTest {
    @TestCase
    func rejectsForeignDomain(): Unit {
        let clock = SystemClock()
        let other = MonotonicInstant(MonoTime.now(), domain: ClockDomain())
        let called = AtomicBool(false)
        @ExpectThrows[IllegalArgumentException](clock.scheduleWake(other, { => called.store(true) }))
        @Expect(!called.load())
    }

    @TestCase
    func futureDeadlineDeliversOnceAfterDue(): Unit {
        let clock = SystemClock()
        let done = Signal()
        let fired = AtomicInt64(0)
        let early = AtomicBool(false)
        let due = clock.now() + Duration.millisecond * 40
        let token = clock.scheduleWake(due, { =>
            early.store(clock.now() < due)
            fired.fetchAdd(1)
            done.fire()
        })
        @Expect(done.await(Duration.second * 2))
        @Expect(!early.load())
        @Expect(fired.load() == 1)
        token.cancelWake()
        token.cancelWake()
        @Expect(fired.load() == 1)
    }

    @TestCase
    func expiredAndZeroDeadlinesDeliverOnce(): Unit {
        let clock = SystemClock()
        let donePast = Signal()
        let pastCount = AtomicInt64(0)
        let pastToken = clock.scheduleWake(clock.now() - Duration.millisecond * 50, { =>
            pastCount.fetchAdd(1)
            donePast.fire()
        })
        @Expect(donePast.await(Duration.second * 2))
        @Expect(pastCount.load() == 1)
        pastToken.cancelWake()

        let doneZero = Signal()
        let zeroCount = AtomicInt64(0)
        let zeroToken = clock.scheduleWake(clock.now(), { =>
            zeroCount.fetchAdd(1)
            doneZero.fire()
        })
        @Expect(doneZero.await(Duration.second * 2))
        @Expect(zeroCount.load() == 1)
        zeroToken.cancelWake()
    }

    @TestCase
    func cancelBeforeDueSuppressesCallback(): Unit {
        let clock = SystemClock()
        let called = AtomicBool(false)
        let token = clock.scheduleWake(clock.now() + Duration.millisecond * 80, { =>
            called.store(true)
        })
        token.cancelWake()
        token.cancelWake()
        let later = Signal()
        let fence = clock.scheduleWake(clock.now() + Duration.millisecond * 100, { => later.fire() })
        @Expect(later.await(Duration.second * 2))
        fence.cancelWake()
        @Expect(!called.load())
    }

    @TestCase
    func cancelWaitsForInFlightCallback(): Unit {
        let clock = SystemClock()
        let entered = Signal()
        let release = Signal()
        let exited = AtomicBool(false)
        let token = clock.scheduleWake(clock.now() + Duration.millisecond * 20, { =>
            entered.fire()
            let _ = release.await(Duration.second * 2)
            exited.store(true)
        })
        @Expect(entered.await(Duration.second * 2))

        let waiter = spawn {
            token.cancelWake()
            exited.load()
        }
        try {
            if (let Some(alarm) <- (token as ClockAlarm)) {
                @Expect(alarm.awaitJoinForTest())
            } else { throw IllegalStateException("Expected a system clock alarm") }
            @Expect(waiter.tryGet().isNone())
            @Expect(!exited.load())
        } finally { release.fire() }
        @Expect(waiter.get())
    }

    @TestCase
    func reentrantCancelInsideCallbackDoesNotDeadlock(): Unit {
        let clock = SystemClock()
        let box = TokenBox()
        let done = Signal()
        let token = clock.scheduleWake(clock.now() + Duration.millisecond * 20, { =>
            if (let Some(t) <- box.get(Duration.second)) {
                t.cancelWake()
                done.fire()
            }
        })
        box.set(token)
        @Expect(done.await(Duration.second * 2))
        token.cancelWake()
    }

    @TestCase
    func throwingCallbackStillReleasesCancelBarrier(): Unit {
        let clock = SystemClock()
        let entered = Signal()
        let token = clock.scheduleWake(clock.now() + Duration.millisecond * 20, { =>
            entered.fire()
            throw IllegalStateException("boom")
        })
        @Expect(entered.await(Duration.second * 2))
        token.cancelWake()
    }

    @TestCase
    func farFutureDeadlineCancelsWithoutOverflow(): Unit {
        let clock = SystemClock()
        let called = AtomicBool(false)
        let far = clock.now() + Duration.day * 365 * 20
        let token = clock.scheduleWake(far, { => called.store(true) })
        @Expect(!called.load())
        token.cancelWake()
        @Expect(!called.load())
    }

}
