/*
 * Opt-in Oros HTTP/1.1 streaming workload (W7 / M5-030 `stream_16mib` and
 * `stream_64mib` shape).
 *
 * One fixed-length `GET /stream` over the shared bounded memory duplex: 64 KiB
 * per direction, 16 KiB maximum transport write, 64 KiB caller read buffer. The
 * producer generates `absolute_offset & 255`; the whole body is never
 * materialized. The measured span starts before request execution (including
 * caller-buffer creation) and stops when the caller has drained the exact
 * declared length, before the end-of-body probe, response release, endpoint
 * retirement and peer join.
 *
 * Fixed SDK, real Oros pipes and real HTTP/1.1 framing only: this is functional
 * evidence. It establishes no comparison against stdx or Wirestack memory
 * transports, no allocation or copy cost, and no performance claim.
 *
 * Staging: copy this file to `src/core/src/http/streaming_h1_test.cj` and
 * `memory_duplex.cj` to `src/core/src/http/memory_duplex_test.cj` in a frozen build
 * copy. Being staged is the gate: the file is not part of the ordinary Daily
 * test inputs and nothing here runs unless those inputs are compiled.
 */
package oros.http

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.{ScopeTask, spawnScoped}
@When[test]
import oros.io.{DirectReader, IOErrorKind, IOException, IOOptions}
@When[test]
import oros.time.{Clock, SystemClock}
@When[test]
import std.core.Duration
@When[test]
import std.time.MonoTime
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

/* The fixed workload shape, before any caller override. */
private let Http1StreamBytes: Int64 = 16 * 1024 * 1024
private let Http1StreamWideBytes: Int64 = 64 * 1024 * 1024
private let Http1StreamCapacity: Int64 = 64 * 1024
private let Http1StreamMaximumWrite: Int64 = 16 * 1024
private let Http1StreamCallerBuffer: Int64 = 64 * 1024
private let Http1StreamSessionBudget: Duration = Duration.second * 120
/* One short stream still crosses 256-byte periods and the write cap. */
private let Http1StreamShortBytes: Int64 = 256 * 1024 + 1

/*
 * The producer. Each destination byte is the absolute stream position modulo
 * 256, so a consumer can verify content, total length and end of body without
 * the body ever existing as one allocation.
 */
private class Http1BenchPatternBody <: DirectReader {
    private let total: Int64
    private var position: Int64 = 0

    init(total: Int64) {
        if (total < 0) { throw IllegalArgumentException("A pattern body length cannot be negative") }
        this.total = total
    }

    public prop clock: Clock {
        get() { SystemClock() }
    }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        let _ = options
        if (position == total) { return 0 }
        let count = min(destination.size, total - position)
        let base = position
        for (index in 0..count) { destination[index] = UInt8((base + index) & 255) }
        position += count
        count
    }
}

/*
 * A producer that breaks the position rule inside the stream while keeping the
 * byte total identical: positions `shiftAt..shiftAt+1` swap by one. Used only by
 * the negative witness; the workload never uses it.
 */
private class Http1ShiftedPatternBody <: DirectReader {
    private let total: Int64
    private let shiftAt: Int64
    private var position: Int64 = 0

    init(total: Int64, shiftAt: Int64) {
        if (total < 0 || shiftAt < 0 || shiftAt + 1 >= total) {
            throw IllegalArgumentException("A shifted pattern needs an interior position")
        }
        this.total = total
        this.shiftAt = shiftAt
    }

    public prop clock: Clock {
        get() { SystemClock() }
    }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        let _ = options
        if (position == total) { return 0 }
        let count = min(destination.size, total - position)
        let base = position
        for (index in 0..count) {
            let at = base + index
            /* The two adjacent lanes exchange their values, so the byte total is
             * identical and only a per-position check can refuse the body. */
            let value = if (at == shiftAt) { (at + 1) & 255 }
                else if (at == shiftAt + 1) { (at - 1) & 255 }
                else { (at) & 255 }
            destination[index] = UInt8(value)
        }
        position += count
        count
    }
}

/* Sum of `absolute_offset & 255` from the length alone: whole 256-byte periods
 * plus the partial tail. */
private func http1StreamPatternSum(bytes: Int64): Int64 {
    let periods = bytes / 256
    let tail = bytes % 256
    periods * 32640 + tail * (tail - 1) / 2
}

