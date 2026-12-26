package oros.net

import oros.concurrent.CancellationToken
import oros.io.{ClockedIO, IOErrorKind, IOException, IOOptions}
import oros.time.Clock
import std.net.IPSocketAddress

/**
 * Resolves and connects through one explicit TCP route. DNS and TCP use their
 * own stage caps under the same caller budget. Only a transferred connection
 * is returned. Racing and the selected dialer may require a caller task scope.
 */
public class TcpConnector <: ClockedIO {
    private let dialer: TcpDialer
    private let resolver: ?Resolver
    private let timeouts: NetworkTimeoutPolicy
    private let observer: ?NetworkObserver
    private let race: ?TcpRacePolicy

    public init(dialer: TcpDialer, resolver!: ?Resolver = None,
        timeouts!: NetworkTimeoutPolicy = NetworkTimeoutPolicy(), observer!: ?NetworkObserver = None,
        race!: ?TcpRacePolicy = None) {
        this.dialer = dialer
        this.resolver = resolver
        this.timeouts = timeouts
        this.observer = observer
        this.race = race
    }

    public prop clock: Clock { get() { dialer.clock } }

    /** Returns a new route with only its resolver replaced. Existing route
     * users keep their resolver, dialer, budget, race policy and observer. */
    public func withResolver(replacement: Resolver): TcpConnector {
        TcpConnector(dialer, resolver: Some(replacement), timeouts: timeouts, observer: observer, race: race)
    }

    /** Keep this route's resolver and policy, but deny TCP dispatch once this
     * original owner token is requested. This does not wake a pending DNS
     * lookup or stop an already dispatched dial; the owner does that via
     * `IOOptions` and joins those operations normally. A stopped candidate
     * records Cancelled(0) in the same sequential or racing result. */
    public func withDialCancellation(stop: CancellationToken): TcpConnector {
        TcpConnector(DispatchCheckedDialer(dialer, stop), resolver: resolver, timeouts: timeouts,
            observer: observer, race: race)
    }

    /** Resolves a hostname using the selected resolver, or dials a numeric address directly. */
    public func connect(host: String, port: UInt16, options!: IOOptions = IOOptions()): TcpConnection {
        open(host, port, options, None)
    }

    /** Associates a fresh one-opening retirement witness with a TCP race.
     * Inspect it only after this call has returned or thrown. */
    public func connect(host: String, port: UInt16, retirement: TcpDialRetirement,
        options!: IOOptions = IOOptions()): TcpConnection {
        open(host, port, options, Some(retirement))
    }

    private func open(host: String, port: UInt16, options: IOOptions, retirement: ?TcpDialRetirement): TcpConnection {
        let clock = this.clock
        options.checkActive(clock)
        let diagnostics = observer.map { sink => sink.forConnection(clock) }
        let endpoints = resolveEndpoints(host, port, resolver, timeouts, options: options, observer: diagnostics)
        requireTcpCandidates(endpoints)
        connectTcpCandidates(dialer, endpoints, NetworkBudget(clock, options: options, policy: timeouts),
            diagnostics, race, retirement)
    }
}

// Both sequential and raced connect reach this boundary inside their observer call.
private class DispatchCheckedDialer <: TcpDialer {
    DispatchCheckedDialer(private let inner: TcpDialer, private let stop: CancellationToken) {}

    public prop clock: Clock { get() { inner.clock } }
    public func connect(peer: IPSocketAddress, options!: IOOptions): TcpConnection {
        if (stop.isCancellationRequested) { throw IOException(IOErrorKind.Cancelled, 0) }
        inner.connect(peer, options: options)
    }
}
