/* Content reservation adapted from Wirestack d496a242, src/internal/http_resource_budget.cj
 * (Apache-2.0). This queue owns only bytes, never a request, stream or socket. */
package oros.http

import oros.concurrent.TaskScope
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.time.Clock
import std.collection.ArrayList
import std.sync.Monitor

/** Atomic totals for one budget. Waiting reservations own no bytes. */
public struct HttpBufferSnapshot {
    public let reservedBytes: UInt64
    public let highWaterBytes: UInt64
    public let waiting: Int64
    public let isClosed: Bool

    init(used: UInt64, peak: UInt64, waiting: Int64, closed: Bool) {
        reservedBytes = used
        highWaterBytes = peak
        this.waiting = waiting
        isClosed = closed
    }
}

/** One reservation. The owner must close it when the storage is no longer in use. */
public class HttpBufferLease {
    private let budget: HttpBufferBudget
    let bytes: UInt64
    internal var groupTicket: ?HttpAdmissionTicket = None
    var released = false // Guarded by the budget monitor.

    init(budget: HttpBufferBudget, bytes: UInt64) { this.budget = budget; this.bytes = bytes }

    func leaveGroupTicket(): Unit {
        if (let Some(ticket) <- groupTicket) {
            groupTicket = None
            ticket.leave()
        }
    }

    /** Concurrent calls return the bytes only once, even after the budget closes. */
    public func close(): Unit { budget.release(this) }
}

/** Thread-safe shared cap on active HTTP content storage, not wire or request capacity.
 * Positive byte limit, 0..65536 FIFO waiters. Zero waiters means fail fast. */
public class HttpBufferBudget {
    private let maximumBytes: UInt64
    private let maximumWaiters: Int64
    private let group: ?HttpAdmissionGroup
    private let gate = Monitor()
    private let queue = ArrayList<HttpBufferLease>()
    private let entering = ThreadLocal<Bool>()
    private var used = 0u64
    private var peak = 0u64
    private var closed = false
    private var revision = 0u64

    public init(maximumBytes: UInt64, maximumWaiters!: Int64 = 0) {
        this(None, maximumBytes, maximumWaiters)
    }

    /** Share admission sealing and the group waiter cap while retaining this budget's byte cap. */
    public init(group: HttpAdmissionGroup, maximumBytes: UInt64, maximumWaiters!: Int64 = 0) {
        this(Some(group), maximumBytes, maximumWaiters)
    }

    private init(group: ?HttpAdmissionGroup, maximumBytes: UInt64, maximumWaiters: Int64) {
        if (maximumBytes == 0 || maximumWaiters < 0 || maximumWaiters > 65536) {
            throw IllegalArgumentException("Invalid HTTP content buffer bounds")
        }
        this.maximumBytes = maximumBytes
        this.maximumWaiters = maximumWaiters
        this.group = group
    }

    public func snapshot(): HttpBufferSnapshot {
        synchronized(gate) { HttpBufferSnapshot(used, peak, queue.size, closed) }
    }

    /** Reserve 1..maximumBytes or throw IllegalArgumentException. A full queue reports
     * Busy(0). Waits inherit the caller's stop and deadline. Never wait while holding
     * resources needed to release an earlier lease. Clock callbacks cannot reenter. */
    public func reserve(bytes: UInt64, clock: Clock, options!: IOOptions = IOOptions()): HttpBufferLease {
        reserve(bytes, clock, options, immediateOnly: false)
    }

    /** H2 callers already holding a stream may not wait on a group-bound budget. */
    protected func reserveForOpenStream(
        bytes: UInt64,
        clock: Clock,
        options!: IOOptions = IOOptions()
    ): HttpBufferLease {
        reserve(bytes, clock, options, immediateOnly: true)
    }

