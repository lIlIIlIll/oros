package oros_https_loopback_example

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.http.{Http2Connection, Http2ManagedDataLimits, Http2OutboundLimits, Http2Stream,
    Http2WriteQueueFullException, HttpDuplex, HttpServerAdmission, HttpServerGeneration}
import oros.io.{DirectReader, DirectResource, DirectWriter, IOOptions, readExactDirect}
import oros.net.TcpListener
import oros.time.Clock
import oros.tls.{ClientAuthentication, TlsProvider, TlsServerContext, TlsSession, TlsVersion}
import oros_awslc.openAwsLcProvider
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.env.{getStdIn, getStdOut}
import std.net.IPSocketAddress
import std.sync.Monitor

private class BudgetFence {
    private let gate = Monitor()
    private var reached = false
    private var released = false

    func arriveAndWait(clock: Clock, options: IOOptions): Unit {
        synchronized(gate) { reached = true; gate.notifyAll() }
        await(clock, options, { => released })
    }

    func awaitPrefix(clock: Clock, options: IOOptions): Unit { await(clock, options, { => reached }) }

    func release(): Unit { synchronized(gate) { released = true; gate.notifyAll() } }

    private func await(clock: Clock, options: IOOptions, ready: () -> Bool): Unit {
        options.withStopNotifications(clock, { => synchronized(gate) { gate.notifyAll() } }, { =>
            synchronized(gate) {
                while (!ready()) { options.checkActive(clock); gate.wait() }
            }
        })
    }
}

private class BudgetTlsWire <: DirectReader & DirectWriter & DirectResource {
    BudgetTlsWire(let session: TlsSession, let fence: ?BudgetFence, let deadline: IOOptions,
        var requireFirstBatch: Bool) {}

    public prop clock: Clock { get() { session.clock } }
    public func read(destination: Array<Byte>, options!: IOOptions): Int64 {
        let count = session.read(destination, options: options)
        if (requireFirstBatch) {
            requireFirstBatch = false
            requireCoalescedRequest(destination, count)
        }
        count
    }

    private func requireCoalescedRequest(bytes: Array<Byte>, count: Int64): Unit {
        var offset: Int64 = 24
        for (kind in [4u8, 1u8, 0u8]) {
            if (count - offset < 9 || bytes[offset + 3] != kind) {
                throw IllegalStateException("expected SETTINGS, HEADERS and DATA in the original TLS read")
            }
            let length = Int64(bytes[offset]) * 65536 + Int64(bytes[offset + 1]) * 256 + Int64(bytes[offset + 2])
            offset += 9 + length
        }
        if (offset != count) { throw IllegalStateException("incorrect coalesced request size") }
    }

    public func write(source: ByteView, options!: IOOptions): Int64 {
        if (let Some(paused) <- fence && source.size == 12 && source[3] == 0u8) {
            // Confirm the TLS plaintext write, including its ciphertext flush,
            // before withholding the corresponding HTTP/2 write receipt.
            if (session.write(source.slice(0, 10), options: options) != 10) {
                throw IllegalStateException("The real TLS wire did not accept the required prefix")
            }
            paused.arriveAndWait(clock, deadline)
            return 10
        }
        session.write(source, options: options)
    }
    public func close(options!: IOOptions): Unit { session.close(options: options) }
    public func abort(): Unit { session.abort() }
    public func isClosed(): Bool { session.isClosed() }
}

private class BudgetTlsListener {
    BudgetTlsListener(let listener: TcpListener, let provider: TlsProvider, let options: IOOptions) {}

