package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.net.{DatagramSocket, NetworkErrorCode, NetworkIOException, TcpListenOptions, TcpListener, TcpSocketOptions,
    UdpBindOptions, UdpSocketOptionName, UdpSocketSetting}
import oros_linux.LinuxStreamEngine
import oros_linux.net.{LinuxNetworkEngine, LinuxUdpSocket, armStagedShutdownForQualification,
    awaitStagedShutdownForQualification, releaseStagedShutdownForQualification}
import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}
import std.net.IPSocketAddress
import std.sync.Monitor

func linuxNetworkLoopback(): Unit {
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            let loop = IPSocketAddress("127.0.0.1", 0)
            let listenerConfig = TcpListenOptions(reusePort: true, accepted: Some(TcpSocketOptions()))
            let listener = net.listen(loop, listenerConfig)
            let shared = net.listen(listener.localAddress, listenerConfig)
            try { require(shared.localAddress == listener.localAddress, "SO_REUSEPORT selected the wrong endpoint") }
            finally { shared.close() }
            let invalidFamily = try { net.listen(loop, TcpListenOptions(ipv6Only: Some(true))).close(); false }
                catch (error: IOException) { error.nativeStatus == 95 && error.transferred == 0 }
            require(invalidFamily, "IPv6-only gave the wrong IPv4 result")
            let first = net.bindDatagram(loop)
            let second = net.bindDatagram(loop)
            for (invalid in [0, -1, Int64(Int32.Max) + 1]) {
                let refused = try { let _ = TcpSocketOptions(receiveBufferBytes: Some(invalid)); false }
                    catch (_: IllegalArgumentException) { true }
                require(refused, "TCP buffer size was narrowed before checking its bounds")
            }
            netLoopback(net, listener, first, second)
            spawnScoped { =>
                verifyTcpDualStack(net)
                verifyUdpPeerControl(net, loop)
                verifyUdpPeerControl(net, IPSocketAddress("::1", 0))
            }.await()
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
    reentrantUdpPeerClockCanClose()
}

private func verifyTcpDualStack(net: LinuxNetworkEngine): Unit {
    let wildcard = IPSocketAddress("::", 0)
    let only = net.listen(wildcard, TcpListenOptions(ipv6Only: Some(true)))
    try {
        let samePort = net.listen(IPSocketAddress("127.0.0.1", only.localAddress.port))
        try { require(samePort.localAddress.port == only.localAddress.port, "IPv6-only occupied the IPv4 port") }
        finally { samePort.close() }
    } finally { only.close() }

    let dual = net.listen(wildcard, TcpListenOptions(ipv6Only: Some(false)))
    try {
        let options = IOOptions().withTimeout(5 * Duration.second, net.clock)
        verifyTcpDualPeer(net, dual, IPSocketAddress("127.0.0.1", dual.localAddress.port), 71u8, options)
        verifyTcpDualPeer(net, dual, IPSocketAddress("::1", dual.localAddress.port), 72u8, options)
    } finally { dual.close() }
    println("[net] tcp dual-stack v6-only=parallel-v4-bind dual=v4:G,v6:H")
}

private func verifyTcpDualPeer(net: LinuxNetworkEngine, listener: TcpListener, target: IPSocketAddress,
    marker: UInt8, options: IOOptions): Unit {
    let outgoing = net.connect(target, options: options)
    try {
        let incoming = listener.accept(options: options)
        try {
            let tx = outgoing.views.direct.writer.getOrThrow()
            let rx = incoming.views.direct.reader.getOrThrow()
            let data = Array<Byte>(1, repeat: 0)
            require(incoming.localAddress.port == target.port && incoming.remoteAddress.port == outgoing.localAddress.port,
                "Dual-stack accept reported the wrong endpoints")
            require(tx.write(ByteView([marker]), options: options) == 1 &&
                rx.read(data, options: options) == 1 && data[0] == marker, "Dual-stack accept lost its payload")
        } finally { incoming.views.direct.abort() }
    } finally { outgoing.views.direct.abort() }
}

/* Exercise public, already assembled capabilities. The caller selects the
 * actual Linux backend and closes its engine after these scopes have retired. */
