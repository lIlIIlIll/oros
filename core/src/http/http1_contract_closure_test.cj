/*
 * HTTP/1.1 contract-closure regressions for the Wirestack migration ledger.
 *
 * Each case is bound to one upstream assertion that the D-036 reconcile table
 * still lists as missing or only partially covered, and asserts the observable
 * Oros behavior of that contract rather than an upstream-internal type:
 *
 *  - bounded drain of a response body stops at its byte budget and completes
 *    only when the framing end was actually observed (src/http/message_test.cj);
 *  - the literal proxy dial derives its own TCP stage cap without a caller
 *    deadline and that cap really expires (src/internal/http1/
 *    proxy_literal_connect_deadline_test.cj);
 *  - a declared body over the receive limit never becomes a request, and a
 *    chunk over the send limit never reaches the wire (src/internal/http1/
 *    request_writer_test.cj);
 *  - a HEAD response keeps the declared length but opens no representation
 *    source (src/internal/http1/server_writer_test.cj);
 *  - a close-delimited response completes only at transport EOF and never
 *    returns the connection (src/internal/http1/response_reader_test.cj);
 *  - an interim head precedes a progressively streamed fixed body
 *    (src/internal/http1/response_reader_test.cj);
 *  - an unknown-length server response streams canonical chunks and keeps the
 *    connection (src/internal/http1/server_writer_test.cj).
 *
 * Fixtures are real `oros.io` capabilities: scripted `DirectReader`/
 * `DirectWriter` duplexes, the production `Http1BodyReader`/`HttpClient`/
 * `Http1ServerConnection` entry points, and a throwing `TcpDialer`. No socket,
 * resolver or TLS provider participates.
 */

package oros.http

@When[test]
import oros.bytes.{ByteBuffer, ByteView}
@When[test]
import oros.io.{DirectBytesReader, DirectReader, DirectResource, DirectWriter, IOErrorKind, IOException, IOOptions}
@When[test]
import oros.net.{NetworkTimeoutPolicy, TcpConnection, TcpDialer}
@When[test]
import oros.testing.ManualClock
@When[test]
import oros.time.{Clock, MonotonicInstant, SystemClock}
@When[test]
import std.core.Duration
@When[test]
import std.net.{IPAddress, IPSocketAddress}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

/* ---- shared expectations ---- */

@When[test]
private func h1cTrue(what: String, value: Bool): Unit {
    if (!value) { throw IllegalStateException(what) }
}

@When[test]
private func h1cCount(what: String, actual: Int64, expected: Int64): Unit {
    if (actual != expected) { throw IllegalStateException("${what}: ${actual} != ${expected}") }
}

@When[test]
private func h1cText(what: String, actual: String, expected: String): Unit {
    if (actual != expected) { throw IllegalStateException("${what}: \"${actual}\" != \"${expected}\"") }
}

/* ---- scripted duplex fixtures ---- */

/* Inbound bytes delivered in at most `perRead` bytes per call, counting calls. */
@When[test]
private class H1cReader <: DirectReader {
    private let data: Array<Byte>
    private let perRead: Int64
    private var offset: Int64 = 0
    var readCalls: Int64 = 0

    init(text: String, perRead!: Int64 = 0) {
        this.data = text.toArray()
        this.perRead = perRead
    }

    public prop clock: Clock { get() { SystemClock() } }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        if (destination.size == 0) { return 0 }
        readCalls++
        var want = min(destination.size, data.size - offset)
        if (perRead > 0 && want > perRead) { want = perRead }
        for (index in 0..want) { destination[index] = data[offset + index] }
        offset += want
        want
    }
}

/* Outbound bytes with the count of transport writes. */
@When[test]
private class H1cWriter <: DirectWriter {
    private let storage = ByteBuffer()
    var writeCalls: Int64 = 0

    public prop clock: Clock { get() { SystemClock() } }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        writeCalls++
        storage.append(source)
        source.size
    }

    func text(): String { String.fromUtf8(storage.toArray()) }
}

