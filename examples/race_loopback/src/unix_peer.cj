package oros_race_loopback

import oros.bytes.ByteView
import oros.concurrent.CancellationSource
import oros.encoding.hexDecode
import oros.io.{IOErrorKind, IOException, IOOptions, readExactDirect, writeAllAsync, writeAllDirect}
import oros.net.{NetworkErrorCode, NetworkIOException, NetworkPhase, SocketEndpoint, SocketEndpointEvidence, UnixConnection, UnixEndpoint,
    UnixEndpointKind}
import oros.testing.ManualClock
import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}
import oros_linux.LinuxStreamEngine
import oros_linux.net.{LinuxNetworkEngine, LinuxUnixListener}
import std.env.{getStdIn, getStdOut}
import std.fs.exists
import std.sync.Monitor

private func requireUnix(condition: Bool, message: String): Unit {
    if (!condition) { throw IllegalStateException(message) }
}

private func sameUnixKind(left: UnixEndpointKind, right: UnixEndpointKind): Bool {
    match ((left, right)) {
        case (UnixEndpointKind.Pathname, UnixEndpointKind.Pathname) => true
        case (UnixEndpointKind.Abstract, UnixEndpointKind.Abstract) => true
        case (UnixEndpointKind.Unnamed, UnixEndpointKind.Unnamed) => true
        case _ => false
    }
}

private func requireUnixRefusal(host: LinuxNetworkEngine, endpoint: UnixEndpoint, expected: Int32): Unit {
    try { host.connectUnix(endpoint, options: IOOptions()).views.direct.abort() }
    catch (failure: NetworkIOException) {
        let local = failure.endpoints.flatMap { value => value.observedLocal }
        requireUnix(failure.nativeStatus == expected && failure.transferred == 0,
            "Unix dial refusal lost the kernel error or invented progress")
        match (failure.phase) { case NetworkPhase.UnixSocket => (); case _ => throw failure }
        // A real connect may have recorded its local name before decoding an
        // unrepresentable peer. A plain refusal never observed any local name.
        let evidence = failure.endpoints.getOrThrow()
        let hasCorrectLocal = match (local) {
            case Some(SocketEndpoint.Unix(name)) => expected == 36 && name == UnixEndpoint.unnamed()
            case None => expected != 36
            case _ => false
        }
        requireUnix(hasCorrectLocal && evidence.observedRemote.isNone() &&
            evidence.attemptedLocal.isNone(), "a refused Unix dial invented an endpoint fact")
        let destination = evidence.attemptedRemote.getOrThrow()
        match (destination) {
            case SocketEndpoint.Unix(attempted) =>
                requireUnix(sameUnixKind(attempted.kind, endpoint.kind) && attempted.name.size == endpoint.name.size,
                    "the refused Unix dial changed the destination kind or length")
                for (index in 0..endpoint.name.size) {
                    requireUnix(attempted.name[index] == endpoint.name[index],
                        "the refused Unix dial changed a destination byte")
                }
            case _ => throw IllegalStateException("a Unix dial reported an Internet destination")
        }
        return
    }
    throw IllegalStateException("Unix refusal returned success")
}

private func requireUnixStop(why: IOErrorKind, action: () -> Unit): Unit {
    try { action() }
    catch (failure: IOException) {
        requireUnix(failure.kind == why && failure.transferred == 0 && failure.nativeStatus == 0,
            "Unix stop changed native state or returned the wrong class")
        return
    }
    throw IllegalStateException("a stopped Unix operation succeeded")
}

