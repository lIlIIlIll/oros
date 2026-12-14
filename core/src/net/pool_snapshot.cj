/* Adapted from Wirestack src/network_pool_snapshot.cj at
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0). */
package oros.net

import oros.time.MonotonicInstant

/** Owner-local counts, without endpoints, headers or connection identifiers.
 * Draining can overlap leased or connecting counts: admission has stopped
 * but that connection or reservation has not yet physically retired. */
public struct NetworkConnectionPoolSnapshot {
    public let leasedConnections: Int64
    public let idleConnections: Int64
    public let connectingConnections: Int64
    public let queuedRequests: Int64
    public let activeStreams: Int64
    public let reservedStreams: Int64
    public let drainingConnections: Int64
    public let sampledAt: MonotonicInstant

    public init(sampledAt: MonotonicInstant, leasedConnections!: Int64 = 0, idleConnections!: Int64 = 0,
        connectingConnections!: Int64 = 0, queuedRequests!: Int64 = 0, activeStreams!: Int64 = 0,
        reservedStreams!: Int64 = 0, drainingConnections!: Int64 = 0) {
        if (leasedConnections < 0 || idleConnections < 0 || connectingConnections < 0 || queuedRequests < 0 ||
            activeStreams < 0 || reservedStreams < 0 || drainingConnections < 0) {
            throw IllegalArgumentException("Network connection pool snapshot counts must not be negative")
        }
        this.sampledAt = sampledAt
        this.leasedConnections = leasedConnections
        this.idleConnections = idleConnections
        this.connectingConnections = connectingConnections
        this.queuedRequests = queuedRequests
        this.activeStreams = activeStreams
        this.reservedStreams = reservedStreams
        this.drainingConnections = drainingConnections
    }

    /** Sum distinct owners in the same clock domain. The resulting instant
     * is the later sample, not an atomic observation of both owners. */
    public func combinedWith(other: NetworkConnectionPoolSnapshot): NetworkConnectionPoolSnapshot {
        let latest = if (other.sampledAt - sampledAt > Duration.Zero) { other.sampledAt } else { sampledAt }
        NetworkConnectionPoolSnapshot(latest, leasedConnections: leasedConnections + other.leasedConnections,
            idleConnections: idleConnections + other.idleConnections,
            connectingConnections: connectingConnections + other.connectingConnections,
            queuedRequests: queuedRequests + other.queuedRequests, activeStreams: activeStreams + other.activeStreams,
            reservedStreams: reservedStreams + other.reservedStreams,
            drainingConnections: drainingConnections + other.drainingConnections)
    }
}
