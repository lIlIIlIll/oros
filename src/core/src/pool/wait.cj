package oros.pool

import oros.concurrent.CancellationToken
import oros.time.{Clock, MonotonicInstant}
import std.deriving.Derive
import std.sync.{Condition, Mutex}

/// Admission and observation failures, distinct from factory and disposal failures.
@Derive[Equatable, ToString]
public enum PoolFailure {
    | Closed | QueueFull | Cancelled | TimedOut
}

/// Cancellation and expiry only stop this caller, never another lease or an admitted factory.
public class PoolException <: Exception {
    public let reason: PoolFailure

    protected override func getClassName(): String { "PoolException" }

    init(reason: PoolFailure) {
        super("Resource pool: ${reason}")
        this.reason = reason
    }
}

struct WaitLimit {
    let token: CancellationToken
    let deadline: ?MonotonicInstant

    init(token: CancellationToken, deadline: ?MonotonicInstant) {
        this.token = token
        this.deadline = deadline
    }

    // Comparing before checking the token rejects foreign domains even on a stopped call.
    func check(now: MonotonicInstant): Unit {
        let expired = if (let Some(at) <- deadline) { now >= at } else { false }
        if (token.isCancellationRequested) { throw PoolException(PoolFailure.Cancelled) }
        if (expired) { throw PoolException(PoolFailure.TimedOut) }
    }
}

// The same mutex protects the queue, slots, and every wait predicate. A clock can
// run application code. Never call one under the mutex or trust a sample taken
// before a concurrent change of state. Only internal state transitions run in 'body'.
class PoolSignal {
    let gate = Mutex()
    private let changed: Condition
    private let clock: Clock
    private var revision: UInt64 = 0

    init(clock: Clock) {
        this.clock = clock
        changed = synchronized(gate) { gate.condition() }
    }

    // Queue admission changes a subsequent caller's QueueFull decision, but cannot
    // make an existing waiter ready. Invalidate its sample without waking the queue.
    func invalidateLocked(): Unit { revision++ }

    func signalLocked(): Unit {
        invalidateLocked()
        changed.notifyAll()
    }

    func sampled<R>(limit: WaitLimit, body: (MonotonicInstant) -> R): R {
        while (true) {
            let before = synchronized(gate) { revision }
            let now = clock.now()
            synchronized(gate) {
                // A stop is conclusive even if there was unrelated slot churn.
                limit.check(now)
                if (before != revision) { continue }
                return body(now)
            }
        }
        throw IllegalStateException("Unreachable clock sampling state")
    }

    private func wake(): Unit { synchronized(gate) { signalLocked() } }

    // Registration and quiescent detach are outside the lock. The caller retains
    // its queue position until both notifications are detached and stop is rechecked.
    func waitUntil(limit: WaitLimit, ready: () -> Bool): Unit {
        let cancellation = limit.token.subscribe({ => wake() })
        try {
            let alarm = limit.deadline.map { at => clock.scheduleWake(at, { => wake() }) }
            try {
                while (true) {
                    let done = sampled(limit, { _ =>
                        if (ready()) { return true }
                        changed.wait()
                        false
                    })
                    if (done) { return }
                }
            } finally {
                if (let Some(token) <- alarm) { token.cancelWake() }
            }
        } finally {
            cancellation.unsubscribe()
        }
    }
}
