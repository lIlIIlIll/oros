package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.io.{IOException, IOErrorKind, IOOptions}
import oros.time.{Clock, MonotonicInstant, WakeToken}
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.net.IPSocketAddress

// The kernel accepted the datagram, but the original acquisition is still
// unregistering its deadline. The network credit is live for that whole window.
private class NetCleanupGate <: Clock {
    private let base = ManualClock()
    let entered = Latch()
    let resume = Latch()
    public func now(): MonotonicInstant { base.now() }
    public func scheduleWake(at: MonotonicInstant, callback: () -> Unit): WakeToken {
        NetHeldWake(base.scheduleWake(at, callback), entered, resume)
    }
}

private class NetHeldWake <: WakeToken {
    private let base: WakeToken
    private let entered: Latch
    private let resume: Latch
    init(base: WakeToken, entered: Latch, resume: Latch) {
        this.base = base
        this.entered = entered
        this.resume = resume
    }
    public func cancelWake(): Unit {
        base.cancelWake()
        entered.open()
        resume.wait()
    }
}

private func requireManagedRefusal(kind: IOErrorKind, action: () -> Unit): Unit {
    try { action() } catch (e: IOException) {
        require(e.kind == kind && e.transferred == 0 && e.nativeStatus == 0,
            "managed admission refusal fabricated native status or progress")
        return
    }
    throw IllegalStateException("competing acquisition was admitted")
}

func netRetiringCredit(): Unit {
    let clock = NetCleanupGate()
    let streams = LinuxStreamEngine(clock: clock)
    try {
        let net = LinuxNetworkEngine(streams: streams, requestCapacity: 2, payloadCapacity: 1)
        try {
            spawnScoped {
                let socket = net.bindDatagram(IPSocketAddress("127.0.0.1", 0))
                try {
                    let due = clock.now() + Duration.second
                    let sending = spawnScoped {
                        socket.sendTo(socket.localAddress, ByteView("a"), options: IOOptions(deadline: Some(due)))
                    }
                    clock.entered.wait()
                    try {
                        requireManagedRefusal(IOErrorKind.Busy, { => socket.sendTo(socket.localAddress, ByteView("x"), options: IOOptions()) })
                        requireManagedRefusal(IOErrorKind.LimitExceeded, { => socket.sendTo(socket.localAddress, ByteView("xy"), options: IOOptions()) })
                    } finally { clock.resume.open() }
                    sending.await()
                    let bytes = Array<Byte>(1, repeat: 0x58)
                    let first = socket.receiveFrom(bytes, options: IOOptions())
                    require(first.transferred == 1 && first.source == socket.localAddress && bytes[0] == 0x61,
                        "original datagram was not delivered exactly once")
                    socket.sendTo(socket.localAddress, ByteView("b"), options: IOOptions())
                    let next = socket.receiveFrom(bytes, options: IOOptions())
                    require(next.transferred == 1 && next.source == socket.localAddress && bytes[0] == 0x62,
                        "refused request consumed the slot or put its bytes on the wire")
                    println("[net] retiring-credit cleanup=held contender=Busy(0) oversized=LimitExceeded(0) datagrams=ab source=exact")
                } finally { socket.close() }
            }.await()
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
}
