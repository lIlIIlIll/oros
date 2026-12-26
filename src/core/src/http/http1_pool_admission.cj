/* Bounds and owner rotation adapted from Wirestack
 * src/internal/http1/{connection_pool,pool_admission}.cj at
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0). */
package oros.http

import oros.io.IOOptions
import std.collection.ArrayList

/** Opt-in hard bounds for the client's assembled connections and waiters.
 * Reserved, active, idle and not-yet-retired connections all consume capacity. */
public class Http1PoolPolicy {
    public let maximumConnections: Int64
    public let maximumConnectionsPerOrigin: Int64
    public let maximumIdleConnections: Int64
    public let maximumWaiters: Int64
    public let idleTimeout: Duration
    /** Optional logical admission, independent of the physical connection cap. */
    public let requests: ?HttpRequestPolicy
    let group: ?HttpAdmissionGroup

    /** Keep the supplied physical limits and opt into per-client request accounting. */
    public init(requests: HttpRequestPolicy, base!: Http1PoolPolicy = Http1PoolPolicy()) {
        this(base, Some(requests), base.group)
    }

    /** Bind shared admission without replacing an existing request policy.
     * @throws IllegalArgumentException if base already belongs to a group. */
    public init(group: HttpAdmissionGroup, base!: Http1PoolPolicy = Http1PoolPolicy()) {
        this(base, base.requests, Some(group))
        if (base.group.isSome()) { throw IllegalArgumentException("HTTP/1 admission group already bound") }
    }

    private init(base: Http1PoolPolicy, requests: ?HttpRequestPolicy, group: ?HttpAdmissionGroup) {
        maximumConnections = base.maximumConnections
        maximumConnectionsPerOrigin = base.maximumConnectionsPerOrigin
        maximumIdleConnections = base.maximumIdleConnections
        maximumWaiters = base.maximumWaiters
        idleTimeout = base.idleTimeout
        this.requests = requests
        this.group = group
    }

    public init(maximumConnections!: Int64 = 128, maximumConnectionsPerOrigin!: Int64 = 16,
        maximumIdleConnections!: Int64 = 32, maximumWaiters!: Int64 = 256,
        idleTimeout!: Duration = 90 * Duration.second) {
        if (maximumConnections < 1 || maximumConnections > 65536 || maximumConnectionsPerOrigin < 1 ||
            maximumConnectionsPerOrigin > maximumConnections || maximumIdleConnections < 0 ||
            maximumIdleConnections > maximumConnections || maximumWaiters < 0 || maximumWaiters > 65536 ||
            idleTimeout <= Duration.Zero) {
            throw IllegalArgumentException("HTTP/1 connection pool limits are invalid")
        }
        this.maximumConnections = maximumConnections
        this.maximumConnectionsPerOrigin = maximumConnectionsPerOrigin
        this.maximumIdleConnections = maximumIdleConnections
        this.maximumWaiters = maximumWaiters
        this.idleTimeout = idleTimeout
        requests = None
        group = None
    }
}

let Http1MaximumReuseAge = 600 * Duration.second

open class HttpPoolWaiter<Claim> {
    let origin: HttpOrigin
    let thread: Thread
    var granted: ?Claim = None
    var groupTicket: ?HttpAdmissionTicket = None

    func leaveGroup(): Unit {
        if (let Some(ticket) <- groupTicket) {
            ticket.leave()
            groupTicket = None
        }
    }

    init(origin: HttpOrigin) {
        this.origin = origin
        thread = Thread.currentThread
    }
}

class Http1PoolWaiter <: HttpPoolWaiter<Http1PoolAcquisition> {
    let requireFresh: Bool
    let epoch: HttpRequestEpoch

    prop resolverEpoch: HttpResolverEpoch { get() { epoch.dns } }

    init(origin: HttpOrigin, epoch: HttpRequestEpoch, requireFresh: Bool) {
        super(origin)
        this.epoch = epoch
        this.requireFresh = requireFresh
    }
}

private class HttpOriginAdmissionGroup<W> {
    let origin: HttpOrigin
    let waiters = ArrayList<W>()
    init(origin: HttpOrigin, waiter: W) { this.origin = origin; waiters.add(waiter) }

