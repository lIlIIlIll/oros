/*
 * Managed network settlement, through public entry points only.
 *
 * Every fact below comes from a real kernel descriptor or from a decision the
 * engine itself published; nothing is inferred from a delay.
 *
 *   1. A delivered connection is a real duplex descriptor: bytes move both ways
 *      over the returned `TcpConnection`, the two ends report reciprocal
 *      addresses, and the peer sees a real EOF when its owner closes.
 *   2. Two public callers refused in the same window are both released with the
 *      original refusal. The stream lane is retired first, so the network lane
 *      really takes a connected descriptor and really fails to adopt it; the
 *      acquisition reservation must come back each time, and the datagram lane
 *      must still carry real bytes afterwards.
 *   3. `shutdown` returns, fences admission, and subsequent endpoint creation is
 *      `Closed`.
 *
 * All work runs inside one registered task scope, exactly as an application
 * must run it: acquisition installs a retirement registration and refuses to
 * start without a scope.
 */
package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.io.*
import oros.net.*
import oros.time.*
import oros_linux.LinuxStreamEngine
import oros_linux.net.{LinuxNetworkEngine, LinuxTcpListener}
import std.net.IPSocketAddress

/* Sharing a domain is the only meaningful clock identity for an interface. */
private func settlementSameClock(left: Clock, right: Clock): Bool {
    refEq(left.now().domain, right.now().domain)
}

/* One real duplex exchange over a delivered connection. */
private func settlementExchange(connection: TcpConnection, other: TcpConnection, first: ByteView,
    second: ByteView): Unit {
    let out = connection.views.direct.writer.getOrThrow()
    let inBound = other.views.direct.reader.getOrThrow()
    let back = other.views.direct.writer.getOrThrow()
    let inbound = connection.views.direct.reader.getOrThrow()
    let received = Array<Byte>(first.size, repeat: 0)
    require(out.write(first, options: IOOptions()) == first.size &&
        inBound.read(received, options: IOOptions()) == first.size &&
        received[0] == first[0] && received[first.size - 1] == first[first.size - 1],
        "the delivered descriptor did not carry the sending direction's bytes")
    let reversed = Array<Byte>(second.size, repeat: 0)
    require(back.write(second, options: IOOptions()) == second.size &&
        inbound.read(reversed, options: IOOptions()) == second.size &&
        reversed[0] == second[0] && reversed[second.size - 1] == second[second.size - 1],
        "the reverse direction over the same descriptor lost its bytes")
}

private func settlementClose(views: StreamViews): Unit {
    if (!views.direct.isClosed()) { spawnScoped { views.direct.close() }.await() }
}

/* One refused public caller, reduced to its own class. */
private func settlementRefusedConnect(net: LinuxNetworkEngine, listener: LinuxTcpListener): Int64 {
    expectIO(IOErrorKind.Closed, 0, { => net.connect(listener.localAddress, options: IOOptions()); () })
    1
}

/*
 * A real delivered connection, then its owner's close observed as peer EOF.
 */
private func settlementDelivery(net: LinuxNetworkEngine, loop: IPSocketAddress,
    streams: LinuxStreamEngine): Unit {
    let listener = net.listen(loop)
    let accepting = spawnScoped { listener.accept(options: IOOptions()) }
    let target = IPSocketAddress("0.0.0.0", listener.localAddress.port)
    let outgoing = net.connect(target, options: IOOptions())
    let incoming = accepting.await()
    try {
        require(outgoing.remoteAddress == incoming.localAddress && outgoing.remoteAddress != target &&
            incoming.remoteAddress == outgoing.localAddress, "TCP metadata reported the requested address instead of the kernel peer")
        require(settlementSameClock(net.clock, streams.clock) &&
            settlementSameClock(outgoing.views.direct.clock, streams.clock) &&
            settlementSameClock(incoming.views.direct.clock, streams.clock),
            "the network lane did not run on the stream engine's own clock")
        settlementExchange(outgoing, incoming, ByteView("ab"), ByteView("cd"))
        settlementClose(outgoing.views)
        let tail = Array<Byte>(1, repeat: 0x58)
        require(incoming.views.direct.reader.getOrThrow().read(tail, options: IOOptions()) == 0,
            "the delivered descriptor was not closed by its owner")
    } finally {
        settlementClose(incoming.views)
        settlementClose(outgoing.views)
        listener.close()
    }
}

/*
 * Two public callers refused in the same window, then the lane still works.
 *
 * The stream lane is retired before the network engine is built, so every
 * connect takes a real descriptor out of the native record and fails at adopt.
 * Both concurrent callers and a third sequential one must see `Closed(0)`, and
 * the datagram lane must still move real bytes: neither the descriptor nor the
 * acquisition slot was lost.
 */
private func settlementAdoptionRefusal(clock: Clock, loop: IPSocketAddress): Int64 {
    let streams = LinuxStreamEngine(clock: clock)
    streams.shutdown()
    var refusals: Int64 = 0
    let net = LinuxNetworkEngine(streams: streams, requestCapacity: 4)
    try {
        let listener = net.listen(loop)
        try {
            let first = spawnScoped { settlementRefusedConnect(net, listener) }
            let second = spawnScoped { settlementRefusedConnect(net, listener) }
            refusals = first.await() + second.await() + settlementRefusedConnect(net, listener)
        } finally {
            listener.close()
        }
        let sender = net.bindDatagram(loop)
        let receiver = net.bindDatagram(loop)
        try {
            let payload: Array<Byte> = [0x6d, 0x6e]
            sender.sendTo(receiver.localAddress, ByteView(payload), options: IOOptions())
            let destination = Array<Byte>(2, repeat: 0x58)
            let datagram = receiver.receiveFrom(destination, options: IOOptions())
            require(datagram.transferred == 2 && destination[0] == 0x6d && destination[1] == 0x6e,
                "the successor datagram lane did not move its real bytes")
        } finally {
            sender.close()
            receiver.close()
        }
    } finally {
        net.shutdown()
    }
    refusals
}


func netSettlement(): Unit {
    spawnScoped { => settlementRun() }.await()
}

private func settlementRun(): Unit {
    let clock = ManualClock()
    let loop = IPSocketAddress("127.0.0.1", 0)
    let streams = LinuxStreamEngine(clock: clock)
    try {
        let net = LinuxNetworkEngine(streams: streams, requestCapacity: 4)
        try {
            settlementDelivery(net, loop, streams)
        } finally {
            net.shutdown()
        }
        /* Only acquisition is fenced; every later call is a closed lane. */
        expectIO(IOErrorKind.Closed, 0, { => net.listen(loop); () })
        expectIO(IOErrorKind.Closed, 0, { => net.bindDatagram(loop); () })
    } finally {
        streams.shutdown()
    }
    let refusals = settlementAdoptionRefusal(clock, loop)
    println("[net] settlement descriptor=bidirectional refusals=${refusals} " +
        "successor=admitted shutdown=fenced")
}
