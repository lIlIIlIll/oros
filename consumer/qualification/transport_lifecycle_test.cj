/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/internal/transport/lifecycle_test.cj, src/internal/transport_stdnet/{stdnet_transport,
 * m1_023_transport_diagnostics}_test.cj and src/net/package_test.cj. Test effects
 * on the published Linux binding, not states of an unexposed transport wrapper. */
package oros_resolver_example

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.{IOErrorKind, IOException, IOOptions, readExactDirect, writeAllDirect, writeAllAsync}
import oros.net.{NetworkEventBuffer, NetworkEventKind, NetworkObserver, TcpConnection, TcpConnector, TcpListenOptions,
    SocketEndpoint, SocketFailureStage, SocketOperation, TcpListenerOptionName, TcpSocketOptions, TcpStreamOptionName,
    TcpStreamSetting}
import oros_linux.LinuxStreamEngine
import oros_linux.net.{LinuxNetworkEngine, armConnectHandOffForQualification, armAcceptHandOffForQualification,
    awaitAcceptHandOffForQualification, awaitConnectHandOffForQualification, disarmHandOffStagesForQualification,
    handOffBeforeAdoptForQualification, handOffAdoptedBeforeCommitForQualification,
    releaseAcceptHandOffForQualification, releaseConnectHandOffForQualification}
import std.net.IPSocketAddress
import std.unittest.testmacro.*

// Scalar-only qualification ABI. The worker parks after a write exhausted the
// real socket buffer. The controller never waits for I/O before resuming it.
foreign {
    func ol_test_write_poll_barrier_arm(): Int32
    func ol_test_write_barrier_wait(timeout: Int32): Int32
    func ol_test_write_barrier_resume(): Int32
    func ol_test_control_arm(): Int32
    func ol_test_control_await(): Int32
    func ol_test_control_release(): Int32
}

private func onPair(net: LinuxNetworkEngine, run: (TcpConnection, TcpConnection, IOOptions) -> Unit): Unit {
    let options = IOOptions().withTimeout(5 * Duration.second, net.clock)
    let listener = net.listen(IPSocketAddress("127.0.0.1", 0), options: options)
    try {
        let client = net.connect(listener.localAddress, options: options)
        try {
            let peer = listener.accept(options: options)
            try {
                require(client.localAddress == peer.remoteAddress && client.remoteAddress == listener.localAddress &&
                    peer.localAddress == listener.localAddress, "incorrect published endpoint")
                run(client, peer, options)
            } finally { peer.views.direct.abort() }
        } finally { client.views.direct.abort() }
    } finally { listener.close() }
}

private func withNetwork(run: (LinuxNetworkEngine) -> Unit): Unit {
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try { spawnScoped { run(net) }.await() } finally { net.shutdown() }
    } finally { streams.shutdown() }
}

private func checkDirection(first: TcpConnection, other: TcpConnection, options: IOOptions): Unit {
    let readEnd = first.readShutdown ?? throw IllegalStateException("No receive shutdown")
    let writer = other.views.direct.writer.getOrThrow()
    let before = first.localAddress
    readEnd.shutdownRead(options: options)
    readEnd.shutdownRead(options: options)
    writer.shutdownWrite(options: options)
    writer.shutdownWrite(options: options)
    expectIO(IOErrorKind.Closed, 0, { => first.views.direct.reader.getOrThrow().read([0u8], options: options); () })
    expectIO(IOErrorKind.Closed, 0, { => writer.write(ByteView("x"), options: options); () })
    writeAllDirect(first.views.direct.writer.getOrThrow(), ByteView("ok"), options: options)
    let received = [0u8, 0u8]
    readExactDirect(other.views.direct.reader.getOrThrow(), received, options: options)
    require(received == "ok".toArray(), "reverse lane stopped with the first half")
    // Exercise write-first on the other endpoint while TCP is still connected.
    // After both FINs Linux can reject a new SHUT_RD with ENOTCONN.
    other.readShutdown.getOrThrow().shutdownRead(options: options)
    first.views.direct.writer.getOrThrow().shutdownWrite(options: options)
    for (connection in [first, other]) {
        let stream = connection.views.direct
        require(!stream.isClosed(), "two half closes must not retire a binding")
        expectIO(IOErrorKind.Closed, 0, { => stream.reader.getOrThrow().read([1u8], options: options); () })
        expectIO(IOErrorKind.Closed, 0, { => stream.writer.getOrThrow().write(ByteView("x"), options: options); () })
        stream.close(options: options)
        stream.close(options: options)
        connection.views.async.abort().await()
        require(stream.isClosed(), "explicit close did not retire the stream")
    }
    require(first.localAddress == before && first.remoteAddress == other.localAddress &&
        other.remoteAddress == before, "terminal lost the observed endpoints")
}

