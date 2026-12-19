/* Adapted from Wirestack src/internal/transport/completion.cj at d496a242
 * (Apache-2.0). Detach the list without copying. Keep the first fault of
 * each class and report it only after all actions and the winner have run. */
package oros.testing

import std.collection.ArrayList
import std.sync.Mutex

// Identity, not a recyclable slot number. A retained handle cannot keep its
// removed callback alive or remove a successor occupying the same slot.
class OperationCleanupRegistration {
    private let owner: OperationCompletion
    init(owner: OperationCompletion) { this.owner = owner }
    func unregister(): Unit { owner.remove(this) }
}

private type CleanupList = ArrayList<(OperationCleanupRegistration, () -> Unit)>

// This is a claim, not a join. The duplex still owns the pipe terminal and
// waits for both in-flight transfers to retire, including notification teardown.
class OperationCompletion {
    private let gate = Mutex()
    private let capacity: Int64
    private var pending: ?CleanupList = Some(CleanupList())

    init(maxCleanups!: UInt32 = 16u32) {
        if (maxCleanups == 0) { throw IllegalArgumentException("Cleanup limit must be positive") }
        capacity = Int64(maxCleanups)
    }

    @When[test]
    prop activeCleanupCount: Int64 { get() { synchronized(gate) { pending.map { list => list.size } ?? 0 } } }

    @When[test]
    prop isCompleted: Bool { get() { synchronized(gate) { pending.isNone() } } }

    func registerCleanup(cleanup: () -> Unit): OperationCleanupRegistration {
        let ticket = OperationCleanupRegistration(this)
        synchronized(gate) {
            if (let Some(list) <- pending) {
                if (list.size == capacity) { throw IllegalStateException("Cleanup limit reached") }
                list.add((ticket, cleanup))
                return ticket
            }
        }
        // A concurrent terminal may already have attempted to wake this lane.
        cleanup()
        ticket
    }

    func remove(ticket: OperationCleanupRegistration): Unit {
        synchronized(gate) {
            if (let Some(list) <- pending) {
                for (index in 0..list.size) {
                    if (refEq(list[index][0], ticket)) {
                        list.remove(at: index)
                        return
                    }
                }
            }
        }
    }

    func tryComplete(onWinner!: () -> Unit = { => }): Bool {
        let claimed = synchronized(gate) {
            let current = pending
            pending = None
            current
        }
        if (let Some(list) <- claimed) {
            var firstException: ?Exception = None
            var firstError: ?Error = None
            // All callbacks run outside the registry and duplex locks. The
            // winner is the last action even when an earlier cleanup failed.
            for (index in 0..=list.size) {
                let action = if (index == list.size) { onWinner } else { list[index][1] }
                try { action() }
                catch (failure: Exception) { if (firstException.isNone()) { firstException = Some(failure) } }
                catch (failure: Error) { if (firstError.isNone()) { firstError = Some(failure) } }
            }
            if (let Some(error) <- firstError) { throw error }
            if (let Some(error) <- firstException) { throw error }
            return true
        }
        false
    }
}
