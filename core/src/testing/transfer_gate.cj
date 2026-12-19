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

/** A bounded FIFO barrier for Delay steps. A release applies only to an
 * already waiting transfer, not the next arrival. No worker is started. */
public class TransferGate {
    private let capacity: Int64
    private let waiting = ArrayList<DelayedTransfer>()
    private let changes = FixtureWait()

    /** At most capacity unreleased transfers. A full gate reports Busy(0). */
    public init(capacity!: Int64 = 64) {
        if (capacity <= 0) { throw IllegalArgumentException("Delay capacity must be positive") }
        this.capacity = capacity
    }

    public prop pendingCount: Int64 { get() { synchronized(changes.gate) { waiting.size } } }

    /** Wait for at least count enqueued operations without polling. */
    public func awaitPending(count: Int64, clock: Clock, options!: IOOptions = IOOptions()): Unit {
        if (count < 1 || count > capacity) { throw IllegalArgumentException("Invalid pending count") }
        changes.until(clock, options, { => waiting.size >= count })
    }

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
