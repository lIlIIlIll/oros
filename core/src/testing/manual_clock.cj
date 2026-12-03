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
    private let alarms = ArrayList<(MonotonicInstant, ManualAlarm)>()

    /* Keep the caller's raw starting coordinate, not its clock identity. */
    public init(start: MonotonicInstant) {
        this.current = MonotonicInstant(start.toMonoTime(), domain: domain)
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
            let created = ManualAlarm(this, onDue)
            let due = at - current <= Duration.Zero
            if (!due) {
                /* Earliest first on removal from the tail; equal deadlines
                 * retain registration order. */
                var index = alarms.size
                alarms.add((at, created))
                while (index > 0) {
                    let prior = alarms[index - 1]
                    let (whenDue, _) = prior
                    if (whenDue > at) { break }
                    alarms[index] = prior
                    index--
                }
                alarms[index] = (at, created)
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
            while (alarms.size > 0) {
                let index = alarms.size - 1
                let (at, alarm) = alarms[index]
                if (at > current) { break }
                ready.add(alarm)
                alarms.remove(at: index)
            }
        }
        for (alarm in ready) { alarm.fire() }
    }

    func unschedule(alarm: ManualAlarm): Unit {
        synchronized(gate) {
            for (index in 0..alarms.size) {
                let (_, pendingAlarm) = alarms[index]
                if (refEq(alarm, pendingAlarm)) { alarms.remove(at: index); return }
            }
        }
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
    private var owner: Option<ManualClock>
    private var running = false
    private var cancelled = false

    init(owner: ManualClock, callback: () -> Unit) {
        this.owner = Some(owner)
        this.callback = Some(callback)
    }

    func fire(): Unit {
        let action = synchronized(gate) {
            let saved = callback
            callback = None
            owner = None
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
            if (let Some(clock) <- owner) {
                clock.unschedule(this)
                owner = None
            }
            while (running) { gate.wait() }
            cancelled = true
        }
    }

    public prop wasCancelled: Bool {
        get() { synchronized(gate) { cancelled } }
    }
}
