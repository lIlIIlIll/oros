package oros_network_soak

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, ScopeTask, spawnScoped}
import oros.http.{Http2Connection, Http2ServerConfiguration, Http2Stream, HttpDuplex}
import oros.http.secure.acceptHttp2Tls
import oros.io.{IOErrorKind, IOException, IOOptions, writeAllDirect}
import oros.net.TcpListener
import oros.tls.{ClientAuthentication, TlsCertificate, TlsCertificateChain, TlsClientContext,
    TlsLocalIdentity, TlsPrivateKey, TlsProvider, TlsServerContext, TlsTrustPolicy, TlsVersion}
import oros_linux.net.LinuxNetworkEngine
import std.collection.ArrayList
import std.fs.{File, FileInfo, OpenMode}
import std.net.IPSocketAddress
import std.sync.{AtomicBool, Condition, Mutex}

private const MAX_TLS_DER_BYTES: Int64 = 262144
private const SSE_MAX_EVENTS_PER_STREAM: Int64 = 10000
private let SSE_EVENT_INTERVAL: Duration = 5 * Duration.millisecond
private let STALL_HORIZON: Duration = 10 * Duration.second
private const MAX_RETAINED_PEER_TASKS: Int64 = 64

func readDerMaterial(path: String): Array<Byte> {
    let info = FileInfo(path)
    if (!info.isRegular() || info.size <= 0 || info.size > MAX_TLS_DER_BYTES) {
        throw IllegalArgumentException("h2 soak: invalid TLS DER file: ${path}")
    }
    let bytes = Array<Byte>(info.size, repeat: 0u8)
    let input = File(path, OpenMode.Read)
    try {
        var offset: Int64 = 0
        while (offset < bytes.size) {
            let count = input.read(bytes[offset..bytes.size])
            if (count == 0) {
                throw IllegalArgumentException("h2 soak: truncated TLS DER file: ${path}")
            }
            offset += count
        }
        if (input.read(Array<Byte>(1, repeat: 0u8)) != 0) {
            throw IllegalArgumentException("h2 soak: TLS DER file changed while reading: ${path}")
        }
        bytes
    } finally {
        input.close()
    }
}

func buildH2ClientContext(provider: TlsProvider, caPath: String): TlsClientContext {
    let trust = TlsTrustPolicy.customRoots(TlsCertificateChain([TlsCertificate(readDerMaterial(caPath))]))
    TlsClientContext.builder(provider.capabilities())
        .trust(trust)
        .alpn(["h2"])
        .versions(TlsVersion.Tls12, TlsVersion.Tls13)
        .build()
}

func buildH2ServerContext(provider: TlsProvider, certPath: String, keyPath: String): TlsServerContext {
    let rawKey = readDerMaterial(keyPath)
    let key = try {
        TlsPrivateKey.pkcs8(rawKey)
    } finally {
        for (i in 0..rawKey.size) { rawKey[i] = 0u8 }
    }
    try {
        let identity = TlsLocalIdentity(TlsCertificateChain([TlsCertificate(readDerMaterial(certPath))]), key)
        TlsServerContext.builder(provider.capabilities())
            .identity(identity)
            .clientAuthentication(ClientAuthentication.None)
            .versions(TlsVersion.Tls12, TlsVersion.Tls13)
            .alpn(["h2"])
            .build()
    } finally {
        key.close()
    }
}

private class TrackedPeerTask {
    let task: ScopeTask<Unit>
    let done: AtomicBool

    init(task: ScopeTask<Unit>, done: AtomicBool) {
        this.task = task
        this.done = done
    }
}

private func queryCycle(path: String): String {
    let marker = "?c="
    if (let Some(idx) <- path.indexOf(marker)) {
        return path[(idx + marker.size)..path.size]
    }
    "0"
}

private func routeBase(path: String): String {
    if (let Some(idx) <- path.indexOf("?")) {
        return path[0..idx]
    }
    path
}

private func isExpectedStreamTermination(kind: IOErrorKind): Bool {
    kind == IOErrorKind.BrokenPipe || kind == IOErrorKind.Closed || kind == IOErrorKind.Cancelled
}

class H2LoopbackPeer {
    private let net: LinuxNetworkEngine
    private let provider: TlsProvider
    private let serverContext: TlsServerContext
    private let listener: TcpListener
    private let stopSource = CancellationSource()
    private let stopFlag = AtomicBool(false)
    private let closedFlag = AtomicBool(false)

