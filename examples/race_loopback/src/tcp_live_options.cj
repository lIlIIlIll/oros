package oros_race_loopback

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.{IOErrorKind, IOException, IOOptions, readExactDirect, writeAllDirect}
import oros.net.{NetworkErrorCode, NetworkIOException, NetworkPhase, TcpConnection, TcpListenOptions, TcpListenerOptionName,
    TcpSocketOptions, TcpStreamOptionName, TcpStreamOptions, TcpStreamSetting}
import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}
import oros_linux.LinuxStreamEngine
import oros_linux.net.{LinuxNetworkEngine, LinuxTcpListener}
import std.net.IPSocketAddress
import std.env.getStdOut
import std.sync.Monitor

private func requireLiveTcpOptions(predicate: Bool, message: String): Unit {
    if (!predicate) { throw IllegalStateException(message) }
}

private func verifyLiveOptions(settings: TcpStreamOptions, options: IOOptions): Unit {
    requireLiveTcpOptions(settings.get(TcpStreamOptionName.NoDelay, options: options) == 0 &&
        settings.get(TcpStreamOptionName.KeepAlive, options: options) == 0, "configured initial options were not installed")
    settings.configure([TcpStreamSetting.NoDelay(true), TcpStreamSetting.KeepAlive(true),
        TcpStreamSetting.ReceiveBuffer(4096), TcpStreamSetting.SendBuffer(8192)], options: options)
    requireLiveTcpOptions(settings.get(TcpStreamOptionName.NoDelay, options: options) == 1 &&
        settings.get(TcpStreamOptionName.KeepAlive, options: options) == 1, "connected options did not change")
    requireLiveTcpOptions(settings.get(TcpStreamOptionName.ReceiveBuffer, options: options) >= 4096 &&
        settings.get(TcpStreamOptionName.SendBuffer, options: options) >= 8192, "kernel-effective buffer sizes were not reported")
    let duplicate = try {
        settings.configure([TcpStreamSetting.NoDelay(false), TcpStreamSetting.NoDelay(true)], options: options)
        false
    } catch (_: IllegalArgumentException) { true }
    requireLiveTcpOptions(duplicate && settings.get(TcpStreamOptionName.NoDelay, options: options) == 1,
        "invalid batch applied its first setting")
    let stop = CancellationSource()
    stop.cancel()
    let stopped = try {
        settings.configure([TcpStreamSetting.NoDelay(false)], options: IOOptions(token: stop.token))
        false
    } catch (failure: IOException) { failure.kind == IOErrorKind.Cancelled && failure.transferred == 0 }
    requireLiveTcpOptions(stopped && settings.get(TcpStreamOptionName.NoDelay, options: options) == 1,
        "stopped TCP control mutated the socket")
}

private func exerciseLiveTcp(connection: TcpConnection, options: IOOptions): Unit {
    let stream = connection.views.direct
    try {
        let settings = connection.socketOptions.getOrThrow()
        verifyLiveOptions(settings, options)
        let writer = stream.writer.getOrThrow()
        writeAllDirect(writer, ByteView("options"), options: options)
        writer.shutdownWrite(options: options)
        settings.configure([TcpStreamSetting.NoDelay(false)], options: options)
        requireLiveTcpOptions(settings.get(TcpStreamOptionName.NoDelay, options: options) == 0,
            "a completed write half-close invalidated the connected option capability")
        let reader = stream.reader.getOrThrow()
        let reply = Array<Byte>(3, repeat: 0)
        readExactDirect(reader, reply, options: options)
        requireLiveTcpOptions(reply == [0u8, 0xffu8, b'r'] && reader.read(reply, options: options) == 0,
            "live options corrupt the original stream or its reverse FIN")
        stream.close(options: options)
        let closed = try { settings.get(TcpStreamOptionName.NoDelay, options: options); false }
            catch (failure: IOException) { failure.kind == IOErrorKind.Closed && failure.transferred == 0 }
        requireLiveTcpOptions(closed, "retired TCP accepted a new control")
    } finally { stream.close() }
}

private class AcceptStageClock <: Clock {
    private let system = SystemClock()
    private let gate = Monitor()
    private var entered = false
    private var released = false

    public func now(): MonotonicInstant { system.now() }

    public func scheduleWake(at: MonotonicInstant, callback: () -> Unit): WakeToken {
        synchronized(gate) {
            entered = true
            gate.notifyAll()
            while (!released) { gate.wait() }
        }
        system.scheduleWake(at, callback)
    }

