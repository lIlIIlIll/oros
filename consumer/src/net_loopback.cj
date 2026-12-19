package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.net.{DatagramSocket, NetworkErrorCode, NetworkIOException, TcpConnection, TcpListenOptions, TcpListener,
    TcpListenerOptionName, TcpSocketOptions, TcpStreamOptionName, TcpStreamSetting, UdpBindOptions,
    UdpSocketOptionName, UdpSocketSetting}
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
                verifyAcceptedSocketOptions(net, loop)
                verifyListenerQueryHoldsTheAccept(loop)
                verifyUdpFailureRecovery(net, loop)
                verifyUdpPeerControl(net, loop)
                verifyUdpPeerControl(net, IPSocketAddress("::1", 0))
            }.await()
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
    reentrantUdpPeerClockCanClose()
}

/*
 * The listener's accepted profile and the client's own profile are different
 * on purpose: `noDelay` and `keepAlive` are inverted. Both are read back from
 * the kernel on the two connected sockets, so a provider that silently used
 * one profile for both, or applied the accepted profile after publication,
 * fails here.
 */
private func verifyAcceptedSocketOptions(net: LinuxNetworkEngine, loop: IPSocketAddress): Unit {
    let options = IOOptions().withTimeout(5 * Duration.second, net.clock)
    let listener = net.listen(loop, TcpListenOptions(
        accepted: Some(TcpSocketOptions(noDelay: false, keepAlive: true))))
    try {
        require(listener.getOption(TcpListenerOptionName.ReuseAddress) == 1, "listener lost address reuse")
        let outgoing = net.connect(listener.localAddress, TcpSocketOptions(), options: options)
        try {
            let incoming = listener.accept(options: options)
            try {
                let client = outgoing.socketOptions.getOrThrow()
                let accepted = incoming.socketOptions.getOrThrow()
                require(client.get(TcpStreamOptionName.NoDelay, options: options) == 1 &&
                    accepted.get(TcpStreamOptionName.NoDelay, options: options) == 0 &&
                    client.get(TcpStreamOptionName.KeepAlive, options: options) == 0 &&
                    accepted.get(TcpStreamOptionName.KeepAlive, options: options) == 1,
                    "accepted-socket options did not override the client defaults")
                accepted.configure([TcpStreamSetting.NoDelay(true), TcpStreamSetting.KeepAlive(false)], options: options)
                require(accepted.get(TcpStreamOptionName.NoDelay, options: options) == 1 &&
                    accepted.get(TcpStreamOptionName.KeepAlive, options: options) == 0,
                    "accepted socket did not take its live settings")
                verifyAcceptedByte(outgoing, incoming, 17u8, options)
                require(incoming.views.direct.writer.getOrThrow().write(ByteView("o"), options: options) == 1,
                    "the accepted stream lost its write after option application")
                let byte = Array<Byte>(1, repeat: 0)
                require(outgoing.views.direct.reader.getOrThrow().read(byte, options: options) == 1 &&
                    byte[0] == b'o', "the accepted stream lost its byte after option application")
            } finally { incoming.views.direct.close(options: options) }
        } finally { outgoing.views.direct.close(options: options) }
    } finally { listener.close() }
    println("[net] tcp options accepted noDelay=0/1 keepAlive=1/0 payload=o")
}

private func verifyAcceptedByte(client: TcpConnection, peer: TcpConnection, value: Byte, options: IOOptions): Unit {
    require(client.views.direct.writer.getOrThrow().write(ByteView([value]), options: options) == 1,
        "client did not send the witness byte")
    let received = [0u8]
    require(peer.views.direct.reader.getOrThrow().read(received, options: options) == 1 && received[0] == value,
        "accepted socket lost the witness byte")
}

/*
 * A listener option query is exclusive with one live accept on that listener.
 *
 * Liveness is not a delay: `AcceptParkClock` parks the accept inside its own
 * deadline registration, which the engine performs after the request was
 * pinned, prepared and charged. A query issued while that clock is parked
 * therefore competes with an admitted accept and must be refused with the
 * structured `Busy`. Dialing then delivers that accept, and the same listener
 * answers queries again.
 */
private class AcceptParkClock <: Clock {
    private let system = SystemClock()
    private let gate = Monitor()
    private var entered = false
    private var released = false