    private let stateGate = Mutex()
    private let stateCond: Condition
    private var acceptedCount: Int64 = 0
    private var activeConnCount: Int64 = 0
    private var resetCount: Int64 = 0
    private var stallCount: Int64 = 0
    private var releasedStalls: Int64 = 0
    private var peerSpawned: Int64 = 0
    private var peerJoined: Int64 = 0
    private var firstFailure: ?Exception = None

    private let connGate = Mutex()
    private var connTasks = ArrayList<TrackedPeerTask>()
    private var acceptTask: ?ScopeTask<Unit> = None

    let port: UInt16

    init(net: LinuxNetworkEngine, provider: TlsProvider, serverContext: TlsServerContext) {
        this.net = net
        this.provider = provider
        this.serverContext = serverContext
        this.stateCond = synchronized(this.stateGate) { this.stateGate.condition() }
        this.listener = net.listen(IPSocketAddress("127.0.0.1", 0))
        this.port = listener.localAddress.port
        try {
            synchronized(stateGate) { peerSpawned += 1 }
            this.acceptTask = Some(spawnScoped {
                this.acceptLoop()
            })
        } catch (e: Exception) {
            this.listener.close()
            throw e
        } catch (e: Error) {
            this.listener.close()
            throw e
        }
    }

    prop acceptedConnections: Int64 { get() { synchronized(stateGate) { acceptedCount } } }
    prop activeConnections: Int64 { get() { synchronized(stateGate) { activeConnCount } } }
    prop streamResetsObserved: Int64 { get() { synchronized(stateGate) { resetCount } } }
    prop stallArrivals: Int64 { get() { synchronized(stateGate) { stallCount } } }
    prop spawned: Int64 { get() { synchronized(stateGate) { peerSpawned } } }
    prop joined: Int64 { get() { synchronized(stateGate) { peerJoined } } }

    func awaitStreamReset(previous: Int64, options: IOOptions): Unit {
        synchronized(stateGate) {
            while (resetCount <= previous && !stopFlag.load()) {
                if (let Some(err) <- firstFailure) { throw err }
                options.checkActive(net.clock)
                if (let Some(deadline) <- options.deadline) {
                    let remaining = deadline - net.clock.now()
                    if (remaining > Duration.Zero) { stateCond.wait(timeout: remaining) }
                } else { throw IllegalArgumentException("Peer waits require a deadline") }
            }
            if (let Some(err) <- firstFailure) { throw err }
            if (resetCount <= previous) {
                throw IllegalStateException("h2 soak peer: stream reset not observed before stop")
            }
        }
    }

    func awaitStallArrival(previous: Int64, options: IOOptions): Unit {
        synchronized(stateGate) {
            while (stallCount <= previous && !stopFlag.load()) {
                if (let Some(err) <- firstFailure) { throw err }
                options.checkActive(net.clock)
                if (let Some(deadline) <- options.deadline) {
                    let remaining = deadline - net.clock.now()
                    if (remaining > Duration.Zero) { stateCond.wait(timeout: remaining) }
                } else { throw IllegalArgumentException("Peer waits require a deadline") }
            }
            if (let Some(err) <- firstFailure) { throw err }
            if (stallCount <= previous) {
                throw IllegalStateException("h2 soak peer: /stall request not observed before stop")
            }
        }
    }

    private func recordFailure(error: Exception): Unit {
        synchronized(stateGate) {
            if (firstFailure.isNone()) {
                firstFailure = Some(error)
            }
            stateCond.notifyAll()
        }
    }

    private func recordJoined(count: Int64): Unit {
        if (count <= 0) { return }
        synchronized(stateGate) {
            peerJoined += count
            stateCond.notifyAll()
        }
    }

    private func pruneCompletedConnections(): Unit {
        let finished = ArrayList<TrackedPeerTask>()
        synchronized(connGate) {
            let kept = ArrayList<TrackedPeerTask>()
            for (entry in connTasks) {
                if (entry.done.load()) {
                    finished.add(entry)
                } else {
                    kept.add(entry)
                }
            }
            // Bound retention if completed tasks accumulate faster than pruning.
            while (kept.size >= MAX_RETAINED_PEER_TASKS) {
                finished.add(kept.remove(at: 0))
            }
            connTasks = kept
        }
        var joinedHere: Int64 = 0
        for (entry in finished) {
            entry.task.await()
            joinedHere += 1
        }
        recordJoined(joinedHere)
    }

