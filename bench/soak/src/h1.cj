package oros_network_soak

import oros.concurrent.{CancellationSource, ScopeTask, spawnScoped}
import oros.http.{Http1ClientRequest, Http1MessageBody, Http1PoolPolicy, Http1Release, Http1ServerRequest,
    Http1ServerResponse, HttpCleartextAssembly, HttpClient, HttpConnectionAssembly, HttpDuplex, HttpHeaders,
    HttpMethod, HttpOrigin, HttpRoute}
import oros.http.secure.{HttpServer, HttpServerHandlers}
import oros.http.sse.SseEventReader
import oros.io.{DirectReader, IOErrorKind, IOException, IOOptions}
import oros.time.Clock
import oros_linux.net.LinuxNetworkEngine
import std.core.Duration
import std.net.IPSocketAddress
import std.sync.{AtomicBool, AtomicInt64, Condition, Mutex}
import std.time.MonoTime

private const H1_SOAK_MIN_SSE_EVENTS: Int64 = 4
private const H1_SOAK_IO_BUDGET_SECONDS: Int64 = 10

private func requireH1(condition: Bool, message: String): Unit {
    if (!condition) { throw IllegalStateException("H1Load: ${message}") }
}

private func isReusable(release: Http1Release): Bool {
    match (release) {
        case Http1Release.Reusable => true
        case Http1Release.Discarded => false
    }
}

private func expectEmptyBody(reader: DirectReader, options: IOOptions, what: String): Unit {
    let buffer = Array<Byte>(64, repeat: 0)
    let count = reader.read(buffer, options: options)
    requireH1(count == 0, "${what}: expected empty response body, got ${count} bytes")
}

private class CountingH1Assembly <: HttpConnectionAssembly {
    private let inner: HttpConnectionAssembly
    private let dialCounter = AtomicInt64(0)

    init(inner: HttpConnectionAssembly) {
        this.inner = inner
    }

    public prop clock: Clock {
        get() { inner.clock }
    }

    prop dials: Int64 {
        get() { dialCounter.load() }
    }

    public func assemble(origin: HttpOrigin, options!: IOOptions = IOOptions()): HttpDuplex {
        let duplex = inner.assemble(origin, options: options)
        dialCounter.fetchAdd(1)
        duplex
    }
}

private class SseGate {
    private let mutex = Mutex()
    private let cond: Condition
    private var generation = 0i64

    init() {
        this.cond = synchronized(this.mutex) { this.mutex.condition() }
    }

    prop ticket: Int64 { get() { synchronized(mutex) { generation } } }

    func release(): Unit {
        synchronized(mutex) {
            generation++
            cond.notifyAll()
        }
    }

    func awaitRelease(clock: Clock, options: IOOptions, ticket!: Int64 = 0): Unit {
        let deadline = MonoTime.now() + Duration.second * H1_SOAK_IO_BUDGET_SECONDS
        options.withStopNotifications(clock, { =>
            synchronized(mutex) { cond.notifyAll() }
        }, { =>
            synchronized(mutex) {
                while (generation == ticket) {
                    if (options.token.isCancellationRequested) {
                        throw IOException(IOErrorKind.Cancelled, "SSE producer cancelled")
                    }
                    let remaining = deadline - MonoTime.now()
                    if (remaining <= Duration.Zero) {
                        throw IOException(IOErrorKind.TimedOut, "SSE producer gate timed out")
                    }
                    cond.wait(timeout: remaining)
                }
            }
        })
    }
}

private func dispatchHttp1(
    request: Http1ServerRequest,
    clock: Clock,
    sseHeaders: HttpHeaders,
    sseGate: SseGate,
    closing: AtomicBool
): Http1ServerResponse {
    match (request.head.target) {
        case "/empty" =>
            Http1ServerResponse(204, reason: "No Content")
        case "/events" =>
            let body = Http1MessageBody(Option.None, { =>
                NumberedSseReader(clock, sseGate, H1_SOAK_MIN_SSE_EVENTS, closing)
            })
            Http1ServerResponse(200, reason: "OK", headers: sseHeaders, body: Some(body))
        case _ =>
            Http1ServerResponse(404, reason: "Not Found")
    }
}

