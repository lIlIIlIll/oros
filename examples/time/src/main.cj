package oros_time_example

import oros.time.*
import std.collection.ArrayList
import std.sync.Monitor
import std.core.Duration
import std.time.MonoTime

func require(ok: Bool, message: String): Unit {
    if (!ok) { throw IllegalStateException(message) }
}

func expectReject(message: String, body: () -> Unit): Unit {
    try { body() } catch (_: IllegalArgumentException) { return }
    throw IllegalStateException(message)
}

/* Mutable capture from a callback needs shared, non-mutable state. */
class Counter {
    private let gate = Monitor()
    private var count: Int64 = 0

    func bump(): Unit { synchronized(gate) { count++ } }

    prop value: Int64 {
        get() { synchronized(gate) { count } }
    }
}

/* Minimal manual clock: one owner of both now() and wake delivery. */
class TestClock <: Clock {
    let domain = ClockDomain()
    let origin = MonotonicInstant(MonoTime.now(), domain: domain)
    private let gate = Monitor()
    private var current = origin
    private let pending = ArrayList<(MonotonicInstant, TestAlarm)>()

    public func now(): MonotonicInstant { synchronized(gate) { current } }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        let (alarm, due) = synchronized(gate) {
            let alarm = TestAlarm(onDue)
            let due = at - current <= Duration.Zero
            if (!due) { pending.add((at, alarm)) }
            (alarm, due)
        }
        if (due) { alarm.fire() }
        alarm
    }

    func advance(by: Duration): Unit {
        let ready = ArrayList<TestAlarm>()
        synchronized(gate) {
            current = current + by
            var index: Int64 = 0
            while (index < pending.size) {
                let (at, alarm) = pending[index]
                if (at - current <= Duration.Zero) {
                    ready.add(alarm)
                    pending.remove(at: index)
                } else {
                    index++
                }
            }
        }
        for (alarm in ready) { alarm.fire() }
    }
}

class TestAlarm <: WakeToken {
    private let gate = Monitor()
    private var callback: Option<() -> Unit>
    private var running = false
    private var cancelled = false

    init(callback: () -> Unit) { this.callback = Some(callback) }

    func fire(): Unit {
        let action = synchronized(gate) {
            let f = callback
            callback = None
            if (f.isSome()) { running = true }
            f
        }
        if (let Some(f) <- action) {
            try { f() } finally { synchronized(gate) { running = false; gate.notifyAll() } }
        }
    }

    public func cancelWake(): Unit {
        synchronized(gate) {
            callback = None
            while (running) { gate.wait() }
            cancelled = true
        }
    }

    func wasCancelled(): Bool { synchronized(gate) { cancelled } }
}

func domainChecks(): Unit {
    let one = ClockDomain()
    let two = ClockDomain()
    require(!refEq(one, two) && refEq(ClockDomain.system(), ClockDomain.system()), "domain identity wrong")
    let raw = MonoTime.now()
    let left = MonotonicInstant(raw, domain: one)
    let right = MonotonicInstant(raw, domain: two)
    expectReject("cross-domain compare accepted", { => left.compare(right); () })
    expectReject("cross-domain equality accepted", { => _ = left == right; () })
    expectReject("cross-domain subtraction accepted", { => left - right; () })
        let same = MonotonicInstant(raw, domain: one)
    require(left.compare(same) == EQ && left == same && !(left < same) && left <= same, "same-domain ordering wrong")
    let later = left + Duration.second
    require(later > left && left < later && later - left == Duration.second && refEq(later.domain, one), "duration math wrong")
}

func wakeChecks(): Unit {
    let clock = TestClock()
    let fired = Counter()
    let deadline = clock.now() + Duration.second * 2
    let token = clock.scheduleWake(deadline, { => fired.bump() })
    clock.advance(Duration.second)
    require(fired.value == 0 && clock.now() < deadline, "wake fired early")
    clock.advance(Duration.second)
    require(fired.value == 1, "due wake was not delivered")
    token.cancelWake()
    token.cancelWake()
    require(fired.value == 1, "repeated cancellation changed delivery")

    let other = TestClock()
    expectReject("foreign clock accepted a system-domain deadline", { =>
        SystemClock().scheduleWake(other.now() + Duration.second, { => fired.bump() }); ()
    })
    let past = clock.scheduleWake(clock.now() - Duration.second, { => fired.bump() })
    require(fired.value == 2, "already-past deadline was not delivered")
    past.cancelWake()
}

main() {
    domainChecks()
    wakeChecks()
    println("PASS time")
}