/* The upstream row name for the two fixed sizes; anything else is a scaled run. */
private func http1StreamScenario(bytes: Int64): String {
    if (bytes == Http1StreamBytes) { return "stream_16mib" }
    if (bytes == Http1StreamWideBytes) { return "stream_64mib" }
    "stream"
}

/* A payload byte that is not the absolute position it claims to be. Its own
 * class lets the control prove exactly which check refused the exchange. */
private class Http1StreamPositionMismatch <: Exception {
    let position: Int64
    let actual: Byte
    let expected: Byte

    init(position: Int64, actual: Byte, expected: Byte) {
        super("Streamed byte ${position} is ${actual}, not ${expected}")
        this.position = position
        this.actual = actual
        this.expected = expected
    }

    protected override func getClassName(): String { "Http1StreamPositionMismatch" }
}

/* The workload shape one stream runs under. */
private struct Http1StreamShape {
    let bytes: Int64
    let maximumWrite: Int64
    let callerBuffer: Int64

    init(bytes: Int64, maximumWrite: Int64, callerBuffer: Int64) {
        if (bytes <= 0) { throw IllegalArgumentException("A streamed body must have a positive length") }
        if (callerBuffer <= 0) { throw IllegalArgumentException("A caller read buffer must be positive") }
        this.bytes = bytes
        this.maximumWrite = maximumWrite
        this.callerBuffer = callerBuffer
    }
}

/* What the bounded transport actually did, kept apart from the message verdict. */
private class Http1StreamTransport {
    let largestWrite: Int64
    let largestRead: Int64

    init(largestWrite: Int64, largestRead: Int64) {
        this.largestWrite = largestWrite
        this.largestRead = largestRead
    }
}

/* The observable verdict of one streamed message. */
private class Http1StreamWitness {
    let requests: Int64
    let release: Http1Release
    let complete: Bool
    let transport: Http1StreamTransport

    init(requests: Int64, release: Http1Release, complete: Bool, transport: Http1StreamTransport) {
        this.requests = requests
        this.release = release
        this.complete = complete
        this.transport = transport
    }

    func reusable(): Bool { release == Http1Release.Reusable }
}

/* One streamed exchange's result; `report` is the row the staged case prints. */
private class Http1StreamingSample {
    let decodedBytes: Int64
    let checksum: Int64
    let elapsedNanos: Int64
    let witness: Http1StreamWitness

    init(decodedBytes: Int64, checksum: Int64, elapsedNanos: Int64, witness: Http1StreamWitness) {
        this.decodedBytes = decodedBytes
        this.checksum = checksum
        this.elapsedNanos = elapsedNanos
        this.witness = witness
    }

    func scenario(): String { http1StreamScenario(decodedBytes) }

    func expectedChecksum(): Int64 { http1StreamPatternSum(decodedBytes) }

    func report(): String {
        "H1_STREAM scenario=${scenario()} bytes=${decodedBytes} nanos=${elapsedNanos} " +
        "checksum=${checksum} expected=${expectedChecksum()} requests=${witness.requests} " +
        "reusable=${witness.reusable()} complete=${witness.complete} " +
        "largestWrite=${witness.transport.largestWrite} largestRead=${witness.transport.largestRead}"
    }
}

/* Best-effort endpoint retirement: the run's primary verdict is authoritative,
 * and both terminals are idempotent, so this never replaces it. */
private func http1StreamRetire(terminal: HttpMemoryDuplexTerminal): Unit {
    try {
        terminal.abort()
    } catch (_: Exception) {
        ()
    } catch (_: Error) {
        ()
    }
}

/* The server side: one request, one fixed-length body. The duplex is borrowed,
 * so this stops its connection and never retires the owner's endpoints. */
