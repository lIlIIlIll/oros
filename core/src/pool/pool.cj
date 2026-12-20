package oros.pool

import oros.concurrent.CancellationToken
import oros.time.{Clock, MonotonicInstant, SystemClock}
import std.sync.Mutex

/// One exclusive loan. Do not use or retain an alias when close/discard begins.
/// Concurrent terminal calls elect exactly one return; other calls do not join it.
public class PoolLease<T> <: Resource {
    private let gate = Mutex()
    private let pool: ResourcePool<T>
    private var item: ?T = None

    init(pool: ResourcePool<T>) { this.pool = pool }

    // Before the lease is published to the borrower.
    func accept(value: T): Unit { item = Some(value) }

    /// Throws IllegalStateException after either terminal operation takes ownership.
    public prop value: T {
        get() {
            synchronized(gate) {
                if (let Some(resource) <- item) { return resource }
                throw IllegalStateException("Lease has been returned")
            }
        }
    }

    public func isClosed(): Bool { synchronized(gate) { item.isNone() } }

    private func take(): ?T {
        synchronized(gate) {
            let saved = item
            item = None
            saved
        }
    }

    /// Return a reusable resource. After pool closure the pool disposes it instead.
    public func close(): Unit {
        if (let Some(resource) <- take()) { pool.recycle(resource) }
    }

    /// Dispose a broken resource instead of putting it back in circulation.
    public func discard(): Unit {
        if (let Some(resource) <- take()) { pool.retire(resource) }
    }
}

/**
 * Thread-safe synchronous pool. create transfers one exclusive resource on success;
 * destroy consumes it even when reporting an error. Both may run concurrently, outside
 * the mutex. They must not wait on work requiring the slot they hold. No background tasks.
 * maxWaiters bounds the FIFO and, separately, concurrent drain observers. All limits are positive.
 */
public class ResourcePool<T> <: Resource {
    private let state: Admission<T>
    private let create: () -> T
    private let destroy: (T) -> Unit
    private let entering = ThreadLocal<Bool>()

    public init(capacity: Int64, create: () -> T, destroy: (T) -> Unit, maxWaiters!: Int64 = 64,
        idleTimeout!: ?Duration = None, clock!: Clock = SystemClock()) {
        state = Admission<T>(capacity, maxWaiters, idleTimeout, clock)
        this.create = create
        this.destroy = destroy
    }

    /// Physical counts, including idle items not yet lazily checked for expiry.
    public func snapshot(): PoolSnapshot { state.snapshot() }

    /// No queueing or barging. May run synchronous creation or expired-item destruction.
    public func tryBorrow(): ?PoolLease<T> {
        acquire(WaitLimit(CancellationToken.none, None), false)
    }

    /// Wait for a slot in FIFO order. Cancellation and absolute deadline apply until
    /// the reservation wins, not to an already admitted factory. Foreign deadlines are invalid.
    public func borrow(token!: CancellationToken = CancellationToken.none,
        deadline!: ?MonotonicInstant = None): PoolLease<T> {
        if (let Some(lease) <- acquire(WaitLimit(token, deadline), true)) { return lease }
        throw IllegalStateException("Blocking pool admission returned without a reservation")
    }

    private func enter(): Unit {
        if (entering.get().isSome()) { throw IllegalStateException("Pool callback cannot wait on its own pool") }
        entering.set(Some(true))
    }

    private func acquire(limit: WaitLimit, canWait: Bool): ?PoolLease<T> {
        enter()
        try {
            let lease = PoolLease<T>(this)
            if (let Some(reservation) <- state.reserve(limit, canWait)) {
                var handedOff = false
                try {
                    lease.accept(materialize(reservation))
                    handedOff = true
                    return Some(lease)
                } finally {
                    if (!handedOff) { state.retire() }
                }
            }
            None
        } finally { entering.set(None<Bool>) }
    }

    private func materialize(reservation: Reservation<T>): T {
        match (reservation) {
            case Create => create()
            case Reuse(item) => item
            case Replace(item) =>
                dispose(item)
                create()
        }
    }

    // Returning from another callback is allowed; preserve the outer self-wait guard.
    func recycle(resource: T): Unit {
        let outer = entering.get()
        var parked = false
        try {
            entering.set(Some(true))
            parked = state.park(resource)
        } finally {
            entering.set(outer)
            if (!parked) { retire(resource) }
        }
    }

    private func dispose(resource: T): Unit {
        let outer = entering.get()
        entering.set(Some(true))
        try {
            destroy(resource)
        } catch (failure: Exception) {
            state.record(failure)
            throw failure
        } catch (failure: Error) {
            state.record(failure)
            throw failure
        } finally { entering.set(outer) }
    }

    func retire(resource: T): Unit {
        try { dispose(resource) } finally { state.retire() }
    }

    /// True once admission is sealed, not necessarily drained.
    public func isClosed(): Bool { state.snapshot().isClosed }

    /// Seal immediately, wake borrowers, and dispose idle resources synchronously.
    /// Does not revoke admitted loans. All idle releases are attempted even if one fails.
    public func close(): Unit {
        let failures = DisposalFailures()
        if (!state.seal()) { return }
        while (let Some(resource) <- state.popIdle()) {
            try { retire(resource) }
            catch (failure: Exception) { failures.record(failure) }
            catch (failure: Error) { failures.record(failure) }
        }
        failures.check()
    }

    /// After close, wait for all slots and queued borrowers to retire. Stopping this
    /// observation leaves the pool sealed. Replay the first disposal Error or Exception.
    public func awaitDrained(token!: CancellationToken = CancellationToken.none,
        deadline!: ?MonotonicInstant = None): Unit {
        enter()
        try { state.awaitDrained(WaitLimit(token, deadline)) } finally { entering.set(None<Bool>) }
    }
}
