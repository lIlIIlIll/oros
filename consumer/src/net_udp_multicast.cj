package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.io.{IOException, IOOptions}
import oros.net.{NetworkErrorCode, NetworkIOException, UdpBindOptions, UdpSocketSetting}
import oros_linux.LinuxStreamEngine
import oros_linux.net.{LinuxNetworkEngine, LinuxUdpSocket}
import std.convert.Parsable
import std.net.{IPSocketAddress, IPv6Address}

func linuxUdpMulticast(interfaceText: String): Unit {
    let interfaceIndex = UInt32.parse(interfaceText)
    require(interfaceIndex > 0, "multicast requires the explicit fixture interface")
    spawnScoped { =>
        let streams = LinuxStreamEngine()
        try {
            let net = LinuxNetworkEngine(streams: streams)
            try {
                verifyMulticastPackets(net, interfaceIndex, ipv6: false)
                verifyMulticastPackets(net, interfaceIndex, ipv6: true)
                verifyBroadcastPackets(net)
            } finally { net.shutdown() }
        } finally { streams.shutdown() }
    }.await()
}

private func verifyMulticastPackets(net: LinuxNetworkEngine, index: UInt32, ipv6!: Bool): Unit {
    let options = IOOptions(deadline: Some(net.clock.now() + 6 * Duration.second))
    let host = if (ipv6) { "2001:db8:1::1" } else { "192.0.2.1" }
    let wildcard = IPSocketAddress(if (ipv6) { "::" } else { "0.0.0.0" }, 0)
    let settings = UdpBindOptions(ipv6Only: if (ipv6) { Some(true) } else { None<Bool> })
    let receiver = net.bindUdp(wildcard, configuration: settings, options: options)
    try {
        let sender = net.bindUdp(IPSocketAddress(host, 0), configuration: settings, options: options)
        try { sendMulticastPackets(sender, receiver, index, options, ipv6: ipv6) }
        finally { sender.close() }
    } finally { receiver.close() }
    println("[udp multicast] family=${if (ipv6) { 6 } else { 4 }} join=received leave=not-delivered capacity=16")
}

private func sendMulticastPackets(sender: LinuxUdpSocket, receiver: LinuxUdpSocket, index: UInt32,
    options: IOOptions, ipv6!: Bool): Unit {
    let port = receiver.localAddress.port
    let group = IPSocketAddress(if (ipv6) { "ff02::115" } else { "239.10.15.17" }, port)
    let target = if (ipv6) {
        let address = (group.address as IPv6Address).getOrThrow()
        IPSocketAddress(address.scope(index), port)
    } else { group }
    sender.configure([UdpSocketSetting.MulticastInterface(index), UdpSocketSetting.MulticastLoopback(true)], options: options)
    receiver.joinMulticastGroup(group.address, interfaceIndex: index, options: options)
    let duplicate = try { receiver.joinMulticastGroup(group.address, interfaceIndex: index, options: options); false }
        catch (error: NetworkIOException) {
            match (error.code) { case NetworkErrorCode.InvalidState => error.transferred == 0; case _ => false }
        }
    require(duplicate, "duplicate multicast membership was admitted")
    let _ = sender.sendTo(target, ByteView("joined"), options: options)
    udpControlPayload(receiver, sender.localAddress, "joined", options)
    receiver.leaveMulticastGroup(group.address, interfaceIndex: index, options: options)
    let _ = sender.sendTo(target, ByteView("must not arrive"), options: options)
    let _ = sender.sendTo(IPSocketAddress(sender.localAddress.address, port), ByteView("unicast"), options: options)
    udpControlPayload(receiver, sender.localAddress, "unicast", options)
    verifyMembershipCapacity(receiver, index, ipv6, options)
}

private func verifyMembershipCapacity(receiver: LinuxUdpSocket, index: UInt32, ipv6: Bool, options: IOOptions): Unit {
    let groups = Array(17, { i: Int64 =>
        IPSocketAddress(if (ipv6) { "ff02::2${i}" } else { "239.10.16.${i + 1}" }, 0).address
    })
    for (i in 0..16) { receiver.joinMulticastGroup(groups[i], interfaceIndex: index, options: options) }
    let full = try { receiver.joinMulticastGroup(groups[16], interfaceIndex: index, options: options); false }
        catch (error: NetworkIOException) {
            match (error.code) { case NetworkErrorCode.ResourceExhausted => error.transferred == 0; case _ => false }
        }
    require(full, "multicast membership admission exceeded sixteen")
    receiver.leaveMulticastGroup(groups[0], interfaceIndex: index, options: options)
    receiver.joinMulticastGroup(groups[16], interfaceIndex: index, options: options)
}

private func verifyBroadcastPackets(net: LinuxNetworkEngine): Unit {
    let options = IOOptions(deadline: Some(net.clock.now() + 4 * Duration.second))
    let receiver = net.bindUdp(IPSocketAddress("0.0.0.0", 0))
    try {
        let sender = net.bindUdp(IPSocketAddress("192.0.2.1", 0))
        try {
            let to = IPSocketAddress("192.0.2.255", receiver.localAddress.port)
            rejectBroadcast(sender, to, options)
            sender.configure([UdpSocketSetting.Broadcast(true)], options: options)
            let _ = sender.sendTo(to, ByteView("broadcast"), options: options)
            udpControlPayload(receiver, sender.localAddress, "broadcast", options)
            sender.configure([UdpSocketSetting.Broadcast(false)], options: options)
            rejectBroadcast(sender, to, options)
        } finally { sender.close() }
    } finally { receiver.close() }
    println("[udp broadcast] disabled=EACCES enabled=received disabled-again=EACCES")
}

private func rejectBroadcast(sender: LinuxUdpSocket, to: IPSocketAddress, options: IOOptions): Unit {
    let refused = try { let _ = sender.sendTo(to, ByteView("must not arrive"), options: options); false }
        catch (error: IOException) { error.nativeStatus == 13 && error.transferred == 0 }
    require(refused, "broadcast with SO_BROADCAST disabled did not report EACCES(0)")
}

private func udpControlPayload(receiver: LinuxUdpSocket, source: IPSocketAddress, payload: String, options: IOOptions): Unit {
    let result = receiver.receive(32, options: options)
    require(result.datagram.source == source && result.datagram.datagramBytes == payload.size &&
        String.fromUtf8(result.payload.toArray()) == payload, "UDP packet was not from the intended sender and group")
}
