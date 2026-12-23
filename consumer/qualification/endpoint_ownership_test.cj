/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/net/{m8_002_tcp,m8_002_udp,package}_test.cj. Observe real endpoint
 * retirement, not a second state machine. */
package oros_resolver_example

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, ScopeTask, spawnScoped}
import oros.io.{IOErrorKind, IOException, IOOptions, readExactDirect, writeAllDirect}
import oros.net.{NetworkIOException, NetworkErrorCode, NetworkPhase, SocketEndpoint, SocketFailureStage,
    SocketOperation, TcpListenOptions, TcpListenerOptionName, UdpReceiveResult, UdpSocketOptionName, UdpSocketSetting}
import oros.testing.ManualClock
import std.sync.SyncCounter
import oros_linux.LinuxStreamEngine
import oros_linux.net.{LinuxNetworkEngine, LinuxTcpListener, armSubmittedReturnParkForQualification,
    awaitSubmittedReturnParkForQualification, releaseSubmittedReturnParkForQualification,
    onNextEndpointCloseFollowerForQualification, onNextEndpointFenceForQualification, awaitShutdownFencedForQualification,
    refuseNetworkStorageForQualification}
import std.net.IPSocketAddress
import std.unittest.*
import std.unittest.testmacro.*

// One-shot scalar controls only. No managed storage crosses these boundaries.
foreign {
    func ol_arm_listen_failure(): Unit
    func ol_arm_active_option(): Unit
    func ol_arm_listener_query(error: Int32): Unit
    func ol_arm_peer_failure(site: Int32): Unit
    func ol_arm_endpoint_release(): Unit
    func ol_endpoint_release_count(): Int32
}

private func withEndpointEngine(run: (LinuxNetworkEngine) -> Unit): Unit {
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams, requestCapacity: 3)
        try { spawnScoped { run(net) }.await() } finally { net.shutdown() }
    } finally { streams.shutdown() }
}

private func verifyDuplicate(address: IPSocketAddress, open: (IPSocketAddress) -> LinuxTcpListener): Unit {
    let failure = @AssertThrows[NetworkIOException](open(address).close())
    @Expect(match ((failure.phase, failure.code)) { case (ServerAccept, AddressInUse) => true; case _ => false })
    @Expect(failure.kind == IOErrorKind.Other && failure.transferred == 0 && failure.nativeStatus == 98)
    let facts = failure.endpoints ?? throw IllegalStateException("Missing bind evidence")
    @Expect(match (facts.attemptedLocal) {
        case Some(SocketEndpoint.Internet(local)) => local == address
        case _ => false
    })
    @Expect(facts.attemptedRemote.isNone() && facts.observedLocal.isNone() && facts.observedRemote.isNone())
    @Assert(failure.causes.size, 1)
    let original = (failure.causes[0] as IOException) ?? throw IllegalStateException("Missing original error")
    @Expect(original.kind == failure.kind && original.transferred == 0 && original.nativeStatus == 98)
    @Expect(original.causes.size, 1)
}

private func exchangeAfterConflict(net: LinuxNetworkEngine, listener: LinuxTcpListener): Unit {
    let options = IOOptions().withTimeout(5 * Duration.second, net.clock)
    let client = net.connect(listener.localAddress, options: options)
    try {
        let server = listener.accept(options: options)
        try {
            writeAllDirect(client.views.direct.writer.getOrThrow(), ByteView("ok"), options: options)
            let bytes = [0u8, 0u8]
            readExactDirect(server.views.direct.reader.getOrThrow(), bytes, options: options)
            @Expect(bytes, "ok".toArray())
            // Put the active close on the ephemeral client, not on the port
            // we must immediately rebind with SO_REUSEADDR disabled.
            client.views.direct.writer.getOrThrow().shutdownWrite(options: options)
            @Assert(server.views.direct.reader.getOrThrow().read(bytes, options: options), 0)
            server.views.direct.writer.getOrThrow().shutdownWrite(options: options)
            @Assert(client.views.direct.reader.getOrThrow().read(bytes, options: options), 0)
        } finally { server.views.direct.abort() }
    } finally { client.views.direct.abort() }
}