private func serveHttp1Stream(serverDuplex: HttpDuplex, shape: Http1StreamShape, options: IOOptions,
    openBody: () -> DirectReader): Http1StreamServed {
    let server = Http1ServerConnection(serverDuplex, ownership: Http1ConnectionOwnership.Borrowed,
        readSize: shape.maximumWrite)
    try {
        let request = match (server.nextRequest(options: options)) {
            case Some(value) => value
            case None => throw IllegalStateException("The stream request was not delivered")
        }
        /* Witnessed on the server side, from the head it actually parsed. */
        if (request.head.method.value != "GET" || request.head.target != "/stream") {
            throw IllegalStateException(
                "The server parsed ${request.head.method.value} ${request.head.target}, not GET /stream")
        }
        if (request.body.read(Array<Byte>(1, repeat: 0), options: options) != 0) {
            throw IllegalStateException("The stream request carried a body")
        }
        let body = Http1MessageBody(Some(shape.bytes), openBody)
        let release = server.sendResponse(Http1ServerResponse(UInt16(200), reason: "OK", body: Some(body)),
            options: options)
        Http1StreamServed(1, release)
    } catch (error: Exception) {
        /* A refused request is never answered, so this direction ends here: the
         * peer must observe EOF instead of waiting for a response head. */
        try {
            serverDuplex.shutdownWrite()
        } catch (_: Exception) {
            ()
        }
        throw error
    } finally {
        server.close()
    }
}

private class Http1StreamServed {
    let requests: Int64
    let release: Http1Release

    init(requests: Int64, release: Http1Release) {
        this.requests = requests
        this.release = release
    }
}

/*
 * One client exchange on an already-started pair. The caller owns every
 * endpoint and the peer task; this reads, verifies and reports only.
 */
private class Http1StreamExchange {
    private let client: HttpClientConnection
    private let serverTask: ScopeTask<Http1StreamServed>
    private let serverWriter: HttpMemoryBoundedWriter
    private let shape: Http1StreamShape

    init(client: HttpClientConnection, serverTask: ScopeTask<Http1StreamServed>,
        serverWriter: HttpMemoryBoundedWriter, shape: Http1StreamShape) {
        this.client = client
        this.serverTask = serverTask
        this.serverWriter = serverWriter
        this.shape = shape
    }

    func run(options: IOOptions): Http1StreamingSample {
        let start = MonoTime.now()
        let response = client.sendRequest(Http1ClientRequest(HttpMethod("GET")), options: options)
        let destination = Array<Byte>(shape.callerBuffer, repeat: 0)
        var received: Int64 = 0
        var checksum: Int64 = 0
        var largestRead: Int64 = 0
        while (received < shape.bytes) {
            let count = response.body.read(destination, options: options)
            if (count <= 0) {
                throw IllegalStateException("Streamed body ended after ${received} of ${shape.bytes} bytes")
            }
            /* Every byte, not just the endpoints: an interior swap of equal-sum
             * bytes must still fail the witness. */
            for (index in 0..count) {
                let expectedByte = UInt8((received + index) & 255)
                if (destination[index] != expectedByte) {
                    throw Http1StreamPositionMismatch(received + index, destination[index], expectedByte)
                }
                checksum += Int64(destination[index])
            }
            received += count
            if (count > largestRead) { largestRead = count }
        }
        let elapsed = (MonoTime.now() - start).toNanoseconds()
        /* Exactly the declared length: the next read must be the framing end. */
        if (response.body.read(destination, options: options) != 0) {
            throw IllegalStateException("The streamed body outlived its declared length")
        }
        if (response.head.status != UInt16(200)) {
            throw IllegalStateException("Unexpected stream status ${response.head.status}")
        }
        if (!response.body.isComplete || !response.body.isReusable) {
            throw IllegalStateException("The streamed body did not end at its boundary")
        }
        let expected = http1StreamPatternSum(shape.bytes)
        if (received != shape.bytes || checksum != expected) {
            throw IllegalStateException("Streamed bytes ${received}/${checksum} != ${shape.bytes}/${expected}")
        }
        let release = response.release(options: options)
        let served = serverTask.await()
        let transferWrite = serverWriter.largestAcceptedWrite
        if (transferWrite > shape.maximumWrite ||
            (shape.bytes > shape.maximumWrite && transferWrite != shape.maximumWrite)) {
            throw IllegalStateException("The peer write cap ${shape.maximumWrite} was not applied: ${transferWrite}")
        }
        let transport = Http1StreamTransport(transferWrite, largestRead)
        return Http1StreamingSample(received, checksum, elapsed,
            Http1StreamWitness(served.requests, release, response.body.isComplete, transport))
    }
}