    private func acceptLoop(): Unit {
        let acceptOpts = IOOptions(token: stopSource.token)
        while (!stopFlag.load()) {
            let tcp = try {
                listener.accept(options: acceptOpts)
            } catch (e: IOException) {
                if (stopFlag.load() && (e.kind == IOErrorKind.Cancelled || e.kind == IOErrorKind.Closed)) {
                    return
                }
                recordFailure(e)
                return
            } catch (e: Exception) {
                if (stopFlag.load()) { return }
                recordFailure(e)
                return
            }
            pruneCompletedConnections()
            synchronized(stateGate) {
                acceptedCount += 1
                activeConnCount += 1
                peerSpawned += 1
                stateCond.notifyAll()
            }
            let doneFlag = AtomicBool(false)
            let task = spawnScoped {
                try {
                    this.serveConnection(HttpDuplex.of(tcp.views.direct))
                } catch (e: IOException) {
                    if (!this.stopFlag.load() && !isExpectedStreamTermination(e.kind)) {
                        this.recordFailure(e)
                    }
                } catch (e: Exception) {
                    if (!this.stopFlag.load()) {
                        this.recordFailure(e)
                    }
                } finally {
                    doneFlag.store(true)
                    synchronized(this.stateGate) {
                        this.activeConnCount -= 1
                        this.stateCond.notifyAll()
                    }
                }
            }
            synchronized(connGate) {
                connTasks.add(TrackedPeerTask(task, doneFlag))
            }
        }
    }

    private func pruneCompletedStreams(streamTasks: ArrayList<TrackedPeerTask>): Unit {
        let kept = ArrayList<TrackedPeerTask>()
        let finished = ArrayList<TrackedPeerTask>()
        for (entry in streamTasks) {
            if (entry.done.load()) {
                finished.add(entry)
            } else {
                kept.add(entry)
            }
        }
        while (kept.size >= MAX_RETAINED_PEER_TASKS) {
            finished.add(kept.remove(at: 0))
        }
        streamTasks.clear()
        for (entry in kept) { streamTasks.add(entry) }
        var joinedHere: Int64 = 0
        for (entry in finished) {
            entry.task.await()
            joinedHere += 1
        }
        recordJoined(joinedHere)
    }

    private func serveConnection(wire: HttpDuplex): Unit {
        let hsOptions = IOOptions(token: stopSource.token, deadline: Some(net.clock.now() + 10 * Duration.second))
        let h2 = acceptHttp2Tls(
            provider,
            serverContext,
            wire,
            options: hsOptions,
            configuration: Http2ServerConfiguration()
        )
        let streamTasks = ArrayList<TrackedPeerTask>()
        try {
            h2.start(options: hsOptions)
            let acceptOpts = IOOptions(token: stopSource.token)
            while (!stopFlag.load()) {
                let stream = try {
                    h2.acceptRequest(options: acceptOpts)
                } catch (e: IOException) {
                    if (stopFlag.load() || isExpectedStreamTermination(e.kind) ||
                        e.kind == IOErrorKind.UnexpectedEof) {
                        break
                    }
                    recordFailure(e)
                    break
                }
                pruneCompletedStreams(streamTasks)
                synchronized(stateGate) { peerSpawned += 1 }
                let doneFlag = AtomicBool(false)
                let task = spawnScoped {
                    try {
                        this.handleStream(h2, stream)
                    } catch (e: IOException) {
                        if (!this.stopFlag.load() && !isExpectedStreamTermination(e.kind)) {
                            this.recordFailure(e)
                        }
                    } catch (e: Exception) {
                        if (!this.stopFlag.load()) {
                            this.recordFailure(e)
                        }
                    } finally {
                        doneFlag.store(true)
                        try { stream.close(options: IOOptions()) } catch (_: IOException) { () }
                        synchronized(this.stateGate) {
                            this.stateCond.notifyAll()
                        }
                    }
                }
                streamTasks.add(TrackedPeerTask(task, doneFlag))
            }
        } finally {
            try {
                h2.abort()
            } finally {
                for (entry in streamTasks) {
                    entry.task.await()
                    recordJoined(1)
                }
            }
            h2.finish(options: IOOptions(deadline: Some(net.clock.now() + 5 * Duration.second)))
        }
    }