    public func now(): MonotonicInstant { system.now() }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        synchronized(gate) {
            entered = true
            gate.notifyAll()
            while (!released) { gate.wait() }
        }
        system.scheduleWake(at, onDue)
    }

    func awaitParked(): Unit { synchronized(gate) { while (!entered) { gate.wait() } } }

    func release(): Unit { synchronized(gate) { released = true; gate.notifyAll() } }
}

private func verifyListenerQueryHoldsTheAccept(loop: IPSocketAddress): Unit {
    let clock = AcceptParkClock()
    let streams = LinuxStreamEngine(clock: clock)
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            spawnScoped { =>
                let options = IOOptions(deadline: Some(clock.now() + 5 * Duration.second))
                let listener = net.listen(loop)
                try {
                    require(listener.getOption(TcpListenerOptionName.ReuseAddress) == 1 &&
                        listener.getOption(TcpListenerOptionName.ReusePort) == 0,
                        "listener did not report its own bound policy")
                    let accepting = spawnScoped { listener.accept(options: options) }
                    clock.awaitParked()
                    try {
                        expectIO(IOErrorKind.Busy, 0,
                            { => listener.getOption(TcpListenerOptionName.ReceiveBuffer); () })
                        expectIO(IOErrorKind.Busy, 0,
                            { => listener.getOption(TcpListenerOptionName.ReuseAddress); () })
                    } finally { clock.release() }
                    let outgoing = net.connect(listener.localAddress, options: options)
                    try {
                        let incoming = accepting.await()
                        try {
                            require(incoming.remoteAddress == outgoing.localAddress,
                                "the parked accept delivered another peer")
                            verifyAcceptedByte(outgoing, incoming, 11u8, options)
                        } finally { incoming.views.direct.close(options: options) }
                    } finally { outgoing.views.direct.close(options: options) }
                    require(listener.getOption(TcpListenerOptionName.SendBuffer) > 0 &&
                        listener.getOption(TcpListenerOptionName.ReuseAddress) == 1,
                        "listener option query did not recover after the accept retired")
                } finally { listener.close() }
            }.await()
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
    println("[net] tcp listener-query live-accept=Busy(0) recovered=1")
}

private func verifyUdpFailureRecovery(net: LinuxNetworkEngine, loop: IPSocketAddress): Unit {
    let options = IOOptions().withTimeout(5 * Duration.second, net.clock)
    let sender = net.bindUdp(loop, options: options)
    try {
        let peer = net.bindUdp(loop, options: options)
        try {
            verifyUdpFailureKeepsTheSocket(sender, peer, options)
            verifyDatagramOwnership(sender, peer, options)
        }
        finally { peer.close() }
    } finally { sender.close() }
    println("[net] udp refusals invalid-buffer=refused oversize=MessageTooLarge(0) max=65507 after=after")
}