private class NumberedSseReader <: DirectReader {
    private let sourceClock: Clock
    private let gate: SseGate
    private let ticket: Int64
    private let burstEvents: Int64
    private let closing: AtomicBool
    private var nextSeq: Int64 = 0
    private var pending: Array<Byte> = Array<Byte>()
    private var pendingOffset: Int64 = 0

    init(clock: Clock, gate: SseGate, burstEvents: Int64, closing: AtomicBool) {
        this.sourceClock = clock
        this.gate = gate
        // A delayed producer must not wait on the next cycle's release.
        this.ticket = gate.ticket
        this.burstEvents = burstEvents
        this.closing = closing
    }

    public prop clock: Clock {
        get() { sourceClock }
    }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        if (destination.size == 0) { return 0 }
        if (pendingOffset < pending.size) {
            return copyPending(destination)
        }
        if (nextSeq < burstEvents) {
            let eventText = "id: ${nextSeq}\nevent: tick\ndata: ${nextSeq}\n\n"
            nextSeq += 1
            pending = eventText.toArray()
            pendingOffset = 0
            return copyPending(destination)
        }
        if (closing.load()) {
            throw IOException(IOErrorKind.Closed, "SSE stream closed during shutdown")
        }
        gate.awaitRelease(sourceClock, options, ticket: ticket)
        0
    }

    private func copyPending(destination: Array<Byte>): Int64 {
        let available = pending.size - pendingOffset
        let count = if (available < destination.size) { available } else { destination.size }
        for (i in 0..count) {
            destination[i] = pending[pendingOffset + i]
        }
        pendingOffset += count
        if (pendingOffset >= pending.size) {
            pending = Array<Byte>()
            pendingOffset = 0
        }
        count
    }
}

public class H1Load {
    private let net: LinuxNetworkEngine
    private let assembly: CountingH1Assembly
    private let server: HttpServer
    private let client: HttpClient
    private let baseUrl: String
    private let sseGate = SseGate()
    private let closing = AtomicBool(false)
    private let serverTask: ScopeTask<Unit>
    private let sseHeaders: HttpHeaders
    private var closed = false

    private var requestTotal: Int64 = 0
    private var eventTotal: Int64 = 0
    private var reconnectTotal: Int64 = 0
    private var cancellationTotal: Int64 = 0
    let cancellationsTracked = ReleasedOwners()
    private var spawnedTotal: Int64 = 0
    private var joinedTotal: Int64 = 0

    public prop requests: Int64 { get() { requestTotal } }
    public prop events: Int64 { get() { eventTotal } }
    public prop reconnects: Int64 { get() { reconnectTotal } }
    public prop cancellations: Int64 { get() { cancellationTotal } }
    public prop spawned: Int64 { get() { spawnedTotal } }
    public prop joined: Int64 { get() { joinedTotal } }

    public init(net: LinuxNetworkEngine) {
        this.net = net
        this.sseHeaders = HttpHeaders.builder()
            .add("Content-Type", "text/event-stream")
            .add("Cache-Control", "no-cache")
            .build()
        let cleartext = HttpCleartextAssembly(net)
        this.assembly = CountingH1Assembly(cleartext)
        let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
        let port = listener.localAddress.port
        this.baseUrl = "http://127.0.0.1:${port}"
        let serverClock = net.clock
        let headers = this.sseHeaders
        let gate = this.sseGate
        let closingFlag = this.closing
        let handlers = HttpServerHandlers(
            { request, _ => dispatchHttp1(request, serverClock, headers, gate, closingFlag) },
            { _, _ => () }
        )
        let serverInstance = HttpServer(listener, handlers, maximumConnections: 16)
        this.server = serverInstance
        let policy = Http1PoolPolicy(
            maximumConnections: 4,
            maximumConnectionsPerOrigin: 2,
            maximumIdleConnections: 2,
            maximumWaiters: 0
        )
        this.client = HttpClient(HttpRoute(assembly), poolPolicy: Some(policy))
        this.spawnedTotal += 1
        this.serverTask = spawnScoped {
            try {
                serverInstance.serve()
            } catch (error: IOException) {
                if (error.kind != IOErrorKind.Closed) { throw error }
            }
        }
    }

