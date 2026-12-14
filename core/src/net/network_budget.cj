package oros.net

import oros.io.IOOptions
import oros.time.Clock

/* Adapted from Wirestack src/{operation_context,deadline}.cj at
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0).
 * Network stages own policy and attribution only. The endpoint's clock,
 * cancellation and inherited stop remain the authority for the actual I/O. */
public enum NetworkStage {
    | RequestAdmission | ConnectionPool | Dns | TcpConnect | ProxyConnect
    | TlsHandshake | RequestWrite | ResponseHeaders | BodyReadIdle | StreamReadIdle
}

public struct NetworkTimeoutPolicy {
    private let requestAdmission: ?Duration
    private let connectionPool: ?Duration
    private let dns: ?Duration
    private let tcpConnect: ?Duration
    private let proxyConnect: ?Duration
    private let tlsHandshake: ?Duration
    private let requestWrite: ?Duration
    private let responseHeaders: ?Duration
    private let bodyReadIdle: ?Duration
    private let streamReadIdle: ?Duration

    public init(requestAdmission!: ?Duration = None, connectionPool!: ?Duration = None,
        dns!: ?Duration = None, tcpConnect!: ?Duration = None, proxyConnect!: ?Duration = None,
        tlsHandshake!: ?Duration = None, requestWrite!: ?Duration = None, responseHeaders!: ?Duration = None,
        bodyReadIdle!: ?Duration = None, streamReadIdle!: ?Duration = None) {
        this.requestAdmission = positiveCap(requestAdmission)
        this.connectionPool = positiveCap(connectionPool)
        this.dns = positiveCap(dns)
        this.tcpConnect = positiveCap(tcpConnect)
        this.proxyConnect = positiveCap(proxyConnect)
        this.tlsHandshake = positiveCap(tlsHandshake)
        this.requestWrite = positiveCap(requestWrite)
        this.responseHeaders = positiveCap(responseHeaders)
        this.bodyReadIdle = positiveCap(bodyReadIdle)
        this.streamReadIdle = positiveCap(streamReadIdle)
    }

    public func cap(stage: NetworkStage): ?Duration {
        match (stage) {
            case RequestAdmission => requestAdmission
            case ConnectionPool => connectionPool
            case Dns => dns
            case TcpConnect => tcpConnect
            case ProxyConnect => proxyConnect
            case TlsHandshake => tlsHandshake
            case RequestWrite => requestWrite
            case ResponseHeaders => responseHeaders
            case BodyReadIdle => bodyReadIdle
            case StreamReadIdle => streamReadIdle
        }
    }
}

private func positiveCap(cap: ?Duration): ?Duration {
    if (let Some(value) <- cap) {
        if (value <= Duration.Zero) { throw IllegalArgumentException("Network stage caps must be positive") }
    }
    cap
}

/* Only a strict reduction transfers ownership of the deadline to this stage.
 * Derive sibling stages from the root; derive sub-waits from their stage.
 * No alarm, worker, or new cancellation source is created here. */
public struct NetworkBudget {
    public let options: IOOptions
    public let deadlineStage: ?NetworkStage
    private let clock: Clock
    private let policy: NetworkTimeoutPolicy

    public init(clock: Clock, options!: IOOptions = IOOptions(), policy!: NetworkTimeoutPolicy = NetworkTimeoutPolicy()) {
        options.checkClock(clock)
        this.clock = clock
        this.options = options
        this.policy = policy
        this.deadlineStage = None
    }

    private init(parent: NetworkBudget, options: IOOptions, owner: NetworkStage) {
        this.clock = parent.clock
        this.options = options
        this.policy = parent.policy
        this.deadlineStage = Some(owner)
    }

    func trackingDeadline(): NetworkBudget {
        let tracked = options.trackingDeadline()
        if (let Some(owner) <- deadlineStage) {
            return NetworkBudget(this, tracked, owner)
        }
        NetworkBudget(clock, options: tracked, policy: policy)
    }

    public func forStage(stage: NetworkStage): NetworkBudget {
        if (let Some(duration) <- policy.cap(stage)) {
            let child = options.withTimeout(duration, clock)
            if (child.deadline == options.deadline) { return this }
            return NetworkBudget(this, child, stage)
        }
        this
    }
}