/*
 * Runs one stream inside a single owning scope and retires both sides there.
 * The watchdog is one absolute deadline on the pipes' own clock: a peer that
 * stops making progress fails the run instead of hanging it.
 */
private func benchmarkHttp1Streaming(shape: Http1StreamShape): Http1StreamingSample {
    let (clientDuplex, serverDuplex) = benchmarkMemoryDuplex(Http1StreamCapacity, shape.maximumWrite)
    let clientTerminal = memoryTerminalOf(clientDuplex)
    let serverTerminal = memoryTerminalOf(serverDuplex)
    let options = IOOptions(deadline: Some(clientDuplex.clock.now() + Http1StreamSessionBudget))
    return spawnScoped { =>
        let client = HttpClientConnection(HttpOrigin.parse("http://benchmark.test/stream"), clientDuplex,
            ownership: Http1ConnectionOwnership.Borrowed, readSize: shape.maximumWrite)
        let serverTask = spawnScoped { =>
            serveHttp1Stream(serverDuplex, shape, options, { => Http1BenchPatternBody(shape.bytes) })
        }
        try {
            Http1StreamExchange(client, serverTask, memoryWriterOf(serverDuplex), shape).run(options)
        } finally {
            /* Stop a peer that may still be writing, then let the join see it. */
            http1StreamRetire(serverTerminal)
            http1StreamRetire(clientTerminal)
            let _ = serverTask.tryAwait()
        }
    }.await()
}

/*
 * Control scaffolding: one pair on one deadline, one owning scope, and both
 * terminals retired on every path. Only the body differs between the controls.
 */
private func withHttp1StreamPair<T>(budget: Duration,
    body: (HttpDuplex, HttpDuplex, IOOptions) -> T): T {
    let (clientDuplex, serverDuplex) = benchmarkMemoryDuplex(Http1StreamCapacity, Http1StreamMaximumWrite)
    let clientTerminal = memoryTerminalOf(clientDuplex)
    let serverTerminal = memoryTerminalOf(serverDuplex)
    let options = IOOptions(deadline: Some(clientDuplex.clock.now() + budget))
    return spawnScoped { =>
        try {
            body(clientDuplex, serverDuplex, options)
        } finally {
            http1StreamRetire(serverTerminal)
            http1StreamRetire(clientTerminal)
        }
    }.await()
}

/* ---- opt-in tests: functional witnesses and the machine row ---- */

private func http1StreamAssertions(sample: Http1StreamingSample, expectedScenario: String,
    expectedBytes: Int64): Unit {
    @Expect(sample.scenario(), expectedScenario)
    @Expect(sample.decodedBytes, expectedBytes)
    @Expect(sample.checksum, http1StreamPatternSum(expectedBytes))
    @Expect(sample.witness.requests, 1)
    @Expect(sample.witness.reusable())
    @Expect(sample.witness.complete)
    @Expect(sample.witness.transport.largestWrite, Http1StreamMaximumWrite)
    @Expect(sample.witness.transport.largestRead > 0)
    @Expect(sample.witness.transport.largestRead <= Http1StreamCallerBuffer)
}

@When[test]
@Test
@Tag[Performance]
class Http1StreamingMemoryTest {
    @TestCase
    func aShortBoundedStreamEndsAtItsExactLengthWithThePatternTotal(): Unit {
        let sample = benchmarkHttp1Streaming(Http1StreamShape(Http1StreamShortBytes,
            Http1StreamMaximumWrite, Http1StreamCallerBuffer))
        http1StreamAssertions(sample, "stream", Http1StreamShortBytes)
        println(sample.report())
    }

    @TestCase
    func stream16MiBEndsAtItsExactLengthWithThePatternTotal(): Unit {
        let sample = benchmarkHttp1Streaming(Http1StreamShape(Http1StreamBytes,
            Http1StreamMaximumWrite, Http1StreamCallerBuffer))
        http1StreamAssertions(sample, "stream_16mib", Http1StreamBytes)
        @Expect(sample.expectedChecksum(), 2139095040)
        println(sample.report())
    }