    func waitStaged(): Unit { synchronized(gate) { while (!entered) { gate.wait() } } }
    func release(): Unit { synchronized(gate) { released = true; gate.notifyAll() } }
}

private func verifyIPv4OptionDomain(network: LinuxNetworkEngine): Unit {
    let listener = network.listen(IPSocketAddress("127.0.0.1", 0))
    try {
        let refused = try { listener.getOption(TcpListenerOptionName.Ipv6Only); false } catch (failure: NetworkIOException) {
            if (let (NetworkPhase.ServerAccept, NetworkErrorCode.UnsupportedFamily) <- (failure.phase, failure.code)) {
                failure.transferred == 0 && failure.nativeStatus == 0
            } else { false }
        }
        requireLiveTcpOptions(refused, "IPv4 listener queried IPv6-only or invented a native failure")
    } finally { listener.close() }
}

private func verifyListenerOptions(listener: LinuxTcpListener): Unit {
    requireLiveTcpOptions(listener.getOption(TcpListenerOptionName.ReuseAddress) == 1 &&
        listener.getOption(TcpListenerOptionName.ReusePort) == 1 &&
        listener.getOption(TcpListenerOptionName.Ipv6Only) == 1, "listener's actual boolean values differ")
    requireLiveTcpOptions(listener.getOption(TcpListenerOptionName.ReceiveBuffer) >= 4096 &&
        listener.getOption(TcpListenerOptionName.SendBuffer) >= 8192, "listener reported requested instead of usable values")
    let stop = CancellationSource()
    stop.cancel()
    let cancelled = try {
        listener.getOption(TcpListenerOptionName.ReuseAddress, options: IOOptions(token: stop.token))
        false
    } catch (failure: IOException) { failure.kind == IOErrorKind.Cancelled && failure.transferred == 0 }
    requireLiveTcpOptions(cancelled, "cancelled listener option query succeeded")
}

private func acceptWithOptionFence(listener: LinuxTcpListener, stage: AcceptStageClock, options: IOOptions): TcpConnection {
    let owning = spawnScoped { listener.accept(options: options) }
    try {
        stage.waitStaged()
        let busy = try { listener.getOption(TcpListenerOptionName.Ipv6Only); false }
            catch (failure: IOException) { failure.kind == IOErrorKind.Busy && failure.transferred == 0 }
        requireLiveTcpOptions(busy, "listener query overtook its staged accept pin")
    } finally { stage.release() }
    owning.await()
}

private func exerciseListener(network: LinuxNetworkEngine, stage: AcceptStageClock, initial: TcpSocketOptions,
    options: IOOptions): Unit {
    verifyIPv4OptionDomain(network)
    let config = TcpListenOptions(reusePort: true, ipv6Only: Some(true), receiveBufferBytes: Some(4096),
        sendBufferBytes: Some(8192), accepted: Some(initial))
    let listener = network.listen(IPSocketAddress("::1", 0), config)
    try {
        verifyListenerOptions(listener)
        getStdOut().write("TCP LIVE OPTIONS ${listener.localAddress.port}\n".toArray())
        let connection = acceptWithOptionFence(listener, stage, options)
        try {
            requireLiveTcpOptions(listener.getOption(TcpListenerOptionName.Ipv6Only) == 1,
                "listener query did not recover after accept retired")
            listener.close()
            let closed = try { listener.getOption(TcpListenerOptionName.Ipv6Only); false }
                catch (failure: IOException) { failure.kind == IOErrorKind.Closed && failure.transferred == 0 }
            requireLiveTcpOptions(closed, "retired listener admitted a control query")
            exerciseLiveTcp(connection, options)
        } finally { connection.views.direct.close() }
    } finally { listener.close() }
}

func qualifyTcpLiveOptions(peer: ?IPSocketAddress): Unit {
    let stage = AcceptStageClock()
    let streams = LinuxStreamEngine(clock: stage)
    try {
        let network = LinuxNetworkEngine(streams: streams)
        try {
            let options = IOOptions().withTimeout(7 * Duration.second, network.clock)
            let initial = TcpSocketOptions(noDelay: false, keepAlive: false)
            if (let Some(address) <- peer) {
                stage.release()
                exerciseLiveTcp(network.connect(address, initial, options: options), options)
            } else {
                exerciseListener(network, stage, initial, options)
            }
        } finally { network.shutdown() }
    } finally { streams.shutdown() }
    println("PASS tcp live options")
}
