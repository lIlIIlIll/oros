package oros_https_loopback_example

import oros.io.IOOptions
import oros.net.{NetworkEventBuffer, NetworkEventKind, NetworkEventOutcome, NetworkObserver, NetworkTraceContext,
    TcpConnection, TcpDialer}
import oros.time.Clock
import oros_linux.net.LinuxNetworkEngine
import std.net.IPSocketAddress
import std.sync.Monitor

/* The dialer holds both results until native connect succeeded on both addresses.
 * It owns each resource until it returns it to the production race coordinator. */
class RacingRouteDialer <: TcpDialer {
    private let host: LinuxNetworkEngine
    private var started = 0
    private let gate = Monitor()
    private var established = 0
    private let observations = NetworkEventBuffer()
    let observer: NetworkObserver

    init(host: LinuxNetworkEngine) {
        this.host = host
        observer = NetworkObserver(observations, trace: Some(NetworkTraceContext("route-race")), requestId: Some(41))
    }
    func checkBothAttempts(): Unit {
        synchronized(gate) {
            if (started != 2 || established != 2) { throw IllegalStateException("expected exactly two successful native dials") }
        }
        checkTransferObservation()
    }
    public prop clock: Clock { get() { host.clock } }

    private func checkTransferObservation(): Unit {
        let events = observations.drain()
        if (events.size != 7 || !match ((events[0].kind, events[1].kind, events[6].kind, events[6].outcome)) {
            case (NetworkEventKind.DnsStarted, NetworkEventKind.DnsCompleted, NetworkEventKind.TcpConnected,
                NetworkEventOutcome.Succeeded) => true
            case _ => false
        }) { throw IllegalStateException("expected one DNS query and one transferred connection for the two real dials") }
        let winner = events[6]
        if (winner.connectionId.isNone() || winner.connectionId == winner.attemptId) {
            throw IllegalStateException("the route was not correlated independently of its winning candidate")
        }
        for (event in events) {
            if (event.connectionId != winner.connectionId || event.requestId != Some(41) ||
                event.trace.getOrThrow().traceId != "route-race") {
                throw IllegalStateException("the real route lost its correlation across DNS, dialing and transfer")
            }
        }
        for (i in 4..6) {
            if (let NetworkEventKind.ConnectAttemptCompleted <- events[i].kind &&
                events[i].attemptId == winner.attemptId && events[i].connectionAttemptIndex == winner.connectionAttemptIndex) {
                return
            }
        }
        throw IllegalStateException("the transferred connection does not identify one successful attempt")
    }

    public func connect(peer: IPSocketAddress, options!: IOOptions): TcpConnection {
        synchronized(gate) {
            started++
            if (started > 2) { throw IllegalStateException("HTTP assembly began another TCP dial after the race") }
        }
        let owned = host.connect(peer, options: options)
        var transferred = false
        try {
            options.withStopNotifications(clock, { => synchronized(gate) { gate.notifyAll() } }, { =>
                synchronized(gate) {
                    established++; gate.notifyAll()
                    while (established < 2) { options.checkActive(clock); gate.wait() }
                }
            })
            transferred = true
            owned
        } finally { if (!transferred) { owned.views.direct.abort() } }
    }
}
