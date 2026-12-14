/*
 * Regression tests for the two upstream SOCKOPT rows that exercise a partially
 * applied UDP option batch on a real Linux kernel:
 *
 *   - `cancellationBetweenOptionsRetainsEarlierKernelEffectWithoutAbort`
 *     (upstream `src/internal/transport_stdnet/m9_002_option_execution_test.cj`,
 *     assertion row 852);
 *   - `runtimeFailurePreservesExactlyTheSuccessfulPrefix` (same file, row 861).
 *
 * Changed for Oros: upstream injected a synthetic exception through its
 * `configureOptionsUsing` callback. Oros exposes no such seam and needs none.
 *
 *   - Row 852 is driven through the caller's own clock. `configure` samples the
 *     injected options at the batch entry and again before each setting; the
 *     third managed sample cancels the caller's token, and the second setting is
 *     never issued. The kernel then proves the first setting stayed applied.
 *   - Row 861 uses a real kernel refusal instead of a fabricated one: an IPv6
 *     multicast interface index that is independently absent from this network
 *     namespace. The kernel answers ENODEV before mutating the interface
 *     setting, so the successful prefix is the only change.
 *
 * Every effect below is read back from the kernel on the same socket, and the
 * byte counts are real datagrams to a real peer. The samples counted here are
 * managed gate visits in the caller's clock, never syscall counts: the native
 * errno and the kernel readback are the independent effect checks.
 */
package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.net.{UdpBindOptions, UdpSocketOptionName, UdpSocketSetting}
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}
import std.collection.ArrayList
import std.convert.Parsable
import std.fs.{Directory, File, FileInfo, OpenMode}
import std.net.IPSocketAddress
import std.sync.Monitor
import std.unittest.*
import std.unittest.testmacro.*

private let UdpBatchDeadline = Duration.second * 5

/* The kernel's ENODEV, exactly as the provider projects it into `nativeStatus`. */
private let UdpBatchENoDev: Int32 = 19

/*
 * A positive index that no interface in a Linux network namespace can hold in
 * practice: the kernel interface index is a signed 32-bit value, so its maximum
 * is the largest value the request encoder accepts.
 */
private let UdpBatchAbsentIndex: UInt32 = UInt32(Int32.Max)

private func udpBatchCheck(ok: Bool, message: String): Unit {
    if (!ok) { throw IllegalStateException(message) }
}

/*
 * Counts managed boundaries on the caller's clock and can cancel once at a
 * chosen sample.
 *
 * The count is the number of `now()` samples the option lane takes, which is
 * the admission check plus one per setting. That is a managed gate visit, not a
 * syscall: it proves *where* the batch stopped, while the kernel readback and
 * the native errno prove *what* it really did. The one-shot callback runs after
 * the monitor is released, so a cancel never re-enters the clock.
 */
private class UdpBatchClock <: Clock {
    private let system = SystemClock()
    private let gate = Monitor()
    private var countdown: Int64 = 0
    private var samples: Int64 = 0
    private var callback: ?() -> Unit = None

    /* Counts from zero and never fires. */
    func armCount(): Unit {
        synchronized(gate) {
            countdown = 0
            samples = 0
            callback = None
        }
    }

    /* Counts from zero and invokes `action` at the given sample. */
    func armCancel(at: Int64, action: () -> Unit): Unit {
        synchronized(gate) {
            countdown = at
            samples = 0
            callback = Some(action)
        }
    }

    func armedSamples(): Int64 { synchronized(gate) { samples } }

    public func now(): MonotonicInstant {
        var fire: Option<() -> Unit> = None
        synchronized(gate) {
            samples++
            if (countdown > 0) {
                countdown--
                if (countdown == 0) { fire = callback }
                if (countdown == 0) { callback = None }
            }
        }
        if (let Some(action) <- fire) { action() }
        system.now()
    }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken { system.scheduleWake(at, onDue) }
}

/* Options on the injected clock, so every managed sample belongs to this batch. */
private func udpBatchOptions(clock: Clock): IOOptions {
    IOOptions(deadline: Some(clock.now() + UdpBatchDeadline))
}

private func udpBatchBoxes(payload: Array<Byte>, received: ByteView, source: IPSocketAddress,
    expectedSource: IPSocketAddress, message: String): Unit {
    udpBatchCheck(received.size == payload.size, message + ": wrong byte count")
    for (index in 0..payload.size) {
        udpBatchCheck(received[index] == payload[index], message + ": wrong payload byte")
    }
    udpBatchCheck(source == expectedSource, message + ": wrong source endpoint")
}