private func rejectInvalidUnixDials(host: LinuxNetworkEngine, endpoint: UnixEndpoint): Unit {
    let cancelled = CancellationSource()
    cancelled.cancel()
    requireUnixStop(IOErrorKind.Cancelled,
        { => host.connectUnix(endpoint, options: IOOptions(token: cancelled.token)).views.direct.abort() })
    requireUnixStop(IOErrorKind.TimedOut, { =>
        host.connectUnix(endpoint, options: IOOptions(deadline: Some(host.clock.now()))).views.direct.abort()
    })
    let wrongClock = try {
        let foreignDue = IOOptions(deadline: Some(ManualClock().now()))
        host.connectUnix(endpoint, options: foreignDue).views.direct.abort()
        false
    } catch (_: IllegalArgumentException) { true }
    requireUnix(wrongClock, "Unix dial accepted a foreign deadline")
    let unnamed = try {
        host.connectUnix(UnixEndpoint.unnamed(), options: IOOptions()).views.direct.abort()
        false
    } catch (_: IllegalArgumentException) { true }
    requireUnix(unnamed, "unnamed Unix dial was accepted")
}

private func exchangeUnixConnection(connection: UnixConnection, endpoint: UnixEndpoint, options: IOOptions): Unit {
    let views = connection.views
    try {
        requireUnix(connection.localAddress == UnixEndpoint.unnamed() && connection.remoteAddress == endpoint,
            "the native Unix name or the unnamed local endpoint was not preserved")
        let request: Array<Byte> = [0, 0xff, 0x69]
        writeAllAsync(views.async.writer.getOrThrow(), ByteView(request), options: options).await()
        views.direct.writer.getOrThrow().shutdownWrite(options: options)
        let reader = views.direct.reader.getOrThrow()
        let response = Array<Byte>(3, repeat: 0)
        readExactDirect(reader, response, options: options)
        requireUnix(response == [0x69u8, 0xffu8, 0u8] && reader.read(response, options: options) == 0,
            "Unix reverse transfer or FIN lost its exact bytes")
    } finally { views.direct.close(options: IOOptions()) }
}

private func peerUnixEndpoint(dialect: String, text: String): UnixEndpoint {
    let bytes = ByteView(hexDecode(text))
    if (dialect == "abstract") { UnixEndpoint.abstractName(bytes) } else { UnixEndpoint.pathname(bytes) }
}

private func verifyRawUnixPath(): Unit {
    let backing: Array<Byte> = [b'.', b'/', 0xfe]
    let saved = UnixEndpoint.pathname(ByteView(backing))
    backing[2] = 0x61
    requireUnix(saved.name.size == 3 && saved.name[2] == 0xfe, "raw Unix pathname retained a mutable alias")
    let maximum = UnixEndpoint.pathname(ByteView(Array<Byte>(107, repeat: b'a')))
    requireUnix(maximum.name.size == 107 && maximum.name[106] == b'a', "maximum named length was truncated")
    for (invalid in [ByteView.empty, ByteView([b'a', 0u8]), ByteView(Array<Byte>(108, repeat: b'a'))]) {
        let rejected = try { UnixEndpoint.pathname(invalid); false } catch (_: IllegalArgumentException) { true }
        requireUnix(rejected, "invalid raw pathname was accepted")
    }
}

func qualifyUnixDial(mode: String, dialect: String, text: String, observed: String): Unit {
    if (dialect == "pathname") { verifyRawUnixPath() }
    let endpoint = peerUnixEndpoint(dialect, text)
    let streams = LinuxStreamEngine()
    try {
        let host = LinuxNetworkEngine(streams: streams, requestCapacity: 2)
        try {
            if (mode == "--unix-unrepresentable-peer") { requireUnixRefusal(host, endpoint, 36) }
            else if (mode == "--unix-refused") {
                requireUnixRefusal(host, endpoint, if (dialect == "abstract") { 111 } else { 2 })
            }
            else {
                rejectInvalidUnixDials(host, endpoint)
                let options = IOOptions().withTimeout(5 * Duration.second, host.clock)
                let expected = peerUnixEndpoint(dialect, observed)
                exchangeUnixConnection(host.connectUnix(endpoint, options: options), expected, options)
            }
        } finally { host.shutdown() }
    } finally { streams.shutdown() }
    println("PASS ${mode} ${dialect}")
}