    private func boundedOptions(budgetSeconds!: Int64 = H1_SOAK_IO_BUDGET_SECONDS): IOOptions {
        IOOptions(deadline: Some(net.clock.now() + Duration.second * budgetSeconds))
    }

    private func assertPoolBalanced(what: String): Unit {
        let snap = client.observationSnapshot()
        requireH1(snap.leasedConnections == 0 && snap.drainingConnections == 0 &&
            snap.connectingConnections == 0 && snap.queuedRequests == 0,
            "${what}: unbalanced pool leased=${snap.leasedConnections} " +
            "draining=${snap.drainingConnections} queued=${snap.queuedRequests} " +
            "idle=${snap.idleConnections} connecting=${snap.connectingConnections}")
    }

    private func getEmpty(options: IOOptions, what: String): Http1Release {
        let req = Http1ClientRequest(HttpMethod("GET"))
        let response = client.request("${baseUrl}/empty", req, options: options)
        requestTotal += 1
        try {
            requireH1(response.head.status == 204, "${what}: expected 204, got ${response.head.status}")
            expectEmptyBody(response, options, what)
            response.release(options: options)
        } catch (error: Exception) {
            response.abort()
            throw error
        } catch (error: Error) {
            response.abort()
            throw error
        }
    }

    private func runKeepAliveReuse(index: Int64, options: IOOptions): Unit {
        let firstRelease = getEmpty(options, "cycle ${index} keep-alive #1")
        requireH1(isReusable(firstRelease), "cycle ${index} keep-alive #1 must be reusable")
        let dialsAfterFirst = assembly.dials
        let secondRelease = getEmpty(options, "cycle ${index} keep-alive #2")
        requireH1(isReusable(secondRelease), "cycle ${index} keep-alive #2 must be reusable")
        requireH1(assembly.dials == dialsAfterFirst,
            "cycle ${index} keep-alive #2 did not reuse connection (dials ${dialsAfterFirst} -> ${assembly.dials})")
    }

    private func runSseAndCancel(index: Int64, options: IOOptions): Int64 {
        let cancel = CancellationSource()
        cancellationsTracked.observe(cancel)
        let cancelOptions = IOOptions(
            token: cancel.token,
            deadline: Some(net.clock.now() + Duration.second * H1_SOAK_IO_BUDGET_SECONDS)
        )
        let req = Http1ClientRequest(HttpMethod("GET"))
        let response = client.request("${baseUrl}/events", req, options: cancelOptions)
        requestTotal += 1
        let startedGate = SseGate()
        var cancelLatencyNs: Int64 = 0
        try {
            requireH1(response.head.status == 200, "cycle ${index} SSE expected 200, got ${response.head.status}")
            let reader = SseEventReader(response, leaveOpen: true)
            try {
                var received: Int64 = 0
                while (received < H1_SOAK_MIN_SSE_EVENTS) {
                    let event = reader.nextEvent(options: cancelOptions)
                    requireH1(event.isSome(), "cycle ${index} SSE ended early at event ${received}")
                    let value = event.getOrThrow()
                    let expected = received.toString()
                    requireH1(value.eventType == "tick",
                        "cycle ${index} SSE event ${received} type=${value.eventType}")
                    requireH1(value.data == expected,
                        "cycle ${index} SSE event ${received} data=${value.data}")
                    requireH1(value.lastEventId == expected,
                        "cycle ${index} SSE event ${received} id=${value.lastEventId}")
                    received += 1
                }
                eventTotal += received

                spawnedTotal += 1
                let blockedReader = spawnScoped {
                    startedGate.release()
                    let buf = Array<Byte>(64, repeat: 0)
                    var cancelled = false
                    try {
                        let _ = response.read(buf, options: cancelOptions)
                    } catch (error: IOException) {
                        cancelled = error.kind == IOErrorKind.Cancelled
                        if (!cancelled) { throw error }
                    }
                    requireH1(cancelled, "cycle ${index} SSE blocked read did not observe Cancelled")
                }
                startedGate.awaitRelease(net.clock, options)
                // The producer withholds EOF. We require Cancelled, not a particular kernel wait state.
                let started = MonoTime.now()
                cancel.cancel()
                blockedReader.await()
                cancelLatencyNs = (MonoTime.now() - started).toNanoseconds()
                joinedTotal += 1
                cancellationTotal += 1
            } finally {
                reader.close()
                sseGate.release()
                response.abort()
            }
        } catch (error: Exception) {
            sseGate.release()
            response.abort()
            throw error
        } catch (error: Error) {
            sseGate.release()
            response.abort()
            throw error
        }

        let recoveryRelease = getEmpty(options, "cycle ${index} post-cancel recovery")
        requireH1(isReusable(recoveryRelease), "cycle ${index} post-cancel recovery must be reusable")
        cancelLatencyNs
    }