/* Physical terminal with independent close/abort counts. */
@When[test]
private class H1cTerminal <: DirectResource {
    var closeCalls: Int64 = 0
    var abortCalls: Int64 = 0
    private var closed = false

    public prop clock: Clock { get() { SystemClock() } }
    public func close(options!: IOOptions = IOOptions()): Unit { closeCalls++; closed = true }
    public func abort(): Unit { abortCalls++; closed = true }
    public func isClosed(): Bool { closed }
}

/* One scripted duplex, built on demand so a test reads its own counts. */
@When[test]
private class H1cDuplexFixture {
    let reader: H1cReader
    let writer = H1cWriter()
    let terminal = H1cTerminal()

    init(inbound: String, perRead!: Int64 = 0) { reader = H1cReader(inbound, perRead: perRead) }

    func duplex(): HttpDuplex { HttpDuplex(reader, writer, terminal) }
}

/* A client assembly that hands out exactly one scripted duplex. */
@When[test]
private class H1cAssembly <: HttpConnectionAssembly {
    private let fixture: H1cDuplexFixture
    var calls: Int64 = 0

    init(fixture: H1cDuplexFixture) { this.fixture = fixture }

    public prop clock: Clock { get() { fixture.reader.clock } }

    public func assemble(origin: HttpOrigin, options!: IOOptions = IOOptions()): HttpDuplex {
        let _ = origin
        let _ = options
        calls++
        fixture.duplex()
    }
}

/* A body whose opener records that a representation source was ever opened. */
@When[test]
private class H1cOpenedBody {
    var opens: Int64 = 0

    func body(): Http1MessageBody {
        Http1MessageBody(Some(5), { =>
            opens++
            DirectBytesReader(ByteView("hello"))
        })
    }
}

/* ---- Wirestack src/http/message_test.cj#boundedDrainCompletesOnlyWhenEofIsProven ---- */

@When[test]
@Test
class Http1BoundedDrainClosureTest {
    /*
     * The redirect driver drains a hop with `maximumDrainBytes`. The budget is
     * a payload ceiling, not a completion proof: only a body whose framing end
     * was observed becomes complete and reusable.
     */
    @TestCase
    func boundedDrainCompletesOnlyWhenTheFramingEndWasObserved(): Unit {
        let within = H1cReader("data")
        let drained = Http1BodyReader(Http1BodyFraming.ContentLength(4), within)
        drainHttp1Body(drained, 4, IOOptions())
        h1cTrue("an exact budget reached the framing end", drained.isComplete && drained.isReusable)
        h1cCount("drained payload", drained.bodyBytesRead, 4)

        let partial = H1cReader("remaining")
        let short = Http1BodyReader(Http1BodyFraming.ContentLength(7), partial)
        drainHttp1Body(short, 3, IOOptions())
        h1cTrue("a spent budget is not a framing end", !short.isComplete && !short.isReusable)
        h1cCount("budget stopped the payload", short.bodyBytesRead, 3)
        h1cCount("no next-message remainder was claimed", short.messageRemainder.size, 0)

        /* A zero budget performs no transport read at all; the body stays intact. */
        let untouched = H1cReader("hello")
        let deferred = Http1BodyReader(Http1BodyFraming.ContentLength(5), untouched)
        drainHttp1Body(deferred, 0, IOOptions())
        h1cCount("zero budget read nothing", untouched.readCalls, 0)
        h1cCount("zero budget delivered nothing", deferred.bodyBytesRead, 0)
        let all = Array<Byte>(5, repeat: 0)
        h1cCount("the body is still fully readable", deferred.read(all, options: IOOptions()), 5)
        h1cText("payload after the deferred drain", String.fromUtf8(all), "hello")
        h1cTrue("the deferred body then completes", deferred.isComplete)
    }
}

