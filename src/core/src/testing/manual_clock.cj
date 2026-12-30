package oros.testing

import oros.time.{Clock, ClockDomain, MonotonicInstant, WakeToken}
import std.collection.ArrayList
import std.sync.Monitor
import std.time.MonoTime

/**
 * 仅供测试的手动单调时钟，每个实例使用独立时钟域。只有显式推进才改变时间并交付到期唤醒；仅用于测试，不在 combined 生产包中。
 */
public class ManualClock <: Clock {
    private let gate = Monitor()
    private let domain = ClockDomain()
    private var current: MonotonicInstant
    private let alarms = ArrayList<(MonotonicInstant, ManualAlarm)>()

    /**
     * 沿用给定时刻的底层读数，但为新时钟建立独立时钟域。
     * @param start 用作起点的单调时刻，不继承其时钟域。
     */
    public init(start: MonotonicInstant) {
        this.current = MonotonicInstant(start.toMonoTime(), domain: domain)
    }

    /**
     * 以当前系统单调时间为初始读数，此后不随真实时间前进。
     */
    public init() {
        this.current = MonotonicInstant(MonoTime.now(), domain: domain)
    }

    /**
     * 查看当前手动时间。
     * @return 本时钟域内的当前时刻快照。
     */
    public prop instant: MonotonicInstant {
        get() { synchronized(gate) { current } }
    }

    /**
     * 读取手动时钟，不触发推进或唤醒。
     * @return 当前时刻，与 instant 使用相同时间源。
     */
    public func now(): MonotonicInstant { synchronized(gate) { current } }

    /**
     * 安排一次唤醒。已到期时在返回前调用，否则由 advance 触发。回调在时钟锁外执行。
     * @param at 同一手动时钟域内的到期时刻。
     * @param onDue 到期动作，应正常返回；异常会向触发调用传播。
     * @return 可取消此次唤醒的令牌。
     * @throws IllegalArgumentException 到期时刻来自其他时钟域。
     */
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

    /**
     * 先更新读数，再按到期先后同步执行本批回调，同一时刻按注册顺序执行。回调抛错会中断本批执行，不回退读数。
     * @param by 非负推进时长，允许为零。
     * @throws IllegalArgumentException 推进时长为负。
     */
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

    /**
     * 统计仍在时钟队列中等待的唤醒。
     * @return 尚未取出或取消的唤醒数，不含正在执行的回调。
     */
    public prop pending: Int64 {
        get() { synchronized(gate) { alarms.size } }
    }
}

/**
 * 手动时钟的一次性唤醒令牌，可用来等待回调停止；仅用于测试，不在 combined 生产包中。
 */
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

    /**
     * 撤销尚未开始的回调，已开始则等到其返回。不得在该回调中调用自身令牌的 `cancelWake()`，否则会自等待。
     */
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

    /**
     * 区分是否执行过取消与回调是否已经执行。
     * @return 取消完成后为真，即使回调此前已触发。
     */
    public prop wasCancelled: Bool {
        get() { synchronized(gate) { cancelled } }
    }
}