func netLoopback(dialer: LinuxNetworkEngine, listener: TcpListener, first: DatagramSocket, second: DatagramSocket): Unit {
    let stop = CancellationSource()
    stop.cancel()
    let cancelled = IOOptions(token: stop.token)
    let options = IOOptions()
    let socket = TcpSocketOptions(noDelay: false, keepAlive: true, receiveBufferBytes: Some(4096),
        sendBufferBytes: Some(8192))
    spawnScoped {
        expectIO(IOErrorKind.Cancelled, 0, { => dialer.connect(listener.localAddress, socket, options: cancelled); () })
        expectIO(IOErrorKind.Cancelled, 0, { => listener.accept(options: cancelled); () })
        let accepting = spawnScoped { listener.accept(options: options) }
        let outgoing = dialer.connect(listener.localAddress, socket, options: options)
        try {
            let incoming = accepting.await()
            try {
                require(outgoing.remoteAddress == listener.localAddress && incoming.localAddress == listener.localAddress &&
                    outgoing.localAddress == incoming.remoteAddress, "TCP endpoints do not match reciprocal kernel addresses")
                listener.close()
                expectIO(IOErrorKind.Closed, 0, { => listener.accept(options: options); () })
                let data = Array<Byte>(1, repeat: 0x58)
                let tx = outgoing.views.direct.writer.getOrThrow()
                let rx = incoming.views.direct.reader.getOrThrow()
                require(tx.write(ByteView("a"), options: options) == 1, "client failed to send its prefix")
                tx.shutdownWrite(options: options)
                require(rx.read(data, options: options) == 1 && data[0] == 0x61 && rx.read(data, options: options) == 0,
                    "transferred TCP connection lost its prefix or FIN after listener close")
                require(incoming.views.direct.writer.getOrThrow().write(ByteView("b"), options: options) == 1 &&
                    outgoing.views.direct.reader.getOrThrow().read(data, options: options) == 1 && data[0] == 0x62,
                    "TCP half-close incorrectly stopped the reverse direction")
                println("[net] tcp endpoints=reciprocal listener=Closed admitted=live fin=a,EOF reverse=b")
            } finally { incoming.views.direct.abort() }
        } finally { outgoing.views.direct.abort() }
        let src = first.localAddress
        let dst = second.localAddress
        require(src != dst && src != IPSocketAddress("127.0.0.1", 0) && dst != IPSocketAddress("127.0.0.1", 0),
            "UDP endpoint addresses are not independently allocated")
        let pair = Array<Byte>(2, repeat: 0x58)
        first.sendTo(dst, ByteView("abcdef"), options: options)
        first.sendTo(dst, ByteView.empty, options: options)
        first.sendTo(dst, ByteView("z"), options: options)
        expectIO(IOErrorKind.Cancelled, 0, { => second.receiveFrom(pair, options: cancelled); () })
        require(pair[0] == 0x58 && pair[1] == 0x58, "cancelled datagram receive touched storage")
        let truncated = second.receiveFrom(pair, options: options)
        require(truncated.source == src && truncated.transferred == 2 && truncated.datagramBytes == 6 &&
            truncated.truncated && pair[0] == 0x61 && pair[1] == 0x62, "truncated datagram lost its original length or source")
        let empty = second.receiveFrom(pair, options: options)
        require(empty.source == src && empty.transferred == 0 && empty.datagramBytes == 0 && !empty.truncated &&
            pair[0] == 0x61 && pair[1] == 0x62, "empty datagram is not EOF and must not touch destination")
        let last = second.receiveFrom(pair, options: options)
        require(last.source == src && last.transferred == 1 && last.datagramBytes == 1 && !last.truncated &&
            pair[0] == 0x7a && pair[1] == 0x62, "successor datagram was merged or overwrote its suffix")
        first.sendTo(dst, ByteView("xy"), options: options)
        let zero = second.receiveFrom(Array<Byte>(0, repeat: 0), options: options)
        require(zero.source == src && zero.transferred == 0 && zero.datagramBytes == 2 && zero.truncated,
            "a zero-capacity receive did not consume exactly its own datagram")
        second.close()
        expectIO(IOErrorKind.Closed, 0, { => second.receiveFrom(pair, options: options); () })
        println("[net] udp stopped=unchanged trunc=2/6 empty=0/0 successor=z zero-capacity=0/2 source=exact")
    }.await()
}

private func udpPayload(socket: LinuxUdpSocket, source: IPSocketAddress, bytes: String, options: IOOptions): Unit {
    let packet = socket.receive(8, options: options)
    require(packet.datagram.source == source && packet.datagram.datagramBytes == bytes.size &&
        String.fromUtf8(packet.payload.toArray()) == bytes, "UDP sent to or received from the wrong peer")
}

