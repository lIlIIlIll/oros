package oros_race_loopback

import oros.bytes.ByteView
import oros.encoding.hexDecode
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.net.UnixEndpoint
import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.env.getStdOut
import std.net.IPSocketAddress

private class DatagramClockWake <: WakeToken {
    private let normal: WakeToken
    private let cleanup: () -> Unit
    init(normal: WakeToken, cleanup: () -> Unit) { this.normal = normal; this.cleanup = cleanup }

    public func cancelWake(): Unit {
        normal.cancelWake()
        cleanup()
    }
}

private class ReentrantDatagramClock <: Clock {
    private let system = SystemClock()
    var scheduling: ?() -> Unit = None
    var cleaning: ?() -> Unit = None

    public func now(): MonotonicInstant { system.now() }

    public func scheduleWake(at: MonotonicInstant, callback: () -> Unit): WakeToken {
        let schedulingAction = scheduling
        let cleaningAction = cleaning
        scheduling = None
        cleaning = None
        if (let Some(action) <- schedulingAction) { action() }
        let wake = system.scheduleWake(at, callback)
        if (let Some(action) <- cleaningAction) { DatagramClockWake(wake, action) } else { wake }
    }
}

private func checkDatagramClock(condition: Bool, detail: String): Unit {
    if (!condition) { throw IllegalStateException(detail) }
}

private func verifyScheduleRejectsSelfWait(network: LinuxNetworkEngine, endpoint: UnixEndpoint,
    clock: ReentrantDatagramClock): Unit {
    let socket = network.bindUnixDatagram(endpoint)
    try {
        let witness = IllegalStateException("deadline setup refused")
        clock.scheduling = Some({ =>
            getStdOut().write("UNIX DATAGRAM SCHEDULE REENTER\n".toArray())
            let refused = try { socket.close(); false } catch (_: IllegalStateException) { true }
            checkDatagramClock(refused, "deadline installation joined its own endpoint pin")
            throw witness
        })
        let preserved = try {
            socket.receive(1, options: IOOptions().withTimeout(4 * Duration.second, clock))
            false
        } catch (failure: IllegalStateException) { refEq(failure, witness) }
        checkDatagramClock(preserved, "deadline setup lost the original refusal")
        let budget = IOOptions().withTimeout(4 * Duration.second, clock)
        checkDatagramClock(socket.sendTo(endpoint, ByteView("x"), options: budget) == 1 &&
            socket.receive(1, options: budget).payload.toArray() == [b'x'],
            "rejected reentry fenced the endpoint or stranded the staged request")
    } finally { socket.close() }
}

private func verifyCleanupCannotSelfJoin(network: LinuxNetworkEngine, own: UnixEndpoint, peer: UnixEndpoint,
    clock: ReentrantDatagramClock): Unit {
    let receiver = network.bindUnixDatagram(peer)
    try {
        let socket = network.bindUnixDatagram(own)
        try {
            let witness = IllegalStateException("deadline cleanup refused")
            clock.cleaning = Some({ =>
                checkDatagramClock(socket.remoteAddress.isNone(), "peer was published before deadline cleanup")
                let refused = try { network.shutdown(); false } catch (_: IllegalStateException) { true }
                checkDatagramClock(refused, "a network deadline cleanup joined its own grant")
                throw witness
            })
            let unchanged = try {
                socket.connect(peer, options: IOOptions().withTimeout(4 * Duration.second, clock))
                false
            } catch (failure: IllegalStateException) { refEq(failure, witness) }
            checkDatagramClock(unchanged && socket.remoteAddress.isNone(), "failed peer cleanup lost the original error")
            let closed = try { socket.send(ByteView.empty); false }
                catch (failure: IOException) { failure.kind == IOErrorKind.Closed && failure.transferred == 0 }
            checkDatagramClock(closed, "changed but unannounced kernel peer remained usable")
            let successor = network.bindUnixDatagram(own)
            try {
                let budget = IOOptions().withTimeout(4 * Duration.second, clock)
                checkDatagramClock(successor.sendTo(peer, ByteView("next"), options: budget) == 4,
                    "peer rollback did not return the original credit")
                let packet = receiver.receive(4, options: budget)
                checkDatagramClock(packet.datagram.source == own && String.fromUtf8(packet.payload.toArray()) == "next",
                    "engine did not survive the reentrant cleanup refusal")
            } finally { successor.close() }
        } finally { socket.close() }
    } finally { receiver.close() }
}

private func verifyLegacyStageRejectsSelfWait(network: LinuxNetworkEngine, clock: ReentrantDatagramClock): Unit {
    let socket = network.bindDatagram(IPSocketAddress("127.0.0.1", 0))
    try {
        let witness = IllegalStateException("legacy deadline registration stopped")
        clock.scheduling = Some({ =>
            let rejected = try { socket.close(); false } catch (_: IllegalStateException) { true }
            checkDatagramClock(rejected, "legacy facade joined its own staged pin")
            throw witness
        })
        let budget = IOOptions().withTimeout(4 * Duration.second, clock)
        let primary = try { socket.receiveFrom([0u8], options: budget); false }
            catch (failure: IllegalStateException) { refEq(failure, witness) }
        checkDatagramClock(primary, "legacy facade lost the registration failure")
        socket.sendTo(socket.localAddress, ByteView("u"), options: budget)
        let storage = [0u8]
        let received = socket.receiveFrom(storage, options: budget)
        checkDatagramClock(received.source == socket.localAddress && received.transferred == 1 && storage[0] == b'u',
            "rejected legacy close had already sealed the socket")
    } finally { socket.close() }
}

func qualifyUnixDatagramClock(ownHex: String, peerHex: String): Unit {
    let own = UnixEndpoint.abstractName(ByteView(hexDecode(ownHex)))
    let peer = UnixEndpoint.abstractName(ByteView(hexDecode(peerHex)))
    let clock = ReentrantDatagramClock()
    let streams = LinuxStreamEngine(clock: clock)
    try {
        let network = LinuxNetworkEngine(streams: streams, requestCapacity: 3)
        try {
            verifyScheduleRejectsSelfWait(network, own, clock)
            verifyCleanupCannotSelfJoin(network, own, peer, clock)
            verifyLegacyStageRejectsSelfWait(network, clock)
        } finally { network.shutdown() }
    } finally { streams.shutdown() }
    println("PASS unix datagram reentrant clock: staged and cleanup self-waits rejected, real socket remains reusable")
}
