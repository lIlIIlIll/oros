/* Adapted from Wirestack d496a242, src/net/m9_002_socket_option_test.cj
 * (Apache-2.0). Read the effective Linux values on the same socket. */
package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.CancellationSource
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.net.{NetworkErrorCode, NetworkIOException, UdpBindOptions, UdpSocketOptionName, UdpSocketSetting}
import oros_linux.net.{LinuxNetworkEngine, LinuxUdpSocket}
import std.net.IPSocketAddress

func linuxSocketParity(net: LinuxNetworkEngine): Unit {
    let loop = IPSocketAddress("127.0.0.1", 0)
    let socket = net.bindUdp(loop, configuration: UdpBindOptions(reuseAddress: true, reusePort: true,
        receiveBufferBytes: Some(1), sendBufferBytes: Some(1)))
    try {
        parityBufferExtremes(socket)
        parityIpv4Controls(socket)
        parityBatchRefusal(socket)
        parityNativePrefix(net, socket, loop)
        parityStoppedControl(socket)
    } finally { socket.close() }
    let v6 = net.bindUdp(IPSocketAddress("::1", 0), configuration: UdpBindOptions(ipv6Only: Some(true)))
    try { parityIpv6Controls(v6) } finally { v6.close() }
    println("[parity] udp=clamped effective=8192,8192 ttl=255,0 ipv6-hops=255 prefix=1 stopped=no-effect")
}

private func rejectSetting(socket: LinuxUdpSocket, settings: Array<UdpSocketSetting>): Unit {
    try {
        socket.configure(settings)
        throw IllegalStateException("invalid UDP settings accepted")
    } catch (_: IllegalArgumentException) { () }
}

private func parityBufferExtremes(socket: LinuxUdpSocket): Unit {
    require(socket.getOption(UdpSocketOptionName.ReceiveBuffer) > 1 && socket.getOption(UdpSocketOptionName.SendBuffer) > 1,
        "Linux minimum socket buffer was not applied")
    let maximum = Int64(Int32.Max)
    socket.configure([UdpSocketSetting.ReceiveBuffer(maximum), UdpSocketSetting.SendBuffer(maximum)])
    let receive = socket.getOption(UdpSocketOptionName.ReceiveBuffer)
    let send = socket.getOption(UdpSocketOptionName.SendBuffer)
    require(receive > 1 && receive < maximum && send > 1 && send < maximum, "Linux maximum buffer not clamped")
    rejectSetting(socket, [UdpSocketSetting.ReceiveBuffer(-1)])
    rejectSetting(socket, [UdpSocketSetting.SendBuffer(0)])
    rejectSetting(socket, [UdpSocketSetting.ReceiveBuffer(maximum + 1)])
    require(socket.getOption(UdpSocketOptionName.ReceiveBuffer) == receive &&
        socket.getOption(UdpSocketOptionName.SendBuffer) == send, "refused buffer mutated the socket")
}

private func parityIpv4Controls(socket: LinuxUdpSocket): Unit {
    require(socket.getOption(UdpSocketOptionName.ReuseAddress) == 1 && socket.getOption(UdpSocketOptionName.ReusePort) == 1,
        "bind-time reuse option lost")
    socket.configure([UdpSocketSetting.ReceiveBuffer(4096), UdpSocketSetting.SendBuffer(4096),
        UdpSocketSetting.Broadcast(true), UdpSocketSetting.MulticastTtl(255),
        UdpSocketSetting.MulticastLoopback(false), UdpSocketSetting.MulticastInterface(0)])
    require(socket.getOption(UdpSocketOptionName.ReceiveBuffer) == 8192 &&
        socket.getOption(UdpSocketOptionName.SendBuffer) == 8192, "expected Linux doubled buffer sizes")
    require(socket.getOption(UdpSocketOptionName.Broadcast) == 1 && socket.getOption(UdpSocketOptionName.MulticastTtl) == 255 &&
        socket.getOption(UdpSocketOptionName.MulticastLoopback) == 0, "IPv4 controls not effective")
    try {
        let _ = socket.getOption(UdpSocketOptionName.MulticastInterface)
        throw IllegalStateException("IPv4 multicast interface unexpectedly readable")
    } catch (error: NetworkIOException) {
        if (let NetworkErrorCode.Unsupported <- error.code) {
            require(error.transferred == 0 && error.nativeStatus == 95, "unexpected multicast interface refusal")
        } else { throw error }
    }
    socket.configure([UdpSocketSetting.MulticastTtl(0), UdpSocketSetting.Broadcast(false),
        UdpSocketSetting.MulticastLoopback(true)])
    require(socket.getOption(UdpSocketOptionName.MulticastTtl) == 0 && socket.getOption(UdpSocketOptionName.Broadcast) == 0 &&
        socket.getOption(UdpSocketOptionName.MulticastLoopback) == 1, "IPv4 controls did not reset")
}