/* ---- Wirestack src/internal/http1/proxy_literal_connect_deadline_test.cj ---- */

/*
 * Records the dial target and the inherited stage deadline, then refuses. The
 * fixture never returns a transport, which is exactly the upstream shape of
 * this review: the assertion is about the budget the dial derived.
 */
@When[test]
private class H1cProxyDialer <: TcpDialer {
    let time = ManualClock()
    private let expire: Bool
    var calls: Int64 = 0
    var peer: ?IPSocketAddress = None
    var due: ?MonotonicInstant = None

    init(expire!: Bool) { this.expire = expire }

    public prop clock: Clock { get() { time } }

    public func connect(peer: IPSocketAddress, options!: IOOptions): TcpConnection {
        calls++
        this.peer = Some(peer)
        due = options.deadline
        if (expire) {
            time.advance(51 * Duration.millisecond)
            options.checkActive(time)
        }
        throw IllegalStateException("the fixture proxy dial never succeeds")
    }
}

/* A tunnel assembly that must never be consulted for a refused CONNECT. */
@When[test]
private class H1cTunnelAdapter <: HttpTunnelSecuringAssembly {
    var calls: Int64 = 0

    public prop clock: Clock { get() { SystemClock() } }
    public prop negotiatedProtocol: String { get() { "http/1.1" } }

    public func assemble(origin: HttpOrigin, options!: IOOptions = IOOptions()): HttpDuplex {
        let _ = origin
        let _ = options
        throw IllegalStateException("the tunnel assembly was consulted directly")
    }

    public func authenticateTunnel(origin: HttpOrigin, wire: HttpDuplex,
        registerRetirementCheck: (() -> Unit) -> Unit, options: IOOptions): HttpDuplex {
        let _ = origin
        let _ = wire
        let _ = registerRetirementCheck
        let _ = options
        calls++
        wire
    }
}

@When[test]
private func h1cProxyRoute(dialer: H1cProxyDialer, adapter: H1cTunnelAdapter, cap: Duration): HttpRoute {
    let endpoint = HttpProxyEndpoint.address(IPAddress.parse("192.0.2.9"), 3128)
    return HttpRoute(HttpCleartextAssembly(dialer, NetworkTimeoutPolicy(tcpConnect: Some(cap))),
        secure: Some<HttpConnectionAssembly>(adapter),
        proxy: Some(HttpProxyConfig(endpoint, connectTimeout: Some(30 * Duration.millisecond))))
}

@When[test]
@Test
class Http1ProxyDialCapClosureTest {
    /*
     * No caller deadline is given, so the only deadline the literal proxy dial
     * can see is the configured TCP stage cap. The proxy endpoint is an
     * address literal: the origin name never reaches a resolver.
     */
    @TestCase
    func literalProxyDialCarriesItsOwnTcpCapWithoutACallerDeadline(): Unit {
        let dialer = H1cProxyDialer(expire: false)
        let adapter = H1cTunnelAdapter()
        let cap = 50 * Duration.millisecond
        let start = dialer.time.now()
        let client = HttpClient(h1cProxyRoute(dialer, adapter, cap))
        try {
            let _ = @AssertThrows[IllegalStateException](client.request("https://origin.example.test/x",
                Http1ClientRequest(HttpMethod("GET"))))
            h1cCount("exactly one proxy dial", dialer.calls, 1)
            h1cText("the literal proxy endpoint was dialed, not the origin",
                dialer.peer.getOrThrow().toString(), IPSocketAddress("192.0.2.9", 3128).toString())
            h1cTrue("the dial inherited the configured TCP stage deadline",
                dialer.due == Some(start + cap))
            h1cCount("a refused proxy dial never authenticated a tunnel", adapter.calls, 0)
            let pool = client.observationSnapshot()
            h1cCount("no connection stayed charged after the refused dial",
                pool.connectingConnections + pool.leasedConnections + pool.drainingConnections, 0)
        } finally { client.close() }
    }

