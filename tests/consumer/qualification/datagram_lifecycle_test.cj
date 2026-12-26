/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/internal/transport_stdnet/{m9_002_option_execution,m9_003_udp_lifecycle}_test.cj
 * and src/net/{m8_002_udp,m9_002_socket_option,package}_test.cj. Observe actual
 * submitted requests and kernel options, not time spent in a scheduled task. */
package oros_resolver_example

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.{IOErrorKind, IOOptions}
import oros.net.{NetworkErrorCode, NetworkIOException, UdpBindOptions, UdpSocketOptionName, UdpSocketSetting}
import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}
import oros_linux.LinuxStreamEngine
import oros_linux.net.{LinuxNetworkEngine, LinuxUdpSocket, armSubmittedReturnParkForQualification,
    awaitSubmittedReturnParkForQualification, releaseSubmittedReturnParkForQualification}
import std.net.IPSocketAddress
import std.sync.{AtomicInt64, SyncCounter}
import std.unittest.*
import std.unittest.testmacro.*

// The first sample admits the lane; the second is taken by withUdpEndpoint
// outside the lane mutex and before the kernel call. Other operations have no
// deadline, so they cannot trigger this rendezvous.
private class DatagramControlClock <: Clock {
    private let system = SystemClock()
    private let remaining = AtomicInt64(0)
    let arrived = SyncCounter(1)
    let release = SyncCounter(1)
    func arm(): IOOptions {
        let deadline = system.now() + 10 * Duration.second
        remaining.store(2)
        IOOptions(deadline: Some(deadline))
    }
    public func now(): MonotonicInstant {
        if (remaining.load() > 0 && remaining.fetchAdd(-1) == 1) {
            arrived.dec()
            release.waitUntilZero(timeout: 5 * Duration.second)
        }
        system.now()
    }
    public func scheduleWake(at: MonotonicInstant, callback: () -> Unit): WakeToken {
        system.scheduleWake(at, callback)
    }
}

private func withDatagrams(clock: Clock, run: (LinuxUdpSocket, LinuxUdpSocket) -> Unit): Unit {
    let streams = LinuxStreamEngine(clock: clock)
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            spawnScoped {
                let loop = IPSocketAddress("127.0.0.1", 0)
                let socket = net.bindUdp(loop, configuration: UdpBindOptions(reuseAddress: true, reusePort: true))
                try {
                    let peer = net.bindUdp(loop)
                    try { run(socket, peer) } finally { peer.close() }
                } finally { socket.close() }
            }.await()
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
}

private func holdControl(query: Bool): Unit {
    let clock = DatagramControlClock()
    withDatagrams(clock, { socket, peer =>
        let options = clock.arm()
        let active = spawnScoped {
            if (query) { socket.getOption(UdpSocketOptionName.Broadcast, options: options) }
            else {
                socket.configure([UdpSocketSetting.Broadcast(true)], options: options)
                socket.getOption(UdpSocketOptionName.Broadcast)
            }
        }
        try {
            clock.arrived.waitUntilZero(timeout: 5 * Duration.second)
            require(active.tryAwait().isNone(), "control returned before release")
            expectIO(IOErrorKind.Busy, 0, { => socket.sendTo(peer.localAddress, ByteView("x")); () })
            expectIO(IOErrorKind.Busy, 0, { => socket.receive(1); () })
            expectIO(IOErrorKind.Busy, 0, { => socket.connect(peer.localAddress) })
            expectIO(IOErrorKind.Busy, 0, { => socket.getOption(UdpSocketOptionName.Broadcast); () })
            expectIO(IOErrorKind.Busy, 0, { => socket.configure([]) })
        } finally { clock.release.dec() }
        @Expect(active.await(), if (query) { 0i64 } else { 1i64 })
        @Expect(socket.remoteAddress.isNone())
        @Expect(socket.sendTo(peer.localAddress, ByteView([29u8])), 1)
        @Expect(peer.receive(1, options: options).payload.toArray(), [29u8])
    })
}

@Test
func heldUdpSettingExcludesDataPeerAndOtherControls(): Unit { holdControl(false) }

@Test
func submittedReceiveAndUdpQueryExcludeEachOther(): Unit {
    withDatagrams(SystemClock(), { socket, peer =>
        let options = IOOptions().withTimeout(5 * Duration.second, socket.clock)
        armSubmittedReturnParkForQualification()
        let receive = spawnScoped { socket.receive(1, options: options) }
        try {
            awaitSubmittedReturnParkForQualification()
            expectIO(IOErrorKind.Busy, 0, { => socket.getOption(UdpSocketOptionName.Broadcast); () })
            expectIO(IOErrorKind.Busy, 0, { => socket.configure([]) })
        } finally { releaseSubmittedReturnParkForQualification() }
        @Expect(peer.sendTo(socket.localAddress, ByteView([53u8])), 1)
        @Expect(receive.await().payload.toArray(), [53u8])
    })
    holdControl(true)
}

@Test
func closeBeforeUdpControlDispatchLeavesTheReplacementUntouched(): Unit {
    for (query in [false, true]) {
        let clock = DatagramControlClock()
        let streams = LinuxStreamEngine(clock: clock)
        try {
            let net = LinuxNetworkEngine(streams: streams)
            try {
                spawnScoped { closeDuringControl(net, clock, query) }.await()
            } finally { net.shutdown() }
        } finally { streams.shutdown() }
    }
}