@Test
func onlyFailedBindCarriesTheAttemptedListenerAddress(): Unit {
    withEndpointEngine { net =>
        let loop = IPSocketAddress("127.0.0.1", 0)
        for (configured in [false, true]) {
            let open = { address: IPSocketAddress =>
                if (configured) { net.listen(address, TcpListenOptions(reuseAddress: false)) }
                else { net.listen(address) }
            }
            unsafe { ol_arm_listen_failure() }
            let other = @AssertThrows[NetworkIOException](open(loop).close())
            let detail = other.socketFailure.getOrThrow()
            @Expect(detail.stage == SocketFailureStage.Listening && detail.operation == SocketOperation.Listen)
            @Expect(other.nativeStatus == 98 && detail.cause.nativeStatus == 98 && other.endpoints.isNone())
            let listener = open(loop)
            let address = listener.localAddress
            try {
                verifyDuplicate(address, open)
                let stop = CancellationSource()
                stop.cancel()
                expectIO(IOErrorKind.Cancelled, 0, { => net.listen(address, options: IOOptions(token: stop.token)).close() })
                exchangeAfterConflict(net, listener)
            } finally { listener.close() }
            open(address).close()
        }
    }
}

private func afterSubmission(close: () -> Unit): Unit {
    try { awaitSubmittedReturnParkForQualification() } finally { releaseSubmittedReturnParkForQualification() }
    close()
    close()
}

@Test
func deliveredUdpPeerChangesStayActiveAcrossNativeFailureSites(): Unit {
    withEndpointEngine { net =>
        let loop = IPSocketAddress("127.0.0.1", 0)
        let peer = net.bindUdp(loop)
        try {
            for ((site, operation) in [(1i32, SocketOperation.Connect), (2i32, SocketOperation.GetPeerAddress),
                (3i32, SocketOperation.GetLocalAddress)]) {
                let socket = net.bindUdp(loop)
                let bound = socket.localAddress
                try {
                    if (site == 3) { socket.connect(peer.localAddress) }
                    unsafe { ol_arm_peer_failure(site) }
                    let failed = if (site == 3) {
                        @AssertThrows[NetworkIOException](socket.disconnect())
                    } else {
                        @AssertThrows[NetworkIOException](socket.connect(peer.localAddress))
                    }
                    let detail = failed.socketFailure.getOrThrow()
                    @Expect(detail.stage == SocketFailureStage.Active && detail.operation == operation)
                    @Expect(detail.cause.nativeStatus == 5 && refEq(detail.cause, failed.causes[0]))
                    let facts = detail.endpoints.getOrThrow()
                    @Expect(match (facts.observedLocal) {
                        case Some(SocketEndpoint.Internet(local)) => local == bound
                        case _ => false
                    })
                    @Expect(facts.observedRemote.isNone() && facts.attemptedLocal.isNone())
                    @Expect(match (facts.attemptedRemote) {
                        case Some(SocketEndpoint.Internet(target)) => site != 3 && target == peer.localAddress
                        case _ => site == 3
                    })
                    expectIO(IOErrorKind.Closed, 0, { => socket.receive(1); () })
                    net.bindUdp(bound).close()
                } finally { socket.close() }
            }
        } finally { peer.close() }
    }
}

@Test
func listenerQueryErrnoCannotMasqueradeAsAdmissionRefusal(): Unit {
    withEndpointEngine { net =>
        let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
        let name = TcpListenerOptionName.ReuseAddress
        try {
            let original = listener.getOption(name)
            for (code in [9i32, 16i32]) {
                unsafe { ol_arm_listener_query(code) }
                let error = @AssertThrows[NetworkIOException](listener.getOption(name))
                let detail = error.socketFailure.getOrThrow()
                @Expect(detail.stage == SocketFailureStage.Active && detail.operation == SocketOperation.GetOption)
                @Expect(detail.cause.nativeStatus == code && error.nativeStatus == code)
                @Expect(listener.getOption(name), original)
            }
        } finally { listener.close() }
        let closed = @AssertThrows[IOException](listener.getOption(name))
        @Expect(closed.kind == IOErrorKind.Closed && closed.nativeStatus == 0 && !(closed is NetworkIOException))
    }
}

@Test
func releaseReportingErrorCannotTurnIntoSuccessfulClose(): Unit {
    withEndpointEngine { net =>
        let original = try {
            let size = Array<Byte>(Int64.Max, repeat: 0).size
            throw IllegalStateException("Unexpected allocation: ${size}")
        } catch (failure: OutOfMemoryError) { failure }
        unsafe { ol_arm_endpoint_release() }
        let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
        let bound = listener.localAddress
        refuseNetworkStorageForQualification("release-report", original)
        @Expect(refEq(@AssertThrows[OutOfMemoryError](listener.close()), original))
        listener.close()
        @Expect(unsafe { ol_endpoint_release_count() }, 1)
        net.listen(bound).close()
    }
}