    @TestCase
    func stream64MiBEndsAtItsExactLengthWithThePatternTotal(): Unit {
        let sample = benchmarkHttp1Streaming(Http1StreamShape(Http1StreamWideBytes,
            Http1StreamMaximumWrite, Http1StreamCallerBuffer))
        http1StreamAssertions(sample, "stream_64mib", Http1StreamWideBytes)
        @Expect(sample.expectedChecksum(), 8556380160)
        println(sample.report())
    }

    /*
     * The server witness must read the head it parsed, not the client's intent:
     * a request for another target has to be refused there before any response
     * byte, and the caller must observe that refusal.
     */
    @TestCase
    func aMisdirectedTargetIsRefusedByTheServerSideWitness(): Unit {
        let shape = Http1StreamShape(64 * 1024, Http1StreamMaximumWrite, Http1StreamCallerBuffer)
        withHttp1StreamPair(Duration.second * 30, { client, server, options =>
            if (!misdirectedRefusal(client, server, shape, options)) {
                throw IllegalStateException("A request for another target reached the stream body")
            }
        })
    }

    /*
     * A body whose bytes are transposed in place keeps an identical total, so
     * only a per-position check can reject it. The control proves that check is
     * live: the same serving path, one interior swap, and the exchange fails at
     * the exact position rather than passing on a matching checksum.
     */
    @TestCase
    func anInteriorSwapWithAnUnchangedTotalFailsTheByteWitness(): Unit {
        let declared = 256 * 1024
        let shape = Http1StreamShape(declared, Http1StreamMaximumWrite, Http1StreamCallerBuffer)
        withHttp1StreamPair(Duration.second * 30, { clientDuplex, serverDuplex, options =>
            let client = HttpClientConnection(HttpOrigin.parse("http://benchmark.test/stream"), clientDuplex,
                ownership: Http1ConnectionOwnership.Borrowed, readSize: shape.maximumWrite)
            let serverTask = spawnScoped { =>
                serveHttp1Stream(serverDuplex, shape, options,
                    { => Http1ShiftedPatternBody(shape.bytes, shape.bytes / 2) })
            }
            var rejectedAt: ?Int64 = None
            try {
                let _ = Http1StreamExchange(client, serverTask, memoryWriterOf(serverDuplex), shape).run(options)
            } catch (error: Http1StreamPositionMismatch) {
                rejectedAt = Some(error.position)
            }
            /* The refusal must name the swapped position itself. */
            match (rejectedAt) {
                case Some(position) =>
                    if (position != shape.bytes / 2) {
                        throw IllegalStateException("The swap was refused at ${position}, not its own position")
                    }
                case None => throw IllegalStateException("An equal-total interior swap passed the byte witness")
            }
            let _ = serverTask.tryAwait()
        })
    }

    /*
     * A truncated stream must fail the caller's witness instead of looking like
     * a short success. The peer declares the full length, publishes exactly the
     * first declared-1 bytes, then ends its write direction; the caller must
     * receive that whole prefix and then fail with `UnexpectedEof`.
     */
    @TestCase
    func aTruncatedStreamFailsTheExactLengthWitness(): Unit {
        let declared = 64 * 1024
        let shape = Http1StreamShape(declared, Http1StreamMaximumWrite, Http1StreamCallerBuffer)
        /* A short deadline turns any regression into a fast failure, not a hang. */
        withHttp1StreamPair(Duration.second * 10, { client, server, options =>
            requireTruncated(truncatedSession(client, server, shape, options), declared)
        })
    }
}

/* One client that reports the failure class and the exact prefix it received. */
private class Http1TruncatedOutcome {
    let kind: IOErrorKind
    let delivered: Int64

    init(kind: IOErrorKind, delivered: Int64) {
        this.kind = kind
        this.delivered = delivered
    }
}

/*
 * The truncated case is an exact declared-1 exchange. A transport-level peer
 * writes the real response head declaring the full length, publishes exactly
 * the first declared-1 pattern bytes, then ends its write direction gracefully.
 * The client is the real `HttpClientConnection`: it must receive that whole
 * prefix and then fail with `UnexpectedEof`, not hang and not accept a short
 * body as success.
 */
