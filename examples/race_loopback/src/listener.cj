// Bind and accept through the public Linux provider; no native probe or extra transport.
package oros_race_loopback

import oros.bytes.ByteView
import oros.concurrent.CancellationSource
import oros.io.{IOErrorKind, IOException, IOOptions, readExactDirect, writeAllDirect}
import oros.time.{Clock, ClockDomain, MonotonicInstant, SystemClock, WakeToken}
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import oros_linux.net.LinuxTcpListener
import std.env.getStdOut
import std.net.IPSocketAddress
import std.sync.Monitor

private func requireKind(kind: IOErrorKind, run: () -> Unit): Unit {
    try { run() } catch (e: IOException) { if (e.kind != kind || e.transferred != 0) { throw e }; return }
    throw IllegalStateException("stopped network operation succeeded")
}

private func invalidArgument(run: () -> Unit): Unit {
    try { run() } catch (_: IllegalArgumentException) { return }
    throw IllegalStateException("invalid listener argument accepted")
}

// Stop only after a separate provider receives the real EADDRINUSE for this port.
private class BoundPortClock <: Clock {
    let normal = SystemClock()
    let gate = Monitor()
    let stop = CancellationSource()
    let other: LinuxNetworkEngine
    let address: IPSocketAddress
    var target: ?LinuxNetworkEngine = None
    var sawFree = false
    init(other: LinuxNetworkEngine, address: IPSocketAddress) { this.other = other; this.address = address }
    public func now(): MonotonicInstant {
        synchronized(gate) {
            if (let Some(engine) <- target && !stop.token.isCancellationRequested) {
                var full = false
                try { engine.bindDatagram(IPSocketAddress("127.0.0.1", 0)).close() }
                catch (e: IOException) { if (e.kind != IOErrorKind.Busy) { throw e }; full = true }
                if (full) {
                    if (!sawFree) { throw IllegalStateException("slot occupied before bind") }
                    try { other.listen(address).close() } catch (e: IOException) {
                        if (e.nativeStatus != 98) { throw e }
                        stop.cancel()
                    }
                    if (!stop.token.isCancellationRequested) { throw IllegalStateException("slot held without port") }
                } else {
                    other.listen(address).close(); sawFree = true
                }
            }
        }
        normal.now()
    }
    public func scheduleWake(at: MonotonicInstant, action: () -> Unit): WakeToken { normal.scheduleWake(at, action) }
}

private func rollbackAfterBind(probe: LinuxNetworkEngine, address: IPSocketAddress): Unit {
    let clock = BoundPortClock(probe, address)
    let streams = LinuxStreamEngine(clock: clock)
    try {
        let net = LinuxNetworkEngine(streams: streams, requestCapacity: 2)
        try {
            let held = net.bindDatagram(IPSocketAddress("127.0.0.1", 0))
            synchronized(clock.gate) { clock.target = Some(net) }
            let options = IOOptions(token: clock.stop.token, deadline: Some(clock.normal.now() + 8 * Duration.second))
            requireKind(IOErrorKind.Cancelled, { => net.listen(address, options: options).close() })
            if (!clock.stop.token.isCancellationRequested) { throw IllegalStateException("no post-bind witness") }
            // With the datagram still bound only the rolled-back credit can satisfy rebind.
            let rebound = net.listen(address)
            // Accept itself needs another request credit alongside the listener.
            held.close()
            try { echoListener(rebound, 128) } finally { rebound.close() }
        } finally {
            synchronized(clock.gate) { clock.target = None }
            net.shutdown()
        }
    } finally { streams.shutdown() }
}

private func echoListener(listener: LinuxTcpListener, backlog: Int32): Unit {
    getStdOut().write("${backlog} ${listener.localAddress.port}\n".toArray())
    for (i in 0..2) {
        let options = IOOptions().withTimeout(7 * Duration.second, listener.clock)
        let direct = listener.accept(options: options).views.direct
        try {
            let byte = Array<Byte>(1, repeat: 0)
            readExactDirect(direct.reader.getOrThrow(), byte, options: options)
            if (byte[0] != (if (i == 0) { b'a' } else { b'z' })) { throw IllegalStateException("bad peer byte") }
            writeAllDirect(direct.writer.getOrThrow(), ByteView(byte), options: options)
        } finally { direct.close() }
    }
}

func qualifyListener(): Unit {
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            let ephemeral = IPSocketAddress("127.0.0.1", 0)
            let occupied = net.listen(ephemeral)
            let address = occupied.localAddress
            let source = CancellationSource(); source.cancel()
            let stopped = IOOptions(token: source.token)
            let expired = IOOptions(deadline: Some(net.clock.now()))
            try {
                var inUse = false
                try { net.listen(address).close() } catch (e: IOException) { if (e.nativeStatus != 98) { throw e }; inUse = true }
                if (!inUse) { throw IllegalStateException("port was not held exclusively") }
                for (bad in [-1i32, 0i32, 65536i32]) { invalidArgument({ => net.listen(address, backlog: bad).close() }) }
                requireKind(IOErrorKind.Cancelled, { => net.listen(address, options: stopped).close() })
                requireKind(IOErrorKind.TimedOut, { => net.listen(address, options: expired).close() })
                let outside = MonotonicInstant(net.clock.now().toMonoTime(), domain: ClockDomain())
                invalidArgument({ => net.listen(address, options: IOOptions(deadline: Some(outside))).close() })
            } finally { occupied.close() }
            rollbackAfterBind(net, address)
            for (backlog in [1i32, 65535i32]) {
                let listener = net.listen(ephemeral, backlog: backlog)
                try {
                    requireKind(IOErrorKind.Cancelled, { => listener.accept(options: stopped).views.direct.abort() })
                    requireKind(IOErrorKind.TimedOut, { => listener.accept(options: expired).views.direct.abort() })
                    echoListener(listener, backlog)
                } finally { listener.close() }
            }
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
    println("PASS listener")
}