    /*
     * Advancing past the derived cap makes the dial fail with TimedOut and zero
     * progress; the CONNECT exchange never starts and no tunnel handshake runs.
     */
    @TestCase
    func advancingPastTheProxyTcpCapTimesOutBeforeAnyConnectExchange(): Unit {
        let dialer = H1cProxyDialer(expire: true)
        let adapter = H1cTunnelAdapter()
        let client = HttpClient(h1cProxyRoute(dialer, adapter, 50 * Duration.millisecond))
        try {
            let failure = @AssertThrows[IOException](client.request("https://origin.example.test/x",
                Http1ClientRequest(HttpMethod("GET"))))
            h1cTrue("the derived cap expiry is a timeout", failure.kind == IOErrorKind.TimedOut)
            h1cCount("a refused dial moved no payload", failure.transferred, 0)
            h1cCount("the dial was attempted once", dialer.calls, 1)
            h1cCount("no CONNECT refusal produced a tunnel handshake", adapter.calls, 0)
            let pool = client.observationSnapshot()
            h1cCount("the timed-out reservation was released",
                pool.connectingConnections + pool.leasedConnections + pool.drainingConnections, 0)
        } finally { client.close() }
    }
}

/* ---- Wirestack src/internal/http1/request_writer_test.cj ---- */

@When[test]
@Test
class Http1BodyLimitClosureTest {
    /*
     * Receive side: the declared length is known before any body byte is
     * delivered, so the server refuses the message instead of publishing a
     * request or committing an answer.
     */
    @TestCase
    func declaredBodyAboveTheServerLimitIsNeverPublishedOrAnswered(): Unit {
        let fixture = H1cDuplexFixture(
            "POST /up HTTP/1.1\r\nHost: example.test\r\nContent-Length: 4\r\n\r\nWXYZ")
        let server = Http1ServerConnection(fixture.duplex(), ownership: Http1ConnectionOwnership.Owned,
            limits: HttpLimits(maxBodyBytes: 3))
        try {
            let failure = @AssertThrows[Http1FramingException](server.nextRequest())
            h1cTrue("the oversized declaration is a framing refusal", match (failure.code) {
                case Http1FramingErrorCode.InvalidContentLength => true
                case _ => false
            })
            h1cCount("nothing was answered", fixture.writer.writeCalls, 0)
            h1cTrue("the refused message leaves the connection unusable", !server.isReusable)
            h1cTrue("no later request is admitted", server.nextRequest().isNone())
        } finally { server.close() }
        h1cCount("the owned transport was terminated once", fixture.terminal.closeCalls, 1)
        h1cCount("a complete refusal does not abort", fixture.terminal.abortCalls, 0)
    }

    /*
     * Send side: one encoded chunk above the same limit fails closed. The
     * request head is already committed, but no chunk byte (size line, payload
     * or terminator) reaches the transport.
     */
    @TestCase
    func chunkEncoderLimitStopsTheUploadBeforeAnyPayloadByte(): Unit {
        let fixture = H1cDuplexFixture("")
        let assembly = H1cAssembly(fixture)
        let client = HttpClient(HttpRoute(assembly), limits: HttpLimits(maxBodyBytes: 2))
        let body = Http1MessageBody(None, { => DirectBytesReader(ByteView("abc")) })
        try {
            let failure = @AssertThrows[Http1ChunkException](client.request("http://example.test/up",
                Http1ClientRequest(HttpMethod("POST"), body: Some(body))))
            h1cTrue("the oversized chunk is the encoder's own refusal", match (failure.code) {
                case Http1ChunkErrorCode.BodyTooLarge => true
                case _ => false
            })
            h1cText("only the committed head reached the wire", fixture.writer.text(),
                "POST /up HTTP/1.1\r\nHost: example.test\r\nTransfer-Encoding: chunked\r\n\r\n")
            h1cCount("the failed upload aborted its transport once", fixture.terminal.abortCalls, 1)
            let pool = client.observationSnapshot()
            h1cCount("no failed upload stayed charged",
                pool.connectingConnections + pool.leasedConnections + pool.drainingConnections, 0)
        } finally { client.close() }
    }
}