@Test
func activeOptionPermissionFailureKeepsTheDeliveredSocket(): Unit {
    withEndpointEngine { net =>
        let socket = net.bindUdp(IPSocketAddress("127.0.0.1", 0))
        try {
            unsafe { ol_arm_active_option() }
            let enable = [UdpSocketSetting.Broadcast(true)]
            let error = @AssertThrows[NetworkIOException](socket.configure(enable))
            let detail = error.socketFailure.getOrThrow()
            @Expect(detail.stage == SocketFailureStage.Active && detail.operation == SocketOperation.SetOption)
            @Expect(match (error.code) { case PermissionDenied => true; case _ => false })
            @Expect(detail.cause.nativeStatus == 13 && refEq(detail.cause, error.causes[0]))
            @Expect(socket.getOption(UdpSocketOptionName.Broadcast), 0)
            socket.configure(enable)
            @Expect(socket.getOption(UdpSocketOptionName.Broadcast), 1)
        } finally { socket.close() }
    }
}

private func shareFailedRelease(net: LinuxNetworkEngine, shutdownFirst: Bool): Unit {
    unsafe { ol_arm_endpoint_release() }
    let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
    let bound = listener.localAddress
    armSubmittedReturnParkForQualification()
    let waiting = spawnScoped {
        expectIO(IOErrorKind.Closed, 0, { => listener.accept(options: IOOptions()).views.direct.abort() })
    }
    let fenced = SyncCounter(1)
    let joined = SyncCounter(1)
    let (first, second, shutdown) = try {
        awaitSubmittedReturnParkForQualification()
        onNextEndpointFenceForQualification({ => fenced.dec() })
        onNextEndpointCloseFollowerForQualification({ => joined.dec() })
        let first = spawnScoped { @AssertThrows[NetworkIOException](listener.close()) }
        fenced.waitUntilZero(timeout: 5 * Duration.second)
        let second = spawnScoped { @AssertThrows[NetworkIOException](listener.close()) }
        joined.waitUntilZero(timeout: 5 * Duration.second)
        let shutdown = if (shutdownFirst) {
            let request = spawnScoped { @AssertThrows[NetworkIOException](net.shutdown()) }
            awaitShutdownFencedForQualification()
            Some(request)
        } else { None<ScopeTask<NetworkIOException>> }
        (first, second, shutdown)
    } finally { releaseSubmittedReturnParkForQualification() }
    waiting.await()
    let error = first.await()
    @Expect(refEq(error, second.await()))
    if (let Some(request) <- shutdown) { @Expect(refEq(error, request.await())) }
    let detail = error.socketFailure.getOrThrow()
    @Expect(detail.stage == SocketFailureStage.Closing && detail.operation == SocketOperation.Close)
    @Expect(detail.cause.nativeStatus, 5)
    @Expect(match (detail.endpoints.getOrThrow().observedLocal) {
        case Some(SocketEndpoint.Internet(value)) => value == bound
        case _ => false
    })
    listener.close()
    @Expect(unsafe { ol_endpoint_release_count() }, 1)
    if (!shutdownFirst) { net.listen(bound).close() }
}

@Test
func closingFollowersObserveOneFailureAndLaterCallsDoNothing(): Unit {
    withEndpointEngine { net => shareFailedRelease(net, false) }
}

@Test
func fencedShutdownRetainsAnExplicitClosersFailure(): Unit {
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try { spawnScoped { shareFailedRelease(net, true) }.await() }
        finally {
            let failure = @AssertThrows[NetworkIOException](net.shutdown())
            @Expect(failure.nativeStatus, 5)
        }
    } finally { streams.shutdown() }
}

@Test
func listenerCloseWakesAcceptAndCannotCloseItsReplacement(): Unit {
    withEndpointEngine { net =>
        let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
        let options = IOOptions().withTimeout(5 * Duration.second, net.clock)
        let address = listener.localAddress
        armSubmittedReturnParkForQualification()
        let pending = spawnScoped {
            expectIO(IOErrorKind.Closed, 0, { => listener.accept(options: options).views.direct.abort() })
        }
        afterSubmission({ => listener.close() })
        pending.await()
        let next = net.listen(address)
        try {
            listener.close()
            expectIO(IOErrorKind.Closed, 0, { => listener.accept(options: options).views.direct.abort() })
            exchangeAfterConflict(net, next)
        } finally { next.close() }
    }
}

