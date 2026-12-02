package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.{IOErrorKind, IOOptions}
import oros.net.{DatagramSocket, TcpDialer, TcpListener}
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.net.IPSocketAddress

func linuxNetworkLoopback(): Unit {
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            let loop = IPSocketAddress("127.0.0.1", 0)
            let listener = net.listen(loop)
            let first = net.bindDatagram(loop)
            let second = net.bindDatagram(loop)
            netLoopback(net, listener, first, second)
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
}

/* Exercise public, already assembled capabilities. The caller selects the
 * actual Linux backend and closes its engine after these scopes have retired. */
func netLoopback(dialer: TcpDialer, listener: TcpListener, first: DatagramSocket, second: DatagramSocket): Unit {
    let stop = CancellationSource()
    stop.cancel()
    let cancelled = IOOptions(token: stop.token)
    let options = IOOptions()
    spawnScoped {
        expectIO(IOErrorKind.Cancelled, 0, { => dialer.connect(listener.localAddress, options: cancelled); () })
        expectIO(IOErrorKind.Cancelled, 0, { => listener.accept(options: cancelled); () })
        let accepting = spawnScoped { listener.accept(options: options) }
        let outgoing = dialer.connect(listener.localAddress, options: options)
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
