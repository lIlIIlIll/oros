package oros_http_loopback_example

import oros.bytes.{ByteView, compare}
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.http.{Http1ConnectionOwnership, Http1ServerConnection, Http1ServerResponse, HttpAssemblyErrorCode,
    HttpAssemblyException, HttpDuplex, HttpHeaders}
import oros.http.sse.{SseErrorCode, SseException, SseWriter}
import oros.io.{DirectWriter, IOFailureReason, IOErrorKind, IOException, IOOptions}
import oros.time.{Clock, MonotonicInstant, WakeToken}
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.env.{getStdIn, getStdOut}
import std.net.IPSocketAddress
import std.sync.{AtomicBool, Monitor}
import std.time.MonoTime

private let FirstSse = ": first\n\n"
private let FirstChunk = ByteView("9\r\n: first\n\n\r\n")
private let ProbeChunk = ByteView("9\r\n: probe\n\n\r\n")
private let RingCapacity = 16

func qualifySseServer(mode: String): Int64 {
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
            try {
                sseMarker("PORT ${listener.localAddress.port}")
                let options = boundedOptions(net.clock, budget: 12 * Duration.second)
                let incoming = listener.accept(options: options)
                let reader = incoming.views.direct.reader.getOrThrow()
                let target = incoming.views.direct.writer.getOrThrow()
                let gate = SsePeerGate()
                let observed = SsePeerWriter(target, gate, reset: mode == "reset")
                let connection = Http1ServerConnection(HttpDuplex(reader, observed, incoming.views.direct),
                    ownership: Http1ConnectionOwnership.Owned, readSize: RingCapacity)
                try {
                    let request = connection.nextRequest(options: options).getOrThrow()
                    requireFixture("SSE probe request path", request.head.target == "/events")
                    match (mode) {
                        case "head" => sseHead(connection, net.clock, options)
                        case "invalid-content-type" => ssePreflight(connection, observed, net.clock, options, true)
                        case "invalid-framing" => ssePreflight(connection, observed, net.clock, options, false)
                        case "stream" => sseStream(connection, net.clock, options)
                        case "body-stop" => sseBodyStop(connection, observed, net.clock, options)
                        case "reset" => sseReset(connection, observed, gate, net.clock, options)
                        case _ => throw IllegalArgumentException("unknown SSE server qualification mode")
                    }
                    requireFixture("closed HTTP lane accepted another request", connection.nextRequest(options: options).isNone())
                } finally { connection.abort() }
            } finally { listener.close() }
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
    sseMarker("PASS sse-server ${mode}")
    0
}

private func sseHead(connection: Http1ServerConnection, clock: Clock, options: IOOptions): Unit {
    let body = SseWriter(maximumBufferBytes: RingCapacity, clock: clock)
    try {
        body.comment("first")
        requireFixture("HEAD queue was unexpectedly empty", body.queuedBytes == FirstSse.size)
        /* Never complete; a mistaken body send would park after the first chunk. */
        requireFixture("HEAD did not close", !isReusableRelease(body.sendHttp1Response(connection, options: options)))
        requireRetired(body)
    } finally { body.close() }
}

private func ssePreflight(connection: Http1ServerConnection, observed: SsePeerWriter, clock: Clock,
    options: IOOptions, spoofType: Bool): Unit {
    let body = SseWriter(maximumBufferBytes: RingCapacity, clock: clock)
    try {
        body.comment("first")
        let headers = if (spoofType) { HttpHeaders.builder().add("cOnTeNt-TyPe", "text/plain").build() }
            else { HttpHeaders.builder().add("Content-Length", "1").build() }
        let refused = try { body.sendHttp1Response(connection, headers: headers, options: options); false }
        catch (error: HttpAssemblyException) {
            match (error.code) { case HttpAssemblyErrorCode.ReservedHeader => true; case _ => false }
        }
        requireFixture("preflight emitted bytes before refusing", refused && observed.wireBytes == 0)
        requireRetired(body)
        /* The very same request still owns its reply slot. */
        connection.sendResponse(Http1ServerResponse(204, reason: "No Content"), options: options)
    } finally { body.close() }
}

private func sseStream(connection: Http1ServerConnection, clock: Clock, options: IOOptions): Unit {
    let body = SseWriter(maximumBufferBytes: RingCapacity, clock: clock)
    try {
        body.comment("first")
        let producer = spawnScoped {
            ssePermit(b'1')
            let competing = try { body.sendHttp1Response(connection, options: options); false }
            catch (error: SseException) { error.code == SseErrorCode.ConcurrentOperation }
            let borrowed = try { body.read([0x58u8]); false }
            catch (error: SseException) { error.code == SseErrorCode.ConcurrentOperation }
            requireFixture("competing call acquired the active HTTP reader", competing && borrowed && !body.isClosed())
            sseMarker("EXCLUSIVE")
            body.comment("last", options: options)
            body.complete(options: options)
        }
        requireFixture("SSE requested close but returned reusable", !isReusableRelease(body.sendHttp1Response(connection,
            headers: HttpHeaders.builder().add("X-Probe", "stream").build(), options: options)))
        producer.await()
        requireRetired(body)
    } finally { body.close() }
}