    func open(context: TlsServerContext, version: TlsVersion, generation: HttpServerGeneration,
        fence!: ?BudgetFence = None, requireFirstBatch!: Bool = false): Http2Connection {
        let raw = HttpDuplex.of(listener.accept(options: options).views.direct)
        let session = TlsSession.accept(provider, context, raw.reader, raw.writer, raw.resource, options: options)
        try {
            let negotiated = session.handshakeInfo().getOrThrow()
            if (negotiated.version != version || negotiated.negotiatedAlpn != Some("h2")) {
                throw IllegalStateException("Wrong TLS version or ALPN for the admitted generation")
            }
            let secured = BudgetTlsWire(session, fence, options, requireFirstBatch)
            let connection = Http2Connection.server(HttpDuplex(secured, secured, secured), generation: Some(generation))
            connection.start(options: options)
            connection
        } catch (failure: Exception) { session.abort(); throw failure }
          catch (failure: Error) { session.abort(); throw failure }
    }
}

private func budgetRequest(connection: Http2Connection, path: String, options: IOOptions): Http2Stream {
    let stream = connection.acceptRequest(options: options)
    if (stream.awaitRequest(options: options).path != path) { throw IllegalStateException("Unexpected request path") }
    connection.sendResponseHead(stream, 200, options: options)
    stream
}

private func budgetBody(stream: Http2Stream, bytes: String, options: IOOptions): Unit {
    if (stream.output().write(ByteView(bytes), options: options) != 3) {
        throw IllegalStateException("Wrong precision for a completed HTTP/2 DATA frame")
    }
    stream.endLocalStream(options: options)
}

private func contendOnReplacement(next: Http2Connection, fence: BudgetFence, finishOld: () -> Unit,
    options: IOOptions): Unit {
    let same = budgetRequest(next, "/same", options)
    try {
        let _ = same.output().write(ByteView("bad"), options: options)
        throw IllegalStateException("Equivalent authority escaped the retained prior-generation charge")
    } catch (_: Http2WriteQueueFullException) { () }
    let different = budgetRequest(next, "/different", options)
    budgetBody(different, "xyz", options)
    let permit = [0u8]
    if (getStdIn().read(permit) != 1 || permit[0] != b'1') {
        throw IllegalStateException("Missing peer observation of simultaneous old and new writes")
    }
    fence.release()
    finishOld()
    budgetBody(same, "new", options)
    next.shutdown(options: options)
    next.finish(options: options)
}

private func runBudgetListener(owner: BudgetTlsListener, initial: TlsServerContext, next: TlsServerContext): Unit {
    let options = owner.options
    let limits = Http2OutboundLimits(dataBytes: 24u64, dataBytesPerOwner: 12u64, ordinaryControlBytes: 1024u64)
    let admission = HttpServerAdmission(outboundLimits: limits, secure: true)
    let current = admission.current()
    let fence = BudgetFence()
    let old = owner.open(initial, TlsVersion.Tls12, current, fence: Some(fence))
    try {
        let held = budgetRequest(old, "/held", options)
        let writing = spawnScoped { budgetBody(held, "abc", options) }
        try {
            fence.awaitPrefix(old.clock, options)
            let epoch = admission.publish(current.id, security: false)
            old.shutdown(options: options)
            let fresh = owner.open(next, TlsVersion.Tls13, epoch)
            try { contendOnReplacement(fresh, fence, { => writing.await() }, options) }
            finally { fresh.abort() }
        } finally { fence.release() }
        old.finish(options: options)
    } finally { old.abort() }
}