private func verifyUdpPeerControl(net: LinuxNetworkEngine, bindAddress: IPSocketAddress): Unit {
    let options = IOOptions(deadline: Some(net.clock.now() + 4 * Duration.second))
    let config = UdpBindOptions(ipv6Only: if (bindAddress.isIPv6()) { Some(true) } else { None<Bool> })
    let local = net.bindUdp(bindAddress, configuration: config, options: options)
    try {
        verifyUdpKernelSettings(local, bindAddress.isIPv6(), options)
        let first = net.bindUdp(bindAddress, options: options)
        try {
            let other = net.bindUdp(bindAddress, options: options)
            try { verifyUdpPeerChanges(local, first, other, options) }
            finally { other.close() }
        } finally { first.close() }
    } finally { local.close() }
    println("[net] udp-control family=${if (bindAddress.isIPv6()) { 6 } else { 4 }} kernel-filter=1 peer-switch=1 stable-port=1")
}

private func verifyUdpPeerChanges(local: LinuxUdpSocket, first: LinuxUdpSocket, other: LinuxUdpSocket,
    options: IOOptions): Unit {
    let bound = local.localAddress
    local.disconnect(options: options)
    local.connect(first.localAddress, options: options)
    require(local.remoteAddress == Some(first.localAddress), "UDP default peer was not published")
    require(local.send(ByteView("a"), options: options) == 1, "connected send changed its byte count")
    udpPayload(first, bound, "a", options)
    require(local.sendTo(other.localAddress, ByteView("b"), options: options) == 1, "explicit sendTo lost progress")
    checkUdpPeerWhileReadStaged(local)
    udpPayload(other, bound, "b", options)
    require(local.remoteAddress == Some(first.localAddress), "sendTo changed the connected peer")
    let _ = other.sendTo(bound, ByteView("blocked"), options: options)
    let _ = first.sendTo(bound, ByteView("allowed"), options: options)
    udpPayload(local, first.localAddress, "allowed", options)
    let stop = CancellationSource()
    stop.cancel()
    expectIO(IOErrorKind.Cancelled, 0, { => local.disconnect(options: IOOptions(token: stop.token)) })
    require(local.remoteAddress == Some(first.localAddress), "pre-cancelled disconnect changed the peer")
    local.connect(other.localAddress, options: options)
    require(local.send(ByteView.empty, options: options) == 0, "empty connected datagram failed")
    udpPayload(other, bound, "", options)
    let _ = first.sendTo(bound, ByteView("blocked"), options: options)
    let _ = other.sendTo(bound, ByteView("accepted"), options: options)
    udpPayload(local, other.localAddress, "accepted", options)
    local.disconnect(options: options)
    require(local.remoteAddress.isNone() && local.localAddress == bound, "disconnect changed the binding")
    let refused = try { let _ = local.send(ByteView("no peer"), options: options); false }
        catch (failure: NetworkIOException) {
            match (failure.code) { case NetworkErrorCode.NotConnected => failure.transferred == 0; case _ => false }
        }
    require(refused, "unconnected send did not report NotConnected(0)")
    let _ = first.sendTo(bound, ByteView("xyz"), options: options)
    let prefix = local.receive(1, options: options)
    require(prefix.datagram.source == first.localAddress && prefix.datagram.datagramBytes == 3 &&
        prefix.datagram.truncated && prefix.payload[0] == 120u8, "disconnect did not restore the old listener")
    let _ = other.sendTo(bound, ByteView("z"), options: options)
    udpPayload(local, other.localAddress, "z", options)
    require(prefix.payload[0] == 120u8, "receiving another datagram changed a retained payload")
    let _ = local.sendTo(first.localAddress, ByteView("c"), options: options)
    udpPayload(first, bound, "c", options)
    let wildcard = IPSocketAddress(if (bound.isIPv6()) { "::" } else { "0.0.0.0" }, first.localAddress.port)
    local.connect(wildcard, options: options)
    require(local.remoteAddress == Some(first.localAddress), "UDP connect failed to retain the kernel-normalized peer")
    let _ = local.send(ByteView("normalized"), options: options)
    let normalized = first.receive(16, options: options)
    require(normalized.datagram.source == bound && String.fromUtf8(normalized.payload.toArray()) == "normalized",
        "normalized peer did not receive the connected datagram")
}

