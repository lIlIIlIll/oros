/*
 * Stable RFC 8305-style connection-candidate plan, adapted from Wirestack
 * `src/internal/connector/package.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-network.md).
 *
 * Changed for Oros: the plan is built from already-resolved Oros endpoints
 * (`IPSocketAddress`, which already carries family, address octets, an IPv6
 * zone and a port) instead of the upstream `IpAddress` plus a separate port;
 * the candidate count is bounded by an explicit positive limit and the output
 * is exactly the prefix of the complete interleaved sequence; duplicate removal
 * is one ordered pass. Family preference, alternation, family order and
 * `ordinal`/`familyOrdinal` numbering are unchanged. Building a plan neither
 * resolves a name nor dials, and the plan starts nothing.
 */
package oros.net

import std.collection.{ArrayList, HashSet}
import std.net.IPSocketAddress

/* One planned connection attempt: an endpoint plus its plan coordinates. */
public struct ConnectCandidate {
    /* The endpoint to dial, unchanged from what the resolver or caller gave. */
    public let endpoint: IPSocketAddress
    /* Position in the complete interleaved plan, from zero. */
    public let ordinal: Int64
    /* Position among the candidates of the same address family, from zero. */
    public let familyOrdinal: Int64

    /*
     * Package-internal so every candidate is produced by `buildAttemptPlan`;
     * a candidate always belongs to a validated, bounded plan.
     */
    internal init(endpoint: IPSocketAddress, ordinal: Int64, familyOrdinal: Int64) {
        this.endpoint = endpoint
        this.ordinal = ordinal
        this.familyOrdinal = familyOrdinal
    }
}

/*
 * An immutable, nonempty candidate sequence with the delay to apply between
 * scheduled attempts. The plan owns its candidates; `candidates` hands out a
 * defensive copy and no mutation reaches the stored plan.
 */
public struct AttemptPlan {
    /* Candidates emitted when the caller does not choose a smaller bound. */
    public static let DefaultLimit: Int64 = 32
    /* Hard upper bound a caller may request. */
    public static let MaximumLimit: Int64 = 64

    private let ownedCandidates: Array<ConnectCandidate>
    /* Non-negative delay between scheduled attempts; the plan does not sleep. */
    public let attemptDelay: Duration

    /*
     * Package-internal: the caller passes an array it built and does not
     * retain, so ownership is transferred without a second copy. Validation
     * still runs here, because this is the only stored-plan constructor.
     */
    internal init(candidates: Array<ConnectCandidate>, attemptDelay: Duration) {
        if (candidates.isEmpty()) {
            throw IllegalArgumentException("attempt plan requires at least one candidate")
        }
        if (candidates.size > AttemptPlan.MaximumLimit) {
            throw IllegalArgumentException(
                "attempt plan cannot hold more than ${AttemptPlan.MaximumLimit} candidates")
        }
        if (attemptDelay < Duration.Zero) {
            throw IllegalArgumentException("attemptDelay must be non-negative")
        }
        this.ownedCandidates = candidates
        this.attemptDelay = attemptDelay
    }

    /* Defensive copy; mutating it cannot change the plan. */
    public prop candidates: Array<ConnectCandidate> {
        get() { ownedCandidates.clone() }
    }
}

/** Explicit RFC 8305-style selection for an already resolved destination.
 * `maximumAttempts` caps the deduplicated, family-interleaved candidate sequence,
 * not the number of concurrent calls. A zero delay allows immediate starts. */
public struct TcpRacePolicy {
    public let attemptDelay: Duration
    public let maximumAttempts: Int64

    public init(attemptDelay!: Duration = 250 * Duration.millisecond, maximumAttempts!: Int64 = AttemptPlan.DefaultLimit) {
        checkAttemptPlanBounds(maximumAttempts, attemptDelay)
        this.attemptDelay = attemptDelay
        this.maximumAttempts = maximumAttempts
    }
}

private func checkAttemptPlanBounds(limit: Int64, delay: Duration): Unit {
    if (limit <= 0 || limit > AttemptPlan.MaximumLimit) {
        throw IllegalArgumentException("attempt plan limit must be between 1 and ${AttemptPlan.MaximumLimit}")
    }
    if (delay < Duration.Zero) { throw IllegalArgumentException("attemptDelay must be non-negative") }
}

/*
 * Builds the stable interleaving plan from resolved endpoints.
 *
 * Exact duplicate endpoints are removed in first-occurrence order. Distinct
 * IPv6 zones are distinct endpoints. The family of the first unique endpoint is
 * tried first, then the other family; while both remain the plan alternates,
 * and once one family is exhausted the other continues in its original order.
 *
 * `limit` bounds the emitted candidates: the result is the first `limit` items
 * of that complete interleaved sequence, never the interleaving of a truncated
 * input, so a large leading run of one family cannot crowd out the other.
 */
public func buildAttemptPlan(endpoints: Array<IPSocketAddress>,
    limit!: Int64 = AttemptPlan.DefaultLimit,
    attemptDelay!: Duration = 250 * Duration.millisecond): AttemptPlan {
    if (endpoints.isEmpty()) {
        throw IllegalArgumentException("cannot build an attempt plan without endpoints")
    }
    checkAttemptPlanBounds(limit, attemptDelay)

    /*
     * One ordered pass with bounded storage: each family retains at most
     * `limit` unique endpoints, later entries of a full family are skipped, and
     * the pass stops once both families are full. Less than the full input is
     * retained because the emitted plan is at most `limit` candidates long, so
     * no candidate of the first `limit` interleaved positions can be lost: the
     * interleaving consumes at most `limit` entries of either family.
     */
    let seen = HashSet<IPSocketAddress>()
    let ipv4 = ArrayList<IPSocketAddress>()
    let ipv6 = ArrayList<IPSocketAddress>()
    for (endpoint in endpoints) {
        if (ipv4.size >= limit && ipv6.size >= limit) { break }
        let v6 = endpoint.isIPv6()
        if (if (v6) { ipv6.size >= limit } else { ipv4.size >= limit }) { continue }
        if (!seen.add(endpoint)) { continue }
        if (v6) { ipv6.add(endpoint) } else { ipv4.add(endpoint) }
    }

    let preferIpv6 = endpoints[0].isIPv6()
    let result = ArrayList<ConnectCandidate>()
    var v4Index: Int64 = 0
    var v6Index: Int64 = 0
    var chooseIpv6 = preferIpv6
    /*
     * Scanning stops at `limit`, which is the prefix of the complete
     * interleaving: the decision at each step only depends on the two indices,
     * not on how many candidates would follow.
     */
    while (result.size < limit && (v4Index < ipv4.size || v6Index < ipv6.size)) {
        let takeIpv6 = if (chooseIpv6) { v6Index < ipv6.size } else {
            if (v4Index < ipv4.size) { false } else { true }
        }
        if (takeIpv6) {
            result.add(ConnectCandidate(ipv6[v6Index], result.size, v6Index))
            v6Index++
        } else {
            result.add(ConnectCandidate(ipv4[v4Index], result.size, v4Index))
            v4Index++
        }
        chooseIpv6 = !chooseIpv6
    }
    AttemptPlan(result.toArray(), attemptDelay)
}
