package oros.pool

import oros.concurrent.CancellationToken
import oros.time.{Clock, MonotonicInstant}
import std.collection.{ArrayDeque, LinkedList, LinkedListNode}

/**
 * 同一时刻的资源池占用、排队与关闭状态。
 */
public struct PoolSnapshot {
    /**
     * 统计占用容量的槽位。
     *
     * @return 空闲、已借出、创建中及销毁中的槽位总数。
     */
    public let owned: Int64
    /**
     * 统计尚未再次借出的资源。
     *
     * @return 空闲数量，包括尚未检查是否过期的资源。
     */
    public let idle: Int64
    /**
     * 统计正在排队借用的请求。
     *
     * @return 借用队列长度，不含等待排空的观察者。
     */
    public let waiting: Int64
    /**
     * 指示资源池是否停止接受借用。
     *
     * @return 已关闭时为 true，不代表已排空。
     */
    public let isClosed: Bool

    init(owned: Int64, idle: Int64, waiting: Int64, closed: Bool) {
        this.owned = owned
        this.idle = idle
        this.waiting = waiting
        isClosed = closed
    }
}

enum Reservation<T> {
    | Create | Reuse(T) | Replace(T)
}

private class Ticket {}

private enum Attempt<T> {
    | Granted(Reservation<T>) | Enqueued(LinkedListNode<Ticket>) | Full
}

// Record an actual destruction failure without converting Error into Exception.
// Keep the first failure of each category; Error takes priority at the drain barrier.
class DisposalFailures {
    private var exception: ?Exception = None
    private var error: ?Error = None

    func record(failure: Exception): Unit {
        if (exception.isNone()) { exception = Some(failure) }
    }

    func record(failure: Error): Unit {
        if (error.isNone()) { error = Some(failure) }
    }

    func check(): Unit {
        if (let Some(failure) <- error) { throw failure }
        if (let Some(failure) <- exception) { throw failure }
    }
}

class Admission<T> {
    private let signal: PoolSignal
    private let capacity: Int64
    private let maxWaiters: Int64
    private let idleTimeout: ?Duration
    private let queue = LinkedList<Ticket>()
    private let idle = ArrayDeque<(T, MonotonicInstant)>()
    private let failures = DisposalFailures()
    private var owned: Int64 = 0
    private var observers: Int64 = 0
    private var closed = false

    init(capacity: Int64, maxWaiters: Int64, idleTimeout: ?Duration, clock: Clock) {
        if (capacity <= 0 || maxWaiters <= 0) { throw IllegalArgumentException("Pool limits must be positive") }
        if (let Some(age) <- idleTimeout && age <= Duration.Zero) {
            throw IllegalArgumentException("Pool idle timeout must be positive")
        }
        this.capacity = capacity
        this.maxWaiters = maxWaiters
        this.idleTimeout = idleTimeout
        signal = PoolSignal(clock)
    }

    func snapshot(): PoolSnapshot {
        synchronized(signal.gate) { PoolSnapshot(owned, idle.size, queue.size, closed) }
    }

    private func available(): Bool { owned < capacity || idle.size > 0 }

    private func requireOpen(): Unit {
        if (closed) { throw PoolException(PoolFailure.Closed) }
    }

    // The slot is charged before leaving the mutex. Replacement keeps the old
    // charge until its disposal and subsequent creation have both completed.
    private func take(now: MonotonicInstant): Reservation<T> {
        if (let Some((value, returned)) <- idle.first) {
            let expired = if (let Some(age) <- idleTimeout) { now - returned >= age } else { false }
            let result = if (expired) { Reservation<T>.Replace(value) } else { Reservation<T>.Reuse(value) }
            idle.removeFirst()
            signal.signalLocked()
            return result
        }
        owned++
        signal.signalLocked()
        Reservation<T>.Create
    }

    func reserve(limit: WaitLimit, canWait: Bool): ?Reservation<T> {
        let attempt = signal.sampled(limit, { now =>
            requireOpen()
            if (queue.size == 0 && available()) { return Attempt<T>.Granted(take(now)) }
            if (!canWait) { return Attempt<T>.Full }
            if (queue.size >= maxWaiters) { throw PoolException(PoolFailure.QueueFull) }
            let node = queue.addLast(Ticket())
            signal.invalidateLocked()
            Attempt<T>.Enqueued(node)
        })
        match (attempt) {
            case Granted(reservation) => Some(reservation)
            case Enqueued(node) => Some(waitForSlot(node, limit))
            case Full => None
        }
    }

    private func waitForSlot(node: LinkedListNode<Ticket>, limit: WaitLimit): Reservation<T> {
        var granted = false
        try {
            signal.waitUntil(limit, { =>
                requireOpen()
                if (let Some(head) <- queue.first) { return refEq(head, node.value) && available() }
                false
            })
            // While this head detaches, new callers cannot bypass it. Only close can
            // remove idle resources, and it seals admission in the same critical section.
            let result = signal.sampled(limit, { now =>
                requireOpen()
                // A charged slot and its retired ticket must be visible together.
                // take already signals under this mutex; no waiter can see the midpoint.
                let reservation = take(now)
                queue.remove(node)
                reservation
            })
            granted = true
            return result
        } finally {
            if (!granted) {
                synchronized(signal.gate) {
                    queue.remove(node)
                    signal.signalLocked()
                }
            }
        }
    }

    func park(value: T): Bool {
        if (synchronized(signal.gate) { closed }) { return false }
        signal.sampled(WaitLimit(CancellationToken.none, None), { now =>
            if (closed) { return false }
            idle.addLast((value, now))
            signal.signalLocked()
            true
        })
    }

    func retire(): Unit {
        synchronized(signal.gate) {
            owned--
            signal.signalLocked()
        }
    }

    func record(failure: Exception): Unit { synchronized(signal.gate) { failures.record(failure) } }
    func record(failure: Error): Unit { synchronized(signal.gate) { failures.record(failure) } }

    func seal(): Bool {
        synchronized(signal.gate) {
            if (closed) { return false }
            closed = true
            signal.signalLocked()
            true
        }
    }

    func popIdle(): ?T {
        synchronized(signal.gate) { idle.removeFirst().map { item => item[0] } }
    }

    private func drained(): Bool { owned == 0 && queue.size == 0 }

    func awaitDrained(limit: WaitLimit): Unit {
        let waiting = signal.sampled(limit, { _ =>
            if (!closed) { throw IllegalStateException("Close pool before waiting for drain") }
            if (drained()) { return false }
            if (observers >= maxWaiters) { throw PoolException(PoolFailure.QueueFull) }
            observers++
            signal.invalidateLocked()
            true
        })
        if (waiting) {
            try {
                signal.waitUntil(limit, { => drained() })
                signal.sampled(limit, { _ => failures.check() })
            } finally {
                synchronized(signal.gate) {
                    observers--
                    signal.invalidateLocked()
                }
            }
        } else {
            synchronized(signal.gate) { failures.check() }
        }
    }
}
