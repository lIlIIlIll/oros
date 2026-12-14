package oros_race_loopback

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.io.{IOOptions, readExactDirect, writeAllDirect}
import oros.net.{ConnectDisposition, NetworkEvent, NetworkEventBuffer, NetworkEventKind, NetworkEventOutcome,
    NetworkObserver, NetworkTraceContext, TcpConnection, TcpDialer, buildAttemptPlan, connectRacing}
import oros.time.Clock
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.convert.Parsable
import std.net.IPSocketAddress
import std.sync.Monitor

/* Both native connects finish before either result can be offered. */
private class PairedDialer <: TcpDialer {
    private let host: LinuxNetworkEngine
    private let gate = Monitor()
    private var ready: Int64 = 0
    init(host: LinuxNetworkEngine) { this.host = host }
    public prop clock: Clock { get() { host.clock } }
    public func connect(peer: IPSocketAddress, options!: IOOptions): TcpConnection {
        let connection = host.connect(peer, options: options)
        var transferred = false
        try {
            options.withStopNotifications(clock, { => synchronized(gate) { gate.notifyAll() } }, { =>
                synchronized(gate) {
                    ready++; gate.notifyAll()
                    while (ready != 2) { options.checkActive(clock); gate.wait() }
                }
            })
            transferred = true
            connection
        } finally { if (!transferred) { connection.views.direct.abort() } }
    }
}

private func requireTransferObservation(events: Array<NetworkEvent>, winner: Int64): Unit {
    if (events.size != 5) { throw IllegalStateException("expected two native attempts and one TCP transfer") }
    let transfer = events[4]
    if (let NetworkEventKind.TcpConnected <- transfer.kind && let NetworkEventOutcome.Succeeded <- transfer.outcome &&
        transfer.connectionAttemptIndex == Some(winner) && transfer.requestId == Some(17) &&
        transfer.trace.getOrThrow().traceId == "race" && transfer.connectionId == transfer.attemptId) {
        for (i in 2..4) {
            let completion = events[i]
            if (let NetworkEventKind.ConnectAttemptCompleted <- completion.kind &&
                let NetworkEventOutcome.Succeeded <- completion.outcome && completion.attemptId == transfer.attemptId &&
                completion.connectionAttemptIndex == Some(winner)) { return }
        }
    }
    throw IllegalStateException("TCP transfer is not correlated with its earlier winning attempt")
}

main(args: Array<String>): Int64 {
    if (args.size == 1 && args[0] == "--listener") { spawnScoped { qualifyListener() }.await(); return 0 }
    if (args.size == 2 && args[0] == "--dial-error") {
        spawnScoped { qualifyDialError(IPSocketAddress("127.0.0.1", UInt16.parse(args[1]))) }.await()
        return 0
    }
    if (args.size == 3 && args[0] == "--stream-error") {
        spawnScoped { qualifyStreamError(IPSocketAddress("127.0.0.1", UInt16.parse(args[1])), args[2]) }.await()
        return 0
    }
    if (args.size == 3 && args[0] == "--skipped") {
        spawnScoped { qualifySkippedDial(UInt16.parse(args[1]), UInt16.parse(args[2])) }.await()
        return 0
    }
    if (args.size == 4 && (args[0] == "--unix-connect" || args[0] == "--unix-refused" ||
        args[0] == "--unix-unrepresentable-peer") && (args[1] == "pathname" || args[1] == "abstract")) {
        spawnScoped { qualifyUnixDial(args[0], args[1], args[2], args[3]) }.await()
        return 0
    }
    if (args.size == 4 && args[0] == "--unix-listen" && (args[1] == "pathname" || args[1] == "abstract")) {
        spawnScoped { qualifyUnixListen(args[1], args[2], args[3]) }.await()
        return 0
    }
    if (args.size == 3 && args[0] == "--unix-listen-late") {
        spawnScoped { qualifyLateUnixListen(args[1], args[2]) }.await()
        return 0
    }
    if (args.size == 2 && args[0] == "--unix-listen-clock-shutdown") {
        spawnScoped { qualifyUnixListenClockShutdown(args[1]) }.await()
        return 0
    }
    if (args.size == 6 && args[0] == "--unix-datagram" && (args[1] == "pathname" || args[1] == "abstract")) {
        let witness = IPSocketAddress("127.0.0.1", UInt16.parse(args[5]))
        spawnScoped { qualifyUnixDatagram(args[1], args[2], args[3], args[4], witness) }.await()
        return 0
    }
    if (args.size == 3 && args[0] == "--unix-datagram-clock") {
        spawnScoped { qualifyUnixDatagramClock(args[1], args[2]) }.await()
        return 0
    }
    if (args.size == 2 && args[0] == "--tcp-live-dial") {
        let peer = IPSocketAddress("127.0.0.1", UInt16.parse(args[1]))
        spawnScoped { qualifyTcpLiveOptions(Some(peer)) }.await()
        return 0
    }
    if (args.size == 1 && args[0] == "--tcp-live-accept") {
        spawnScoped { qualifyTcpLiveOptions(None) }.await()
        return 0
    }
    if (args.size != 2) { return 2 }
    let endpoints = Array<IPSocketAddress>(2, { i => IPSocketAddress("127.0.0.1", UInt16.parse(args[i])) })
    spawnScoped {
        let streams = LinuxStreamEngine()
        try {
            let net = LinuxNetworkEngine(streams: streams)
            try {
                let options = IOOptions(deadline: Some(net.clock.now() + 6 * Duration.second))
                let events = NetworkEventBuffer()
                let observer = NetworkObserver(events, requestId: Some(17), trace: Some(NetworkTraceContext("race")))
                let plan = buildAttemptPlan(endpoints, attemptDelay: Duration.Zero)
                let raced = connectRacing(PairedDialer(net), plan, options: options, observer: Some(observer))
                let owned = raced.connection.views.direct
                try {
                    var winners = 0
                    var late = 0
                    for (attempt in raced.attempts) {
                        if (attempt.error.isSome() || attempt.startedAt.isNone()) { return 3 }
                        match (attempt.disposition) {
                            case ConnectDisposition.Winner => winners++
                            case ConnectDisposition.LateSuccess => late++
                            case _ => ()
                        }
                    }
                    if (winners != 1 || late != 1) { throw IllegalStateException("race reports do not identify both physical connections") }
                    requireTransferObservation(events.drain(), if (raced.connection.remoteAddress == endpoints[0]) { 1 } else { 2 })
                    let expected: Array<Byte> = [0u8, 0xf1u8, 77u8]
                    writeAllDirect(owned.writer.getOrThrow(), ByteView(expected), options: options)
                    let received = Array<Byte>(3, repeat: 0)
                    readExactDirect(owned.reader.getOrThrow(), received, options: options)
                    if (received != [77u8, 0xf1u8, 0u8]) { throw IllegalStateException("transferred TCP response differs") }
                } finally { owned.close() }
            } finally { net.shutdown() }
        } finally { streams.shutdown() }
        0
    }.await()
}