@Test
func bothHalfCloseOrdersRetainTheReverseLaneAndRequireExplicitClose(): Unit {
    withNetwork { net =>
        onPair(net, checkDirection)
        onPair(net, { client, server, options => checkDirection(server, client, options) })
    }
}

@Test
func peerFinAfterPrefixIsNotLocalShutdown(): Unit {
    withNetwork { net =>
        onPair(net, { client, peer, options =>
            let writer = peer.views.direct.writer.getOrThrow()
            writeAllDirect(writer, ByteView([0xa5u8, 0x5a]), options: options)
            writer.shutdownWrite(options: options)
            let stream = client.views.direct
            let reader = stream.reader.getOrThrow()
            let bytes = [0u8, 0u8, 0x77u8]
            require(reader.read(bytes, options: options) == 2, "expected a single short read before FIN")
            require(bytes == [0xa5u8, 0x5a, 0x77], "bad prefix or suffix")
            require(reader.read(bytes, options: options) == 0 && reader.read(bytes, options: options) == 0 &&
                !stream.isClosed(), "peer FIN terminated the local endpoint")
            writeAllDirect(stream.writer.getOrThrow(), ByteView("r"), options: options)
            require(peer.views.direct.reader.getOrThrow().read(bytes, options: options) == 1 && bytes[0] == b'r',
                "peer FIN prevented a reply")
            stream.close(options: options)
            require(stream.isClosed(), "local close was not effective after FIN")
        })
    }
}

@Test
func gracefulCloseFromEitherHalfRetiresTheSharedBindingOnce(): Unit {
    withNetwork { net =>
        for (readFirst in [true, false]) {
            onPair(net, { client, peer, options =>
                let stream = client.views.direct
                if (readFirst) {
                    client.readShutdown.getOrThrow().shutdownRead(options: options)
                    writeAllDirect(stream.writer.getOrThrow(), ByteView("v"), options: options)
                    let byte = [0u8]
                    readExactDirect(peer.views.direct.reader.getOrThrow(), byte, options: options)
                    require(byte[0] == b'v', "reverse write failed")
                } else {
                    stream.writer.getOrThrow().shutdownWrite(options: options)
                    require(peer.views.direct.reader.getOrThrow().read([0u8], options: options) == 0, "missing FIN")
                }
                require(!stream.isClosed(), "half close retired both directions")
                stream.close(options: options)
                client.views.async.close().await()
                stream.abort()
                require(stream.isClosed() && client.views.async.isClosed(), "close did not retire both views")
                expectIO(IOErrorKind.Closed, 0, { => stream.reader.getOrThrow().read([0u8], options: options); () })
                expectIO(IOErrorKind.Closed, 0, { => stream.writer.getOrThrow().write(ByteView("z"), options: options); () })
            })
        }
    }
}

// Only scalar rendezvous status crosses this qualification ABI. The active
// control must still be pending when the competing calls return.
private func holdTcpControl(action: () -> Int64, conflicts: () -> Unit): Int64 {
    require(unsafe { ol_test_control_arm() } == 0, "control barrier already armed")
    let active = spawnScoped(action)
    try {
        require(unsafe { ol_test_control_await() } == 0, "control not reached")
        conflicts()
        require(active.tryAwait().isNone(), "control completed before release")
    } finally { require(unsafe { ol_test_control_release() } == 0, "control release failed") }
    active.await()
}

private func checkTcpConflicts(client: TcpConnection, options: IOOptions): Unit {
    let stream = client.views.direct
    let control = client.socketOptions.getOrThrow()
    expectIO(IOErrorKind.Busy, 0, { => stream.reader.getOrThrow().read([0u8], options: options); () })
    expectIO(IOErrorKind.Busy, 0, { => stream.writer.getOrThrow().write(ByteView("x"), options: options); () })
    expectIO(IOErrorKind.Busy, 0, { => control.get(TcpStreamOptionName.NoDelay); () })
    expectIO(IOErrorKind.Busy, 0, { => control.configure([]) })
}