    private func reserve(bytes: UInt64, clock: Clock, options: IOOptions, immediateOnly!: Bool): HttpBufferLease {
        if (bytes == 0 || bytes > maximumBytes) {
            throw IllegalArgumentException("HTTP buffer reservation must fit the budget")
        }
        if (entering.get().isSome()) { throw IllegalStateException("Reentrant HTTP buffer reservation") }
        entering.set(Some(true))
        try {
            let lease = HttpBufferLease(this, bytes)
            if (enter(lease, clock, options, immediateOnly)) { return lease }
            var admitted = false
            try {
                awaitCapacity(lease, clock, options)
                // Keep the head in place through detach. Other grants cannot reduce
                // its available capacity while a clock or stop callback runs.
                options.checkActive(clock)
                synchronized(gate) {
                    checkAdmission(options)
                    if (let Some(ticket) <- lease.groupTicket) {
                        ticket.claim(options)
                        lease.groupTicket = None
                    }
                    queue.remove(at: 0)
                    charge(lease)
                    admitted = true
                    signalLocked()
                    lease
                }
            } finally { if (!admitted) { withdraw(lease) } }
        } finally { entering.set(None<Bool>) }
    }

    // Even the fast path needs a sample taken after capacity became available.
    // Never call an application clock under the budget monitor.
    private func enter(lease: HttpBufferLease, clock: Clock, options: IOOptions, immediateOnly: Bool): Bool {
        while (true) {
            let before = synchronized(gate) { revision }
            options.checkActive(clock)
            synchronized(gate) {
                if (revision != before) { continue }
                checkAdmission(options)
                if (let Some(admission) <- group) { admission.check(options) }
                if (queue.isEmpty() && lease.bytes <= maximumBytes - used) {
                    charge(lease)
                    return true
                }
                if (immediateOnly && group.isSome()) { throw IOException(IOErrorKind.Busy, 0) }
                if (queue.size >= maximumWaiters) { throw IOException(IOErrorKind.Busy, 0) }
                if (let Some(admission) <- group) {
                    lease.groupTicket = Some(admission.register(options))
                }
                var queued = false
                try {
                    queue.add(lease)
                    queued = true
                } finally { if (!queued) { lease.leaveGroupTicket() } }
                revision++
                return false
            }
        }
        false
    }

    private func checkAdmission(options: IOOptions): Unit {
        if (options.token.isCancellationRequested || (TaskScope.current().map { s => s.isCancellationRequested } ?? false)) {
            throw IOException(IOErrorKind.Cancelled, 0)
        }
        if (closed) { throw IOException(IOErrorKind.Closed, 0) }
    }

    private func charge(lease: HttpBufferLease): Unit {
        revision++
        used += lease.bytes
        peak = max(peak, used)
    }

    private func awaitCapacity(lease: HttpBufferLease, clock: Clock, options: IOOptions): Unit {
        options.withStopNotifications(clock, { => synchronized(gate) { signalLocked() } }, { =>
            var ready = false
            try {
                while (true) {
                    let before = synchronized(gate) { revision }
                    options.checkActive(clock)
                    if (let Some(admission) <- group) {
                        let version = synchronized(gate) {
                            if (before != revision) { continue }
                            checkAdmission(options)
                            let currentVersion = admission.version()
                            admission.check(options)
                            if (refEq(queue[0], lease) && lease.bytes <= maximumBytes - used) { ready = true; return }
                            currentVersion
                        }
                        admission.waitForChange(version)
                    } else {
                        synchronized(gate) {
                            if (before != revision) { continue }
                            checkAdmission(options)
                            if (refEq(queue[0], lease) && lease.bytes <= maximumBytes - used) { ready = true; return }
                            gate.wait()
                        }
                    }
                }
            } finally {
                if (!ready && group.isSome()) { synchronized(gate) { lease.leaveGroupTicket() } }
            }
        })
    }

    private func withdraw(lease: HttpBufferLease): Unit {
        synchronized(gate) {
            lease.leaveGroupTicket()
            for (i in 0..queue.size) {
                if (refEq(queue[i], lease)) {
                    queue.remove(at: i)
                    if (i == 0) { signalLocked() } else { revision++ }
                    return
                }
            }
        }
    }

    func release(lease: HttpBufferLease): Unit {
        synchronized(gate) {
            if (lease.released) { return }
            lease.released = true
            used -= lease.bytes
            if (!queue.isEmpty()) { signalLocked() } else { revision++ }
        }
    }

    /** Seal admission and wake all waiters with Closed(0). Existing leases remain charged. */
    public func close(): Unit {
        synchronized(gate) {
            if (closed) { return }
            closed = true
            if (group.isSome()) {
                for (lease in queue) { lease.leaveGroupTicket() }
            }
            signalLocked()
        }
    }

    private func signalLocked(): Unit {
        revision++
        gate.notifyAll()
        if (let Some(admission) <- group) { admission.signal() }
    }
}