private func sseBodyStop(connection: Http1ServerConnection, observed: SsePeerWriter, clock: Clock, options: IOOptions): Unit {
    let owner = CancellationSource()
    let body = SseWriter(maximumBufferBytes: RingCapacity, clock: clock, lifetimeToken: Some(owner.token))
    try {
        body.comment("first")
        let producer = spawnScoped { ssePermit(b'1'); owner.cancel() }
        try {
            body.sendHttp1Response(connection, options: options)
            throw IllegalStateException("SSE body cancellation was accepted as normal EOF")
        } catch (error: IOException) {
            requireFixture("wrong HTTP body-stop progress", error.kind == IOErrorKind.Cancelled && error.transferred == FirstSse.size)
            let cause = (error.causes[0] as IOException).getOrThrow()
            requireFixture("body read stop confused with transport error", cause.kind == IOErrorKind.Cancelled &&
                cause.transferred == 0 && observed.transport.isNone())
            sseMarker("STOP http=${error.transferred} sse-read=${cause.transferred} tcp-faults=0")
        }
        producer.await()
        requireRetired(body)
    } finally { body.close() }
}

private func sseReset(connection: Http1ServerConnection, observed: SsePeerWriter, gate: SsePeerGate,
    clock: Clock, options: IOOptions): Unit {
    let marking = SsePeerClock(clock, gate)
    let body = SseWriter(maximumBufferBytes: RingCapacity, clock: marking)
    marking.queued = { => body.queuedBytes }
    try {
        body.comment("first")
        let producer = spawnScoped {
            observed.first.wait()
            body.comment("probe")
            gate.wait()
            try {
                body.comment("a full writer must already have published its first 16 bytes", options: options)
                throw IllegalStateException("producer never blocked after the peer stopped reading")
            } catch (error: IOException) { error }
        }
        try {
            body.sendHttp1Response(connection, options: options)
            throw IllegalStateException("TCP reset became clean SSE EOF")
        } catch (error: IOException) {
            let original = observed.transport.getOrThrow()
            let reset = original.failureReason == Some(IOFailureReason.SocketReset) && original.nativeStatus == 104
            let broken = original.failureReason == Some(IOFailureReason.SocketBrokenPipe) && original.nativeStatus == 32
            requireFixture("expected original TCP error after reset: http=${error.transferred} tcp=${original.transferred} native=${original.nativeStatus}",
                error.transferred == FirstSse.size && original.transferred == 0 && refEq(error.causes[0], original) &&
                (reset || broken))
            let stopped = producer.await()
            requireFixture("SSE progress was confused with HTTP/TCP progress",
                stopped.kind == IOErrorKind.Closed && stopped.transferred == RingCapacity)
            let cause = (stopped.causes[0] as IOException).getOrThrow()
            let pipe = if (cause.transferred == 0) { cause } else { (cause.causes[0] as IOException).getOrThrow() }
            requireFixture("pipe failure fabricated a prefix", pipe.transferred == 0 &&
                (pipe.kind == IOErrorKind.BrokenPipe || pipe.kind == IOErrorKind.Closed))
            sseMarker("RESET http=${error.transferred} producer=${stopped.transferred} tcp=${original.transferred}")
        }
        requireRetired(body)
    } finally { gate.open(); body.close() }
}

private func requireRetired(body: SseWriter): Unit {
    requireFixture("SSE queues or handles survived termination", body.isClosed() && body.queuedBytes == 0)
    let closed = try { body.read([0x58u8]); false }
    catch (error: IOException) { error.kind == IOErrorKind.Closed && error.transferred == 0 }
    requireFixture("retired body was observable as EOF", closed)
}

private func sseMarker(value: String): Unit { getStdOut().write((value + "\n").toArray()) }

private func ssePermit(value: Byte): Unit {
    let byte = [0u8]
    requireFixture("missing synchronized SSE peer permit", getStdIn().read(byte) == 1 && byte[0] == value)
}

private class SsePeerGate {
    private let gate = Monitor()
    private var holding = false
    func open(): Unit { synchronized(gate) { holding = true; gate.notifyAll() } }
    func isOpen(): Bool { synchronized(gate) { holding } }
    func wait(): Unit {
        let expires = MonoTime.now() + Duration.second * 8
        synchronized(gate) {
            while (!holding) {
                let remaining = expires - MonoTime.now()
                requireFixture("TCP did not reach held probe write", remaining > Duration.Zero)
                gate.wait(timeout: remaining)
            }
        }
    }
}

/* Only test sequencing and accounting are local; all bytes go to the real socket. */
private class SsePeerWriter <: DirectWriter {
    private let target: DirectWriter
    private let gate: SsePeerGate
    private let reset: Bool
    let first = SsePeerGate()
    var wireBytes: Int64 = 0
    var transport: ?IOException = None
    init(target: DirectWriter, gate: SsePeerGate, reset!: Bool) {
        this.target = target
        this.gate = gate
        this.reset = reset
    }
    public prop clock: Clock { get() { target.clock } }
    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        if (reset && !gate.isOpen() && compare(source, ProbeChunk) == EQ) { gate.open(); ssePermit(b'2') }
        try {
            let amount = target.write(source, options: options)
            wireBytes += amount
            if (reset && amount > 0 && compare(source, FirstChunk) == EQ) { first.open() }
            amount
        } catch (error: IOException) { transport = Some(error); throw error }
    }
}

private class SsePeerClock <: Clock {
    private let target: Clock
    private let gate: SsePeerGate
    private let reported = AtomicBool(false)
    var queued: () -> Int64 = { => 0 }
    init(target: Clock, gate: SsePeerGate) { this.target = target; this.gate = gate }
    public func now(): MonotonicInstant { target.now() }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        let alarm = target.scheduleWake(at, onDue)
        if (gate.isOpen() && queued() == RingCapacity && !reported.swap(true)) { sseMarker("FULL ${RingCapacity}") }
        alarm
    }
}