    private func runForcedChurn(index: Int64, options: IOOptions): Unit {
        let dialsBefore = assembly.dials
        let req = Http1ClientRequest(HttpMethod("GET"))
        let response = client.request("${baseUrl}/empty", req, options: options)
        requestTotal += 1
        try {
            requireH1(response.head.status == 204, "cycle ${index} churn GET expected 204")
            expectEmptyBody(response, options, "cycle ${index} churn GET")
        } finally {
            response.abort()
        }
        assertPoolBalanced("cycle ${index} after churn abort")
        let reconnectRelease = getEmpty(options, "cycle ${index} post-churn reconnect")
        requireH1(isReusable(reconnectRelease), "cycle ${index} post-churn reconnect must be reusable")
        requireH1(assembly.dials == dialsBefore + 1,
            "cycle ${index} forced churn did not trigger reconnect (dials ${dialsBefore} -> ${assembly.dials})")
        reconnectTotal += 1
    }

    public func cycle(index: Int64): Int64 {
        requireH1(!closed, "cycle called after close")
        requireH1(index >= 0, "cycle index must be non-negative")
        let options = boundedOptions()
        runKeepAliveReuse(index, options)
        let cancelLatencyNs = runSseAndCancel(index, options)
        if (index % 4 == 0) {
            runForcedChurn(index, options)
        }
        assertPoolBalanced("cycle ${index} end")
        cancelLatencyNs
    }

    public func close(): Unit {
        if (closed) { return }
        closed = true
        closing.store(true)
        sseGate.release()
        let options = boundedOptions()
        try {
            client.close(options: options)
        } finally {
            try {
                server.close()
            } finally {
                serverTask.await()
                joinedTotal += 1
            }
        }
        requireH1(spawnedTotal == joinedTotal,
            "unjoined tasks at close: spawned=${spawnedTotal} joined=${joinedTotal}")
        let poolSnap = client.observationSnapshot()
        requireH1(poolSnap.leasedConnections == 0 && poolSnap.idleConnections == 0 &&
            poolSnap.connectingConnections == 0 && poolSnap.queuedRequests == 0 &&
            poolSnap.drainingConnections == 0,
            "pool not drained at close: leased=${poolSnap.leasedConnections} idle=${poolSnap.idleConnections} " +
            "connecting=${poolSnap.connectingConnections} queued=${poolSnap.queuedRequests} " +
            "draining=${poolSnap.drainingConnections}")
        let serverSnap = server.resourceSnapshot()
        requireH1(serverSnap.connections == 0 && serverSnap.activeHandlers == 0,
            "server not drained at close: connections=${serverSnap.connections} " +
            "activeHandlers=${serverSnap.activeHandlers}")
    }
}