@Test
func activeReadAndTcpSettingExcludeEachOtherWithoutStoppingTheRead(): Unit {
    withNetwork { net =>
        onPair(net, { client, peer, options =>
            let byte = [0u8]
            let control = client.socketOptions.getOrThrow()
            let pending = client.views.async.reader.getOrThrow().read(byte, options: options)
            let disable = [TcpStreamSetting.NoDelay(false)]
            expectIO(IOErrorKind.Busy, 0, { => control.configure(disable) })
            expectIO(IOErrorKind.Busy, 0, { => control.get(TcpStreamOptionName.NoDelay); () })
            require(!pending.isCompleted, "control stopped read")
            writeAllDirect(peer.views.direct.writer.getOrThrow(), ByteView([19u8]), options: options)
            require(pending.await() == 1 && byte[0] == 19, "original read lost its byte")
            let value = holdTcpControl({ =>
                control.configure(disable, options: options)
                control.get(TcpStreamOptionName.NoDelay)
            }, { => checkTcpConflicts(client, options) })
            require(value == 0, "setting not applied")
        })
    }
}

@Test
func pinnedListenerAndTcpQueriesExcludeAcquisitionsAndData(): Unit {
    withNetwork { net =>
        let listener = net.listen(IPSocketAddress("127.0.0.1", 0), TcpListenOptions(reuseAddress: true))
        let options = IOOptions().withTimeout(10 * Duration.second, net.clock)
        try {
            let name = TcpListenerOptionName.ReuseAddress
            let reuse = holdTcpControl({ => listener.getOption(name) }, { =>
                expectIO(IOErrorKind.Busy, 0, { => listener.accept(options: options); () })
                expectIO(IOErrorKind.Busy, 0, { => listener.getOption(name); () })
            })
            require(reuse == 1, "listener query lost the bind setting")
            let client = net.connect(listener.localAddress, TcpSocketOptions(noDelay: true), options: options)
            try {
                let peer = listener.accept(options: options)
                try {
                    let value = holdTcpControl({ => client.socketOptions.getOrThrow().get(TcpStreamOptionName.NoDelay) },
                        { => checkTcpConflicts(client, options) })
                    require(value == 1, "wrong effective no-delay")
                    writeAllDirect(client.views.direct.writer.getOrThrow(), ByteView([47u8]), options: options)
                    let byte = [0u8]
                    readExactDirect(peer.views.direct.reader.getOrThrow(), byte, options: options)
                    require(byte[0] == 47, "query lost the connection")
                } finally { peer.views.direct.abort() }
            } finally { client.views.direct.abort() }
        } finally { listener.close() }
    }
}

@Test
func tcpFailureProjectionKeepsTheClosedConnectionsEndpointsAndExactPrefix(): Unit {
    withNetwork { net =>
        onPair(net) { client, peer, options =>
            let output = peer.views.direct.writer.getOrThrow()
            writeAllDirect(output, ByteView([0xa5u8, 0x5au8]), options: options)
            output.shutdownWrite(options: options)
            let bytes = [0u8, 0u8, 0u8]
            let failure = @AssertThrows[IOException](readExactDirect(client.views.direct.reader.getOrThrow(),
                bytes, options: options))
            require(!client.views.direct.isClosed(), "short read closed both directions")
            client.views.direct.close(options: options)
            let report = client.failure(SocketOperation.Receive, failure)
            require(report.stage == SocketFailureStage.Active && report.operation == SocketOperation.Receive &&
                refEq(report.cause, failure) && failure.kind == IOErrorKind.UnexpectedEof && failure.transferred == 2 &&
                bytes == [0xa5u8, 0x5au8, 0u8], "lost the original short read")
            let facts = report.endpoints.getOrThrow()
            require(match ((facts.observedLocal, facts.observedRemote)) {
                case (Some(SocketEndpoint.Internet(local)), Some(SocketEndpoint.Internet(remote))) =>
                    local == peer.remoteAddress && remote == peer.localAddress
                case _ => false
            }, "TCP projection lost its established endpoints")
            require(facts.attemptedLocal.isNone() && facts.attemptedRemote.isNone(), "invented attempted endpoints")
            checkProjectionDomain(client, failure)
        }
    }
}