    private func handleStream(h2: Http2Connection, stream: Http2Stream): Unit {
        let reqOpts = IOOptions(token: stopSource.token, deadline: Some(net.clock.now() + 10 * Duration.second))
        let head = stream.awaitRequest(options: reqOpts)
        let base = routeBase(head.path)
        let cycle = queryCycle(head.path)
        match (base) {
            case "/mux/a" => sendPlain(h2, stream, "mux-a-${cycle}", reqOpts)
            case "/mux/b" => sendPlain(h2, stream, "mux-b-${cycle}", reqOpts)
            case "/sibling" => sendPlain(h2, stream, "sibling-${cycle}", reqOpts)
            case "/probe" => sendPlain(h2, stream, "probe-${cycle}", reqOpts)
            case "/events" => serveSse(h2, stream, cycle)
            case "/stall" => serveStall()
            case _ =>
                h2.sendResponseHead(stream, 404, options: reqOpts)
                stream.endLocalStream(options: reqOpts)
        }
    }

    private func sendPlain(h2: Http2Connection, stream: Http2Stream, body: String, options: IOOptions): Unit {
        let bytes = body.toArray()
        h2.sendResponseHead(
            stream,
            200,
            regular: [("content-type", "text/plain"), ("content-length", bytes.size.toString())],
            options: options
        )
        writeAllDirect(stream.output(), ByteView(bytes), options: options)
        stream.endLocalStream(options: options)
    }

    private func serveSse(h2: Http2Connection, stream: Http2Stream, cycle: String): Unit {
        let headOpts = IOOptions(token: stopSource.token, deadline: Some(net.clock.now() + 10 * Duration.second))
        h2.sendResponseHead(
            stream,
            200,
            regular: [("content-type", "text/event-stream")],
            options: headOpts
        )
        let output = stream.output()
        var seq: Int64 = 1
        while (!stopFlag.load() && seq <= SSE_MAX_EVENTS_PER_STREAM) {
            let chunk = "id: ${seq}\ndata: event-${cycle}-${seq}\n\n".toArray()
            try {
                let writeOpts = IOOptions(
                    token: stopSource.token,
                    deadline: Some(net.clock.now() + 2 * Duration.second)
                )
                writeAllDirect(output, ByteView(chunk), options: writeOpts)
            } catch (e: IOException) {
                if (e.kind == IOErrorKind.BrokenPipe) {
                    synchronized(stateGate) {
                        resetCount += 1
                        stateCond.notifyAll()
                    }
                    return
                }
                if (stopFlag.load() && (e.kind == IOErrorKind.Cancelled || e.kind == IOErrorKind.Closed)) {
                    return
                }
                throw e
            }
            seq += 1
            synchronized(stateGate) {
                if (!stopFlag.load()) {
                    let _ = stateCond.wait(timeout: SSE_EVENT_INTERVAL)
                }
            }
        }
    }

    func releaseStall(): Unit {
        synchronized(stateGate) {
            releasedStalls += 1
            stateCond.notifyAll()
        }
    }

    private func serveStall(): Unit {
        // Hold response headers until the client has observed cancellation. Sibling
        // completions also notify this condition and must not end the stalled stream.
        let deadline = net.clock.now() + STALL_HORIZON
        synchronized(stateGate) {
            stallCount += 1
            let ticket = stallCount
            stateCond.notifyAll()
            while (releasedStalls < ticket && !stopFlag.load()) {
                let remaining = deadline - net.clock.now()
                if (remaining <= Duration.Zero) { throw IllegalStateException("unreleased stalled stream") }
                stateCond.wait(timeout: remaining)
            }
        }
    }

    func close(): Unit {
        if (closedFlag.swap(true)) { return }
        stopFlag.store(true)
        stopSource.cancel()
        synchronized(stateGate) { stateCond.notifyAll() }
        try {
            listener.close()
        } finally {
            try {
                if (let Some(task) <- acceptTask) {
                    acceptTask = None
                    task.await()
                    recordJoined(1)
                }
            } finally {
                let remaining = synchronized(connGate) {
                    let copy = connTasks
                    connTasks = ArrayList<TrackedPeerTask>()
                    copy
                }
                var joinedHere: Int64 = 0
                try {
                    for (entry in remaining) {
                        entry.task.await()
                        joinedHere += 1
                    }
                } finally {
                    recordJoined(joinedHere)
                }
            }
        }
        synchronized(stateGate) {
            if (activeConnCount != 0) {
                throw IllegalStateException("h2 soak peer: ${activeConnCount} active connections remain after close")
            }
            if (peerJoined != peerSpawned) {
                throw IllegalStateException("h2 soak peer: task leak spawned=${peerSpawned} joined=${peerJoined}")
            }
            if (let Some(err) <- firstFailure) {
                throw err
            }
        }
    }
}
