/* Adapted from Wirestack d496a242, src/internal/resolver/resolver_observation_test.cj
 * and src/net/dns_observation_test.cj (Apache-2.0). Counts never confer ownership. */
package oros.net

import oros.time.{MonotonicInstant, SystemClock}
import std.sync.Mutex

private let identityGate = Mutex()
private var lastResolverId = 0i64

private func allocateResolverId(): Int64 {
    synchronized(identityGate) {
        if (lastResolverId == Int64.Max) { throw IllegalStateException("Resolver identity space exhausted") }
        lastResolverId++
        lastResolverId
    }
}

/** A point-in-time sample for one resolver. Active includes queued and running
 * work, and may include staging or completion awaiting retirement. Cache entries
 * count retained records, not necessarily unexpired answers. No host is retained. */
public struct ResolverResourceSnapshot {
    public let ownerId: Int64
    public let activeQueries: Int64
    public let queuedQueries: Int64
    public let runningWork: Int64
    public let cacheEntries: Int64
    public let rejectedQueries: Int64
    public let sampledAt: MonotonicInstant
    public let isLive: Bool

    init(source: ResolverObservation, active: Int64, queued: Int64, running: Int64, cached: Int64, live: Bool) {
        ownerId = source.identity
        activeQueries = active
        queuedQueries = queued
        runningWork = running
        cacheEntries = cached
        rejectedQueries = source.rejections
        sampledAt = source.time.now()
        isLive = live
    }
}

/** Provider-side observation source. Create one per resolver and serialize its
 * use with that resolver's admission lock. No worker, callbacks or I/O. */
public class ResolverObservation {
    let identity = allocateResolverId()
    let time = SystemClock()
    var rejections = 0i64

    public init() {}

    /** Count a capacity rejection, saturating rather than wrapping. */
    public func recordRejection(): Unit {
        if (rejections < Int64.Max) { rejections++ }
    }

    /** Sample under the owner's lock. Negative or inconsistent counts are invalid.
     * The provider must retain and replay its final non-live sample unchanged. */
    public func sample(active: Int64, queued: Int64, running: Int64, cached: Int64,
        live!: Bool = true): ResolverResourceSnapshot {
        if (queued < 0 || running < 0 || cached < 0 || active < queued || running > active - queued) {
            throw IllegalArgumentException("Inconsistent resolver resource counts")
        }
        ResolverResourceSnapshot(this, active, queued, running, cached, live)
    }
}
