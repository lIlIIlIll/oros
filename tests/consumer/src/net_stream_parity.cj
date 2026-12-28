/* Adapted from Wirestack src/net/m8_002_tcp_test.cj and
 * src/internal/transport_stdnet/stdnet_transport_test.cj at d496a242
 * (Apache-2.0). Exercise Linux streams, not a std.net fallback. */
package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.{EngineLimits, IOErrorKind, IOException, IOOptions, readExactDirect, writeAllDirect}
import oros.net.{NetworkEventBuffer, NetworkEventKind, NetworkEventOutcome, NetworkObserver, NetworkTraceContext,
    Resolver, TcpConnection, TcpConnector, TcpListenOptions, TcpListener, TcpListenerOptionName, TcpRacePolicy}
import oros.time.Clock
import oros_linux.{LinuxCombined, LinuxProbe, LinuxStreamEngine, linuxCombinedWithProbe}
import oros_linux.net.{LinuxNetworkEngine, armSubmittedReturnParkForQualification,
    awaitSubmittedReturnParkForQualification, releaseSubmittedReturnParkForQualification}
import std.net.IPSocketAddress

func linuxStreamParity(): Unit {
    spawnScoped { verifyTcpChunks() }.await()
    let manual = ManualClock()
    let streams = LinuxStreamEngine(clock: manual)
    try {
        let net = LinuxNetworkEngine(streams: streams, requestCapacity: 4)
        try {
            spawnScoped {
                parityBind(net, manual)
                parityAcceptStops(net, manual)
                parityCloseAccept(net)
                linuxSocketParity(net)
                let listener = net.listen(IPSocketAddress("127.0.0.1", 0), backlog: 4)
                try {
                    parityConcurrentAccept(net, listener)
                    withTcpPair(net, listener, parityTransfers)
                    withTcpPair(net, listener, parityRecordSlices)
                    parityObservedRace(net, listener)
                    withTcpPair(net, listener, { client, server => parityReadStops(client, server, manual) })
                    withTcpPair(net, listener, parityHalfClose)
                    for (abortive in [true, false]) {
                        withTcpPair(net, listener, { client, _ => parityTerminal(client, abortive) })
                    }
                } finally { listener.close() }
            }.await()
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
}

private func verifyTcpChunks(): Unit {
    // Enough for one 64 KiB payload plus its request, but not two request headers.
    let streams = LinuxStreamEngine(limits: EngineLimits(131072, 4, 2))
    try {
        for (bad in [Int64.Min, 0i64, 65537i64, Int64.Max]) {
            try {
                LinuxNetworkEngine(streams: streams, tcpMaxPayloadBytes: Some(bad)).shutdown()
                throw IllegalStateException("Invalid TCP payload size accepted")
            } catch (_: IllegalArgumentException) { () }
        }
        checkChunkPair(LinuxNetworkEngine(streams: streams, tcpMaxPayloadBytes: Some(1)), checkTinyChunk)
    } finally { streams.shutdown() }
    let probe = LinuxProbe()
    let combined = linuxCombinedWithProbe(EngineLimits(131072, 4, 2), 2048, 8192, probe: Some(probe))
    try {
        let net = LinuxNetworkEngine(combined: combined, tcpMaxPayloadBytes: Some(65536))
        checkChunkPair(net, { client, server => checkLargeChunk(client, server, probe) })
    } finally { combined.shutdown() }
    println("[parity] tcp-chunk=1,65536 invalid=4 duplex=ok quota=Busy(0) recovered=exact")
}

private func checkChunkPair(net: LinuxNetworkEngine, run: (TcpConnection, TcpConnection) -> Unit): Unit {
    try {
        let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
        try { withTcpPair(net, listener, run) } finally { listener.close() }
    } finally { net.shutdown() }
}

private func checkLargeChunk(client: TcpConnection, server: TcpConnection, probe: LinuxProbe): Unit {
    let tx = client.views.direct.writer.getOrThrow()
    let dst = Array<Byte>(65537, repeat: 99)
    let pending = client.views.async.reader.getOrThrow().read(dst, options: IOOptions())
    try {
        require(probe.submittedStreamBytes == 65536, "wrong TCP read submission size")
        expectIO(IOErrorKind.Busy, 0, { => tx.write(ByteView("x"), options: IOOptions()); () })
    } finally { pending.requestCancel() }
    expectIO(IOErrorKind.Cancelled, 0, { => pending.await(); () })
    require(dst[0] == 99, "cancelled read overwrote its destination")
    let source = Array<Byte>(65537, { i => UInt8(i % 251) })
    let sent = tx.write(ByteView(source), options: IOOptions())
    require(probe.submittedStreamBytes == 65536, "wrong TCP write submission size")
    require(sent > 0 && sent <= 65536, "write crossed the configured TCP limit")
    let target = Array<Byte>(sent + 2, repeat: 0xff)
    readExactDirect(server.views.direct.reader.getOrThrow(), target.slice(1, sent))
    require(target[0] == 255 && target[sent + 1] == 255 && target.slice(1, sent) == source.slice(0, sent),
        "large TCP prefix lost data or changed a guard")
}

private func checkTinyChunk(client: TcpConnection, server: TcpConnection): Unit {
    let dst = [0u8, 99u8]
    let read = client.views.async.reader.getOrThrow().read(dst, options: IOOptions())
    try {
        let sent = client.views.async.writer.getOrThrow().write(ByteView("ab"), options: IOOptions())
        require(sent.await() == 1, "async write did not respect the configured cap")
        let byte = [0u8]
        readExactDirect(server.views.direct.reader.getOrThrow(), byte)
        require(byte[0] == b'a', "wrong concurrent write prefix")
        require(server.views.direct.writer.getOrThrow().write(ByteView("xy"), options: IOOptions()) == 1,
            "accepted socket did not respect the configured cap")
        require(read.await() == 1 && dst == [b'x', 99u8], "reverse read lost its prefix or guard")
        writeAllDirect(server.views.direct.writer.getOrThrow(), ByteView("bc"))
        let input = client.views.direct.reader.getOrThrow()
        for (expected in [b'b', b'c']) {
            require(input.read(dst, options: IOOptions()) == 1 && dst == [expected, 99u8],
                "read consumed the next chunk or modified the guard")
        }
    } finally { read.requestCancel() }
}

private func withTcpPair(net: LinuxNetworkEngine, listener: TcpListener,
    run: (TcpConnection, TcpConnection) -> Unit): Unit {
    let client = net.connect(listener.localAddress, options: IOOptions())
    try {
        let server = listener.accept(options: IOOptions())
        try {
            require(listener.localAddress.port != 0 && client.remoteAddress == listener.localAddress &&
                server.localAddress == listener.localAddress && client.localAddress == server.remoteAddress,
                "accepted endpoints are not reciprocal")
            run(client, server)
        } finally { server.views.direct.abort() }
    } finally { client.views.direct.abort() }
}

private func parityTransfers(client: TcpConnection, server: TcpConnection): Unit {
    let tx = client.views.direct.writer.getOrThrow()
    let rx = client.views.direct.reader.getOrThrow()
    let peer = server.views.direct
    require(rx.read([], options: IOOptions()) == 0 && tx.write(ByteView.empty, options: IOOptions()) == 0,
        "empty I/O did not return zero")
    let request = [0u8, 0x7fu8, 0x80u8, 0xffu8, 0x31u8]
    writeAllDirect(tx, ByteView(request))
    let received = Array<Byte>(request.size, repeat: 0)
    readExactDirect(peer.reader.getOrThrow(), received)
    require(received == request, "wrong request bytes")
    let response = [0xa5u8, 0x5au8, 1u8]
    writeAllDirect(peer.writer.getOrThrow(), ByteView(response))
    let bytes = Array<Byte>(response.size, repeat: 0)
    readExactDirect(rx, bytes)
    require(bytes == response, "wrong response bytes")
    peer.close(options: IOOptions())
    require(rx.read(bytes, options: IOOptions()) == 0 && bytes == response, "peer FIN was not an empty EOF")
    println("[parity] empty=0,0 exact=5,3 peer=EOF endpoints=reciprocal")
}

// The Linux provider can admit only a prefix. Count the bytes that actually
// crossed the socket; a completed write is not a measurement of staging copies.
private func parityRecordSlices(client: TcpConnection, server: TcpConnection): Unit {
    let data = Array<Byte>(16384, { i => UInt8(i % 251) })
    let tx = client.views.direct.writer.getOrThrow()
    let rx = server.views.direct.reader.getOrThrow()
    let whole = ByteView(data)
    let sent = tx.write(whole, options: IOOptions())
    require(sent > 0 && sent < data.size, "expected a bounded first TCP write")
    writeAllDirect(tx, whole.slice(sent, data.size - sent))
    let received = Array<Byte>(data.size, repeat: 0)
    readExactDirect(rx, received)
    require(received == data, "short write lost part of a TLS-sized record")
    let reverse = server.views.direct.writer.getOrThrow()
    let input = client.views.direct.reader.getOrThrow()
    writeAllDirect(reverse, ByteView(received))
    let echo = Array<Byte>(data.size, repeat: 0)
    readExactDirect(input, echo)
    require(echo == data, "record echo differs")
    let padded = [91u8, 1u8, 2u8, 3u8, 92u8]
    writeAllDirect(tx, ByteView(padded).slice(1, 3))
    let target = [51u8, 0u8, 0u8, 0u8, 52u8]
    readExactDirect(rx, target.slice(1, 3))
    require(target == [51u8, 1u8, 2u8, 3u8, 52u8], "nonzero read offset lost its guards")
    writeAllDirect(reverse, ByteView(target).slice(1, 3))
    let result = [31u8, 0u8, 0u8, 0u8, 32u8]
    readExactDirect(input, result.slice(1, 3))
    require(result == [31u8, 1u8, 2u8, 3u8, 32u8], "subrange echo crossed a guard")
    println("[parity] record=16384 first=partial echo=exact subrange=1..4 guards=both")
}

private class ParityRoute <: Resolver {
    private let listener: TcpListener
    var queries = 0
    init(listener: TcpListener) { this.listener = listener }
    public prop clock: Clock { get() { listener.clock } }
    public func resolve(host: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        options.checkActive(clock)
        require(host == "loopback.test" && port == listener.localAddress.port, "unexpected static route")
        queries++
        [listener.localAddress]
    }
}

// The route carries observation; tracing is never a distinct stream I/O mode.
private func parityObservedRace(net: LinuxNetworkEngine, listener: TcpListener): Unit {
    let route = ParityRoute(listener)
    let events = NetworkEventBuffer()
    let sink = NetworkObserver(events, trace: Some(NetworkTraceContext("race")), requestId: Some(19))
    let connector = TcpConnector(net, resolver: Some<Resolver>(route), race: Some(TcpRacePolicy()), observer: Some(sink))
    let client = connector.connect("loopback.test", listener.localAddress.port)
    try {
        let server = listener.accept(options: IOOptions())
        try {
            let batch = events.drain()
            require(route.queries == 1 && batch.size == 5 && client.remoteAddress == listener.localAddress &&
                client.localAddress == server.remoteAddress, "single candidate did not win exactly once")
            require(match ((batch[2].kind, batch[3].kind, batch[3].outcome, batch[4].kind, batch[4].outcome)) {
                case (ConnectAttemptStarted, ConnectAttemptCompleted, Succeeded, TcpConnected, Succeeded) => true
                case _ => false
            }, "missing successful TCP attempt or transfer")
            require(batch[4].connectionAttemptIndex == Some(1) && batch[4].attemptId.isSome() &&
                batch[2].attemptId == batch[4].attemptId && batch[3].attemptId == batch[4].attemptId,
                "wrong race winner")
            for (event in batch) {
                require(event.requestId == Some(19) && event.trace.getOrThrow().traceId == "race" &&
                    event.connectionId.isSome() && event.connectionId == batch[4].connectionId, "lost route identity")
            }
            parityObservedPayload(client, server)
        } finally { server.views.direct.abort() }
    } finally { client.views.direct.abort() }
}

private func parityObservedPayload(client: TcpConnection, server: TcpConnection): Unit {
    let before = client.localAddress
    let remote = client.remoteAddress
    let tx = client.views.direct.writer.getOrThrow()
    let rx = server.views.direct.reader.getOrThrow()
    for (value in [11u8, 22u8]) {
        require(tx.write(ByteView([value]), options: IOOptions()) == 1, "observed route lost a write")
        let byte = [0u8]
        require(rx.read(byte, options: IOOptions()) == 1 && byte[0] == value, "observed route lost a byte")
    }
    tx.shutdownWrite(options: IOOptions())
    require(rx.read([0u8], options: IOOptions()) == 0, "missing observed FIN")
    client.views.direct.close(options: IOOptions())
    require(client.localAddress == before && client.remoteAddress == remote && client.views.direct.isClosed(),
        "closing the observed stream changed its endpoints")
    println("[parity] observed=one-winner route=correlated payload=11,22 fin=1 endpoints=stable")
}

private func parityReadStops(client: TcpConnection, server: TcpConnection, manual: ManualClock): Unit {
    let rx = client.views.async.reader.getOrThrow()
    let direct = client.views.direct.reader.getOrThrow()
    let destination = Array<Byte>(4, repeat: 0x58)
    let stopped = CancellationSource()
    stopped.cancel()
    expectIO(IOErrorKind.Cancelled, 0, { => direct.read(destination, options: IOOptions(token: stopped.token)); () })
    expectIO(IOErrorKind.TimedOut, 0, { => direct.read(destination, options: IOOptions(deadline: Some(manual.now()))); () })
    let timed = rx.read(destination, options: IOOptions(deadline: Some(manual.now() + 6 * Duration.second)))
    require(!timed.isCompleted, "no live bounded read")
    manual.advance()
    require(!timed.isCompleted, "the read ended at half its budget")
    manual.advance()
    expectIO(IOErrorKind.TimedOut, 0, { => timed.await(); () })
    writeAllDirect(server.views.direct.writer.getOrThrow(), ByteView([33u8]))
    let resumed = [0u8]
    require(direct.read(resumed, options: IOOptions()) == 1 && resumed[0] == 33u8,
        "timed read poisoned the next unbounded read")
    let source = CancellationSource()
    let pending = rx.read(destination, options: IOOptions(token: source.token))
    require(!pending.isCompleted, "the deadline leaked into the next read")
    expectIO(IOErrorKind.Busy, 0, { => direct.read([0u8], options: IOOptions()); () })
    require(!pending.isCompleted, "the competing read disturbed the first")
    source.cancel()
    expectIO(IOErrorKind.Cancelled, 0, { => pending.await(); () })
    require(destination == "XXXX".toArray() && !client.views.direct.isClosed(), "a stopped read committed data")
    let active = rx.read(destination, options: IOOptions())
    require(!active.isCompleted, "expected a new active read")
    expectIO(IOErrorKind.Busy, 0, { => direct.read([0u8], options: IOOptions()); () })
    writeAllDirect(server.views.direct.writer.getOrThrow(), ByteView("v"))
    require(active.await() == 1 && destination == "vXXX".toArray(), "the active read lost the peer byte")
    println("[parity] read=TimedOut(0),Cancelled(0) resumed=33 competitor=Busy(0) active=v")
}

private func parityHalfClose(client: TcpConnection, server: TcpConnection): Unit {
    let tx = client.views.direct.writer.getOrThrow()
    let rx = server.views.direct.reader.getOrThrow()
    writeAllDirect(tx, ByteView("a"))
    tx.shutdownWrite(options: IOOptions())
    let byte = [0u8]
    require(rx.read(byte, options: IOOptions()) == 1 && byte[0] == b'a' &&
        rx.read(byte, options: IOOptions()) == 0, "missing prefix or FIN")
    writeAllDirect(server.views.direct.writer.getOrThrow(), ByteView("b"))
    readExactDirect(client.views.direct.reader.getOrThrow(), byte)
    require(byte[0] == b'b' && !client.views.direct.isClosed(), "half-close stopped the reverse direction")
    println("[parity] half-close=a,FIN reverse=b")
}

private func parityTerminal(client: TcpConnection, abortive: Bool): Unit {
    let byte = [0x58u8]
    let live = client.views.async.reader.getOrThrow().read(byte, options: IOOptions())
    require(!live.isCompleted, "terminal test missed the pending read")
    let stream = client.views.direct
    expectIO(IOErrorKind.Busy, 0, { => stream.reader.getOrThrow().read([0u8], options: IOOptions()); () })
    if (abortive) { stream.abort() } else { stream.close(options: IOOptions()) }
    expectIO(IOErrorKind.Closed, 0, { => live.await(); () })
    if (abortive) { stream.close(options: IOOptions()) } else { stream.abort() }
    require(byte[0] == 0x58 && stream.isClosed(), "terminal call lost its result")
    expectIO(IOErrorKind.Closed, 0, { => stream.reader.getOrThrow().read(byte, options: IOOptions()); () })
    println("[parity] abort-first=${abortive} pending=Closed(0) next=Closed(0)")
}

private func parityBind(net: LinuxNetworkEngine, clock: ManualClock): Unit {
    let loop = IPSocketAddress("127.0.0.1", 0)
    for (backlog in [0i32, -1i32, 65536i32]) {
        try {
            net.listen(loop, backlog: backlog).close()
            throw IllegalStateException("invalid backlog was accepted")
        } catch (_: IllegalArgumentException) { () }
    }
    let stop = CancellationSource()
    stop.cancel()
    expectIO(IOErrorKind.Cancelled, 0, { => net.listen(loop, options: IOOptions(token: stop.token)).close() })
    expectIO(IOErrorKind.TimedOut, 0, { => net.listen(loop, options: IOOptions(deadline: Some(clock.now()))).close() })
    let config = TcpListenOptions(reuseAddress: false)
    let first = net.listen(loop, config)
    try {
        try {
            net.listen(first.localAddress, config).close()
            throw IllegalStateException("duplicate listener bound")
        } catch (error: IOException) {
            require(error.kind == IOErrorKind.Other && error.transferred == 0 && error.nativeStatus == 98,
                "missing duplicate bind evidence")
        }
        expectIO(IOErrorKind.Cancelled, 0, { =>
            net.connect(first.localAddress, options: IOOptions(token: stop.token)).views.direct.abort()
        })
        // No cancelled socket can precede the next real connection in this backlog.
        withTcpPair(net, first, { client, server =>
            writeAllDirect(client.views.direct.writer.getOrThrow(), ByteView("u"))
            let byte = [0u8]
            readExactDirect(server.views.direct.reader.getOrThrow(), byte)
            require(byte[0] == b'u', "duplicate bind or cancelled connect disturbed the first listener")
        })
        println("[parity] backlog=bounded bind=Cancelled,TimedOut,EADDRINUSE connect=Cancelled(0) recovered=u")
    } finally { first.close() }
}

private func parityAcceptStops(net: LinuxNetworkEngine, clock: ManualClock): Unit {
    let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
    try {
        for (cancel in [true, false]) {
            let source = CancellationSource()
            let options = IOOptions(token: source.token, deadline: Some(clock.now() + 3 * Duration.second))
            let expected = if (cancel) { IOErrorKind.Cancelled } else { IOErrorKind.TimedOut }
            armSubmittedReturnParkForQualification()
            let blocked = spawnScoped {
                expectIO(expected, 0, { => listener.accept(options: options).views.direct.abort() })
            }
            try { awaitSubmittedReturnParkForQualification() }
            finally { releaseSubmittedReturnParkForQualification() }
            if (cancel) { source.cancel() } else { clock.advance() }
            blocked.await()
            require(listener.getOption(TcpListenerOptionName.ReuseAddress) == 1,
                "stopping accept left the listener unusable")
        }
        withTcpPair(net, listener, { client, server =>
            writeAllDirect(server.views.direct.writer.getOrThrow(), ByteView("r"))
            let bytes = [0u8]
            readExactDirect(client.views.direct.reader.getOrThrow(), bytes)
            require(bytes[0] == b'r', "reused listener lost the peer")
        })
        println("[parity] accept=Cancelled(0),TimedOut(0) recovered=r")
    } finally { listener.close() }
}

// Unlike Wirestack's single-accept listener, both calls must own submitted
// requests before the first connecting socket exists. Arrival order is free.
private func parityConcurrentAccept(net: LinuxNetworkEngine, listener: TcpListener): Unit {
    let stop = CancellationSource()
    let options = IOOptions(token: stop.token)
    armSubmittedReturnParkForQualification()
    let first = spawnScoped { listener.accept(options: options) }
    let second = spawnScoped { listener.accept(options: options) }
    try {
        try { awaitSubmittedReturnParkForQualification(count: 2) }
        finally { releaseSubmittedReturnParkForQualification() }
        let a = net.connect(listener.localAddress, options: IOOptions())
        try {
            let b = net.connect(listener.localAddress, options: IOOptions())
            try {
                let x = first.await()
                try {
                    let y = second.await()
                    try { verifyAcceptedPair(a, b, x, y) } finally { y.views.direct.abort() }
                } finally { x.views.direct.abort() }
            } finally { b.views.direct.abort() }
        } finally { a.views.direct.abort() }
    } finally { stop.cancel() }
    println("[parity] overlap=submitted:2 distinct=2 delivery=a,b")
}

private func verifyAcceptedPair(a: TcpConnection, b: TcpConnection, x: TcpConnection, y: TcpConnection): Unit {
    require(a.localAddress != b.localAddress && x.remoteAddress != y.remoteAddress &&
        x.localAddress == a.remoteAddress && y.localAddress == b.remoteAddress, "accept endpoint alias")
    let (one, two) = if (a.localAddress == x.remoteAddress) { (x, y) } else { (y, x) }
    require(one.remoteAddress == a.localAddress && two.remoteAddress == b.localAddress, "accept lost a peer")
    writeAllDirect(a.views.direct.writer.getOrThrow(), ByteView("a"))
    writeAllDirect(b.views.direct.writer.getOrThrow(), ByteView("b"))
    let data = [0u8, 0u8]
    readExactDirect(two.views.direct.reader.getOrThrow(), data.slice(1, 1))
    two.views.direct.close(options: IOOptions())
    readExactDirect(one.views.direct.reader.getOrThrow(), data.slice(0, 1))
    require(data == [b'a', b'b'], "a closed accept disturbed another peer")
}

private func parityCloseAccept(net: LinuxNetworkEngine): Unit {
    let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
    try {
        armSubmittedReturnParkForQualification()
        let blocked = spawnScoped {
            expectIO(IOErrorKind.Closed, 0, { => listener.accept(options: IOOptions()).views.direct.abort() })
        }
        try { awaitSubmittedReturnParkForQualification() }
        finally { releaseSubmittedReturnParkForQualification() }
        listener.close()
        blocked.await()
        listener.close()
        expectIO(IOErrorKind.Closed, 0, { => listener.accept(options: IOOptions()).views.direct.abort() })
        println("[parity] accept-close=Closed(0) next=Closed(0)")
    } finally { listener.close() }
}