private func requireExactAttempt(evidence: ?SocketEndpointEvidence, endpoint: UnixEndpoint, what: String): Unit {
    let location = evidence.getOrThrow()
    requireUnix(location.observedLocal.isNone() && location.observedRemote.isNone() &&
        location.attemptedRemote.isNone(), "${what} invented an unrelated endpoint fact")
    match (location.attemptedLocal.getOrThrow()) {
        case SocketEndpoint.Unix(attempted) =>
            requireUnix(sameUnixKind(attempted.kind, endpoint.kind) && attempted.name.size == endpoint.name.size,
                "${what} changed the attempted kind or length")
            for (index in 0..endpoint.name.size) {
                requireUnix(attempted.name[index] == endpoint.name[index], "${what} changed an attempted byte")
            }
        case _ => throw IllegalStateException("${what} reported an Internet endpoint")
    }
}

private func assertUnixOccupied(host: LinuxNetworkEngine, endpoint: UnixEndpoint): Unit {
    try { host.listenUnix(endpoint).close() }
    catch (failure: NetworkIOException) {
        requireUnix(failure.transferred == 0 && failure.nativeStatus == 98, "Unix bind lost EADDRINUSE")
        match ((failure.phase, failure.code)) {
            case (NetworkPhase.UnixSocket, NetworkErrorCode.AddressInUse) => ()
            case _ => throw failure
        }
        // A real bind(2) refusal reports the exact name it was given and never
        // an observed local or peer: the kernel supplied neither.
        requireExactAttempt(failure.endpoints, endpoint, "the occupied Unix bind")
        return
    }
    throw IllegalStateException("a second owner replaced the Unix node")
}

private func echoAfterListenerClose(listener: LinuxUnixListener, own: UnixEndpoint, remote: UnixEndpoint): Unit {
    requireUnix(listener.localAddress == own, "listener changed the bound name")
    let stopped = CancellationSource()
    stopped.cancel()
    requireUnixStop(IOErrorKind.Cancelled,
        { => listener.accept(options: IOOptions(token: stopped.token)).views.direct.abort() })
    requireUnixStop(IOErrorKind.TimedOut, { =>
        listener.accept(options: IOOptions(deadline: Some(listener.clock.now()))).views.direct.abort()
    })
    getStdOut().write("UNIX LISTENING\n".toArray())
    let options = IOOptions().withTimeout(6 * Duration.second, listener.clock)
    let accepted = listener.accept(options: options)
    try {
        requireUnix(accepted.localAddress == own && accepted.remoteAddress == remote,
            "accept lost one of the authenticated kernel peer names")
        listener.close()
        requireUnixStop(IOErrorKind.Closed, { => listener.accept(options: options).views.direct.abort() })
        let reader = accepted.views.direct.reader.getOrThrow()
        let data = Array<Byte>(3, repeat: 0)
        readExactDirect(reader, data, options: options)
        requireUnix(data == [0u8, 0xffu8, 0x69u8] && reader.read(data, options: options) == 0,
            "accepted stream was damaged by listener retirement")
        writeAllDirect(accepted.views.direct.writer.getOrThrow(), ByteView([0x69u8, 0xffu8, 0u8]), options: options)
        accepted.views.direct.writer.getOrThrow().shutdownWrite(options: options)
    } finally { accepted.views.direct.close() }
}

private func rejectInvalidUnixListeners(host: LinuxNetworkEngine, own: UnixEndpoint): Unit {
    let cancelled = CancellationSource()
    cancelled.cancel()
    requireUnixStop(IOErrorKind.Cancelled,
        { => host.listenUnix(own, options: IOOptions(token: cancelled.token)).close() })
    requireUnixStop(IOErrorKind.TimedOut,
        { => host.listenUnix(own, options: IOOptions(deadline: Some(host.clock.now()))).close() })
    for (invalid in [0i32, 65536i32]) {
        let rejected = try {
            host.listenUnix(own, backlog: invalid).close()
            false
        } catch (_: IllegalArgumentException) { true }
        requireUnix(rejected, "invalid Unix backlog admitted an endpoint")
    }
    let unnamed = try {
        host.listenUnix(UnixEndpoint.unnamed()).close()
        false
    } catch (_: IllegalArgumentException) { true }
    requireUnix(unnamed, "unnamed Unix listener admitted an endpoint")
}

