/* Adapted from Wirestack src/internal/transport/scripted_transport.cj at
 * d496a242 (Apache-2.0). Oros owns stop registration and the physical pipes. */
package oros.testing

import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.time.Clock
import std.collection.ArrayList
import std.sync.Monitor

// User clocks and notification unregistration must run outside the monitor.
// A wake during sampling invalidates that sample, never a later wait.
class FixtureWait {
    let gate = Monitor()
    private var revision = 0u64

    func signalLocked(): Unit {
        revision++
        gate.notifyAll()
    }

    func wake(): Unit { synchronized(gate) { signalLocked() } }

    func until(clock: Clock, options: IOOptions, readyLocked: () -> Bool): Unit {
        options.withStopNotifications(clock, wake, { =>
            while (true) {
                let before = synchronized(gate) { revision }
                options.checkActive(clock)
                synchronized(gate) {
                    if (before != revision) { continue }
                    if (readyLocked()) { return }
                    gate.wait()
                }
            }
        })
    }
}

private class DelayedTransfer {
    var released = false
}

/**
 * 为测试中的 Delay 步骤提供有界先进先出队列。只放行已在等待的传输，不预存许可或创建工作线程；仅用于测试，不在 combined 生产包中。
 */
public class TransferGate {
    private let capacity: Int64
    private let waiting = ArrayList<DelayedTransfer>()
    private let changes = FixtureWait()

    /**
     * 设置可同时等待的传输数。队满后新的延迟操作报告 Busy(0)。
     * @param capacity 未放行传输的数量上限，默认 64。
     * @throws IllegalArgumentException 容量不为正。
     */
    public init(capacity!: Int64 = 64) {
        if (capacity <= 0) { throw IllegalArgumentException("Delay capacity must be positive") }
        this.capacity = capacity
    }

    /**
     * 检查当前正在排队的延迟操作数。
     * @return 尚未被放行或移除的操作数。
     */
    public prop pendingCount: Int64 { get() { synchronized(changes.gate) { waiting.size } } }

    /**
     * 等待队列中至少有指定数量的操作，不消费或放行任何操作。
     * @param count 目标数量，从 1 到容量上限，含两端。
     * @param clock 用于判断截止时间和安排唤醒的时钟。
     * @param options 本次等待的取消和同域期限设置，默认 IOOptions()。
     * @throws IllegalArgumentException 数量越界或期限时钟域不匹配。
     * @throws IOException 等待取消或超时。
     */
    public func awaitPending(count: Int64, clock: Clock, options!: IOOptions = IOOptions()): Unit {
        if (count < 1 || count > capacity) { throw IllegalArgumentException("Invalid pending count") }
        changes.until(clock, options, { => waiting.size >= count })
    }

    /**
     * 从队首移除并放行一个等待者，不等待其完成传输。
     * @return 实际放行时为真，队列为空时为假。
     */
    public func releaseNext(): Bool {
        synchronized(changes.gate) {
            if (waiting.isEmpty()) { return false }
            let ticket = waiting.remove(at: 0)
            ticket.released = true
            changes.signalLocked()
            true
        }
    }

    func wake(): Unit { changes.wake() }

    func park(clock: Clock, options: IOOptions, closed: () -> Bool): Unit {
        let ticket = DelayedTransfer()
        synchronized(changes.gate) {
            if (closed()) { throw IOException(IOErrorKind.Closed, 0) }
            if (waiting.size >= capacity) { throw IOException(IOErrorKind.Busy, 0) }
            waiting.add(ticket)
            changes.signalLocked()
        }
        try {
            changes.until(clock, options, { => ticket.released || closed() })
            options.checkActive(clock)
            if (closed()) { throw IOException(IOErrorKind.Closed, 0) }
        } finally {
            synchronized(changes.gate) {
                if (!ticket.released) {
                    for (index in 0..waiting.size) {
                        if (refEq(waiting[index], ticket)) {
                            waiting.remove(at: index)
                            changes.signalLocked()
                            break
                        }
                    }
                }
            }
        }
    }
}