/* ---- Wirestack src/internal/http1/server_writer_test.cj ---- */

@When[test]
@Test
class Http1ServerResponseShapeClosureTest {
    /*
     * HEAD keeps the framing description of the representation but never opens
     * or transfers it, and the connection is reusable afterwards.
     */
    @TestCase
    func headResponseDeclaresTheLengthButOpensNoRepresentationSource(): Unit {
        let fixture = H1cDuplexFixture(
            "HEAD /h HTTP/1.1\r\nHost: example.test\r\n\r\n" +
            "GET /next HTTP/1.1\r\nHost: example.test\r\n\r\n")
        let server = Http1ServerConnection(fixture.duplex(), ownership: Http1ConnectionOwnership.Owned)
        let representation = H1cOpenedBody()
        try {
            let head = server.nextRequest().getOrThrow()
            h1cText("HEAD target", head.head.target, "/h")
            h1cTrue("HEAD keeps the declared length but sends no bytes",
                server.sendResponse(Http1ServerResponse(200, reason: "OK",
                    body: Some(representation.body()))) == Http1Release.Reusable)
            h1cCount("the representation source was never opened", representation.opens, 0)
            let next = server.nextRequest().getOrThrow()
            h1cText("the pipelined request follows the bodyless HEAD", next.head.target, "/next")
            h1cTrue("the second exchange also reuses the connection",
                server.sendResponse(Http1ServerResponse(204, reason: "No Content")) == Http1Release.Reusable)
        } finally { server.close() }
        h1cText("wire carries the length fields and no representation bytes",
            fixture.writer.text(),
            "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n" + "HTTP/1.1 204 No Content\r\n\r\n")
        h1cCount("owned transport closed once", fixture.terminal.closeCalls, 1)
        h1cCount("a complete response never aborts", fixture.terminal.abortCalls, 0)
    }

    /*
     * A response without any framing field is close-delimited: the payload ends
     * only at transport EOF, and such a message can never be pooled.
     */
    @TestCase
    func closeDelimitedResponseCompletesOnlyAtEofAndIsNeverReusable(): Unit {
        let fixture = H1cDuplexFixture("HTTP/1.1 200 OK\r\n\r\nchunkless")
        let connection = HttpClientConnection(HttpOrigin.parse("http://example.test/c"),
            fixture.duplex(), ownership: Http1ConnectionOwnership.Owned)
        let response = connection.sendRequest(Http1ClientRequest(HttpMethod("GET")))
        let buffer = Array<Byte>(32, repeat: 0)
        let out = ByteBuffer()
        while (true) {
            let count = response.body.read(buffer, options: IOOptions())
            if (count == 0) { break }
            out.append(ByteView(buffer).slice(0, count))
        }
        h1cText("close-delimited payload", String.fromUtf8(out.toArray()), "chunkless")
        h1cCount("payload progress excludes framing", response.body.bodyBytesRead, 9)
        h1cTrue("EOF completes the message", response.body.isComplete)
        h1cTrue("an EOF-terminated body is never reusable", !response.body.isReusable && !response.isReusable)
        h1cTrue("release discards the connection", response.release() == Http1Release.Discarded)
        h1cTrue("the closed connection is unusable", !connection.isReusable)
        h1cCount("the owned transport was closed once", fixture.terminal.closeCalls, 1)
        h1cCount("a fully consumed close-delimited message is not aborted", fixture.terminal.abortCalls, 0)
    }
}

/* ---- Wirestack src/internal/http1/response_reader_test.cj ---- */

