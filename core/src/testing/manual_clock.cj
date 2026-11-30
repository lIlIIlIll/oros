package oros.testing

import oros.time.{Clock, ClockDomain, MonotonicInstant, WakeToken}
import std.collection.ArrayList
import std.sync.Monitor
import std.time.MonoTime

/*
 * A clock whose "now" advances only when the test says so, and whose scheduled
 * wakes fire on that same advance. Tests therefore never wait on real time and
 * never observe a clock that advanced without delivering its due wakes.
 *
 * The domain is fresh, so a deadline from `SystemClock` cannot be mixed in.
 */
public class ManualClock <: Clock {
    private let gate = Monitor()
    private let domain = ClockDomain()
    private var current: MonotonicInstant
    private var nextId: Int64 = 0
    private let alarms = ArrayList<(MonotonicInstant, ManualAlarm)>()

    /* Starts at a caller-chosen instant in this clock's own domain. */
    public init(start: MonotonicInstant) {
        if (!refEq(start.domain, domain)) {
            throw IllegalArgumentException("Start instant belongs to another clock domain")
        }
        this.current = start
    }

    public init() {
        this.current = MonotonicInstant(MonoTime.now(), domain: domain)
    }

    public prop instant: MonotonicInstant {
        get() { synchronized(gate) { current } }
    }

    public func now(): MonotonicInstant { synchronized(gate) { current } }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        let (alarm, due) = synchronized(gate) {
            let created = ManualAlarm(onDue)
            let due = at - current <= Duration.Zero
            if (!due) {
                nextId++
                alarms.add((at, created))
            }
            (created, due)
        }
        /* An already-past deadline is delivered before returning. */
        if (due) { alarm.fire() }
        alarm
    }

    /* Moves time forward and fires every wake that becomes due, in order. */
    public func advance(by: Duration): Unit {
        if (by < Duration.Zero) { throw IllegalArgumentException("Time only advances") }
        let ready = ArrayList<ManualAlarm>()
        synchronized(gate) {
            current = current + by
            var index: Int64 = 0
            while (index < alarms.size) {
                let (at, alarm) = alarms[index]
                if (at - current <= Duration.Zero) {
                    ready.add(alarm)
                    alarms.remove(at: index)
                } else {
                    index++
                }
            }
        }
        for (alarm in ready) { alarm.fire() }
    }

    /* Number of wakes still scheduled. */
    public prop pending: Int64 {
        get() { synchronized(gate) { alarms.size } }
    }
}

/* A single due callback with the cancellation contract of `WakeToken`. */
public class ManualAlarm <: WakeToken {
    private let gate = Monitor()
    private var callback: Option<() -> Unit>
    private var running = false
    private var cancelled = false

    init(callback: () -> Unit) { this.callback = Some(callback) }

    func fire(): Unit {
        let action = synchronized(gate) {
            let saved = callback
            callback = None
            if (saved.isSome()) { running = true }
            saved
        }
        if (let Some(f) <- action) {
            try {
                f()
            } finally {
                synchronized(gate) { running = false; gate.notifyAll() }
            }
        }
    }

    /* Suppresses an unclaimed callback; waits for a claimed one to return. */
    public func cancelWake(): Unit {
        synchronized(gate) {
            callback = None
            while (running) { gate.wait() }
            cancelled = true
        }
    }

    public prop wasCancelled: Bool {
        get() { synchronized(gate) { cancelled } }
    }
}