@Test
class UdpOptionBatchTest {
    /*
     * Row 852. The first setting's real kernel effect survives a stop that wins
     * before the second setting, and the socket still carries a datagram.
     */
    @TestCase
    func cancellationBetweenOptionsRetainsEarlierKernelEffectWithoutAbort(): Unit {
        let clock = UdpBatchClock()
        let streams = LinuxStreamEngine(clock: clock)
        try {
            let net = LinuxNetworkEngine(streams: streams)
            try {
                spawnScoped { => udpOptionCancellationRow(net, clock) }.await()
            } finally { net.shutdown() }
        } finally { streams.shutdown() }
        println("[udp-option] cancel row=852 samples=3 broadcast=1 ttl=1 datagram=23")
    }

    /*
     * Row 861. A real kernel refusal at position 1, 2 and 3 keeps exactly the
     * successfully applied prefix, and the same socket still carries a datagram.
     */
    @TestCase
    func runtimeFailurePreservesExactlyTheSuccessfulPrefix(): Unit {
        let absent = udpBatchAbsentInterfaceIndex()
        let clock = UdpBatchClock()
        let streams = LinuxStreamEngine(clock: clock)
        try {
            let net = LinuxNetworkEngine(streams: streams)
            try {
                spawnScoped { => udpOptionRefusalRows(net, clock, absent) }.await()
            } finally { net.shutdown() }
        } finally { streams.shutdown() }
        println("[udp-option] refusal rows=1..3 native=19 hop=1/77/77 loop=1/1/0 interface=0 datagram=37")
    }
}

private func udpOptionCancellationRow(net: LinuxNetworkEngine, clock: UdpBatchClock): Unit {
    let loop = IPSocketAddress("127.0.0.1", 0)
    let socket = net.bindUdp(loop)
    try {
        let peer = net.bindUdp(loop)
        try {
            let seeded = udpBatchOptions(clock)
            socket.configure([UdpSocketSetting.Broadcast(false), UdpSocketSetting.MulticastTtl(1)],
                options: seeded)
            udpBatchCheck(socket.getOption(UdpSocketOptionName.Broadcast, options: seeded) == 0,
                "the broadcast seed did not reach the kernel")
            udpBatchCheck(socket.getOption(UdpSocketOptionName.MulticastTtl, options: seeded) == 1,
                "the multicast TTL seed did not reach the kernel")

            /* Arm only after setup and deadline construction; select the stop by
             * the third managed sample, never by elapsed time. */
            let stop = CancellationSource()
            let options = IOOptions(token: stop.token, deadline: Some(clock.now() + UdpBatchDeadline))
            clock.armCancel(3, { => stop.cancel() })
            let failure = try {
                socket.configure([UdpSocketSetting.Broadcast(true), UdpSocketSetting.MulticastTtl(77)],
                    options: options)
                None<IOException>
            } catch (error: IOException) { Some(error) }
            udpBatchCheck(failure.isSome(), "a stop between settings did not stop the batch")
            let stopped = failure.getOrThrow()
            udpBatchCheck(stopped.kind == IOErrorKind.Cancelled && stopped.transferred == 0 &&
                stopped.nativeStatus == 0, "the stopped batch did not report Cancelled(0) with native status 0")
            udpBatchCheck(clock.armedSamples() == 3, "the batch stopped at a different managed gate")

            /* The first setting really reached the kernel; the second never did. */
            let applied = udpBatchOptions(clock)
            udpBatchCheck(socket.getOption(UdpSocketOptionName.Broadcast, options: applied) == 1,
                "the successful first setting was not retained")
            udpBatchCheck(socket.getOption(UdpSocketOptionName.MulticastTtl, options: applied) == 1,
                "the skipped second setting changed the kernel value")

            let payload = Array<Byte>(23, { index: Int64 => UInt8(0x40 + index) })
            udpBatchCheck(socket.sendTo(peer.localAddress, ByteView(payload), options: applied) == 23,
                "the stopped socket lost its datagram send")
            let received = peer.receive(23, options: applied)
            udpBatchCheck(received.datagram.datagramBytes == 23, "the datagram length changed in transit")
            udpBatchBoxes(payload, received.payload, received.datagram.source, socket.localAddress,
                "the stopped socket's datagram")
        } finally { peer.close() }
    } finally { socket.close() }
}

private func udpOptionRefusalRows(net: LinuxNetworkEngine, clock: UdpBatchClock, absent: UInt32): Unit {
    for (row in 1..=3) { udpOptionRefusalRow(net, clock, row, absent) }
}