private func checkUdpPeerWhileReadStaged(socket: LinuxUdpSocket): Unit {
    let stop = CancellationSource()
    let storage = Array<Byte>(1, repeat: 0xffu8)
    armStagedShutdownForQualification()
    let reading = spawnScoped { =>
        expectIO(IOErrorKind.Cancelled, 0, { => socket.receiveFrom(storage, options: IOOptions(token: stop.token)); () })
    }
    awaitStagedShutdownForQualification()
    try {
        expectIO(IOErrorKind.Busy, 0, { => socket.disconnect() })
        expectIO(IOErrorKind.Busy, 0, { => socket.receiveFrom(storage); () })
    } finally { stop.cancel(); releaseStagedShutdownForQualification() }
    reading.await()
    require(storage[0] == 0xffu8, "staged receive or contending control changed the destination")
}

private func verifyUdpKernelSettings(socket: LinuxUdpSocket, ipv6: Bool, options: IOOptions): Unit {
    let initialLoopback = socket.getOption(UdpSocketOptionName.MulticastLoopback, options: options)
    let failed = try {
        socket.configure([UdpSocketSetting.MulticastLoopback(initialLoopback == 0),
            UdpSocketSetting.ReceiveBuffer(0)], options: options)
        false
    } catch (_: IllegalArgumentException) { true }
    require(failed && socket.getOption(UdpSocketOptionName.MulticastLoopback, options: options) == initialLoopback,
        "an invalid later setting changed the first option")
    let hop = if (ipv6) { UdpSocketSetting.MulticastHopLimit(13u8) } else { UdpSocketSetting.MulticastTtl(13u8) }
    let query = if (ipv6) { UdpSocketOptionName.MulticastHopLimit } else { UdpSocketOptionName.MulticastTtl }
    socket.configure([hop, UdpSocketSetting.MulticastLoopback(initialLoopback == 0),
        UdpSocketSetting.ReceiveBuffer(8192)], options: options)
    require(socket.getOption(query, options: options) == 13 &&
        socket.getOption(UdpSocketOptionName.MulticastLoopback, options: options) == 1 - initialLoopback &&
        socket.getOption(UdpSocketOptionName.ReceiveBuffer, options: options) >= 8192,
        "runtime UDP settings did not reach the kernel")
    if (!ipv6) {
        socket.configure([UdpSocketSetting.Broadcast(true)], options: options)
        require(socket.getOption(UdpSocketOptionName.Broadcast, options: options) == 1, "UDP broadcast did not turn on")
        socket.configure([UdpSocketSetting.Broadcast(false)], options: options)
        require(socket.getOption(UdpSocketOptionName.Broadcast, options: options) == 0, "UDP broadcast did not turn off")
    } else {
        require(socket.getOption(UdpSocketOptionName.Ipv6Only, options: options) == 1, "IPv6-only bind setting was lost")
    }
}

private class UdpReentrantClock <: Clock {
    private let system = SystemClock()
    private let gate = Monitor()
    private var remaining: Int64 = 0
    private var callback: ?() -> Unit = None

    func arm(close: () -> Unit): Unit {
        synchronized(gate) { remaining = 3; callback = Some(close) }
    }

    public func now(): MonotonicInstant {
        let run = synchronized(gate) {
            if (remaining == 0) { None<() -> Unit> }
            else {
                remaining--
                if (remaining == 0) { callback } else { None<() -> Unit> }
            }
        }
        if (let Some(close) <- run) { close() }
        system.now()
    }

    public func scheduleWake(at: MonotonicInstant, notify: () -> Unit): WakeToken { system.scheduleWake(at, notify) }
}

private func reentrantUdpPeerClockCanClose(): Unit {
    let clock = UdpReentrantClock()
    let streams = LinuxStreamEngine(clock: clock)
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            let socket = net.bindUdp(IPSocketAddress("127.0.0.1", 0))
            let bound = socket.localAddress
            let options = IOOptions(deadline: Some(clock.now() + 4 * Duration.second))
            clock.arm(socket.close)
            expectIO(IOErrorKind.Closed, 0, { => socket.connect(bound, options: options) })
            require(socket.remoteAddress.isNone(), "reentrant close left a visible peer")
            net.bindUdp(bound).close()
            println("[net] udp-clock reentrant-close=joined old-bind=reusable")
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
}