private func checkProjectionDomain(client: TcpConnection, failure: IOException): Unit {
    for (operation in [SocketOperation.GetOption, SocketOperation.SetOption, SocketOperation.Send,
        SocketOperation.Shutdown, SocketOperation.Close]) {
        let detail = client.failure(operation, failure)
        let stage = if (operation == SocketOperation.Close) { SocketFailureStage.Closing } else { SocketFailureStage.Active }
        require(detail.stage == stage && detail.operation == operation && refEq(detail.cause, failure),
            "incorrect TCP failure projection")
    }
    for (operation in [SocketOperation.Create, SocketOperation.Bind, SocketOperation.Listen, SocketOperation.Connect,
        SocketOperation.Accept, SocketOperation.GetLocalAddress, SocketOperation.GetPeerAddress]) {
        @AssertThrows[IllegalArgumentException](client.failure(operation, failure))
    }
}

@Test
func effectiveUdpOptionsAndFailurePrefixesOnLiveSockets(): Unit {
    withNetwork { net => linuxSocketParity(net) }
}

private func checkBusyProjection(client: TcpConnection, operation: SocketOperation, call: () -> Unit): Unit {
    let conflict = @AssertThrows[IOException](call())
    let report = client.failure(operation, conflict)
    let facts = report.endpoints.getOrThrow()
    require(report.stage == SocketFailureStage.Active && report.operation == operation &&
        refEq(report.cause, conflict) && conflict.kind == IOErrorKind.Busy && conflict.transferred == 0,
        "lost the active operation conflict")
    require(match ((facts.observedLocal, facts.observedRemote)) {
        case (Some(SocketEndpoint.Internet(local)), Some(SocketEndpoint.Internet(remote))) =>
            local == client.localAddress && remote == client.remoteAddress
        case _ => false
    }, "conflict lost the connection endpoints")
    require(!client.views.direct.isClosed(), "conflict closed the TCP connection")
}

private func cancelPending(client: TcpConnection, peer: TcpConnection, options: IOOptions): Unit {
    let stop = CancellationSource()
    let buffer = [0x58u8]
    let live = client.views.async.reader.getOrThrow().read(buffer, options: IOOptions(token: stop.token))
    try {
        require(!live.isCompleted, "unseeded read completed")
        let control = client.socketOptions.getOrThrow()
        expectIO(IOErrorKind.Busy, 0, { => control.get(TcpStreamOptionName.NoDelay); () })
        expectIO(IOErrorKind.Busy, 0, { => control.configure([TcpStreamSetting.NoDelay(false)]) })
        let reader = client.views.direct.reader.getOrThrow()
        checkBusyProjection(client, SocketOperation.Receive, { => reader.read(buffer, options: options); () })
        checkBusyProjection(client, SocketOperation.Receive, { => readExactDirect(reader, buffer, options: options) })
    } finally { stop.cancel() }
    expectIO(IOErrorKind.Cancelled, 0, { => live.await(); () })
    require(buffer[0] == 0x58 && !client.views.direct.isClosed(), "stopped read closed or mutated its caller")
    let count = peer.views.direct.writer.getOrThrow().write(ByteView("s"), options: options)
    require(count == 1 && client.views.direct.reader.getOrThrow().read(buffer, options: options) == 1 &&
        buffer[0] == b's', "successor lost the byte to a cancelled read")
    client.views.direct.close(options: options)
    require(client.views.async.isClosed(), "close did not reach the shared stream")
}

@Test
func cancelledPendingReadsRetireWithoutStealingTheSuccessorByte(): Unit {
    withNetwork { net => for (_ in 0..32) { onPair(net, cancelPending) } }
}