@When[test]
@Test
class Http1InterimAndStreamingClosureTest {
    /*
     * The informational head is exposed in order, and the fixed body that
     * follows is pulled as the caller reads: one transport read per delivered
     * byte here, with no eager buffering of the representation.
     */
    @TestCase
    func interimHeadPrecedesAProgressivelyStreamedFixedBody(): Unit {
        let fixture = H1cDuplexFixture(
            "HTTP/1.1 103 Early Hints\r\nLink: </style.css>\r\n\r\n" +
            "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello", perRead: 1)
        let connection = HttpClientConnection(HttpOrigin.parse("http://example.test/s"),
            fixture.duplex(), ownership: Http1ConnectionOwnership.Owned)
        let response = connection.sendRequest(Http1ClientRequest(HttpMethod("GET")))
        let prior = response.interim
        h1cCount("one interim head", prior.size, 1)
        h1cCount("interim status", Int64(prior[0].status), 103)
        h1cText("interim field", prior[0].headers.getFirst("link").getOrThrow(), "</style.css>")
        h1cCount("final status", Int64(response.head.status), 200)
        h1cText("declared length", response.head.headers.getFirst("content-length").getOrThrow(), "5")
        let before = fixture.reader.readCalls
        let buffer = Array<Byte>(1, repeat: 0)
        let payload = ByteBuffer()
        while (true) {
            let count = response.body.read(buffer, options: IOOptions())
            if (count == 0) { break }
            payload.append(ByteView(buffer).slice(0, count))
        }
        h1cText("streamed payload", String.fromUtf8(payload.toArray()), "hello")
        h1cCount("each payload byte came from its own transport read",
            fixture.reader.readCalls - before, 5)
        h1cCount("body progress", response.body.bodyBytesRead, 5)
        h1cTrue("the exchange is reusable", response.release() == Http1Release.Reusable)
        h1cCount("nothing terminated a reusable connection",
            fixture.terminal.closeCalls + fixture.terminal.abortCalls, 0)
    }
}

/* ---- Wirestack src/internal/http1/server_writer_test.cj#streamsChunkedResponseAndTrailer ---- */

@When[test]
@Test
class Http1ServerChunkedStreamClosureTest {
    /*
     * An unknown-length response is written as canonical chunks as the source
     * is pulled: each 2-byte transport read becomes its own chunk, followed by
     * exactly one final chunk, and the connection stays reusable.
     */
    @TestCase
    func chunkedResponseStreamsCanonicalChunksAndStaysReusable(): Unit {
        let fixture = H1cDuplexFixture(
            "GET /s HTTP/1.1\r\nHost: example.test\r\n\r\n" +
            "GET /t HTTP/1.1\r\nHost: example.test\r\n\r\n")
        let server = Http1ServerConnection(fixture.duplex(), ownership: Http1ConnectionOwnership.Owned, readSize: 2)
        try {
            let first = server.nextRequest().getOrThrow()
            h1cText("first target", first.head.target, "/s")
            let body = Http1MessageBody(None, { => DirectBytesReader(ByteView("abcde")) })
            h1cTrue("the chunked response reused the connection",
                server.sendResponse(Http1ServerResponse(200, reason: "OK", body: Some(body))) == Http1Release.Reusable)
            let second = server.nextRequest().getOrThrow()
            h1cText("the next request follows the final chunk", second.head.target, "/t")
            h1cTrue("the second exchange answered",
                server.sendResponse(Http1ServerResponse(204, reason: "No Content")) == Http1Release.Reusable)
        } finally { server.close() }
        let wire = fixture.writer.text()
        h1cText("exact chunked wire", wire,
            "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" +
            "2\r\nab\r\n2\r\ncd\r\n1\r\ne\r\n0\r\n\r\n" +
            "HTTP/1.1 204 No Content\r\n\r\n")
        h1cTrue("a chunked response declares no length", !wire.contains("Content-Length:"))
        h1cCount("owned transport closed once", fixture.terminal.closeCalls, 1)
        h1cCount("a complete streamed response never aborts", fixture.terminal.abortCalls, 0)
    }
}
