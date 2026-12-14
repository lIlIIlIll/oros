package oros_race_loopback

import oros.bytes.ByteView
import oros.io.{IOOptions, readExactDirect, writeAllDirect}
import oros.net.{NetworkEvent, NetworkEventBuffer, NetworkEventKind, NetworkEventOutcome, NetworkObserver,
    Resolver, TcpConnector, TcpRacePolicy}
import oros.testing.ManualClock
import oros.time.Clock
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.net.IPSocketAddress

private class SkippedPeerPlan <: Resolver {
    private let time: Clock
    private let endpoints: Array<IPSocketAddress>
    init(clock: Clock, first: UInt16, alternate: UInt16) {
        time = clock
        endpoints = [IPSocketAddress("::1", first), IPSocketAddress("127.0.0.1", alternate)]
    }
    public prop clock: Clock { get() { time } }
    public func resolve(host: String, port: UInt16, options!: IOOptions = IOOptions()): Array<IPSocketAddress> {
        endpoints
    }
}

func qualifySkippedDial(v6: UInt16, v4: UInt16): Unit {
    // Native connects are real; the manual clock never releases the delay.
    let clock = ManualClock()
    let streams = LinuxStreamEngine(clock: clock)
    try {
        let network = LinuxNetworkEngine(streams: streams)
        try {
            let events = NetworkEventBuffer()
            let connector = TcpConnector(network, resolver: Some<Resolver>(SkippedPeerPlan(clock, v6, v4)),
                observer: Some(NetworkObserver(events)), race: Some(TcpRacePolicy(attemptDelay: Duration.second)))
            let winner = connector.connect("race.example.test", v6)
            let endpoint = winner.views.direct
            try {
                if (winner.remoteAddress != IPSocketAddress("::1", v6)) {
                    throw IllegalStateException("wrong candidate transferred")
                }
                requireSkippedObservation(events.drain())
                writeAllDirect(endpoint.writer.getOrThrow(), ByteView([0u8, 0xf1u8, 77u8]))
                let response = Array<Byte>(3, repeat: 0)
                readExactDirect(endpoint.reader.getOrThrow(), response)
                if (response != [77u8, 0xf1u8, 0u8]) { throw IllegalStateException("wrong IPv6 peer response") }
            } finally { endpoint.close() }
        } finally { network.shutdown() }
    } finally { streams.shutdown() }
}

private func requireSkippedObservation(events: Array<NetworkEvent>): Unit {
    if (events.size != 6) { throw IllegalStateException("unexpected number of DNS or TCP observations") }
    let started = events[2]
    let ended = events[3]
    let skipped = events[4]
    let transferred = events[5]
    match ((started.kind, ended.kind, skipped.kind, skipped.outcome, transferred.kind)) {
        case (ConnectAttemptStarted, ConnectAttemptCompleted, ConnectAttemptCompleted, NotExecuted, TcpConnected) => ()
        case _ => throw IllegalStateException("candidate did not publish one explicit skip before transfer")
    }
    if (started.connectionAttemptIndex != Some(1) || skipped.connectionAttemptIndex != Some(2) ||
        skipped.attemptId == started.attemptId || ended.attemptId != started.attemptId ||
        transferred.attemptId != started.attemptId || transferred.connectionId.isNone()) {
        throw IllegalStateException("skip and transfer lost physical route correlation")
    }
    for (event in events) {
        if (event.connectionId != transferred.connectionId) { throw IllegalStateException("route identity changed") }
    }
}