private func checkBackpressure(client: TcpConnection, peer: TcpConnection, cancel: Bool): Unit {
    let options = IOOptions().withTimeout(10 * Duration.second, client.views.direct.clock)
    let payload = Array<Byte>(128 * 1024, repeat: 61)
    let stop = CancellationSource()
    let control = client.socketOptions.getOrThrow()
    require(unsafe { ol_test_write_poll_barrier_arm() } == 0, "could not arm write poll")
    let writing = try {
        let pending = writeAllAsync(client.views.async.writer.getOrThrow(), ByteView(payload),
            options: IOOptions(token: stop.token))
        require(unsafe { ol_test_write_barrier_wait(5000) } == 1 && !pending.isCompleted, "no blocked write")
        expectIO(IOErrorKind.Busy, 0, { => control.get(TcpStreamOptionName.NoDelay); () })
        expectIO(IOErrorKind.Busy, 0, { => control.configure([]) })
        let busyWriter = client.views.direct.writer.getOrThrow()
        checkBusyProjection(client, SocketOperation.Send, { => busyWriter.write(ByteView("x"), options: options); () })
        checkBusyProjection(client, SocketOperation.Send, { => writeAllDirect(busyWriter, ByteView("x"), options: options) })
        if (cancel) { stop.cancel() }
        pending
    } finally { require(unsafe { ol_test_write_barrier_resume() } == 0, "write worker stayed parked") }
    let delivered = if (cancel) {
        let stopped = try {
            writing.await()
            throw IllegalStateException("cancelled blocked write succeeded")
        } catch (failure: IOException) { failure }
        require(stopped.kind == IOErrorKind.Cancelled && stopped.transferred > 0 &&
            stopped.transferred < payload.size, "missing accepted prefix")
        stopped.transferred
    } else { payload.size }
    let bytes = Array<Byte>(delivered, repeat: 0)
    let reader = peer.views.direct.reader.getOrThrow()
    readExactDirect(reader, bytes, options: options)
    require(bytes == payload[0..delivered], "backpressured bytes changed")
    if (!cancel) { writing.await() }
    require(control.get(TcpStreamOptionName.NoDelay) == 1, "control lane did not recover")
    let writer = client.views.direct.writer.getOrThrow()
    writeAllDirect(writer, ByteView("!"), options: options)
    writer.shutdownWrite(options: options)
    require(reader.read(bytes, options: options) == 1 && bytes[0] == b'!' &&
        reader.read(bytes, options: options) == 0, "undelivered suffix reached peer")
}

@Test
func blockedWriteExcludesControlAndRetainsOnlyActualProgress(): Unit {
    withNetwork { net =>
        let listen = TcpListenOptions(receiveBufferBytes: Some(4096),
            accepted: Some(TcpSocketOptions(receiveBufferBytes: Some(4096))))
        let listener = net.listen(IPSocketAddress("127.0.0.1", 0), listen)
        try {
            for (cancel in [false, true]) {
                let options = IOOptions().withTimeout(5 * Duration.second, net.clock)
                let client = net.connect(listener.localAddress, TcpSocketOptions(sendBufferBytes: Some(4096)),
                    options: options)
                try {
                    let peer = listener.accept(options: options)
                    try { checkBackpressure(client, peer, cancel) } finally { peer.views.direct.abort() }
                } finally { client.views.direct.abort() }
            }
        } finally { listener.close() }
    }
}

private func observePublication(net: LinuxNetworkEngine, stage: Int32): Unit {
    let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
    let events = NetworkEventBuffer()
    let connector = TcpConnector(net, observer: Some(NetworkObserver(events)))
    let options = IOOptions().withTimeout(10 * Duration.second, net.clock)
    try {
        armConnectHandOffForQualification(stage)
        armAcceptHandOffForQualification(stage)
        let server = spawnScoped { listener.accept(options: options) }
        let client = spawnScoped { connector.connect("127.0.0.1", listener.localAddress.port, options: options) }
        try {
            awaitConnectHandOffForQualification(stage)
            awaitAcceptHandOffForQualification(stage)
            require(client.tryAwait().isNone() && server.tryAwait().isNone(), "premature endpoint publication")
            for (event in events.drain()) {
                if (let NetworkEventKind.TcpConnected <- event.kind) {
                    throw IllegalStateException("premature TCP success event")
                }
            }
        } finally {
            releaseConnectHandOffForQualification(stage)
            releaseAcceptHandOffForQualification(stage)
        }
        let outgoing = client.await()
        try {
            let incoming = server.await()
            try {
                var transfers = 0
                for (event in events.drain()) {
                    if (let NetworkEventKind.TcpConnected <- event.kind) { transfers++ }
                }
                require(transfers == 1 && outgoing.localAddress == incoming.remoteAddress &&
                    outgoing.remoteAddress == incoming.localAddress, "incorrect TCP handoff")
                let bytes = [0u8]
                writeAllDirect(incoming.views.direct.writer.getOrThrow(), ByteView("a"), options: options)
                readExactDirect(outgoing.views.direct.reader.getOrThrow(), bytes, options: options)
                require(bytes[0] == b'a', "published stream not usable")
            } finally { incoming.views.direct.abort() }
        } finally { outgoing.views.direct.abort() }
    } finally { disarmHandOffStagesForQualification(); listener.close() }
}

@Test
func connectAndAcceptPublishOnlyAfterAdoptionAndCommit(): Unit {
    withNetwork { net =>
        observePublication(net, handOffBeforeAdoptForQualification())
        observePublication(net, handOffAdoptedBeforeCommitForQualification())
    }
}
