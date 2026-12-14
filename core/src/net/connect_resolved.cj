package oros.net

import oros.io.{IOErrorKind, IOException, IOOptions}
import std.collection.ArrayList
import std.net.IPSocketAddress

/* Sequential by default. With `race`, a nonempty list is raced in the caller's
 * task scope and returns only the transferred TCP connection after the losers
 * retire. Both paths share one absolute TCP-stage budget across candidates. */
public func connectResolved(dialer: TcpDialer, endpoints: Array<IPSocketAddress>,
    options!: IOOptions = IOOptions(), timeouts!: NetworkTimeoutPolicy = NetworkTimeoutPolicy(),
    observer!: ?NetworkObserver = None, race!: ?TcpRacePolicy = None): TcpConnection {
    requireTcpCandidates(endpoints)
    connectTcpCandidates(dialer, endpoints, NetworkBudget(dialer.clock, options: options, policy: timeouts),
        observer, race, None)
}

func requireTcpCandidates(endpoints: Array<IPSocketAddress>): Unit {
    if (endpoints.isEmpty()) { throw IOException(IOErrorKind.Other, "No address to connect", transferred: 0) }
}

func connectTcpCandidates(dialer: TcpDialer, endpoints: Array<IPSocketAddress>, parent: NetworkBudget,
    observer: ?NetworkObserver, race: ?TcpRacePolicy, retirement: ?TcpDialRetirement): TcpConnection {
    if (let Some(policy) <- race) {
        let plan = buildAttemptPlan(endpoints, limit: policy.maximumAttempts, attemptDelay: policy.attemptDelay)
        return raceResolved(dialer, plan, parent, observer, retirement).connection
    }
    let clock = dialer.clock
    let budget = parent.forStage(NetworkStage.TcpConnect)
    let tcp = budget.options
    var earlier: ?ArrayList<Exception> = None
    var index: Int64 = 0
    while (true) {
        try {
            tcp.checkActive(clock)
            if (let Some(sink) <- observer) {
                let endpoint = endpoints[index]
                let (connection, attempt) = observeNetworkCall(sink, Some(index + 1), clock, budget,
                    { => dialer.connect(endpoint, options: tcp) })
                sink.report(NetworkEventKind.TcpConnected, NetworkEventOutcome.Succeeded, attempt, clock)
                return connection
            }
            return dialer.connect(endpoints[index], options: tcp)
        } catch (error: IOException) {
            index++
            if (index == endpoints.size || error.kind == IOErrorKind.Cancelled ||
                error.kind == IOErrorKind.TimedOut || error.kind == IOErrorKind.Closed) {
                if (let Some(failures) <- earlier) {
                    let causes = Array<Exception>(failures.size + 1, { i => if (i == 0) { error } else { failures[i - 1] } })
                    if (let Some(classified) <- (error as NetworkIOException)) {
                        throw NetworkIOException((classified.phase, classified.code), error.kind, error.transferred,
                            classified.endpoints, nativeStatus: error.nativeStatus, causes: causes)
                    }
                    throw IOException(error.kind, error.transferred, nativeStatus: error.nativeStatus, causes: causes)
                }
                throw error
            }
            if (earlier.isNone()) { earlier = Some(ArrayList<Exception>()) }
            earlier.getOrThrow().add(error)
        }
    }
    throw IllegalStateException("Unreachable address selection state")
}
