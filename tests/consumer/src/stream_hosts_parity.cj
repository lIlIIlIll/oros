/* Wirestack d496a242 src/net/dns_resolver_test.cj (Apache-2.0).
 * Retain the observer's attempt-start clock transition, without pulling a
 * system resolver or an implicit hosts policy into the connection factory. */
package oros_consumer

import oros.bytes.ByteView
import oros.io.{IOErrorKind, IOOptions, readExactDirect, writeAllDirect}
import oros.net.{ConnectRaceFailure, DnsHostsFile, DnsNamePolicy, HostsFileResolver, NetworkEvent, NetworkEventKind,
    NetworkEventSink, NetworkObserver, NetworkPhase, TcpConnection, TcpConnector, TcpRacePolicy}
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.env.getVariable
import std.fs.{Directory, File, removeIfExists}
import std.net.IPSocketAddress
import std.sync.AtomicInt64

private class HostsDialEvents <: NetworkEventSink {
    HostsDialEvents(private let clock: ManualClock) {}
    let resolutions = AtomicInt64(0)
    let attempts = AtomicInt64(0)

    public func emit(event: NetworkEvent): Unit {
        match (event.kind) {
            case NetworkEventKind.DnsCompleted => resolutions.fetchAdd(1); ()
            case NetworkEventKind.ConnectAttemptStarted =>
                if (let Some(NetworkPhase.TcpConnect) <- event.phase && attempts.fetchAdd(1) == 0) {
                    clock.advance()
                }
            case _ => ()
        }
    }
}

func verifyHostsDial(clock: ManualClock): Unit {
    let directory = Directory.createTemp(getVariable("TMPDIR").getOrThrow())
    try {
        let path = directory.toString() + "/hosts"
        File.writeTo(path, "127.0.0.1 native-connect.test\n192.0.2.1 service\n".toArray())
        let hosts = HostsFileResolver(DnsHostsFile.load(path: path), clock: clock)
        File.writeTo(path, "198.51.100.2 service\n".toArray())
        let newer = HostsFileResolver(DnsHostsFile.load(path: path), clock: clock)
        for (afterInvalid in [false, true]) {
            if (afterInvalid) {
                expectIllegalArgument({ => let _ = DnsNamePolicy(ndots: -1) }, "negative ndots")
            }
            require(hosts.resolve("service", 80u16, options: IOOptions()) == [IPSocketAddress("192.0.2.1", 80u16)] &&
                newer.resolve("service", 80u16, options: IOOptions()) == [IPSocketAddress("198.51.100.2", 80u16)],
                "policy validation or a file edit changed an existing hosts generation")
        }
        let streams = LinuxStreamEngine(clock: clock)
        try {
            let net = LinuxNetworkEngine(streams: streams)
            try { dialHostsGeneration(net, hosts, clock) } finally { net.shutdown() }
        } finally { streams.shutdown() }
    } finally { let _ = removeIfExists(directory, recursive: true) }
}

private func dialHostsGeneration(net: LinuxNetworkEngine, hosts: HostsFileResolver, clock: ManualClock): Unit {
    let listener = net.listen(IPSocketAddress("127.0.0.1", 0), backlog: 2)
    try {
        let events = HostsDialEvents(clock)
        let connect = TcpConnector(net, resolver: Some(hosts), observer: Some(NetworkObserver(events)),
            race: Some(TcpRacePolicy(attemptDelay: Duration.Zero)))
        let port = listener.localAddress.port
        let due = clock.now() + Duration.second
        try {
            connect.connect("native-connect.test", port, options: IOOptions(deadline: Some(due))).views.direct.abort()
            throw IllegalStateException("expired TCP dial published a connection")
        } catch (failure: ConnectRaceFailure) {
            let records = failure.attempts
            require(failure.kind == IOErrorKind.TimedOut && failure.transferred == 0 &&
                !failure.allCandidatesFailed && records.size == 1 && records[0].candidate.endpoint == listener.localAddress,
                "deadline lost its TCP attempt or was attributed to resolution")
        }
        require(events.resolutions.load() == 1 && events.attempts.load() == 1, "wrong expired dial stage")
        let options = IOOptions(deadline: Some(clock.now() + 6 * Duration.second))
        let client = connect.connect("native-connect.test", port, options: options)
        try {
            let server = listener.accept(options: options)
            try {
                require(client.remoteAddress == listener.localAddress && client.localAddress == server.remoteAddress &&
                    server.localAddress == client.remoteAddress, "expired dial leaked into the backlog")
                exchangeHostsBytes(client, server, options)
            } finally { server.views.direct.close() }
        } finally { client.views.direct.close() }
        require(client.remoteAddress == listener.localAddress && events.resolutions.load() == 2 &&
            events.attempts.load() == 2, "dial changed endpoint identity or retried")
        println("[wire] hosts=old,new,stable expired=TimedOut(0) dns=2 attempts=2 transfer=3,2 endpoints=stable")
    } finally { listener.close() }
}

private func exchangeHostsBytes(client: TcpConnection, server: TcpConnection, options: IOOptions): Unit {
    let request = [0x10u8, 0x20u8, 0x30u8]
    let response = [0xa0u8, 0xb0u8]
    let received = Array<Byte>(3, repeat: 0)
    let answer = Array<Byte>(2, repeat: 0)
    writeAllDirect(client.views.direct.writer.getOrThrow(), ByteView(request), options: options)
    readExactDirect(server.views.direct.reader.getOrThrow(), received, options: options)
    writeAllDirect(server.views.direct.writer.getOrThrow(), ByteView(response), options: options)
    readExactDirect(client.views.direct.reader.getOrThrow(), answer, options: options)
    require(request == received && response == answer, "hosts connection delivered the wrong bytes")
}
