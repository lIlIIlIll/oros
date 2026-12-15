/* Physical limits and the public observation of a shared HTTP/2 pool. */

package oros.http

public class Http2PoolPolicy {
    public let maximumConnections: Int64
    public let maximumConnectionsPerOrigin: Int64
    public let maximumWaiters: Int64
    public let idleTimeout: Duration
    public let connectionLifetime: Duration
    public let outboundLimits: Http2OutboundLimits

    public init(maximumConnections!: Int64 = 128, maximumConnectionsPerOrigin!: Int64 = 16,
        maximumWaiters!: Int64 = 256, idleTimeout!: Duration = 90 * Duration.second,
        connectionLifetime!: Duration = 600 * Duration.second,
        outboundLimits!: Http2OutboundLimits = Http2OutboundLimits()) {
        if (maximumConnections < 1 || maximumConnections > 65536 || maximumConnectionsPerOrigin < 1 ||
            maximumConnectionsPerOrigin > maximumConnections || maximumWaiters < 0 || maximumWaiters > 65536 ||
            idleTimeout <= Duration.Zero || connectionLifetime <= Duration.Zero) {
            throw IllegalArgumentException("Invalid HTTP/2 pool limits")
        }
        this.maximumConnections = maximumConnections
        this.maximumConnectionsPerOrigin = maximumConnectionsPerOrigin
        this.maximumWaiters = maximumWaiters
        this.idleTimeout = idleTimeout
        this.connectionLifetime = connectionLifetime
        this.outboundLimits = outboundLimits
    }
}

public struct Http2PoolSnapshot {
    public let connecting: Int64
    public let reusable: Int64
    public let draining: Int64
    public let quarantined: Int64
    public let streamLeases: Int64
    public let availableStreams: Int64
    public let waiting: Int64

    init(connecting: Int64, reusable: Int64, draining: Int64, quarantined: Int64,
        streamLeases: Int64, availableStreams: Int64, waiting: Int64) {
        this.connecting = connecting
        this.reusable = reusable
        this.draining = draining
        this.quarantined = quarantined
        this.streamLeases = streamLeases
        this.availableStreams = availableStreams
        this.waiting = waiting
    }
}