private func closeDuringControl(net: LinuxNetworkEngine, clock: DatagramControlClock, query: Bool): Unit {
    let socket = net.bindUdp(IPSocketAddress("127.0.0.1", 0))
    let bound = socket.localAddress
    let options = clock.arm()
    let control = spawnScoped {
        expectIO(IOErrorKind.Closed, 0, { =>
            if (query) { let _ = socket.getOption(UdpSocketOptionName.Broadcast, options: options) }
            else { socket.configure([UdpSocketSetting.Broadcast(true)], options: options) }
        })
    }
    let next = try {
        clock.arrived.waitUntilZero(timeout: 5 * Duration.second)
        socket.close()
        socket.close()
        net.bindUdp(bound)
    } finally { clock.release.dec() }
    try {
        control.await()
        @Expect(next.getOption(UdpSocketOptionName.Broadcast), 0)
        next.configure([UdpSocketSetting.Broadcast(true)])
        @Expect(next.getOption(UdpSocketOptionName.Broadcast), 1)
        expectIO(IOErrorKind.Closed, 0, { => socket.configure([]) })
    } finally { next.close() }
}

@Test
func closeWakesSubmittedUdpReceiveAndRemainsClosed(): Unit {
    withDatagrams(SystemClock(), { socket, _ =>
        let options = IOOptions().withTimeout(5 * Duration.second, socket.clock)
        let byte = [0x5au8]
        armSubmittedReturnParkForQualification()
        let pending = spawnScoped {
            expectIO(IOErrorKind.Closed, 0, { => socket.receiveFrom(byte, options: options); () })
        }
        try { awaitSubmittedReturnParkForQualification() } finally { releaseSubmittedReturnParkForQualification() }
        socket.close()
        socket.close()
        pending.await()
        @Expect(byte[0], 0x5au8)
        expectIO(IOErrorKind.Closed, 0, { => socket.receive(1); () })
    })
}

@Test
func cancelledConnectedReceiveRetainsPeerUntilExplicitDisconnect(): Unit {
    withDatagrams(SystemClock(), { socket, peer =>
        socket.connect(peer.localAddress)
        let stop = CancellationSource()
        armSubmittedReturnParkForQualification()
        let read = spawnScoped {
            expectIO(IOErrorKind.Cancelled, 0, { => socket.receive(1, options: IOOptions(token: stop.token)); () })
        }
        try {
            awaitSubmittedReturnParkForQualification()
            expectIO(IOErrorKind.Busy, 0, { => socket.disconnect() })
            @Expect(socket.remoteAddress, Some(peer.localAddress))
        } finally { releaseSubmittedReturnParkForQualification(); stop.cancel() }
        read.await()
        @Expect(socket.remoteAddress, Some(peer.localAddress))
        @Expect(socket.send(ByteView("z")), 1)
        @Expect(peer.receive(1, options: IOOptions().withTimeout(5 * Duration.second, peer.clock)).payload[0], b'z')
        socket.disconnect()
        @Expect(socket.remoteAddress.isNone())
    })
}

@Test
func udpExactMaximumZeroAndRetainedPayloadHaveIndependentStorage(): Unit {
    withDatagrams(SystemClock(), { socket, peer =>
        let options = IOOptions().withTimeout(5 * Duration.second, socket.clock)
        @AssertThrows[IllegalArgumentException](peer.receive(65508, options: options))
        let tooLarge = @AssertThrows[NetworkIOException](socket.sendTo(peer.localAddress,
            ByteView(Array<Byte>(65508, repeat: 1)), options: options))
        @Expect(match (tooLarge.code) { case MessageTooLarge => true; case _ => false })
        @Expect(tooLarge.transferred == 0 && tooLarge.nativeStatus == 0)
        let missing = @AssertThrows[NetworkIOException](socket.send(ByteView("x")))
        @Expect(match (missing.code) { case NotConnected => true; case _ => false })
        let data = Array<Byte>(65507, { i => Byte(i % 251) })
        @Assert(socket.sendTo(peer.localAddress, ByteView(data), options: options), 65507)
        let whole = peer.receive(65507, options: options)
        @Assert(whole.datagram.source == socket.localAddress && !whole.datagram.truncated)
        @Assert(whole.payload.toArray(), data)
        let prefix: Array<Byte> = [1, 2, 3, 4]
        @Assert(socket.sendTo(peer.localAddress, ByteView(prefix)), 4)
        let retained = peer.receive(3, options: options)
        @Expect(retained.datagram.truncated && retained.datagram.datagramBytes == 4)
        prefix[0] = 9
        @Assert(socket.sendTo(peer.localAddress, ByteView(prefix)), 4)
        @Expect(peer.receive(3, options: options).payload.toArray(), [9u8, 2u8, 3u8])
        @Assert(socket.sendTo(peer.localAddress, ByteView.empty), 0)
        let empty = peer.receive(0, options: options)
        @Expect(empty.datagram.datagramBytes == 0 && !empty.datagram.truncated)
        @Expect(retained.payload.toArray(), [1u8, 2u8, 3u8])
        @Expect(whole.payload.toArray(), data)
    })
}