func qualifyUnixListen(dialect: String, text: String, remoteText: String): Unit {
    let own = peerUnixEndpoint(dialect, text)
    let remote = peerUnixEndpoint(dialect, remoteText)
    let streams = LinuxStreamEngine()
    try {
        let host = LinuxNetworkEngine(streams: streams, requestCapacity: 2)
        try {
            rejectInvalidUnixListeners(host, own)
            if (dialect == "pathname") { assertUnixOccupied(host, UnixEndpoint.pathname("./owned-file")) }
            let listener = host.listenUnix(own, backlog: 1)
            try {
                if (dialect == "abstract") { assertUnixOccupied(host, own) }
                echoAfterListenerClose(listener, own, remote)
            } finally { listener.close() }
        } finally { host.shutdown() }
    } finally { streams.shutdown() }
    println("PASS --unix-listen ${dialect}")
}

private class BoundPathClock <: Clock {
    let normal = SystemClock()
    private let caller = Thread.currentThread
    private let gate = Monitor()
    private var callback: ?() -> Unit = None
    private let path: String
    init(path: String) { this.path = path }

    func onceBound(action: () -> Unit): Unit { synchronized(gate) { callback = Some(action) } }

    public func now(): MonotonicInstant {
        if (Thread.currentThread.id == caller.id && exists(path)) {
            let pending = synchronized(gate) { let armed = callback; callback = None; armed }
            if (let Some(action) <- pending) { action() }
        }
        normal.now()
    }
    public func scheduleWake(at: MonotonicInstant, action: () -> Unit): WakeToken { normal.scheduleWake(at, action) }
}

func qualifyLateUnixListen(path: String, successor: String): Unit {
    let clock = BoundPathClock(path)
    let streams = LinuxStreamEngine(clock: clock)
    try {
        // Success requires the stopped listener's own credit to have returned.
        let host = LinuxNetworkEngine(streams: streams, requestCapacity: 1)
        try {
            let stop = CancellationSource()
            clock.onceBound({ => stop.cancel() })
            let options = IOOptions(token: stop.token, deadline: Some(clock.normal.now() + 7 * Duration.second))
            requireUnixStop(IOErrorKind.Cancelled,
                { => host.listenUnix(UnixEndpoint.pathname(path), options: options).close() })
            requireUnix(stop.token.isCancellationRequested && exists(path),
                "did not witness a real bind before losing publication")
            getStdOut().write("UNIX ROLLED BACK\n".toArray())
            let permission = Array<Byte>(1, repeat: 0)
            requireUnix(getStdIn().read(permission) == 1 && permission[0] == b'1', "missing independent close check")
            host.listenUnix(UnixEndpoint.pathname(successor)).close()
        } finally { host.shutdown() }
    } finally { streams.shutdown() }
    println("PASS --unix-listen-late")
}

func qualifyUnixListenClockShutdown(path: String): Unit {
    let clock = BoundPathClock(path)
    let streams = LinuxStreamEngine(clock: clock)
    try {
        let host = LinuxNetworkEngine(streams: streams)
        try {
            // Shutdown must be able to drain the registry from this very clock call.
            clock.onceBound({ =>
                getStdOut().write("UNIX CLOCK SHUTDOWN\n".toArray())
                host.shutdown()
            })
            let options = IOOptions(deadline: Some(clock.normal.now() + 7 * Duration.second))
            requireUnixStop(IOErrorKind.Closed,
                { => host.listenUnix(UnixEndpoint.pathname(path), options: options).close() })
        } finally { host.shutdown() }
    } finally { streams.shutdown() }
    println("PASS --unix-listen-clock-shutdown")
}
