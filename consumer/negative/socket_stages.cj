package socket_stages

import oros.net.{TcpListenerOptionName, TcpStreamSetting, UdpBindOptions, UdpSocketSetting}

func wrongStreamTargets(): Unit {
    let _ = TcpStreamSetting.ReuseAddress(true)
    let _ = TcpStreamSetting.ReusePort(true)
    let _ = TcpStreamSetting.Broadcast(true)
    let _ = TcpStreamSetting.MulticastTtl(1)
    let _ = TcpStreamSetting.Ipv6Only(true)
    let _ = TcpStreamSetting.MulticastInterface(0)
    let _ = TcpStreamSetting.MulticastHopLimit(1)
    let _ = TcpStreamSetting.MulticastLoopback(true)
}

func wrongListenerQueries(): Unit {
    let _ = TcpListenerOptionName.NoDelay
    let _ = TcpListenerOptionName.KeepAlive
    let _ = TcpListenerOptionName.Broadcast
    let _ = TcpListenerOptionName.MulticastTtl
    let _ = TcpListenerOptionName.MulticastInterface
    let _ = TcpListenerOptionName.MulticastHopLimit
    let _ = TcpListenerOptionName.MulticastLoopback
}

func wrongUdpTargets(): Unit {
    let _ = UdpSocketSetting.NoDelay(true)
    let _ = UdpSocketSetting.KeepAlive(true)
    let _ = UdpSocketSetting.Ipv6Only(true)
    let _ = UdpSocketSetting.ReuseAddress(true)
    let _ = UdpSocketSetting.ReusePort(true)
    let _ = UdpBindOptions(broadcast: true)
    let _ = UdpBindOptions(multicastTtl: 1)
    let _ = UdpBindOptions(multicastInterface: 0)
    let _ = UdpBindOptions(multicastLoopback: true)
}