func serveHttp2Budget(ca: String, cert: String, pkcs8: String, receive: Bool): Int64 {
    spawnScoped {
        let provider = openAwsLcProvider()
        try {
            let initial = serverContext(provider, ca, cert, pkcs8, ["h2"], authentication: ClientAuthentication.None)
            try {
                let fresh = serverContext(provider, ca, cert, pkcs8, ["h2"], minimum: TlsVersion.Tls13,
                    authentication: ClientAuthentication.None)
                try {
                    let streams = LinuxStreamEngine()
                    try {
                        let net = LinuxNetworkEngine(streams: streams)
                        try {
                            let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
                            try {
                                getStdOut().write("${listener.localAddress.port}\n".toArray())
                                getStdOut().flush()
                                let options = IOOptions().withTimeout(12 * Duration.second, net.clock)
                                let owner = BudgetTlsListener(listener, provider, options)
                                if (receive) { runInboundBudgetListener(owner, initial, fresh) }
                                else { runBudgetListener(owner, initial, fresh) }
                            } finally { listener.close() }
                        } finally { net.shutdown() }
                    } finally { streams.shutdown() }
                } finally { fresh.identity.privateKey.close() }
            } finally { initial.identity.privateKey.close() }
        } finally { provider.close() }
    }.await()
    let lane = if (receive) { "inbound" } else { "outbound" }
    getStdOut().write("PASS shared TLS HTTP/2 ${lane} budget\n".toArray())
    0
}

private func runInboundBudgetListener(owner: BudgetTlsListener, initial: TlsServerContext, next: TlsServerContext): Unit {
    let limits = Http2OutboundLimits(managedData:
        Some(Http2ManagedDataLimits(receiveBytes: 14u64, bytesPerRoute: 7u64, bytesPerOrigin: 7u64)))
    let admission = HttpServerAdmission(outboundLimits: limits, secure: true)
    let current = admission.current()
    let options = owner.options
    let old = owner.open(initial, TlsVersion.Tls12, current, requireFirstBatch: true)
    try {
        let held = inboundRequest(old, "/held", options)
        try {
            requireRequestBytes(held, [b'a'], options)
            if (!held.isPeerEnded || held.bufferedBytes != 2) { throw IllegalStateException("original body was not retained") }
            old.sendResponseHead(held, 204, endStreamOnHeaders: true, options: options)
            let epoch = admission.publish(current.id, security: false)
            old.shutdown(options: options)
            old.finish(options: options)
            let fresh = owner.open(next, TlsVersion.Tls13, epoch)
            try { verifyReplacementRequest(fresh, held, options) }
            finally { fresh.abort() }
        } finally { held.close() }
    } finally { old.abort() }
}

private func verifyReplacementRequest(fresh: Http2Connection, held: Http2Stream, options: IOOptions): Unit {
    let permit = [0u8]
    if (getStdIn().read(permit) != 1 || permit[0] != b'1') {
        throw IllegalStateException("peer did not observe cross-generation authority refusal")
    }
    replyToBudgetRequest(fresh, "/different", b'd', options)
    requireRequestBytes(held, [b'b', b'c'], options)
    if (held.reader().read([0u8], options: options) != 0) { throw IllegalStateException("old read did not end") }
    getStdOut().write("OLD BODY RETIRED\n".toArray())
    getStdOut().flush()
    replyToBudgetRequest(fresh, "/recovered", b'r', options)
    fresh.shutdown(options: options)
    fresh.finish(options: options)
}

private func inboundRequest(connection: Http2Connection, path: String, options: IOOptions): Http2Stream {
    let stream = connection.acceptRequest(options: options)
    if (stream.awaitRequest(options: options).path != path) {
        throw IllegalStateException("wrong authority request survived receive admission")
    }
    stream
}

private func replyToBudgetRequest(connection: Http2Connection, path: String, value: Byte, options: IOOptions): Unit {
    let stream = inboundRequest(connection, path, options)
    try {
        requireRequestBytes(stream, [value], options)
        if (stream.reader().read([0u8], options: options) != 0) { throw IllegalStateException("request did not end") }
        connection.sendResponseHead(stream, 204, endStreamOnHeaders: true, options: options)
    } finally { stream.close() }
}

private func requireRequestBytes(stream: Http2Stream, expected: Array<Byte>, options: IOOptions): Unit {
    let actual = Array<Byte>(expected.size, repeat: 0u8)
    let _ = readExactDirect(stream.reader(), actual, options: options)
    for (index in 0..actual.size) {
        if (actual[index] != expected[index]) { throw IllegalStateException("wrong retained request body bytes") }
    }
}