private func udpOptionRefusalRow(net: LinuxNetworkEngine, clock: UdpBatchClock, row: Int64, absent: UInt32): Unit {
    let loop = IPSocketAddress("::1", 0)
    let bind = UdpBindOptions(ipv6Only: Some(true))
    let socket = net.bindUdp(loop, configuration: bind)
    try {
        let seeded = udpBatchOptions(clock)
        socket.configure([UdpSocketSetting.MulticastHopLimit(1), UdpSocketSetting.MulticastLoopback(true),
            UdpSocketSetting.MulticastInterface(0)], options: seeded)
        udpBatchCheck(socket.getOption(UdpSocketOptionName.MulticastHopLimit, options: seeded) == 1,
            "the hop-limit seed did not reach the kernel")
        udpBatchCheck(socket.getOption(UdpSocketOptionName.MulticastLoopback, options: seeded) == 1,
            "the loopback seed did not reach the kernel")
        udpBatchCheck(socket.getOption(UdpSocketOptionName.MulticastInterface, options: seeded) == 0,
            "the interface seed did not reach the kernel")

        let options = udpBatchOptions(clock)
        clock.armCount()
        let settings = match (row) {
            case 1 => [UdpSocketSetting.MulticastInterface(absent), UdpSocketSetting.MulticastHopLimit(77),
                UdpSocketSetting.MulticastLoopback(false)]
            case 2 => [UdpSocketSetting.MulticastHopLimit(77), UdpSocketSetting.MulticastInterface(absent),
                UdpSocketSetting.MulticastLoopback(false)]
            case _ => [UdpSocketSetting.MulticastHopLimit(77), UdpSocketSetting.MulticastLoopback(false),
                UdpSocketSetting.MulticastInterface(absent)]
        }
        let failure = try {
            socket.configure(settings, options: options)
            None<IOException>
        } catch (error: IOException) { Some(error) }
        udpBatchCheck(failure.isSome(), "the kernel accepted an absent multicast interface")
        let refused = failure.getOrThrow()
        udpBatchCheck(refused.kind == IOErrorKind.Other && refused.transferred == 0 &&
            refused.nativeStatus == UdpBatchENoDev,
            "the refusal did not report the kernel's ENODEV as Other(0) with native status")
        /* One admission sample plus one per issue position: the batch stopped at
         * the failing setting. Counted before any readback, and it counts gate
         * visits rather than syscalls. */
        udpBatchCheck(clock.armedSamples() == row + 1, "the batch visited a different number of managed gates")

        let applied = udpBatchOptions(clock)
        let expectedHop: Int64 = if (row == 1) { 1 } else { 77 }
        let expectedLoop: Int64 = if (row == 3) { 0 } else { 1 }
        udpBatchCheck(socket.getOption(UdpSocketOptionName.MulticastHopLimit, options: applied) == expectedHop,
            "the refusal did not retain exactly the successful hop-limit prefix")
        udpBatchCheck(socket.getOption(UdpSocketOptionName.MulticastLoopback, options: applied) == expectedLoop,
            "the refusal did not retain exactly the successful loopback prefix")
        udpBatchCheck(socket.getOption(UdpSocketOptionName.MulticastInterface, options: applied) == 0,
            "the refused interface request changed the kernel interface setting")

        let peer = net.bindUdp(loop, configuration: bind)
        try {
            let payload = Array<Byte>(37, { index: Int64 => UInt8(0x80 + index) })
            udpBatchCheck(socket.sendTo(peer.localAddress, ByteView(payload), options: applied) == 37,
                "the refused socket lost its datagram send")
            let received = peer.receive(37, options: applied)
            udpBatchCheck(received.datagram.datagramBytes == 37, "the datagram length changed in transit")
            udpBatchBoxes(payload, received.payload, received.datagram.source, socket.localAddress,
                "the refused socket's datagram")
        } finally { peer.close() }
    } finally { socket.close() }
}

/*
 * Proves the chosen index is absent without asking the socket layer: the
 * interface indexes are read from sysfs, and a nonempty enumeration is required
 * so an unreadable tree cannot be mistaken for an absent interface.
 */
private func udpBatchAbsentInterfaceIndex(): UInt32 {
    let found = ArrayList<Int64>()
    Directory.walk("/sys/class/net", { entry: FileInfo =>
        let file = File("/sys/class/net/" + entry.name + "/ifindex", OpenMode.Read)
        try {
            let buffer = Array<Byte>(32, repeat: 0u8)
            let count = file.read(buffer)
            if (count > 0) {
                let text = String.fromUtf8(buffer[0..count]).trimAscii()
                try { found.add(Int64.parse(text)) } catch (_: Exception) { () }
            }
        } finally { file.close() }
        true
    })
    udpBatchCheck(found.size > 0, "the interface index enumeration read nothing")
    let candidate = Int64(UdpBatchAbsentIndex)
    for (index in 0..found.size) {
        udpBatchCheck(found[index] != candidate, "the chosen interface index is present in this namespace")
    }
    UdpBatchAbsentIndex
}