private func truncatedSession(clientDuplex: HttpDuplex, serverDuplex: HttpDuplex,
    shape: Http1StreamShape, options: IOOptions): Http1TruncatedOutcome {
    let client = HttpClientConnection(HttpOrigin.parse("http://benchmark.test/stream"), clientDuplex,
        ownership: Http1ConnectionOwnership.Borrowed, readSize: shape.maximumWrite)
    let declared = shape.bytes
    let prefix = declared - 1
    let serverTask = spawnScoped { => publishTruncatedPrefix(serverDuplex, shape, declared, prefix) }
    var delivered: Int64 = 0
    var kind: ?IOErrorKind = None
    try {
        let response = client.sendRequest(Http1ClientRequest(HttpMethod("GET")), options: options)
        if (response.head.status != UInt16(200)) {
            throw IllegalStateException("The truncated peer answered ${response.head.status}")
        }
        let destination = Array<Byte>(shape.callerBuffer, repeat: 0)
        while (true) {
            let count = response.body.read(destination, options: options)
            if (count <= 0) { break }
            for (index in 0..count) {
                let expectedByte = UInt8((delivered + index) & 255)
                if (destination[index] != expectedByte) {
                    throw Http1StreamPositionMismatch(delivered + index, destination[index], expectedByte)
                }
            }
            delivered += count
        }
    } catch (error: IOException) {
        kind = Some(error.kind)
    }
    let _ = serverTask.tryAwait()
    Http1TruncatedOutcome(kind.getOrDefault({ => IOErrorKind.Cancelled }), delivered)
}

/* Requests another target and reports whether the server witness refused it. */
private func misdirectedRefusal(clientDuplex: HttpDuplex, serverDuplex: HttpDuplex,
    shape: Http1StreamShape, options: IOOptions): Bool {
    let client = HttpClientConnection(HttpOrigin.parse("http://benchmark.test/other"), clientDuplex,
        ownership: Http1ConnectionOwnership.Borrowed, readSize: shape.maximumWrite)
    let serverTask = spawnScoped { =>
        serveHttp1Stream(serverDuplex, shape, options, { => Http1BenchPatternBody(shape.bytes) })
    }
    try {
        try {
            let _ = client.sendRequest(Http1ClientRequest(HttpMethod("GET")), options: options)
        } catch (_: IOException) {
            ()
        } catch (_: HttpAssemblyException) {
            ()
        }
    } finally {
        /* The refusing peer already ended its own direction; this is only a
         * best-effort repeat for the case where it never reached the refusal. */
        try {
            serverDuplex.shutdownWrite()
        } catch (_: Exception) {
            ()
        }
    }
    var refused = false
    try {
        let _ = serverTask.await()
    } catch (error: IllegalStateException) {
        refused = error.message.contains("not GET /stream")
    }
    refused
}

/* Transport-level peer: a valid head for the full length, declared-1 bytes, EOF. */
private func publishTruncatedPrefix(serverDuplex: HttpDuplex, shape: Http1StreamShape,
    declared: Int64, prefix: Int64): Unit {
    let head = "HTTP/1.1 200 OK\r\nContent-Length: ${declared}\r\n\r\n"
    if (writeAllBounded(serverDuplex, ByteView(head)) != head.size) {
        throw IllegalStateException("The truncated head was not published")
    }
    let producer = Http1BenchPatternBody(prefix)
    let piece = Array<Byte>(shape.maximumWrite, repeat: 0)
    var published: Int64 = 0
    while (published < prefix) {
        let count = producer.read(piece, options: IOOptions())
        if (count <= 0) { throw IllegalStateException("The prefix producer stopped early") }
        if (writeAllBounded(serverDuplex, ByteView(piece).slice(0, count)) != count) {
            throw IllegalStateException("The truncated prefix was not published")
        }
        published += count
    }
    /* Graceful end of this direction: the peer drains, then observes EOF. */
    serverDuplex.shutdownWrite()
}

/* The truncation witness: the exact declared-1 prefix, then UnexpectedEof. */
private func requireTruncated(outcome: Http1TruncatedOutcome, declared: Int64): Unit {
    match (outcome.kind) {
        case IOErrorKind.UnexpectedEof => ()
        case _ => throw IllegalStateException(
            "A truncated stream did not end as UnexpectedEof")
    }
    if (outcome.delivered != declared - 1) {
        throw IllegalStateException(
            "A truncated stream delivered ${outcome.delivered}, not its declared minus one ${declared - 1}")
    }
}