private func parityBatchRefusal(socket: LinuxUdpSocket): Unit {
    let first = UdpSocketSetting.Broadcast(true)
    rejectSetting(socket, [first, UdpSocketSetting.ReceiveBuffer(0)])
    rejectSetting(socket, [first, UdpSocketSetting.Broadcast(false)])
    rejectSetting(socket, [first, UdpSocketSetting.SendBuffer(2147483648)])
    rejectSetting(socket, [first, UdpSocketSetting.MulticastInterface(2147483648u32)])
    rejectSetting(socket, Array<UdpSocketSetting>(13, repeat: first))
    require(socket.getOption(UdpSocketOptionName.Broadcast) == 0, "invalid batch applied an earlier valid setting")
}

private func parityNativePrefix(net: LinuxNetworkEngine, socket: LinuxUdpSocket, loop: IPSocketAddress): Unit {
    socket.configure([UdpSocketSetting.MulticastTtl(1)])
    try {
        socket.configure([UdpSocketSetting.Broadcast(true), UdpSocketSetting.MulticastInterface(2147483647u32),
            UdpSocketSetting.MulticastTtl(77)])
        throw IllegalStateException("missing multicast interface accepted")
    } catch (failure: IOException) {
        // Linux may report the missing address (EADDRNOTAVAIL) or device (ENODEV).
        let missing = failure.nativeStatus == 99 || failure.nativeStatus == 19
        require(failure.kind == IOErrorKind.Other && missing && failure.transferred == 0,
            "expected a native refusal for the absent multicast interface")
    }
    require(socket.getOption(UdpSocketOptionName.Broadcast) == 1 && socket.getOption(UdpSocketOptionName.MulticastTtl) == 1,
        "native failure lost the accepted prefix or applied the suffix")
    let peer = net.bindUdp(loop)
    try {
        require(socket.sendTo(peer.localAddress, ByteView([91u8]), options: IOOptions()) == 1, "UDP recovery send failed")
        let received = peer.receive(4, options: IOOptions())
        require(received.datagram.source == socket.localAddress && received.payload.toArray() == [91u8],
            "native refusal lost the original socket")
    } finally { peer.close() }
}

private func parityStoppedControl(socket: LinuxUdpSocket): Unit {
    socket.configure([UdpSocketSetting.Broadcast(false)])
    let stop = CancellationSource()
    stop.cancel()
    let cancelled = IOOptions(token: stop.token)
    let expired = IOOptions(deadline: Some(socket.clock.now()))
    let enable = [UdpSocketSetting.Broadcast(true)]
    expectIO(IOErrorKind.Cancelled, 0, { => socket.configure(enable, options: cancelled) })
    expectIO(IOErrorKind.TimedOut, 0, { => socket.configure(enable, options: expired) })
    expectIO(IOErrorKind.TimedOut, 0, { => let _ = socket.getOption(UdpSocketOptionName.Broadcast, options: expired) })
    require(socket.getOption(UdpSocketOptionName.Broadcast) == 0, "stopped control changed the socket")
    socket.configure(enable)
    require(socket.getOption(UdpSocketOptionName.Broadcast) == 1, "stopped control made socket unusable")
    socket.close()
    expectIO(IOErrorKind.Closed, 0, { => let _ = socket.getOption(UdpSocketOptionName.Broadcast) })
    expectIO(IOErrorKind.Cancelled, 0, { => let _ = socket.getOption(UdpSocketOptionName.Broadcast, options: cancelled) })
}

private func parityIpv6Controls(socket: LinuxUdpSocket): Unit {
    require(socket.getOption(UdpSocketOptionName.Ipv6Only) == 1, "IPv6-only bind lost")
    socket.configure([UdpSocketSetting.MulticastHopLimit(255), UdpSocketSetting.MulticastInterface(0),
        UdpSocketSetting.MulticastLoopback(false)])
    require(socket.getOption(UdpSocketOptionName.MulticastHopLimit) == 255 &&
        socket.getOption(UdpSocketOptionName.MulticastInterface) == 0 &&
        socket.getOption(UdpSocketOptionName.MulticastLoopback) == 0, "IPv6 controls not effective")
    for (wrong in [UdpSocketSetting.Broadcast(true), UdpSocketSetting.MulticastTtl(1)]) {
        try {
            socket.configure([wrong])
            throw IllegalStateException("IPv4 setting applied to IPv6 socket")
        } catch (failure: NetworkIOException) {
            require(match (failure.code) { case Unsupported => true; case _ => false }, "wrong family error")
        }
    }
    require(socket.getOption(UdpSocketOptionName.Ipv6Only) == 1, "refusal changed IPv6 bind setting")
}
