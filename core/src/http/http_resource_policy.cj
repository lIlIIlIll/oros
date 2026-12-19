package oros.http

import oros.time.MonotonicInstant

/** Simultaneous slot limits. A reservation consumes capacity before activation. */
public struct HttpResourceCaps {
    public let total: Int64
    public let perOrigin: Int64
    public let perRoute: Int64

    /** Requires 1 <= perRoute <= perOrigin <= total <= 65536. */
    public init(total: Int64, perOrigin: Int64, perRoute: Int64) {
        if (perRoute < 1 || perRoute > perOrigin || perOrigin > total || total > 65536) {
            throw IllegalArgumentException("Invalid HTTP resource caps")
        }
        this.total = total
        this.perOrigin = perOrigin
        this.perRoute = perRoute
    }
}

/** Shared limits on client pool slots, complete requests and locally opened HTTP/2 streams.
 * The owner bound counts nonempty (origin, selected proxy) rows, not pending waiters. */
public class HttpResourcePolicy {
    public let connections: HttpResourceCaps
    public let requests: HttpResourceCaps
    public let streams: HttpResourceCaps
    public let maximumOwners: Int64

    /** Throws IllegalArgumentException for an owner limit outside 1..65536. */
    public init(connections: HttpResourceCaps, requests: HttpResourceCaps, streams: HttpResourceCaps,
        maximumOwners: Int64) {
        if (maximumOwners < 1 || maximumOwners > 65536) {
            throw IllegalArgumentException("Invalid HTTP resource owner limit")
        }
        this.connections = connections
        this.requests = requests
        this.streams = streams
        this.maximumOwners = maximumOwners
    }

    func caps(kind: HttpResourceKind): HttpResourceCaps {
        match (kind) {
            case Connection => connections
            case HttpResourceKind.Request => requests
            case Stream => streams
        }
    }
}

/** Immutable counts at one level. Each high water includes reservations. */
public struct HttpResourceCounts {
    public let reservedConnections: Int64
    public let activeConnections: Int64
    public let activeRequests: Int64
    public let reservedStreams: Int64
    public let activeStreams: Int64
    public let highWaterConnections: Int64
    public let highWaterRequests: Int64
    public let highWaterStreams: Int64

    init(row: HttpResourceRow) {
        reservedConnections = row.connections - row.liveConnections
        activeConnections = row.liveConnections
        activeRequests = row.requests
        reservedStreams = row.streams - row.liveStreams
        activeStreams = row.liveStreams
        highWaterConnections = row.peakConnections
        highWaterRequests = row.peakRequests
        highWaterStreams = row.peakStreams
    }
}

/** Canonical scheme, host and effective port, without a request target. */
public struct HttpOriginUsage {
    public let origin: String
    public let counts: HttpResourceCounts

    init(key: HttpOriginKey, row: HttpResourceRow) {
        origin = canonicalMeterOrigin(key)
        counts = HttpResourceCounts(row)
    }
}

/** Per-origin route usage. None means direct; proxy is the endpoint identity, never credentials. */
public struct HttpRouteUsage {
    public let origin: String
    public let proxy: ?String
    public let counts: HttpResourceCounts

    init(key: HttpResourceKey, row: HttpResourceRow) {
        origin = canonicalMeterOrigin(key.origin)
        proxy = key.proxy
        counts = HttpResourceCounts(row)
    }
}

private func canonicalMeterOrigin(key: HttpOriginKey): String {
    let scheme = if (key.secure) { "https" } else { "http" }
    "${scheme}://${key.host}:${key.port}"
}

/** Atomic group snapshot. Arrays are caller-owned, unordered and independent of the pool.
 * Treat origin and proxy identities as sensitive. Row peaks expire with the row. */
public struct HttpResourceSnapshot {
    public let sampledAt: MonotonicInstant
    public let isSealed: Bool
    public let waiting: Int64
    public let total: HttpResourceCounts
    public let origins: Array<HttpOriginUsage>
    public let routes: Array<HttpRouteUsage>

    init(at: MonotonicInstant, state: HttpAdmissionSnapshot, total: HttpResourceCounts,
        origins: Array<HttpOriginUsage>, routes: Array<HttpRouteUsage>) {
        sampledAt = at
        isSealed = state.isSealed
        waiting = state.waiting
        this.total = total
        this.origins = origins
        this.routes = routes
    }
}