// Wirestack m8_002_udp_test.cj (d496a242, Apache-2.0): keep two received
// datagrams live across another receive, including a nonzero send offset.
private func verifyDatagramOwnership(sender: LinuxUdpSocket, peer: LinuxUdpSocket, options: IOOptions): Unit {
    let framed = ByteView([0xffu8, 1u8, 2u8, 0xffu8])
    require(sender.sendTo(peer.localAddress, framed.slice(1, 2), options: options) == 2, "UDP slice length")
    require(sender.sendTo(peer.localAddress, ByteView([3u8, 4u8, 5u8]), options: options) == 3, "UDP length")
    let first = peer.receive(8, options: options)
    let second = peer.receive(3, options: options)
    require(first.datagram.source == sender.localAddress && second.datagram.source == sender.localAddress &&
        !first.datagram.truncated && !second.datagram.truncated, "UDP source or exact-capacity truncation")
    require(first.payload.toArray() == [1u8, 2u8] && second.payload.toArray() == [3u8, 4u8, 5u8],
        "UDP slice crossed a datagram boundary")
    require(sender.sendTo(peer.localAddress, ByteView([9u8, 8u8]), options: options) == 2, "UDP successor length")
    let third = peer.receive(8, options: options)
    require(third.payload.toArray() == [9u8, 8u8] && first.payload.toArray() == [1u8, 2u8] &&
        second.payload.toArray() == [3u8, 4u8, 5u8], "UDP receive overwrote a retained payload")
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
        require(dual.getOption(TcpListenerOptionName.Ipv6Only) == 0, "dual-stack listener reported IPv6-only")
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
    local.disconnect(options: options)
    require(local.remoteAddress.isNone() && local.localAddress == bound, "repeated disconnect changed the binding")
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
    require(local.sendTo(first.localAddress, ByteView("c"), options: options) == 1, "sendTo after disconnect")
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

/*
 * A refused input keeps the bound socket usable. Neither refusal below reaches
 * the kernel as a partial send: the static batch is rejected by Oros and the
 * oversized datagram is refused before any syscall. Afterwards the same socket
 * still transmits a real datagram to a real peer, including the largest IPv4
 * UDP payload, which proves both the recovery and the exact size bound.
 */
private func verifyUdpFailureKeepsTheSocket(socket: LinuxUdpSocket, peer: LinuxUdpSocket, options: IOOptions): Unit {
    let refusedBatch = try {
        socket.configure([UdpSocketSetting.ReceiveBuffer(0)], options: options)
        false
    } catch (_: IllegalArgumentException) { true }
    require(refusedBatch, "an invalid UDP buffer size reached the kernel")
    let oversize = ByteView(Array<Byte>(65508, repeat: 0x41))
    let refusedSend = try {
        let _ = socket.sendTo(peer.localAddress, oversize, options: options)
        false
    } catch (failure: NetworkIOException) {
        match (failure.code) {
            case NetworkErrorCode.MessageTooLarge => failure.transferred == 0 && failure.nativeStatus == 0
            case _ => false
        }
    }
    require(refusedSend, "an oversized IPv4 datagram was not refused before the kernel")
    let maximum = ByteView(Array<Byte>(65507, { index => UInt8(index % 251) }))
    require(socket.sendTo(peer.localAddress, maximum, options: options) == 65507,
        "the largest IPv4 UDP payload was not transmitted whole")
    let whole = peer.receive(65507, options: options)
    require(whole.datagram.source == socket.localAddress && whole.datagram.datagramBytes == 65507 &&
        !whole.datagram.truncated && whole.payload.size == maximum.size,
        "the maximum datagram did not arrive whole from the refused socket")
    require(socket.sendTo(peer.localAddress, ByteView("after"), options: options) == 5,
        "a refused input left the UDP socket unusable")
    let tail = peer.receive(8, options: options)
    require(String.fromUtf8(tail.payload.toArray()) == "after", "the socket did not send after its refusals")
    for (index in 0..maximum.size) {
        require(whole.payload[index] == maximum[index], "a later receive changed the retained UDP payload")
    }
}

/*
 * The closed UDP setting set is validated as a whole before any syscall, and a
 * setting that belongs to the other address family is refused as unsupported
 * rather than silently ignored. Every refusal is checked for "current value
 * unchanged" so a partially applied batch would fail here.
 */
private func verifyUdpOptionDomainRules(socket: LinuxUdpSocket, ipv6: Bool, options: IOOptions): Unit {
    let before = socket.getOption(UdpSocketOptionName.ReceiveBuffer, options: options)
    for (rejectedSize in [-1i64, 0i64, Int64(Int32.Max) + 1]) {
        let refused = try {
            socket.configure([UdpSocketSetting.ReceiveBuffer(rejectedSize)], options: options)
            false
        } catch (_: IllegalArgumentException) { true }
        require(refused, "UDP receive buffer ${rejectedSize} reached the kernel")
        require(socket.getOption(UdpSocketOptionName.ReceiveBuffer, options: options) == before,
            "a refused UDP buffer size changed the socket")
    }
    let duplicate = try {
        socket.configure([UdpSocketSetting.ReceiveBuffer(4096), UdpSocketSetting.ReceiveBuffer(8192)],
            options: options)
        false
    } catch (_: IllegalArgumentException) { true }
    require(duplicate && socket.getOption(UdpSocketOptionName.ReceiveBuffer, options: options) == before,
        "a duplicated UDP setting mutated the socket")
    let crossFamily = try {
        let wrongFamily: Array<UdpSocketSetting> = if (ipv6) {
            [UdpSocketSetting.Broadcast(true)]
        } else { [UdpSocketSetting.MulticastHopLimit(1u8)] }
        socket.configure(wrongFamily, options: options)
        false
    } catch (failure: NetworkIOException) {
        /* The refusal is decided before any syscall, so it carries no errno. */
        match (failure.code) {
            case NetworkErrorCode.Unsupported => failure.transferred == 0 && failure.nativeStatus == 0
            case _ => false
        }
    }
    require(crossFamily && socket.getOption(UdpSocketOptionName.ReceiveBuffer, options: options) == before,
        "a setting from the other family was accepted or changed the socket")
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
    verifyUdpOptionDomainRules(socket, ipv6, options)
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