    // Compact in arrival order and remove only the already-moved tail.
    func prune(affected: (W) -> Bool): Int64 {
        let old = waiters.size
        var keep: Int64 = 0
        for (index in 0..old) {
            let waiter = waiters[index]
            if (!affected(waiter)) {
                if (keep != index) { waiters[keep] = waiter }
                keep++
            }
        }
        while (waiters.size > keep) { let _ = waiters.remove(at: waiters.size - 1) }
        old - keep
    }
}

/* The pool monitor owns this list. A waiter stays watched until its
 * notification scope detaches, even if it has left the scheduling queue. */
class HttpAdmissionQueue<W, Claim> where W <: HttpPoolWaiter<Claim> {
    private let origins = ArrayList<HttpOriginAdmissionGroup<W>>()
    private let watched = ArrayList<W>()
    private var queued: Int64 = 0

    func watchedCount(): Int64 { watched.size }
    func queuedCount(): Int64 { queued }
    func seal(): Unit {
        for (waiter in watched) { waiter.leaveGroup() }
        origins.clear()
        queued = 0
    }

    func sealMatching(affected: (W) -> Bool): Unit {
        // Eligibility changes now; notification ownership remains in
        // watched until each waiting scope exits.
        for (waiter in watched) {
            if (waiter.groupTicket.isSome() && affected(waiter)) { waiter.leaveGroup() }
        }
        var keep: Int64 = 0
        for (index in 0..origins.size) {
            let group = origins[index]
            queued -= group.prune(affected)
            if (!group.waiters.isEmpty()) {
                if (keep != index) { origins[keep] = group }
                keep++
            }
        }
        while (origins.size > keep) { let _ = origins.remove(at: origins.size - 1) }
    }

    func watch(waiter: W, group: ?HttpAdmissionGroup, options: IOOptions): Unit {
        beginWatch(waiter, group, options)
        var queuedHere = false
        try {
            enqueue(waiter)
            queuedHere = true
        } finally {
            if (!queuedHere) {
                watched.remove(at: watched.size - 1)
                waiter.leaveGroup()
            }
        }
    }

    func beginWatch(waiter: W, group: ?HttpAdmissionGroup, options: IOOptions): Unit {
        if (let Some(bound) <- group) { waiter.groupTicket = Some(bound.register(options)) }
        let previous = watched.size
        try { watched.add(waiter) }
        finally { if (watched.size == previous) { waiter.leaveGroup() } }
    }

    func enqueue(waiter: W): Unit {
        for (queue in origins) {
            if (queue.origin.sameOrigin(waiter.origin)) { queue.waiters.add(waiter); queued++; return }
        }
        origins.add(HttpOriginAdmissionGroup<W>(waiter.origin, waiter))
        queued++
    }

    func leaveQueue(waiter: W): Unit { removeQueued(waiter, rotate: false) }

    func currentThreadWaits(thread: Thread): Bool {
        for (waiter in watched) { if (waiter.thread.id == thread.id) { return true } }
        false
    }

    func firstEligible(eligible: (W) -> Bool): ?W {
        for (queue in origins) {
            let first = queue.waiters[0]
            if (eligible(first)) { return Some(first) }
        }
        None<W>
    }

    func hasQueuedOrigin(origin: HttpOrigin): Bool {
        origins.any({ queue => queue.origin.sameOrigin(origin) })
    }

    func grant(waiter: W, acquisition: Claim): Unit {
        waiter.granted = Some(acquisition)
        removeQueued(waiter, rotate: true)
    }

    func detach(waiter: W): Unit {
        removeQueued(waiter, rotate: false)
        for (index in 0..watched.size) {
            if (refEq(watched[index], waiter)) { watched.remove(at: index); return }
        }
    }

    private func removeQueued(waiter: W, rotate!: Bool): Unit {
        waiter.leaveGroup()
        for (i in 0..origins.size) {
            let queue = origins[i]
            if (!queue.origin.sameOrigin(waiter.origin)) { continue }
            for (j in 0..queue.waiters.size) {
                if (refEq(queue.waiters[j], waiter)) {
                    queue.waiters.remove(at: j)
                    queued--
                    if (queue.waiters.isEmpty()) { origins.remove(at: i) }
                    else if (rotate) {
                        for (k in i..(origins.size - 1)) { origins[k] = origins[k + 1] }
                        origins[origins.size - 1] = queue
                    }
                    return
                }
            }
            return
        }
    }
}
