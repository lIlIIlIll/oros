package oros.http

import oros.concurrent.{CancellationToken, TaskScope}
import oros.io.{IOErrorKind, IOException, IOOptions}
import std.sync.Monitor

/** One atomic observation. Waiting counts admission candidates, not callbacks still detaching. */
public struct HttpAdmissionSnapshot {
    public let isSealed: Bool
    public let waiting: Int64
    public let highWaterWaiters: Int64

    init(closed: Bool, count: Int64, peak: Int64) {
        isSealed = closed
        waiting = count
        highWaterWaiters = peak
    }
}

/** Optional shared waiter cap and one-way seal for client pools and content budgets.
 * Thread-safe. Does not own the pools, outstanding leases or their capacity counters.
 * Waiters queue only with the resource that can satisfy them. */
public class HttpAdmissionGroup {
    private let gate = Monitor()
    private let limit: Int64
    private let resources: ?HttpResourceLedger
    private var sealed = false
    private var waiting = 0
    private var peak = 0
    private var revision = 0u64

    /** Accepts 0..65536; zero permits immediate admission and physical handshakes only.
     * @throws IllegalArgumentException if the waiter bound is out of range. */
    public init(maximumWaiters: Int64) {
        this(maximumWaiters, None)
    }

    /** Also enforce hierarchical limits. Participating pools require request admission
     * and a route with verifiable physical retirement. The group never owns a pool. */
    public init(resources: HttpResourcePolicy, maximumWaiters: Int64) {
        this(maximumWaiters, Some(resources))
    }

    private init(maximumWaiters: Int64, policy: ?HttpResourcePolicy) {
        if (maximumWaiters < 0 || maximumWaiters > 65536) {
            throw IllegalArgumentException("Invalid shared HTTP waiter limit")
        }
        limit = maximumWaiters
        resources = policy.map { selected => HttpResourceLedger(selected) }
    }

    /** Refuse further grants and wake candidates without waiting for cleanup or revoking prior grants. */
    public func seal(): Unit {
        synchronized(gate) {
            if (sealed) { return }
            sealed = true
            waiting = 0
            gate.notifyAll()
        }
    }

    /** Constant-time observation of this group only. */
    public func snapshot(): HttpAdmissionSnapshot {
        synchronized(gate) { HttpAdmissionSnapshot(sealed, waiting, peak) }
    }

    prop metered: Bool { get() { resources.isSome() } }

    @When[test]
    internal var failNextResourceInsert: ?OutOfMemoryError = None

    /** None for seal-only groups. Copies the nonempty origin and route rows in
     * O(rows) time. The timestamp uses the system monotonic domain. */
    public func resourceSnapshot(): ?HttpResourceSnapshot {
        synchronized(gate) {
            resources.map { ledger => ledger.snapshot(HttpAdmissionSnapshot(sealed, waiting, peak)) }
        }
    }

    func reserveResource(key: HttpResourceKey, kind: HttpResourceKind, options: IOOptions,
        ticket!: ?HttpAdmissionTicket = None, caller!: CancellationToken = CancellationToken.none): ?HttpResourceCharge {
        synchronized(gate) {
            checkLocked(options, caller)
            let charge = resources.getOrThrow().reserve(this, key, kind)
            if (charge.isSome() && let Some(active) <- ticket) { removeLocked(active) }
            charge
        }
    }

    func activateResource(charge: HttpResourceCharge): Unit {
        synchronized(gate) { resources.getOrThrow().activate(charge) }
    }

    func releaseResource(charge: HttpResourceCharge): Unit {
        synchronized(gate) { resources.getOrThrow().release(charge) }
    }

    func selectIdle(key: HttpResourceKey, kind: HttpResourceKind, options: IOOptions,
        candidates: Array<HttpIdleCandidate>, local!: HttpIdleConstraint = HttpIdleConstraint.AnySlot): ?Array<Int64> {
        let selection = HttpIdleSelection(candidates)
        synchronized(gate) {
            checkLocked(options, CancellationToken.none)
            selection.select(resources.getOrThrow(), key, kind, local)
        }
    }

    // Local owner -> group only. Never sample user clocks or call back into an owner here.
    private func checkLocked(options: IOOptions, caller: CancellationToken): Unit {
        // A joined notification can lag the original caller's published stop.
        if (caller.isCancellationRequested || options.token.isCancellationRequested ||
            (TaskScope.current().map { s => s.isCancellationRequested } ?? false)) {
            throw IOException(IOErrorKind.Cancelled, 0)
        }
        if (sealed) { throw IOException(IOErrorKind.Closed, 0) }
    }

    func check(options: IOOptions, caller!: CancellationToken = CancellationToken.none): Unit {
        synchronized(gate) { checkLocked(options, caller) }
    }

    func register(options: IOOptions, caller!: CancellationToken = CancellationToken.none): HttpAdmissionTicket {
        synchronized(gate) {
            checkLocked(options, caller)
            if (waiting >= limit) { throw IOException(IOErrorKind.Busy, 0) }
            let ticket = HttpAdmissionTicket(this)
            waiting++
            peak = max(peak, waiting)
            ticket
        }
    }

    func remove(ticket: HttpAdmissionTicket, claim: ?IOOptions): Unit {
        synchronized(gate) {
            if (let Some(options) <- claim) { checkLocked(options, CancellationToken.none) }
            removeLocked(ticket)
        }
    }

    private func removeLocked(ticket: HttpAdmissionTicket): Unit {
        if (ticket.pending) {
            ticket.pending = false
            if (!sealed) { waiting-- }
        }
    }

    // Capture before releasing the local predicate lock; park without that lock.
    func version(): UInt64 { synchronized(gate) { revision } }

    func signal(): Unit {
        synchronized(gate) {
            if (sealed) { return }
            revision++
            gate.notifyAll()
        }
    }

    func waitForChange(observed: UInt64): Unit {
        synchronized(gate) {
            while (!sealed && observed == revision) { gate.wait() }
        }
    }
}

class HttpAdmissionTicket {
    private let group: HttpAdmissionGroup
    var pending = true // Protected by the group, including concurrent local and group seals.

    init(group: HttpAdmissionGroup) { this.group = group }

    func claim(options: IOOptions): Unit { group.remove(this, Some(options)) }
    func leave(): Unit { group.remove(this, None) }
}

func checkPoolAdmission(bound: ?HttpAdmissionGroup, options: IOOptions): Unit {
    if (let Some(group) <- bound) {
        group.check(options)
    } else if (options.token.isCancellationRequested ||
        (TaskScope.current().map { scope => scope.isCancellationRequested } ?? false)) {
        throw IOException(IOErrorKind.Cancelled, 0)
    }
}