@Test
func cancelledOwnerStillRetiresItsListenerWithoutAStopOption(): Unit {
    withEndpointEngine { net =>
        let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
        let address = listener.localAddress
        let stopped = CancellationSource()
        stopped.cancel()
        try {
            expectIO(IOErrorKind.Cancelled, 0, { =>
                listener.accept(options: IOOptions(token: stopped.token)).views.direct.abort()
            })
            exchangeAfterConflict(net, listener)
            let proceed = SyncCounter(1)
            let closer = spawnScoped {
                proceed.waitUntilZero(timeout: 5 * Duration.second)
                expectIO(IOErrorKind.Cancelled, 0, { => IOOptions().checkActive(net.clock) })
                listener.close()
            }
            try { closer.requestCancel() } finally { proceed.dec() }
            closer.await()
            expectIO(IOErrorKind.Closed, 0, { => listener.accept(options: IOOptions()).views.direct.abort() })
            net.listen(address).close()
        } finally { listener.close() }
    }
}

@Test
func submittedUdpDeadlineRetiresBeforeTheNextPacket(): Unit {
    let clock = ManualClock()
    let streams = LinuxStreamEngine(clock: clock)
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            spawnScoped {
                let loop = IPSocketAddress("127.0.0.1", 0)
                let socket = net.bindUdp(loop)
                try {
                    let options = IOOptions(deadline: Some(clock.now() + Duration.second))
                    armSubmittedReturnParkForQualification()
                    let pending = spawnScoped {
                        expectIO(IOErrorKind.TimedOut, 0, { => socket.receive(1, options: options); () })
                    }
                    try {
                        awaitSubmittedReturnParkForQualification()
                        @Expect(pending.tryAwait().isNone())
                        clock.advance(Duration.second)
                    } finally { releaseSubmittedReturnParkForQualification() }
                    pending.await()
                    @Expect(clock.pending, 0)
                    let peer = net.bindUdp(loop)
                    try {
                        @Assert(peer.sendTo(socket.localAddress, ByteView("x")), 1)
                        let received = socket.receive(1)
                        @Expect(received.datagram.source, peer.localAddress)
                        @Expect(received.payload.toArray(), "x".toArray())
                    } finally { peer.close() }
                } finally { socket.close() }
            }.await()
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
}

@Test
func udpStopsLeaveTheSocketUsableUntilCloseAndRebind(): Unit {
    withEndpointEngine { net =>
        let loop = IPSocketAddress("127.0.0.1", 0)
        let socket = net.bindUdp(loop)
        let address = socket.localAddress
        let peer = net.bindUdp(loop)
        try {
            let stop = CancellationSource()
            stop.cancel()
            expectIO(IOErrorKind.Cancelled, 0, { => socket.receive(1, options: IOOptions(token: stop.token)); () })
            expectIO(IOErrorKind.TimedOut, 0, { => socket.receive(1, options: IOOptions(deadline: Some(net.clock.now()))); () })
            let options = IOOptions().withTimeout(5 * Duration.second, net.clock)
            @Assert(peer.sendTo(address, ByteView("a")), 1)
            let first: UdpReceiveResult = socket.receive(1, options: options)
            @Assert(peer.sendTo(address, ByteView("bc")), 2)
            let zero = socket.receive(0, options: options)
            @Expect(zero.payload.size == 0 && zero.datagram.truncated && zero.datagram.datagramBytes == 2)
            @Assert(peer.sendTo(address, ByteView.empty), 0)
            @Expect(!socket.receive(0, options: options).datagram.truncated)
            armSubmittedReturnParkForQualification()
            let pending = spawnScoped { expectIO(IOErrorKind.Closed, 0, { => socket.receive(1, options: options); () }) }
            afterSubmission({ => socket.close() })
            pending.await()
            expectIO(IOErrorKind.Closed, 0, { => socket.receive(1); () })
            let next = net.bindUdp(address)
            try {
                socket.close()
                @Assert(peer.sendTo(address, ByteView("z")), 1)
                @Expect(next.receive(1, options: options).payload.toArray(), "z".toArray())
                @Expect(first.payload.toArray(), "a".toArray())
            } finally { next.close() }
        } finally { peer.close(); socket.close() }
    }
}
