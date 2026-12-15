/*
 * Regression tests for HTTP/1.1 connection assembly.
 *
 * Every fixture is a real public `oros.io` capability: a scripted
 * `DirectReader` and a recording `DirectWriter` stand in for the duplex
 * directions, and a recording `DirectResource` stands in for its terminal.
 * No socket, resolver or TLS provider participates, so the cases are
 * deterministic and assert observed bytes rather than wiring.
 *
 * The cases cover what a consumer can see: the request head the assembly
 * writes, the response/request head it accepts, payload-only progress, the
 * release decision (reuse versus discard), forwarded pipelined bytes, the
 * refusal of `https` before any resolution or dial, and the refusal of a
 * second attempt on a spent one-shot body.
 */

package oros.http

@When[test]
import oros.bytes.{ByteBuffer, ByteView}
@When[test]
import oros.concurrent.CancellationSource
@When[test]
import oros.io.{AdmittedRequest, AttachedProvider, CapabilitySet, Completion, DirectBufferedReader, DirectBytesReader, DirectReader,
    DirectResource, DirectWriteShutdown, DirectWriter, EngineLimits, IOFailureReason, IOErrorKind, IOException, IOOptions,
    ProviderBinding, ProviderEngine, ProviderHost, pipeDirect}
@When[test]
import oros.concurrent.spawnScoped
@When[test]
import oros.time.{Clock, ClockDomain, MonotonicInstant, SystemClock, WakeToken}
@When[test]
import oros.net.{TcpConnection, TcpDialer}
@When[test]
import std.core.Duration
@When[test]
import std.net.IPSocketAddress
@When[test]
import std.time.MonoTime
@When[test]
import std.sync.{AtomicBool, Monitor}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private func expectConnTrue(what: String, value: Bool): Unit {
    if (!value) { throw IllegalStateException(what) }
}

@When[test]
private func expectConnText(what: String, actual: String, expected: String): Unit {
    if (actual != expected) {
        throw IllegalStateException("${what}: \"${actual}\" != \"${expected}\"")
    }
}

@When[test]
private func expectConnCount(what: String, actual: Int64, expected: Int64): Unit {
    if (actual != expected) { throw IllegalStateException("${what}: ${actual} != ${expected}") }
}

@When[test]
private func expectConnFailure(kind: IOErrorKind, what: String, action: () -> Unit): IOException {
    try {
        action()
    } catch (error: IOException) {
        if (error.kind != kind) { throw IllegalStateException("${what}: kind ${error.kind} != ${kind}") }
        return error
    }
    throw IllegalStateException("${what}: no failure")
}

@When[test]
private func expectConnAssembly(code: HttpAssemblyErrorCode, what: String,
    action: () -> Unit): HttpAssemblyException {
    try {
        action()
    } catch (error: HttpAssemblyException) {
        if (!(error.code == code)) { throw IllegalStateException("${what}: unexpected assembly code") }
        return error
    }
    throw IllegalStateException("${what}: no assembly failure")
}

/* Reads a body to its own end; zero means the framing was consumed. */
@When[test]
private func readConnBody(reader: DirectReader): String {
    let buffer = Array<Byte>(64, repeat: 0)
    let out = ByteBuffer()
    while (true) {
        let count = reader.read(buffer, options: IOOptions())
        if (count == 0) { break }
        out.append(ByteView(buffer).slice(0, count))
    }
    String.fromUtf8(out.toArray())
}

/* ---- fixtures ---- */

/*
 * Fixture-side option discipline: the deadline must belong to the fixture's own
 * domain, so an accidentally forwarded foreign deadline surfaces as the
 * argument error the real transports raise.
 */
@When[test]
private func fixtureChecks(options: IOOptions): Unit {
    if (let Some(due) <- options.deadline) {
        if (!refEq(due.domain, SystemClock().now().domain)) {
            throw IllegalArgumentException("A fixture deadline belongs to another clock domain")
        }
    }
}

/* Inbound bytes, delivered in at most `maxPerRead` bytes per call. */
@When[test]
private class ConnScriptedReader <: DirectReader {
    private let data: Array<Byte>
    private let perReadLimit: Int64
    private var offset: Int64 = 0
    var readCalls: Int64 = 0
    var failure: ?IOException = None

    init(text: String, maxPerRead!: Int64 = 0) {
        this.data = text.toArray()
        this.perReadLimit = maxPerRead
    }

    public prop clock: Clock {
        get() { SystemClock() }
    }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        fixtureChecks(options)
        if (destination.size == 0) { return 0 }
        readCalls++
        if (let Some(error) <- failure) { throw error }
        var want = destination.size
        let available = data.size - offset
        if (want > available) { want = available }
        if (perReadLimit > 0 && want > perReadLimit) { want = perReadLimit }
        for (index in 0..want) { destination[index] = data[offset + index] }
        offset += want
        want
    }
}

/* Outbound bytes; `perCallLimit` forces short writes, `stall` accepts nothing. */
@When[test]
private class ConnRecordingWriter <: DirectWriter {
    private let storage = ByteBuffer()
    private let perCallLimit: Int64
    private let stallAfter: Int64
    var writeCalls: Int64 = 0

    init(perCallLimit!: Int64 = 0, stall!: Bool = false, stallAfter!: Int64 = Int64.Max) {
        this.perCallLimit = perCallLimit
        this.stallAfter = if (stall) { 0 } else { stallAfter }
    }

    public prop clock: Clock {
        get() { SystemClock() }
    }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        fixtureChecks(options)
        if (source.size == 0) { return 0 }
        writeCalls++
        if (writeCalls > stallAfter) { return 0 }
        let accepted = if (perCallLimit > 0 && source.size > perCallLimit) { perCallLimit } else { source.size }
        storage.append(source.slice(0, accepted))
        accepted
    }

    func text(): String { String.fromUtf8(storage.toArray()) }

    prop length: Int64 {
        get() { storage.length }
    }
}

/* Terminal events, so "terminated once" and "never terminated" are observable. */
@When[test]
private class ConnRecordingTerminal <: DirectResource {
    var closeCalls: Int64 = 0
    var abortCalls: Int64 = 0
    private var closed = false
    private let terminalFailure: Option<IOException>

    init(failure!: Option<IOException> = None) { this.terminalFailure = failure }

    public prop clock: Clock {
        get() { SystemClock() }
    }

    public func close(options!: IOOptions = IOOptions()): Unit {
        fixtureChecks(options)
        closeCalls++
        closed = true
        if (let Some(error) <- terminalFailure) { throw error }
    }

    public func abort(): Unit {
        abortCalls++
        closed = true
        if (let Some(error) <- terminalFailure) { throw error }
    }

    public func isClosed(): Bool { closed }
}

/* A half-close capable writer, for the duplex capability check. */
@When[test]
private class ConnHalfCloseWriter <: DirectWriter & DirectWriteShutdown {
    private let storage = ByteBuffer()
    var shutdownCalls: Int64 = 0

    public prop clock: Clock {
        get() { SystemClock() }
    }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        fixtureChecks(options)
        storage.append(source)
        source.size
    }

    public func shutdownWrite(options!: IOOptions = IOOptions()): Unit {
        fixtureChecks(options)
        shutdownCalls++
    }

    /* Half-close keeps the read side; the writer must still accept later bytes. */
    func text(): String { String.fromUtf8(storage.toArray()) }
}

@When[test]
private class ConnFixture {
    let reader: ConnScriptedReader
    let writer: ConnRecordingWriter
    let terminal: ConnRecordingTerminal

    init(inbound: String, perCallWrite!: Int64 = 0, stall!: Bool = false, maxPerRead!: Int64 = 0) {
        this.reader = ConnScriptedReader(inbound, maxPerRead: maxPerRead)
        this.writer = ConnRecordingWriter(perCallLimit: perCallWrite, stall: stall)
        this.terminal = ConnRecordingTerminal()
    }

    func duplex(): HttpDuplex { HttpDuplex(reader, writer, terminal) }
}

/* A cleartext assembly that must never be consulted for a secure origin. */
@When[test]
private class ConnCountingDialer <: TcpDialer {
    var connectCalls: Int64 = 0

    public prop clock: Clock {
        get() { SystemClock() }
    }

    public func connect(peer: IPSocketAddress, options!: IOOptions): TcpConnection {
        fixtureChecks(options)
        if (peer.port == 0) { throw IllegalStateException("A fixture origin never uses port zero") }
        connectCalls++
        throw IllegalStateException("A refused origin must not reach the dialer")
    }
}

/* A clock in its own domain, so a foreign deadline is observable. */
@When[test]
private class ConnForeignClock <: Clock {
    private let domain = ClockDomain()

    public func now(): MonotonicInstant { MonotonicInstant(MonoTime.now(), domain: domain) }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        if (!refEq(at.domain, domain)) {
            throw IllegalArgumentException("A fixture wake belongs to another clock domain")
        }
        onDue()
        throw IllegalStateException("The foreign fixture clock never schedules")
    }
}

/* ---- origin ---- */

@When[test]
@Test
class HttpOriginTest {
    @TestCase
    func urlComponentsBecomeAnExplicitOriginRoute(): Unit {
        let plain = HttpOrigin.parse("http://example.test/a/b?x=1")
        expectConnText("target", plain.requestTarget, "/a/b?x=1")
        expectConnText("authority hides the default port", plain.authority, "example.test")
        expectConnCount("default port", plain.port, 80)
        expectConnTrue("http is cleartext", !plain.isSecure)

        let explicit = HttpOrigin.parse("http://example.test:8080/")
        expectConnText("explicit port is written", explicit.authority, "example.test:8080")
        expectConnTrue("explicit port recorded", explicit.explicitPort)

        let secure = HttpOrigin.parse("https://example.test")
        expectConnCount("https default port", secure.port, 443)
        expectConnText("empty path becomes the root", secure.requestTarget, "/")
        expectConnTrue("https is secure", secure.isSecure)

        let literal = HttpOrigin.parse("http://[2001:db8::1]:8081/x")
        expectConnText("host keeps its brackets", literal.host, "[2001:db8::1]")
        expectConnText("endpoint host drops them", literal.endpointHost, "2001:db8::1")
        expectConnText("authority keeps them", literal.authority, "[2001:db8::1]:8081")
    }

    @TestCase
    func ambiguousOriginsAreRejected(): Unit {
        for (text in ["example.test/a", "ftp://example.test/a", "http://user@example.test/a",
            "http://example.test/a#frag", "http://example.test:/a", "http:///a", "http://exa mple.test/a"]) {
            let rejected = try {
                let _ = HttpOrigin.parse(text)
                false
            } catch (_: HttpAssemblyException) {
                true
            }
            expectConnTrue("rejected origin: ${text}", rejected)
        }
    }

    @TestCase
    func originComparisonAndRetargetingStayOnTheSameOrigin(): Unit {
        let base = HttpOrigin.parse("http://Example.Test:8080/a")
        let same = HttpOrigin.parse("http://example.test:8080/b")
        let otherPort = HttpOrigin.parse("http://example.test:8081/b")
        let otherScheme = HttpOrigin.parse("https://example.test:8080/b")
        expectConnTrue("same origin", base.sameOrigin(same))
        expectConnTrue("different port", !base.sameOrigin(otherPort))
        expectConnTrue("different scheme", !base.sameOrigin(otherScheme))
        expectConnText("retarget", base.withTarget("/next?q=1").requestTarget, "/next?q=1")
        expectConnText("// is still a path", base.withTarget("//p/a%5Bb?x/y?z").requestTarget, "//p/a%5Bb?x/y?z")
        let _ = expectConnAssembly(HttpAssemblyErrorCode.InvalidOrigin, "bad path character", { => base.withTarget("/a["); () })
        let _ = expectConnAssembly(HttpAssemblyErrorCode.InvalidOrigin, "bad numeric host", { => HttpOrigin.parse("http://999.0.0.1/"); () })
    }
}

/* ---- client: reuse, discard and pipelined remainder ---- */

@When[test]
@Test
class Http1ClientConnectionTest {
    // Unlike the Wirestack request writer, ordinary Oros messages borrow
    // exactly the declared prefix. The rest can belong to another message.
    @TestCase
    func zeroLengthClaimsTheBodyWithoutReadingTheNextByte(): Unit {
        for (clientSide in [true, false]) {
            let input = DirectBytesReader(ByteView("x"))
            let body = Http1MessageBody(Some(0), { => input })
            let fixture = ConnFixture(if (clientSide) { "HTTP/1.1 204 No Content\r\n\r\n" }
                else { "GET / HTTP/1.1\r\nHost: example.test\r\n\r\n" })
            if (clientSide) {
                let connection = HttpClientConnection(HttpOrigin.parse("http://example.test/"), fixture.duplex())
                try {
                    let response = connection.sendRequest(Http1ClientRequest(HttpMethod("POST"), body: Some(body)))
                    @Expect(response.head.status, 204)
                    @Expect(response.release() == Http1Release.Reusable)
                } finally { connection.close() }
            } else {
                let server = Http1ServerConnection(fixture.duplex())
                try {
                    let request = server.nextRequest().getOrThrow()
                    @Expect(request.body.read([0u8], options: IOOptions()), 0)
                    let release = server.sendResponse(Http1ServerResponse(200, reason: "OK", body: Some(body)))
                    @Expect(release == Http1Release.Reusable)
                } finally { server.close() }
            }
            let _ = @AssertThrows[HttpAssemblyException](body.open())
            @Expect(input.readByte(), Some(b'x'))
            @Expect(fixture.writer.text().endsWith("Content-Length: 0\r\n\r\n"))
        }
    }

    // Adapted from Wirestack src/internal/http1/response_reader_test.cj (d496a242, Apache-2.0).
    @TestCase
    func received4xxAnd5xxRemainHttpResponses(): Unit {
        for (status in [404u16, 500u16]) {
            let fixture = ConnFixture("HTTP/1.1 ${status} Received\r\nContent-Length: 0\r\n\r\n")
            let connection = HttpClientConnection(HttpOrigin.parse("http://example.test/"), fixture.duplex())
            try {
                let response = connection.sendRequest(Http1ClientRequest(HttpMethod("GET")))
                @Expect(response.head.status, status)
                @Expect(response.body.read([0u8], options: IOOptions()), 0)
                @Expect(response.release() == Http1Release.Reusable)
            } finally { connection.close() }
        }
    }

    @TestCase
    func twoSequentialResponsesReuseOneConnectionAndPipelinedBytesSurvive(): Unit {
        let fixture = ConnFixture(
            "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello" +
            "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nbye")
        let connection = HttpClientConnection(HttpOrigin.parse("http://example.test/a"),
            fixture.duplex(), ownership: Http1ConnectionOwnership.Owned)
        let method = HttpMethod("GET")

        let first = connection.sendRequest(Http1ClientRequest(method))
        expectConnText("request head", fixture.writer.text(),
            "GET /a HTTP/1.1\r\nHost: example.test\r\n\r\n")
        expectConnCount("first status", Int64(first.head.status), 200)
        expectConnText("first body", readConnBody(first.body), "hello")
        expectConnCount("payload progress", first.body.bodyBytesRead, 5)
        expectConnTrue("first message reused", first.release() == Http1Release.Reusable)

        let readsAfterFirst = fixture.reader.readCalls
        let second = connection.sendRequest(Http1ClientRequest(method))
        expectConnText("second body", readConnBody(second.body), "bye")
        expectConnTrue("second message reused", second.release() == Http1Release.Reusable)
        expectConnCount("the carried remainder needed no new transport read",
            fixture.reader.readCalls, readsAfterFirst)
        expectConnCount("owned connection was never terminated",
            fixture.terminal.abortCalls + fixture.terminal.closeCalls, 0)
        expectConnText("both request heads", fixture.writer.text(),
            "GET /a HTTP/1.1\r\nHost: example.test\r\n\r\nGET /a HTTP/1.1\r\nHost: example.test\r\n\r\n")
    }

    @TestCase
    func chunkedResponseDeliversPayloadOnlyAndKeepsTheNextResponse(): Unit {
        let fixture = ConnFixture(
            "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" +
            "4\r\nWiki\r\n5\r\npedia\r\n0\r\nDigest: ok\r\n\r\n" +
            "HTTP/1.1 204 No Content\r\n\r\n")
        let connection = HttpClientConnection(HttpOrigin.parse("http://example.test/c"),
            fixture.duplex(), ownership: Http1ConnectionOwnership.Owned)

        let first = connection.sendRequest(Http1ClientRequest(HttpMethod("GET")))
        expectConnText("chunked payload", readConnBody(first.body), "Wikipedia")
        expectConnCount("framing is not payload", first.body.bodyBytesRead, 9)
        expectConnText("trailer", match (first.body.trailer) {
            case Some(value) => match (value.headers.getFirst("digest")) {
                case Some(text) => text
                case None => ""
            }
            case None => ""
        }, "ok")
        expectConnTrue("chunked message reused", first.release() == Http1Release.Reusable)

        let second = connection.sendRequest(Http1ClientRequest(HttpMethod("GET")))
        expectConnCount("204 status", Int64(second.head.status), 204)
        expectConnText("204 carries no body", readConnBody(second.body), "")
        expectConnTrue("204 message reused", second.release() == Http1Release.Reusable)
    }

    @TestCase
    func responseHeaderEofAndMalformedSyntaxAreDifferentFailures(): Unit {
        for (input in ["", "HTTP/1.1 200 OK\r\nContent-Len"]) {
            let fixture = ConnFixture(input)
            let connection = HttpClientConnection(HttpOrigin.parse("http://example.test/t"),
                fixture.duplex(), ownership: Http1ConnectionOwnership.Owned)
            let error = expectConnFailure(IOErrorKind.UnexpectedEof, "response ended inside the head", { =>
                let _ = connection.sendRequest(Http1ClientRequest(HttpMethod("GET")))
            })
            @Expect(error is Http1TruncatedMessage)
            @Expect(error.transferred, 0)
            @Expect(fixture.terminal.abortCalls, 1)
        }
        for (ending in ["\r\n\r\n", "\r\n", "\r"]) {
            let malformed = ConnFixture("HTTP/1.1 200 OK\r\nInvalid header" + ending)
            let connection = HttpClientConnection(HttpOrigin.parse("http://example.test/t"),
                malformed.duplex(), ownership: Http1ConnectionOwnership.Owned)
            let error = @AssertThrows[Http1ParseException](connection.sendRequest(Http1ClientRequest(HttpMethod("GET"))))
            @Expect(match (error.code) { case Http1ParseErrorCode.InvalidHeader => true; case _ => false })
            @Expect(malformed.terminal.abortCalls, 1)
        }
    }

    @TestCase
    func truncatedContentLengthDiscardsAndNeverReusesTheConnection(): Unit {
        let fixture = ConnFixture("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nabc")
        let connection = HttpClientConnection(HttpOrigin.parse("http://example.test/t"),
            fixture.duplex(), ownership: Http1ConnectionOwnership.Owned)
        let response = connection.sendRequest(Http1ClientRequest(HttpMethod("GET")))
        let error = expectConnFailure(IOErrorKind.UnexpectedEof, "truncated body", { =>
            let _ = readConnBody(response.body)
            ()
        })
        @Expect(error is Http1TruncatedMessage)
        expectConnCount("payload progress is the verified prefix", response.body.bodyBytesRead, 3)
        expectConnTrue("truncation is not completion", !response.body.isComplete)
        expectConnTrue("truncation is never reusable", !response.body.isReusable)
        expectConnTrue("release discards", response.release() == Http1Release.Discarded)
        expectConnCount("owned duplex aborted", fixture.terminal.abortCalls, 1)
        expectConnCount("owned duplex not closed", fixture.terminal.closeCalls, 0)

        let written = fixture.writer.length
        let refused = expectConnAssembly(HttpAssemblyErrorCode.MessageFailed, "reuse after discard", { =>
            let _ = connection.sendRequest(Http1ClientRequest(HttpMethod("GET")))
            ()
        })
        expectConnCount("nothing written for the refused message", fixture.writer.length, written)
        expectConnCount("the failure was not retried", fixture.terminal.abortCalls, 1)
        expectConnTrue("error kept", refused.code == HttpAssemblyErrorCode.MessageFailed)
        expectConnCount("lower failure retained its progress", error.transferred, 0)
    }

    @TestCase
    func aSecondRequestCannotStartBeforeTheResponseIsReleased(): Unit {
        let fixture = ConnFixture("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
        let connection = HttpClientConnection(HttpOrigin.parse("http://example.test/i"),
            fixture.duplex(), ownership: Http1ConnectionOwnership.Owned)
        let response = connection.sendRequest(Http1ClientRequest(HttpMethod("GET")))
        let _ = expectConnAssembly(HttpAssemblyErrorCode.MessageFailed, "overlapping request", { =>
            let _ = connection.sendRequest(Http1ClientRequest(HttpMethod("GET")))
            ()
        })
        expectConnText("in-flight response body", readConnBody(response.body), "")
        expectConnTrue("in-flight response reused", response.release() == Http1Release.Reusable)
    }

    @TestCase
    func partialWritesAreCompletedWithoutLosingOrReorderingBytes(): Unit {
        let fixture = ConnFixture("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nOK", perCallWrite: 3)
        let connection = HttpClientConnection(HttpOrigin.parse("http://example.test/w"),
            fixture.duplex(), ownership: Http1ConnectionOwnership.Owned)
        let response = connection.sendRequest(Http1ClientRequest(HttpMethod("GET")))
        expectConnText("short writes still write the whole head", fixture.writer.text(),
            "GET /w HTTP/1.1\r\nHost: example.test\r\n\r\n")
        expectConnTrue("the writer was called more than once", fixture.writer.writeCalls > 1)
        expectConnText("body", readConnBody(response.body), "OK")
        expectConnTrue("reused", response.release() == Http1Release.Reusable)
    }

    @TestCase
    func aWriterThatAcceptsNothingIsWriteZeroAndEndsTheConnection(): Unit {
        let fixture = ConnFixture("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n", stall: true)
        let connection = HttpClientConnection(HttpOrigin.parse("http://example.test/s"),
            fixture.duplex(), ownership: Http1ConnectionOwnership.Owned)
        let error = expectConnFailure(IOErrorKind.WriteZero, "stalled writer", { =>
            let _ = connection.sendRequest(Http1ClientRequest(HttpMethod("GET")))
            ()
        })
        expectConnCount("nothing was transferred", error.transferred, 0)
        expectConnCount("owned duplex aborted", fixture.terminal.abortCalls, 1)
        expectConnCount("no bytes accepted", fixture.writer.length, 0)
    }

    @TestCase
    func absoluteBudgetStopsEveryMessageBeforeAnyWrite(): Unit {
        let source = CancellationSource()
        let cases = [
            ("elapsed deadline", IOOptions(deadline: Some(SystemClock().now()))),
            ("foreign clock domain",
                IOOptions(deadline: Some(ConnForeignClock().now())))
        ]
        for ((label, options) in cases) {
            let fixture = ConnFixture("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
            let connection = HttpClientConnection(HttpOrigin.parse("http://example.test/d"),
                fixture.duplex(), ownership: Http1ConnectionOwnership.Owned)
            let refused = try {
                let _ = connection.sendRequest(Http1ClientRequest(HttpMethod("GET")), options: options)
                false
            } catch (_: IllegalArgumentException) {
                true
            } catch (_: IOException) {
                true
            }
            expectConnTrue("budget refused: ${label}", refused)
            expectConnCount("nothing written: ${label}", fixture.writer.length, 0)
            expectConnCount("no transport read: ${label}", fixture.reader.readCalls, 0)
        }

        source.cancel()
        let cancelled = ConnFixture("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
        let cancelledConnection = HttpClientConnection(HttpOrigin.parse("http://example.test/d"),
            cancelled.duplex(), ownership: Http1ConnectionOwnership.Owned)
        let _ = expectConnFailure(IOErrorKind.Cancelled, "cancelled token", { =>
            let _ = cancelledConnection.sendRequest(Http1ClientRequest(HttpMethod("GET")),
                options: IOOptions(token: source.token))
            ()
        })
        expectConnCount("nothing written for a cancelled message", cancelled.writer.length, 0)
    }

    @TestCase
    func assemblyOwnedFieldsAndSpentBodiesAreRefusedBeforeAnyWrite(): Unit {
        let fixture = ConnFixture("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
        let connection = HttpClientConnection(HttpOrigin.parse("http://example.test/h"),
            fixture.duplex(), ownership: Http1ConnectionOwnership.Owned)

        let hostHeader = HttpHeaders(entries: [HttpHeader("Host", "evil.test")])
        let _ = expectConnAssembly(HttpAssemblyErrorCode.ReservedHeader, "caller Host", { =>
            let _ = connection.sendRequest(Http1ClientRequest(HttpMethod("GET"), headers: hostHeader))
            ()
        })
        let lengthHeader = HttpHeaders(entries: [HttpHeader("Content-Length", "3")])
        let _ = expectConnAssembly(HttpAssemblyErrorCode.ReservedHeader, "caller length", { =>
            let _ = connection.sendRequest(Http1ClientRequest(HttpMethod("POST"), headers: lengthHeader))
            ()
        })
        let tunnel = expectConnAssembly(HttpAssemblyErrorCode.TunnelNotSupported, "CONNECT", { =>
            let _ = connection.sendRequest(Http1ClientRequest(HttpMethod("CONNECT")))
            ()
        })
        expectConnCount("no bytes for a reserved field", fixture.writer.length, 0)
        expectConnTrue("tunnel refused", tunnel.code == HttpAssemblyErrorCode.TunnelNotSupported)

        let body = Http1MessageBody.bytes(ByteView("payload"))
        let first = connection.sendRequest(Http1ClientRequest(HttpMethod("POST"), body: Some(body)))
        expectConnText("declared body", fixture.writer.text(),
            "POST /h HTTP/1.1\r\nHost: example.test\r\nContent-Length: 7\r\n\r\npayload")
        expectConnText("response", readConnBody(first.body), "")
        expectConnTrue("reused", first.release() == Http1Release.Reusable)

        let written = fixture.writer.length
        let spent = expectConnAssembly(HttpAssemblyErrorCode.OneShotBodyReused, "spent body", { =>
            let _ = connection.sendRequest(Http1ClientRequest(HttpMethod("POST"), body: Some(body)))
            ()
        })
        expectConnCount("nothing written for a spent body", fixture.writer.length, written)
        expectConnTrue("spent body refused", spent.code == HttpAssemblyErrorCode.OneShotBodyReused)
    }

    @TestCase
    func clientRereadsTheSchemeAndRefusesHttpsBeforeAnyDial(): Unit {
        let dialer = ConnCountingDialer()
        let route = HttpRoute(HttpCleartextAssembly(dialer))
        let secure = HttpOrigin.parse("https://service.example.test/x")
        expectConnTrue("route refuses https", route.selection(secure) == HttpRouteSelection.Refused)
        let _ = expectConnAssembly(HttpAssemblyErrorCode.SecureRouteUnavailable, "route assemble", { =>
            let _ = route.assemble(secure)
            ()
        })
        expectConnCount("no dial for a refused origin", dialer.connectCalls, 0)

        let adapter = HttpCleartextAssembly(dialer)
        let _ = expectConnAssembly(HttpAssemblyErrorCode.SecureRouteUnavailable, "adapter assemble", { =>
            let _ = adapter.assemble(secure)
            ()
        })
        expectConnCount("the adapter dialed nothing", dialer.connectCalls, 0)

        let client = HttpClient(route)
        let _ = expectConnAssembly(HttpAssemblyErrorCode.SecureRouteUnavailable, "client request", { =>
            let _ = client.request("https://service.example.test/x", Http1ClientRequest(HttpMethod("GET")))
            ()
        })
        expectConnCount("the client dialed nothing", dialer.connectCalls, 0)
        expectConnTrue("http still selects cleartext",
            route.selection(HttpOrigin.parse("http://service.example.test:8080/x")) ==
            HttpRouteSelection.Cleartext)
    }
}

/* ---- server: accepted duplex, streaming request body, reuse ---- */

@When[test]
@Test
class Http1ServerConnectionTest {
    @TestCase
    func twoPipelinedRequestsAreAnsweredOnOneConnection(): Unit {
        let fixture = ConnFixture(
            "POST /up HTTP/1.1\r\nHost: example.test\r\nContent-Length: 2\r\n\r\nhi" +
            "GET /down HTTP/1.1\r\nHost: example.test\r\n\r\n")
        let server = Http1ServerConnection(fixture.duplex(), ownership: Http1ConnectionOwnership.Owned)

        let first = match (server.nextRequest()) {
            case Some(value) => value
            case None => throw IllegalStateException("first request missing")
        }
        expectConnText("method", first.head.method.value, "POST")
        expectConnText("target", first.head.target, "/up")
        expectConnText("request body", readConnBody(first.body), "hi")
        let firstRelease = server.sendResponse(Http1ServerResponse(UInt16(200), reason: "OK",
            body: Some(Http1MessageBody.bytes(ByteView("ok")))))
        expectConnTrue("first response reuses", firstRelease == Http1Release.Reusable)

        let second = match (server.nextRequest()) {
            case Some(value) => value
            case None => throw IllegalStateException("pipelined second request missing")
        }
        expectConnText("second method", second.head.method.value, "GET")
        expectConnText("second body", readConnBody(second.body), "")
        let secondRelease = server.sendResponse(Http1ServerResponse(UInt16(204), reason: "No Content"))
        expectConnTrue("second response reuses", secondRelease == Http1Release.Reusable)
        expectConnTrue("peer ended at a boundary", server.nextRequest().isNone())

        expectConnText("both responses", fixture.writer.text(),
            "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok" +
            "HTTP/1.1 204 No Content\r\n\r\n")
        expectConnCount("no abort on a clean exchange", fixture.terminal.abortCalls, 0)
        server.close()
        expectConnCount("owned duplex closed once", fixture.terminal.closeCalls, 1)
    }

    @TestCase
    func anUnconsumedRequestBodyForcesCloseAndNeverReuse(): Unit {
        let fixture = ConnFixture(
            "POST /up HTTP/1.1\r\nHost: example.test\r\nContent-Length: 4\r\n\r\nWXYZ")
        let server = Http1ServerConnection(fixture.duplex(), ownership: Http1ConnectionOwnership.Owned)
        let request = match (server.nextRequest()) {
            case Some(value) => value
            case None => throw IllegalStateException("request missing")
        }
        expectConnText("target", request.head.target, "/up")
        /* Answered without reading the body: the remaining bytes are unaccounted for. */
        let releaseValue = server.sendResponse(Http1ServerResponse(UInt16(400), reason: "Bad Request"))
        expectConnTrue("unconsumed body discards", releaseValue == Http1Release.Discarded)
        /* A bodyless response declares an explicit zero length, never a close-delimited one. */
        expectConnText("close is announced", fixture.writer.text(),
            "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        expectConnCount("owned duplex closed after the response", fixture.terminal.closeCalls, 1)
        expectConnCount("a complete response is not aborted", fixture.terminal.abortCalls, 0)
        expectConnTrue("no further request is accepted", server.nextRequest().isNone())
    }

    @TestCase
    func aResponseBodyShorterThanItsDeclaredLengthIsTruncatedAndAborts(): Unit {
        let fixture = ConnFixture("GET /x HTTP/1.1\r\nHost: example.test\r\n\r\n")
        let server = Http1ServerConnection(fixture.duplex(), ownership: Http1ConnectionOwnership.Owned)
        let request = match (server.nextRequest()) {
            case Some(value) => value
            case None => throw IllegalStateException("request missing")
        }
        expectConnText("request body", readConnBody(request.body), "")
        let short = Http1MessageBody(Some(5), { => DirectBytesReader(ByteView("abc")) })
        let error = expectConnFailure(IOErrorKind.UnexpectedEof, "short response body", { =>
            let _ = server.sendResponse(Http1ServerResponse(UInt16(200), reason: "OK", body: Some(short)))
            ()
        })
        expectConnCount("payload progress excludes the framing", error.transferred, 3)
        expectConnCount("failed write aborts the owned duplex", fixture.terminal.abortCalls, 1)
        expectConnTrue("head was written before the body failed",
            fixture.writer.text().startsWith("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n"))
    }

    @TestCase
    func aBorrowedDuplexIsNeverTerminatedByHttp(): Unit {
        let fixture = ConnFixture("GET /x HTTP/1.1\r\nHost: example.test\r\n\r\n")
        let server = Http1ServerConnection(fixture.duplex())
        let request = match (server.nextRequest()) {
            case Some(value) => value
            case None => throw IllegalStateException("request missing")
        }
        expectConnText("body", readConnBody(request.body), "")
        /* A fully consumed request may be answered and kept, whatever the status. */
        let releaseValue = server.sendResponse(Http1ServerResponse(UInt16(500), reason: "Error"))
        expectConnTrue("consumed request may reuse", releaseValue == Http1Release.Reusable)
        server.abort()
        expectConnCount("borrowed duplex not closed", fixture.terminal.closeCalls, 0)
        expectConnCount("borrowed duplex not aborted", fixture.terminal.abortCalls, 0)
    }

    @TestCase
    func aTruncatedRequestHeadLeavesTheConnectionUnusable(): Unit {
        let fixture = ConnFixture("GET /x HTTP/1.1\r\nHost: exam")
        let server = Http1ServerConnection(fixture.duplex(), ownership: Http1ConnectionOwnership.Owned)
        let _ = expectConnFailure(IOErrorKind.UnexpectedEof, "truncated head", { =>
            let _ = server.nextRequest()
            ()
        })
        expectConnTrue("connection is no longer reusable", !server.isReusable)
        expectConnTrue("no further request", server.nextRequest().isNone())
        expectConnCount("nothing was written", fixture.writer.length, 0)
    }
}

/* ---- duplex capability ---- */

@When[test]
@Test
class HttpDuplexCapabilityTest {
    @TestCase
    func halfCloseIsOfferedOnlyByAWriterThatImplementsIt(): Unit {
        let readable = ConnScriptedReader("")
        let plainWriter = ConnRecordingWriter()
        let terminal = ConnRecordingTerminal()
        let plain = HttpDuplex(readable, plainWriter, terminal)
        let refused = expectConnAssembly(HttpAssemblyErrorCode.DuplexUnavailable, "no half-close", { =>
            plain.shutdownWrite()
        })
        expectConnTrue("refused", refused.code == HttpAssemblyErrorCode.DuplexUnavailable)

        let halfWriter = ConnHalfCloseWriter()
        let half = HttpDuplex(ConnScriptedReader(""), halfWriter, ConnRecordingTerminal())
        half.shutdownWrite()
        expectConnCount("half-close reached the stream", halfWriter.shutdownCalls, 1)
        let _ = half.writer.write(ByteView("x"), options: IOOptions())
        expectConnText("a half-closed stream still writes", halfWriter.text(), "x")
        expectConnTrue("clock comes from the reader", refEq(half.clock.now().domain, plain.clock.now().domain))
    }
}

/* ---- WS-04 reuse across request targets, and preflight before the pool ---- */

/*
 * A scripted assembly: it hands out the given duplexes in order and counts how
 * many assemblies happened. It stands where the dialer would, so "zero extra
 * dial" is observable without a socket.
 */
@When[test]
private class ConnQueuedAssembly <: HttpConnectionAssembly {
    private var pending: Array<HttpDuplex>
    private var next: Int64 = 0
    var assembleCalls: Int64 = 0

    init(duplexes: Array<HttpDuplex>) {
        this.pending = duplexes
    }

    public prop clock: Clock {
        get() { SystemClock() }
    }

    public func assemble(origin: HttpOrigin, options!: IOOptions = IOOptions()): HttpDuplex {
        fixtureChecks(options)
        if (origin.requestTarget.size == 0) { throw IllegalStateException("an origin needs a target") }
        assembleCalls++
        if (next >= pending.size) {
            throw IllegalStateException("A preflight-refused request reached the assembly")
        }
        let value = pending[next]
        next++
        value
    }
}

/* A writer whose write fails after accepting a native prefix. */
@When[test]
private class ConnFailingWriter <: DirectWriter {
    private let failure: IOException
    private var calls: Int64 = 0

    init(failure: IOException) { this.failure = failure }

    public prop clock: Clock {
        get() { SystemClock() }
    }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        fixtureChecks(options)
        /* The lower failure's own prefix is larger than this piece, which the
           caller must reject rather than count. */
        if (source.size > this.failure.transferred) { calls++ }
        throw failure
    }
}

@When[test]
@Test
class HttpClientTargetAndPreflightTest {
    /*
     * The regression Main observed: five same-origin requests on one pooled
     * connection must each carry their own request target, because the target
     * belongs to the message and not to the connection that carries it.
     */
    @TestCase
    func reuseSendsEachMessageOwnTargetAndKeepsOneAssembly(): Unit {
        let fixture = ConnFixture(
            "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n" +
            "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n" +
            "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
        let assembly = ConnQueuedAssembly([fixture.duplex()])
        let client = HttpClient(HttpRoute(assembly))
        let targets = ["/first", "/second/x?q=1", "/third"]
        for (index in 0..targets.size) {
            let response = client.request("http://example.test${targets[index]}",
                Http1ClientRequest(HttpMethod("GET")))
            expectConnCount("status", Int64(response.head.status), 200)
            expectConnTrue("released for reuse", response.release() == Http1Release.Reusable)
            expectConnCount("assemblies so far", assembly.assembleCalls, 1)
        }
        expectConnText("each message carried its own target", fixture.writer.text(),
            "GET /first HTTP/1.1\r\nHost: example.test\r\n\r\n" +
            "GET /second/x?q=1 HTTP/1.1\r\nHost: example.test\r\n\r\n" +
            "GET /third HTTP/1.1\r\nHost: example.test\r\n\r\n")
    }

    /*
     * After two legitimate connections are established, a stopped or foreign
     * request must not dial, assemble or evict anything: the caller's own
     * budget is checked before the pool is consulted.
     */
    @TestCase
    func stoppedForeignAndRefusedRequestsAddNoDialAndLeaveThePoolAlone(): Unit {
        let fixture = ConnFixture(
            "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n" +
            "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n" +
            "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
        let assembly = ConnQueuedAssembly([fixture.duplex()])
        let route = HttpRoute(assembly)
        let client = HttpClient(route)

        let first = client.request("http://example.test/a", Http1ClientRequest(HttpMethod("GET")))
        let _ = first.release()
        let second = client.request("http://example.test/b", Http1ClientRequest(HttpMethod("GET")))
        let _ = second.release()
        expectConnCount("two legitimate requests, one assembly", assembly.assembleCalls, 1)

        let cancelled = CancellationSource()
        cancelled.cancel()
        let _ = expectConnFailure(IOErrorKind.Cancelled, "pre-cancelled request", { =>
            let _ = client.request("http://example.test/c", Http1ClientRequest(HttpMethod("GET")),
                options: IOOptions(token: cancelled.token))
            ()
        })
        let _ = expectConnFailure(IOErrorKind.TimedOut, "elapsed deadline", { =>
            let _ = client.request("http://example.test/c", Http1ClientRequest(HttpMethod("GET")),
                options: IOOptions(deadline: Some(route.clock.now() - Duration.second)))
            ()
        })
        let _ = expectConnAssembly(HttpAssemblyErrorCode.SecureRouteUnavailable, "https on a cleartext route", { =>
            let _ = client.request("https://example.test/c", Http1ClientRequest(HttpMethod("GET")))
            ()
        })
        expectConnCount("no extra assembly", assembly.assembleCalls, 1)
        expectConnCount("no termination of the healthy pooled connection",
            fixture.terminal.abortCalls + fixture.terminal.closeCalls, 0)

        /* The untouched pooled connection still carries the next message. */
        let third = client.request("http://example.test/d", Http1ClientRequest(HttpMethod("GET")))
        expectConnCount("still the same connection", assembly.assembleCalls, 1)
        expectConnTrue("still reusable", third.release() == Http1Release.Reusable)
    }

    /*
     * A caller-side refusal that moved no byte is not a transport failure, so
     * the pooled connection survives it and serves the following request.
     */
    @TestCase
    func aRefusedRequestWithASpentBodyKeepsThePooledConnection(): Unit {
        let fixture = ConnFixture(
            "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n" +
            "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
        let assembly = ConnQueuedAssembly([fixture.duplex()])
        let client = HttpClient(HttpRoute(assembly))
        let body = Http1MessageBody.bytes(ByteView("x"))
        let first = client.request("http://example.test/a",
            Http1ClientRequest(HttpMethod("POST"), body: Some(body)))
        let _ = first.release()
        let written = fixture.writer.length

        let _ = expectConnAssembly(HttpAssemblyErrorCode.OneShotBodyReused, "spent body", { =>
            let _ = client.request("http://example.test/b",
                Http1ClientRequest(HttpMethod("POST"), body: Some(body)))
            ()
        })
        expectConnCount("no bytes for the refused message", fixture.writer.length, written)
        expectConnCount("no replacement assembly", assembly.assembleCalls, 1)

        let third = client.request("http://example.test/c", Http1ClientRequest(HttpMethod("GET")))
        expectConnTrue("pooled connection still usable", third.release() == Http1Release.Reusable)
        expectConnCount("no redial after a caller-side refusal", assembly.assembleCalls, 1)
    }

    /*
     * An overlapping request is refused without destroying the response the
     * caller still holds: the pool entry stays, so the held body keeps working.
     */
    @TestCase
    func anOverlappingRequestKeepsTheUnreleasedResponseUsable(): Unit {
        let fixture = ConnFixture(
            "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello" +
            "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
        let assembly = ConnQueuedAssembly([fixture.duplex()])
        let client = HttpClient(HttpRoute(assembly))
        let held = client.request("http://example.test/a", Http1ClientRequest(HttpMethod("GET")))
        let _ = expectConnAssembly(HttpAssemblyErrorCode.MessageFailed, "overlapping request", { =>
            let _ = client.request("http://example.test/b", Http1ClientRequest(HttpMethod("GET")))
            ()
        })
        expectConnText("the held body still reads", readConnBody(held.body), "hello")
        expectConnTrue("the held response releases", held.release() == Http1Release.Reusable)
        expectConnCount("no second assembly", assembly.assembleCalls, 1)
        let next = client.request("http://example.test/c", Http1ClientRequest(HttpMethod("GET")))
        expectConnTrue("the pool survived the refusal", next.release() == Http1Release.Reusable)
        expectConnCount("still one connection", assembly.assembleCalls, 1)
    }

    /* An overlap for another origin is refused before any second dial. */
    @TestCase
    func anOverlapForAnotherOriginDialsNothing(): Unit {
        let fixture = ConnFixture(
            "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok" +
            "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
        let assembly = ConnQueuedAssembly([fixture.duplex()])
        let client = HttpClient(HttpRoute(assembly))
        let held = client.request("http://example.test/a", Http1ClientRequest(HttpMethod("GET")))
        let _ = expectConnAssembly(HttpAssemblyErrorCode.MessageFailed, "cross-origin overlap", { =>
            let _ = client.request("http://other.example.test/b", Http1ClientRequest(HttpMethod("GET")))
            ()
        })
        expectConnCount("no second assembly", assembly.assembleCalls, 1)
        expectConnText("the held body is untouched", readConnBody(held.body), "ok")
        expectConnTrue("the held response releases", held.release() == Http1Release.Reusable)
        expectConnCount("the healthy connection was never terminated",
            fixture.terminal.abortCalls + fixture.terminal.closeCalls, 0)
    }

    /*
     * A failed re-dial cannot cost the caller a connection that was still
     * healthy: the replacement is assembled before the old one is discarded.
     */
    @TestCase
    func aFailedReplacementKeepsTheHealthyPooledConnection(): Unit {
        let fixture = ConnFixture(
            "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n" +
            "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
        let assembly = ConnQueuedAssembly([fixture.duplex()])
        let client = HttpClient(HttpRoute(assembly))
        let first = client.request("http://example.test/a", Http1ClientRequest(HttpMethod("GET")))
        let _ = first.release()

        /* A different origin forces a replacement, and the queued assembly is empty. */
        let _ = expectConnRunFailure("replacement refuses", { =>
            let _ = client.request("http://other.example.test/a", Http1ClientRequest(HttpMethod("GET")))
            ()
        })
        expectConnCount("the healthy connection was not terminated",
            fixture.terminal.abortCalls + fixture.terminal.closeCalls, 0)
        let next = client.request("http://example.test/b", Http1ClientRequest(HttpMethod("GET")))
        expectConnTrue("the original origin still reuses", next.release() == Http1Release.Reusable)
    }
}

/* Any non-I/O failure of the fixture assembly is reported as itself. */
@When[test]
private func expectConnRunFailure(what: String, action: () -> Unit): Unit {
    try {
        action()
    } catch (_: IllegalStateException) {
        return
    }
    throw IllegalStateException("${what}: expected a fixture failure")
}

/* ---- budget, termination and answer-order regressions ---- */

@When[test]
@Test
class HttpConnectionBudgetAndOrderTest {
    /* Release performs no I/O but still rejects a foreign clock domain before deciding. */
    @TestCase
    func releaseRejectsAForeignDeadlineAndKeepsTheMessageUndecided(): Unit {
        let fixture = ConnFixture("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
        let connection = HttpClientConnection(HttpOrigin.parse("http://example.test/r"),
            fixture.duplex(), ownership: Http1ConnectionOwnership.Owned)
        let response = connection.sendRequest(Http1ClientRequest(HttpMethod("GET")))
        let alien = MonotonicInstant(MonoTime.now(), domain: ClockDomain())
        let _ = expectConnThrows("foreign release", { =>
            let _ = response.release(options: IOOptions(deadline: Some(alien)))
        })
        expectConnTrue("the rejected release decided nothing", response.body.isReusable)
        expectConnTrue("still releasable", response.release() == Http1Release.Reusable)
    }

    /* A stop at the release point discards instead of pooling an unproved message. */
    @TestCase
    func aStoppedReleaseDiscardsTheConnectionInsteadOfPoolingIt(): Unit {
        let fixture = ConnFixture("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
        let connection = HttpClientConnection(HttpOrigin.parse("http://example.test/s"),
            fixture.duplex(), ownership: Http1ConnectionOwnership.Owned)
        let response = connection.sendRequest(Http1ClientRequest(HttpMethod("GET")))
        let elapsed = IOOptions(deadline: Some(SystemClock().now() - Duration.second))
        expectConnTrue("a stopped release discards", response.release(options: elapsed) == Http1Release.Discarded)
        expectConnCount("owned duplex closed once", fixture.terminal.closeCalls, 1)
        /* A second close from the caller cannot terminate it again. */
        connection.close()
        expectConnCount("no second termination", fixture.terminal.closeCalls + fixture.terminal.abortCalls, 1)
    }

    /* Head-write failure reports no body payload even when the transport moved bytes. */
    @TestCase
    func aHeadWriteFailureReportsZeroPayloadAndKeepsTheCause(): Unit {
        let reader = ConnScriptedReader("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
        let terminal = ConnRecordingTerminal()
        let lower = IOException(IOErrorKind.BrokenPipe, "head write failed", transferred: 7)
        let connection = HttpClientConnection(HttpOrigin.parse("http://example.test/h"),
            HttpDuplex(reader, ConnFailingWriter(lower), terminal), ownership: Http1ConnectionOwnership.Owned)
        let error = expectConnFailure(IOErrorKind.BrokenPipe, "head write", { =>
            let _ = connection.sendRequest(Http1ClientRequest(HttpMethod("GET")))
            ()
        })
        expectConnCount("head bytes are not body payload", error.transferred, 0)
        expectConnCount("cause retained", error.causes.size, 1)
        expectConnCount("owned duplex aborted once", terminal.abortCalls, 1)
        let _ = expectConnAssembly(HttpAssemblyErrorCode.MessageFailed, "no reuse after a failed write", { =>
            let _ = connection.sendRequest(Http1ClientRequest(HttpMethod("GET")))
            ()
        })
        expectConnCount("the failure is not retried", terminal.abortCalls, 1)
    }

    /* A rejected response leaves the pending request answerable in order. */
    @TestCase
    func aRejectedResponseDoesNotConsumeThePendingRequest(): Unit {
        let fixture = ConnFixture(
            "GET /one HTTP/1.1\r\nHost: example.test\r\n\r\n" +
            "GET /two HTTP/1.1\r\nHost: example.test\r\n\r\n")
        let server = Http1ServerConnection(fixture.duplex(), ownership: Http1ConnectionOwnership.Owned)
        let first = match (server.nextRequest()) {
            case Some(value) => value
            case None => throw IllegalStateException("first request missing")
        }
        let _ = readConnBody(first.body)
        let reserved = HttpHeaders(entries: [HttpHeader("Content-Length", "1")])
        let _ = expectConnAssembly(HttpAssemblyErrorCode.ReservedHeader, "reserved response field", { =>
            let _ = server.sendResponse(Http1ServerResponse(UInt16(200), reason: "OK", headers: reserved))
            ()
        })
        expectConnThrows("a final response cannot consume this request with 103", { =>
            server.sendResponse(Http1ServerResponse(103)); ()
        })
        let _ = expectConnAssembly(HttpAssemblyErrorCode.UnsupportedUpgrade, "101 cannot change protocols", { =>
            server.sendResponse(Http1ServerResponse(101)); ()
        })
        expectConnCount("nothing written by the rejected response", fixture.writer.length, 0)
        var nextRefused = false
        try {
            let _ = server.nextRequest()
        } catch (_: IllegalStateException) {
            nextRefused = true
        }
        expectConnTrue("no new request is accepted meanwhile", nextRefused)
        let releaseValue = server.sendResponse(Http1ServerResponse(UInt16(204), reason: "No Content"))
        expectConnTrue("the same request was answered", releaseValue == Http1Release.Reusable)
        let second = match (server.nextRequest()) {
            case Some(value) => value
            case None => throw IllegalStateException("second request missing")
        }
        expectConnText("the next request is the peer's second", second.head.target, "/two")
        let _ = readConnBody(second.body)
        server.close()
        expectConnText("one response only", fixture.writer.text(), "HTTP/1.1 204 No Content\r\n\r\n")
        expectConnCount("owned duplex closed exactly once", fixture.terminal.closeCalls, 1)
        expectConnCount("never aborted", fixture.terminal.abortCalls, 0)
    }

    /* A failed response terminates the owned duplex once, even if the caller closes after. */
    @TestCase
    func aFailedResponseTerminatesTheOwnedDuplexExactlyOnce(): Unit {
        let fixture = ConnFixture("GET /x HTTP/1.1\r\nHost: example.test\r\n\r\n")
        let server = Http1ServerConnection(fixture.duplex(), ownership: Http1ConnectionOwnership.Owned)
        let request = match (server.nextRequest()) {
            case Some(value) => value
            case None => throw IllegalStateException("request missing")
        }
        let _ = readConnBody(request.body)
        let broken = Http1MessageBody(Some(4), { =>
            DirectBytesReader(ByteView("ab"))
        })
        let _ = expectConnFailure(IOErrorKind.UnexpectedEof, "short body", { =>
            let _ = server.sendResponse(Http1ServerResponse(UInt16(200), reason: "OK", body: Some(broken)))
            ()
        })
        expectConnCount("failed response aborts once", fixture.terminal.abortCalls, 1)
        server.close()
        server.abort()
        expectConnCount("a later close does not terminate again",
            fixture.terminal.abortCalls + fixture.terminal.closeCalls, 1)
    }

    /* The caller's absolute deadline governs the body read of the same exchange. */
    @TestCase
    func theMessageDeadlineIsEnforcedOnTheStreamingBody(): Unit {
        let fixture = ConnFixture("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello")
        let connection = HttpClientConnection(HttpOrigin.parse("http://example.test/b"),
            fixture.duplex(), ownership: Http1ConnectionOwnership.Owned)
        let response = connection.sendRequest(Http1ClientRequest(HttpMethod("GET")))
        let elapsed = IOOptions(deadline: Some(SystemClock().now() - Duration.second))
        let _ = expectConnFailure(IOErrorKind.TimedOut, "elapsed body budget", { =>
            let _ = response.body.read(Array<Byte>(8, repeat: 0), options: elapsed)
            ()
        })
        expectConnCount("the stop is not payload progress", response.body.bodyBytesRead, 0)
        /* The same message remains readable under a live budget. */
        expectConnText("body under a live budget", readConnBody(response.body), "hello")
        expectConnTrue("released for reuse", response.release() == Http1Release.Reusable)
    }
}

@When[test]
private func expectConnThrows(what: String, action: () -> Unit): Unit {
    try {
        action()
    } catch (_: IllegalArgumentException) {
        return
    }
    throw IllegalStateException("${what}: expected an argument error")
}

/* ---- accepted/dialed stream becomes a duplex without a downcast ---- */

@When[test]
private class ConnStreamAdapter <: AttachedProvider {
    private let host: ProviderHost
    private let owner: ConnStreamBinding

    init(host: ProviderHost, owner: ConnStreamBinding) {
        this.host = host
        this.owner = owner
    }

    /* One ordinary read and the terminal close; the terminal is all that matters here. */
    public func invoke(admitted: AdmittedRequest): Unit {
        match (admitted.request) {
            case Close => host.publish(admitted.admission, Completion(0), true)
            case _ => host.publish(admitted.admission, Completion(0, transferred: 0, value: 0), true)
        }
    }

    public func shutdown(): Unit { owner.noteShutdown() }
}

@When[test]
private class ConnStreamBinding <: ProviderBinding {
    var attaches: Int64 = 0
    var shutdowns: Int64 = 0

    public func attach(host: ProviderHost): AttachedProvider {
        attaches++
        ConnStreamAdapter(host, this)
    }

    func noteShutdown(): Unit { shutdowns++ }
}

@When[test]
@Test
class HttpDuplexStreamTest {
    /*
     * `DirectStream` already implements `DirectResource`, so the accepted or
     * dialed stream is carried directly: one construction, no downcast, and the
     * directions are the stream's own.
     */
    @TestCase
    func aRealDuplexStreamBecomesAnHttpDuplexWithoutADowncast(): Unit {
        spawnScoped {
            let engine = ProviderEngine(EngineLimits(16384, 4, 4), SystemClock())
            try {
                let binding = ConnStreamBinding()
                let views = engine.bindStream(binding,
                    CapabilitySet(CapabilitySet.StreamDuplexOperations, 8, 4096))
                let duplex = HttpDuplex.of(views.direct)
                expectConnTrue("clock comes from the stream",
                    refEq(duplex.clock.now().domain, views.direct.clock.now().domain))
                expectConnCount("read direction is the stream's own", duplex.reader.read(Array<Byte>(1, repeat: 0), options: IOOptions()), 0)
                duplex.resource.close(options: IOOptions())
                expectConnTrue("the stream itself was terminated", views.direct.isClosed())
            } finally {
                engine.shutdown()
            }
        }.await()
    }

    /* A one-way stream is refused and terminated instead of pretending to be a duplex. */
    @TestCase
    func aOneWayStreamIsRefusedAndTerminated(): Unit {
        spawnScoped {
            let engine = ProviderEngine(EngineLimits(16384, 4, 4), SystemClock())
            try {
                let views = engine.bindStream(ConnStreamBinding(),
                    CapabilitySet(CapabilitySet.StreamWriteOperations, 8, 4096))
                let _ = expectConnAssembly(HttpAssemblyErrorCode.DuplexUnavailable, "write-only stream", { =>
                    let _ = HttpDuplex.of(views.direct)
                })
                expectConnTrue("the refused stream was terminated", views.direct.isClosed())
            } finally {
                engine.shutdown()
            }
        }.await()
    }
}

/* ---- P3-01 review regressions: origin diagnostics, pure preflight, dead release ---- */

@When[test]
private class ConnScratchFailure <: DirectReader {
    let lower = IOException(IOErrorKind.BrokenPipe, 2, nativeStatus: 54)
    private var prefix: Bool
    init(prefix!: Bool = false) { this.prefix = prefix }
    public prop clock: Clock { get() { SystemClock() } }
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        fixtureChecks(options)
        if (prefix) { prefix = false; destination[0] = b'a'; return 1 }
        destination[0] = b'x'
        destination[1] = b'y'
        throw lower
    }
}

/* The transport has settled, but its Direct caller still holds the buffer.
 * Holding that return boundary makes premature HTTP close observable. */
@When[test]
private open class ConnReturnGate {
    private let gate = Monitor()
    private var armed = false
    private var released = false
    private var stage: Int64 = 0
    func arm(): Unit { synchronized(gate) { armed = true } }
    func resume(): Unit { synchronized(gate) { released = true; gate.notifyAll() } }
    prop quiet: Bool { get() { synchronized(gate) { stage == 3 } } }
    func awaitBoundary(at: Int64): Unit {
        synchronized(gate) {
            while (stage < at) {
                if (!gate.wait(timeout: Duration.second * 5)) { throw IllegalStateException("Missing borrowed read boundary ${at}") }
            }
        }
    }
    func hold(action: () -> Int64): Int64 {
        let watched = synchronized(gate) {
            let observing = armed
            if (observing) { armed = false; stage = 1; gate.notifyAll() }
            observing
        }
        if (!watched) { return action() }
        try { action() }
        finally {
            synchronized(gate) {
                stage = 2
                gate.notifyAll()
                while (!released) { gate.wait() }
                stage = 3
                gate.notifyAll()
            }
        }
    }
}

@When[test]
private class ConnHeldTerminal <: ConnReturnGate & DirectResource {
    var reenter: () -> Unit = { => () }
    var closeCalls: Int64 = 0
    var abortCalls: Int64 = 0
    private let afterClose: () -> Unit
    private let afterAbort: () -> Unit

    init(closeResult!: () -> Unit = { => () }, abortResult!: () -> Unit = { => () }) {
        afterClose = closeResult
        afterAbort = abortResult
        arm()
    }

    public prop clock: Clock { get() { SystemClock() } }
    public func close(options!: IOOptions = IOOptions()): Unit {
        fixtureChecks(options)
        closeCalls++
        reenter()
        hold({ => 0 })
        afterClose()
    }
    public func abort(): Unit { abortCalls++; hold({ => 0 }); afterAbort() }
    public func isClosed(): Bool { quiet }
}

@When[test]
private class ConnHeldAssembly <: ConnReturnGate & HttpConnectionAssembly {
    var reenter: () -> Unit = { => () }
    var onStop: () -> Unit = { => () }
    var calls: Int64 = 0
    private let duplex: HttpDuplex
    private let stopped = Monitor()
    private var cancellationObserved = false

    init(duplex: HttpDuplex) { this.duplex = duplex; arm() }
    public prop clock: Clock { get() { duplex.reader.clock } }
    public func assemble(_: HttpOrigin, options!: IOOptions = IOOptions()): HttpDuplex {
        calls++
        reenter()
        let registration = options.token.subscribe({ =>
            synchronized(stopped) { cancellationObserved = true; stopped.notifyAll() }
            onStop()
        })
        try {
            hold({ => 0 })
            /* The provider already acquired a handle whose delivery can lose to close. */
            duplex
        } finally { registration.unsubscribe() }
    }
    func awaitCancellation(): Unit {
        synchronized(stopped) {
            while (!cancellationObserved) {
                if (!stopped.wait(timeout: 5 * Duration.second)) {
                    throw IllegalStateException("Pool did not stop its pending assembly")
                }
            }
        }
    }
}

@When[test]
private class ConnHeldPipeReturn <: ConnReturnGate & DirectReader {
    private let source: DirectReader
    init(source: DirectReader) { this.source = source }
    public prop clock: Clock { get() { source.clock } }
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        hold({ => source.read(destination, options: options) })
    }
}

@When[test]
private class ConnHeldPayloadWrite <: ConnReturnGate & DirectWriter {
    private let target: DirectWriter
    private let head = ConnRecordingWriter()
    init(target: DirectWriter) { this.target = target }
    public prop clock: Clock { get() { target.clock } }
    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        if (head.length == 0) { return head.write(source, options: options) }
        hold({ => target.write(source, options: options) })
    }
}

@When[test]
private func checkBorrowedStop(at: ConnReturnGate, use: () -> Unit, stop: () -> Unit): Unit {
    at.arm()
    let worker = spawnScoped { expectConnFailure(IOErrorKind.Cancelled, "only HTTP's admitted child stopped", use) }
    try {
        at.awaitBoundary(1)
        let closer = spawnScoped { stop(); expectConnTrue("HTTP must wait for the held Direct return", at.quiet) }
        at.awaitBoundary(2)
        at.resume()
        closer.await()
        expectConnCount("stopped call delivered no content", worker.await().transferred, 0)
    } finally { at.resume() }
}

@When[test]
private class ConnScopedForward <: DirectReader {
    private let gate = Monitor()
    private var captured: Option<IOOptions> = None
    private var ready = false
    private let forward: (Array<Byte>, IOOptions) -> Int64
    init(forward: (Array<Byte>, IOOptions) -> Int64) { this.forward = forward }
    public prop clock: Clock { get() { SystemClock() } }
    func resume(): Unit { synchronized(gate) { ready = true; gate.notifyAll() } }
    func optionsSeen(): IOOptions {
        synchronized(gate) {
            while (captured.isNone()) {
                if (!gate.wait(timeout: Duration.second * 5)) { throw IllegalStateException("Wrapper never passed its child context") }
            }
            captured.getOrThrow()
        }
    }
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        synchronized(gate) {
            captured = Some(options)
            gate.notifyAll()
            while (!ready) { gate.wait() }
        }
        forward(destination, options)
    }
}

@When[test]
private class ConnThrowingClock <: Clock {
    private let onFailure: () -> Unit
    private var count: Int64 = 0
    init(onFailure: () -> Unit) { this.onFailure = onFailure }
    func arm(): Unit { count = 2 }
    public func now(): MonotonicInstant {
        if (count > 0) { count--; if (count == 0) { onFailure() } }
        SystemClock().now()
    }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken { SystemClock().scheduleWake(at, onDue) }
}

@When[test]
private class ConnReadClock <: DirectReader {
    private let source: DirectReader
    private let chosen: Clock
    init(source: DirectReader, chosen: Clock) { this.source = source; this.chosen = chosen }
    public prop clock: Clock { get() { chosen } }
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 { source.read(destination, options: options) }
}

@When[test]
@Test
class HttpReviewRegressionTest {
    /* A malformed URL is an invalid origin, and the URL's own diagnostic is kept. */
    @TestCase
    func urlRejectionsBecomeInvalidOriginWithTheOriginalDiagnostic(): Unit {
        let cases = ["http://example.test:70000/x", "http://example.test:65536/x",
            "http://[::1/x", "http://example.test:99999999999999999999/x"]
        for (text in cases) {
            var code: Option<HttpAssemblyErrorCode> = None
            var message = ""
            try {
                let _ = HttpOrigin.parse(text)
            } catch (error: HttpAssemblyException) {
                code = Some(error.code)
                message = error.message
            }
            expectConnTrue("invalid origin: ${text}", code.isSome() && code.getOrThrow() ==
                HttpAssemblyErrorCode.InvalidOrigin)
            expectConnTrue("UrlError diagnostic retained: ${text}",
                message.contains("port out of range") || message.contains("unterminated IPv6 literal"))
        }
        /* A rejected URL stays rejected through the client, before any dial. */
        let dialer = ConnCountingDialer()
        let client = HttpClient(HttpRoute(HttpCleartextAssembly(dialer)))
        var refused = false
        try {
            let _ = client.request("http://example.test:70000/x", Http1ClientRequest(HttpMethod("GET")))
        } catch (error: HttpAssemblyException) {
            refused = error.code == HttpAssemblyErrorCode.InvalidOrigin
        }
        expectConnTrue("client reports an invalid origin", refused)
        expectConnCount("no dial for a malformed URL", dialer.connectCalls, 0)
    }

    /*
     * A spent one-shot body and a reserved field are refused before the pool is
     * touched: no assembly, and the healthy pooled connection survives.
     */
    @TestCase
    func pureInvalidRequestsAreRefusedBeforeThePoolIsTouched(): Unit {
        let fixture = ConnFixture(
            "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n" +
            "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
        let assembly = ConnQueuedAssembly([fixture.duplex()])
        let client = HttpClient(HttpRoute(assembly))
        let body = Http1MessageBody.bytes(ByteView("p"))
        let first = client.request("http://example.test/a",
            Http1ClientRequest(HttpMethod("POST"), body: Some(body)))
        let _ = first.release()
        let written = fixture.writer.length

        let _ = expectConnAssembly(HttpAssemblyErrorCode.OneShotBodyReused, "spent body before pool", { =>
            let _ = client.request("http://example.test/b",
                Http1ClientRequest(HttpMethod("POST"), body: Some(body)))
            ()
        })
        let reserved = HttpHeaders(entries: [HttpHeader("Host", "evil.test")])
        let _ = expectConnAssembly(HttpAssemblyErrorCode.ReservedHeader, "reserved field before pool", { =>
            let _ = client.request("http://example.test/b",
                Http1ClientRequest(HttpMethod("GET"), headers: reserved))
            ()
        })
        expectConnCount("no bytes written for refusals", fixture.writer.length, written)
        expectConnCount("no extra assembly", assembly.assembleCalls, 1)
        expectConnCount("the healthy connection was not terminated",
            fixture.terminal.abortCalls + fixture.terminal.closeCalls, 0)

        let next = client.request("http://example.test/c", Http1ClientRequest(HttpMethod("GET")))
        expectConnTrue("the pool survived the refusals", next.release() == Http1Release.Reusable)
        expectConnCount("still one connection", assembly.assembleCalls, 1)
    }

    /*
     * With no pooled connection a failed dial would otherwise mask the caller's
     * own error, so the pure refusal must come first and dial nothing.
     */
    @TestCase
    func aSpentBodyIsRefusedBeforeAnyDialCouldMaskIt(): Unit {
        let assembly = ConnQueuedAssembly([])
        let client = HttpClient(HttpRoute(assembly))
        let body = Http1MessageBody.bytes(ByteView("x"))
        let _ = body.open()
        let _ = expectConnAssembly(HttpAssemblyErrorCode.OneShotBodyReused, "spent body without a pool", { =>
            let _ = client.request("http://example.test/a",
                Http1ClientRequest(HttpMethod("POST"), body: Some(body)))
            ()
        })
        expectConnCount("no dial was attempted for the refused request", assembly.assembleCalls, 0)

        let reserved = HttpHeaders(entries: [HttpHeader("Content-Length", "1")])
        let _ = expectConnAssembly(HttpAssemblyErrorCode.ReservedHeader, "reserved field without a pool", { =>
            let _ = client.request("http://example.test/a",
                Http1ClientRequest(HttpMethod("POST"), headers: reserved))
            ()
        })
        expectConnCount("still no dial", assembly.assembleCalls, 0)
    }

    /*
     * A valid one-shot body is not spent by a failed dial: the refusal happens
     * before the body is opened, so the caller may still send it.
     */
    @TestCase
    func aFailedDialDoesNotConsumeAValidOneShotBody(): Unit {
        let assembly = ConnQueuedAssembly([])
        let client = HttpClient(HttpRoute(assembly))
        let body = Http1MessageBody.bytes(ByteView("payload"))
        let _ = expectConnRunFailure("failed dial", { =>
            let _ = client.request("http://example.test/a",
                Http1ClientRequest(HttpMethod("POST"), body: Some(body)))
            ()
        })
        expectConnCount("one attempt", assembly.assembleCalls, 1)
        /*
         * The body was never opened, so a second attempt still reports the dial
         * failure instead of a spent body, and its payload is intact.
         */
        try {
            let _ = client.request("http://example.test/a",
                Http1ClientRequest(HttpMethod("POST"), body: Some(body)))
        } catch (error: HttpAssemblyException) {
            throw IllegalStateException("a failed dial reported a spent body")
        } catch (_: IllegalStateException) {
            ()
        }
    }

    /* Releasing after close or discard cannot claim the dead connection is reusable. */
    @TestCase
    func releasingACompleteResponseAfterCloseIsDiscarded(): Unit {
        let closedFixture = ConnFixture("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
        let closedConnection = HttpClientConnection(HttpOrigin.parse("http://example.test/c"),
            closedFixture.duplex(), ownership: Http1ConnectionOwnership.Owned)
        let closedResponse = closedConnection.sendRequest(Http1ClientRequest(HttpMethod("GET")))
        closedConnection.close()
        expectConnTrue("closed response never advertises reuse", !closedResponse.isReusable)
        expectConnTrue("close then release discards", closedResponse.release() == Http1Release.Discarded)
        expectConnCount("closed once", closedFixture.terminal.closeCalls, 1)
        expectConnTrue("released connection is not reusable", !closedConnection.isReusable)

        let abortedFixture = ConnFixture("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
        let abortedConnection = HttpClientConnection(HttpOrigin.parse("http://example.test/d"),
            abortedFixture.duplex(), ownership: Http1ConnectionOwnership.Owned)
        let abortedResponse = abortedConnection.sendRequest(Http1ClientRequest(HttpMethod("GET")))
        abortedConnection.discard()
        expectConnTrue("discarded response never advertises reuse", !abortedResponse.isReusable)
        expectConnTrue("discard then release discards", abortedResponse.release() == Http1Release.Discarded)
        expectConnCount("aborted once", abortedFixture.terminal.abortCalls, 1)
    }

    /* A second release of an already released response keeps its own contract. */
    @TestCase
    func aRepeatedReleaseStillReportsItsOwnState(): Unit {
        let fixture = ConnFixture("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
        let connection = HttpClientConnection(HttpOrigin.parse("http://example.test/e"),
            fixture.duplex(), ownership: Http1ConnectionOwnership.Owned)
        let response = connection.sendRequest(Http1ClientRequest(HttpMethod("GET")))
        expectConnTrue("first release reuses", response.release() == Http1Release.Reusable)
        var repeated = false
        try {
            let _ = response.release()
        } catch (_: IllegalStateException) {
            repeated = true
        }
        expectConnTrue("a repeated release is still refused", repeated)
        expectConnCount("the live connection was not terminated",
            fixture.terminal.abortCalls + fixture.terminal.closeCalls, 0)
    }

    @TestCase
    func readSizeValidationAndAllocationCannotLeakAnAssembledDuplex(): Unit {
        let fixture = ConnFixture("")
        let assembly = ConnQueuedAssembly([fixture.duplex()])
        let get = Http1ClientRequest(HttpMethod("GET"))
        expectConnThrows("nonpositive size", { => HttpClient(HttpRoute(assembly), readSize: 0).request("http://example.test/", get); () })
        expectConnCount("rejected before acquisition", assembly.assembleCalls, 0)
        let refused = try {
            HttpClient(HttpRoute(assembly), readSize: Int64.Max).request("http://example.test/", get)
            false
        } catch (_: OutOfMemoryError) { true }
        expectConnTrue("scratch allocation error propagated", refused)
        expectConnCount("legal size reached assembly", assembly.assembleCalls, 1)
        expectConnCount("orphaned connection aborted once", fixture.terminal.abortCalls, 1)
        expectConnCount("no request byte written", fixture.writer.length, 0)
    }

    @TestCase
    func foreignCloseLeavesTheLiveBodyAnswerableOnBothFacadesAndOwnershipModes(): Unit {
        let wrong = IOOptions(deadline: Some(ConnForeignClock().now()))
        for (owned in [false, true]) {
            let mode = if (owned) { Http1ConnectionOwnership.Owned } else { Http1ConnectionOwnership.Borrowed }
            let want: Int64 = if (owned) { 1 } else { 0 }
            let left = ConnFixture("HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\na")
            let client = HttpClientConnection(HttpOrigin.parse("http://example.test/"), left.duplex(), ownership: mode)
            let response = client.sendRequest(Http1ClientRequest(HttpMethod("GET")))
            expectConnThrows("foreign client close", { => client.close(options: wrong) })
            expectConnThrows("foreign response release", { => response.release(options: wrong); () })
            expectConnCount("rejected close/release performed no terminal action", left.terminal.closeCalls + left.terminal.abortCalls, 0)
            expectConnText("both rejected operations left the same readable response", readConnBody(response.body), "a")
            expectConnTrue("still eligible for normal release", response.release() == Http1Release.Reusable)
            client.close()
            expectConnTrue("only the actual client owner closed", left.terminal.closeCalls == want && left.terminal.abortCalls == 0)
            let right = ConnFixture("POST / HTTP/1.1\r\nHost: example.test\r\nContent-Length: 1\r\n\r\nb")
            let server = Http1ServerConnection(right.duplex(), ownership: mode)
            let request = server.nextRequest().getOrThrow()
            expectConnThrows("foreign server close", { => server.close(options: wrong) })
            expectConnCount("server kept its original terminal capability", right.terminal.closeCalls + right.terminal.abortCalls, 0)
            expectConnText("same pending request still reads", readConnBody(request.body), "b")
            expectConnTrue("same pending request can be answered", server.sendResponse(Http1ServerResponse(204)) == Http1Release.Reusable)
            server.close()
            expectConnTrue("only the actual server owner closed", right.terminal.closeCalls == want && right.terminal.abortCalls == 0)
        }
    }

    @TestCase
    func anOwnedTerminalErrorIsNotSwallowedOrReplaced(): Unit {
        let original = IOException(IOErrorKind.BrokenPipe, 0, nativeStatus: 51)
        let second = IOException(IOErrorKind.Other, 0, nativeStatus: 52)
        let outgoing = ConnRecordingWriter()
        let terminal = ConnRecordingTerminal(failure: Some(original))
        let server = Http1ServerConnection(HttpDuplex(ConnScriptedReader("GET / HTTP/1.1\r\nHost: example.test\r\nConnection: close\r\n\r\n"), outgoing, terminal), ownership: Http1ConnectionOwnership.Owned)
        let _ = server.nextRequest().getOrThrow()
        let closeError = expectConnFailure(IOErrorKind.BrokenPipe, "normal post-response close", { => server.sendResponse(Http1ServerResponse(204)); () })
        expectConnTrue("original terminal failure", refEq(closeError, original) && outgoing.length != 0)
        server.close()
        expectConnCount("terminal decision was made once", terminal.closeCalls, 1)

        let first = ConnRecordingTerminal(failure: Some(original))
        let replacement = ConnRecordingTerminal(failure: Some(second))
        let assembly = ConnQueuedAssembly([
            HttpDuplex(ConnScriptedReader("HTTP/1.1 204 No Content\r\n\r\n"), ConnRecordingWriter(), first),
            HttpDuplex(ConnScriptedReader(""), ConnRecordingWriter(), replacement)])
        let pool = HttpClient(HttpRoute(assembly))
        let get = Http1ClientRequest(HttpMethod("GET"))
        let _ = pool.request("http://example.test/a", get).release()
        let failed = expectConnFailure(IOErrorKind.BrokenPipe, "replace failed old connection", { => pool.request("http://other.example.test/b", get); () })
        expectConnTrue("cleanup cannot mask first failure", refEq(failed, original))
        expectConnTrue("both resources accounted exactly once", first.abortCalls == 1 && replacement.abortCalls == 1)
    }

    @TestCase
    func aFailedAbortWithholdsTheRetryablePrimaryOfAnUnfinishedExchange(): Unit {
        for (abortFails in [false, true]) {
            let primary = IOException(IOErrorKind.Other, 0, IOFailureReason.SocketReset, nativeStatus: 104)
            let secondary = IOException(IOErrorKind.Other, 0, nativeStatus: 9)
            let input = ConnScriptedReader("")
            input.failure = Some(primary)
            let writer = ConnRecordingWriter()
            let terminal = ConnRecordingTerminal(failure: if (abortFails) { Some(secondary) } else { None })
            let route = ConnQueuedAssembly([HttpDuplex(input, writer, terminal)])
            let client = HttpClient(HttpRoute(route))
            let request = { => client.request("http://example.test/events", Http1ClientRequest(HttpMethod("GET"))) }
            if (abortFails) {
                let failure = @AssertThrows[Http1ExchangeRetirementFailure](request())
                @Expect(refEq(failure.primary, primary))
                let abortFailure = @AssertThrows[IOException](failure.rethrowRetirement())
                @Expect(refEq(abortFailure, secondary))
            } else {
                let failure = @AssertThrows[IOException](request())
                @Expect(refEq(failure, primary))
            }
            if (abortFails) {
                let _ = @AssertThrows[HttpAssemblyException](request())
                @Expect(refEq(@AssertThrows[IOException](client.close()), secondary))
            } else { client.close() }
            @Expect(route.assembleCalls, 1)
            @Expect(terminal.abortCalls, 1)
            @Expect(terminal.closeCalls, 0)
            @Expect(writer.text(), "GET /events HTTP/1.1\r\nHost: example.test\r\n\r\n")
        }
    }

    @TestCase
    func poolCloseAndCompetingRequestsCannotSpendThePendingAssemblyReservation(): Unit {
        spawnScoped {
            let terminal = ConnHeldTerminal()
            let writer = ConnRecordingWriter()
            let assembly = ConnHeldAssembly(HttpDuplex(ConnScriptedReader(""), writer, terminal))
            let client = HttpClient(HttpRoute(assembly))
            let get = Http1ClientRequest(HttpMethod("GET"))
            let closeReturned = AtomicBool(false)
            let notificationFailure = IllegalArgumentException("stop observer failure after waking assembly")
            assembly.onStop = { =>
                let _ = @AssertThrows[IllegalStateException](client.close())
                throw notificationFailure
            }
            assembly.reenter = { => let _ = @AssertThrows[IllegalStateException](client.close()) }
            let pending = spawnScoped {
                @AssertThrows[HttpAssemblyException](client.request("http://example.test/first", get))
            }
            try {
                assembly.awaitBoundary(2)
                let _ = @AssertThrows[HttpAssemblyException](client.request("http://other.example.test/", get))
                @Expect(assembly.calls, 1)
                let closing = spawnScoped {
                    try { @AssertThrows[IllegalArgumentException](client.close()) }
                    finally { closeReturned.store(true) }
                }
                assembly.awaitCancellation()
                @Expect(!closeReturned.load())
                let stopJoin = CancellationSource()
                stopJoin.cancel()
                let withdrawn = @AssertThrows[IOException](client.close(options: IOOptions(token: stopJoin.token)))
                @Expect(withdrawn.kind == IOErrorKind.Cancelled && withdrawn.transferred == 0)
                let timed = IOOptions(deadline: Some(client.clock.now() - Duration.second))
                let expired = @AssertThrows[IOException](client.close(options: timed))
                @Expect(expired.kind == IOErrorKind.TimedOut && expired.transferred == 0)
                @Expect(!closeReturned.load())
                assembly.resume()
                terminal.awaitBoundary(2)
                @Expect(!closeReturned.load() && writer.length == 0 && terminal.abortCalls == 1)
                terminal.resume()
                let failure = pending.await()
                @Expect(failure.code == HttpAssemblyErrorCode.MessageFailed)
                @Expect(refEq(closing.await(), notificationFailure))
                @Expect(closeReturned.load() && terminal.isClosed())
                @Expect(terminal.closeCalls, 0)
                let _ = @AssertThrows[HttpAssemblyException](client.request("http://example.test/last", get))
                @Expect(assembly.calls, 1)
            } finally { assembly.resume(); terminal.resume() }
        }.await()
    }

    @TestCase
    func poolCloseArbitratesPublicationBeforeItTouchesTheConnection(): Unit {
        spawnScoped {
            let fixture = ConnFixture("HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\nx")
            let route = ConnQueuedAssembly([fixture.duplex()])
            let client = HttpClient(HttpRoute(route))
            let removing = ConnReturnGate()
            let delivery = ConnReturnGate()
            removing.arm(); delivery.arm()
            client.testPoolBoundary({ at =>
                if (at == "deliver") { let _ = delivery.hold({ => 0 }) }
                if (at == "close") { let _ = removing.hold({ => 0 }) }
            })
            let request = spawnScoped {
                @AssertThrows[HttpAssemblyException](client.request("http://example.test/", Http1ClientRequest(HttpMethod("GET"))))
            }
            try {
                delivery.awaitBoundary(2)
                let closing = spawnScoped { client.close() }
                removing.awaitBoundary(2)
                @Expect(fixture.terminal.closeCalls + fixture.terminal.abortCalls, 0)
                delivery.resume()
                @Expect(request.await().code == HttpAssemblyErrorCode.MessageFailed)
                @Expect(fixture.terminal.abortCalls, 1)
                removing.resume()
                closing.await()
                @Expect(fixture.terminal.closeCalls, 0)
                @Expect(fixture.writer.text(), "GET / HTTP/1.1\r\nHost: example.test\r\n\r\n")
            } finally { delivery.resume(); removing.resume() }
        }.await()
    }

    @TestCase
    func finishedBodyIsNotReusableWhenPoolClosedBeforeLeaseWasReturned(): Unit {
        spawnScoped {
            let fixture = ConnFixture("HTTP/1.1 204 No Content\r\n\r\n")
            let client = HttpClient(HttpRoute(ConnQueuedAssembly([fixture.duplex()])))
            let closing = ConnReturnGate()
            let returning = ConnReturnGate()
            closing.arm(); returning.arm()
            client.testPoolBoundary({ at =>
                if (at == "return") { let _ = returning.hold({ => 0 }) }
                if (at == "close") { let _ = closing.hold({ => 0 }) }
            })
            let response = client.request("http://example.test/", Http1ClientRequest(HttpMethod("GET")))
            let release = spawnScoped { response.release() }
            try {
                returning.awaitBoundary(2)
                let closed = spawnScoped { client.close() }
                closing.awaitBoundary(2)
                @Expect(fixture.terminal.closeCalls + fixture.terminal.abortCalls, 0)
                returning.resume()
                @Expect(release.await() == Http1Release.Discarded)
                closing.resume()
                closed.await()
                @Expect(fixture.terminal.closeCalls, 1)
                @Expect(fixture.terminal.abortCalls, 0)
            } finally { returning.resume(); closing.resume() }
        }.await()
    }

    @TestCase
    func stoppingDuringReplacementRetiresBothChargesWithoutSendingOnTheCandidate(): Unit {
        spawnScoped {
            let old = ConnHeldTerminal()
            let fresh = ConnRecordingTerminal()
            let candidate = ConnRecordingWriter()
            let input = "HTTP/1.1 204 No Content\r\n\r\n"
            let route = ConnQueuedAssembly([
                HttpDuplex(ConnScriptedReader(input), ConnRecordingWriter(), old),
                HttpDuplex(ConnScriptedReader(input), candidate, fresh)])
            let client = HttpClient(HttpRoute(route))
            let get = Http1ClientRequest(HttpMethod("GET"))
            let stopped = CancellationSource()
            @Expect(client.request("http://example.test/", get).release() == Http1Release.Reusable)
            let replacing = spawnScoped {
                @AssertThrows[IOException](client.request("http://other.example.test/", get,
                    options: IOOptions(token: stopped.token)))
            }
            try {
                old.awaitBoundary(2)
                @Expect(!old.isClosed() && !fresh.isClosed() && candidate.length == 0)
                let _ = @AssertThrows[HttpAssemblyException](client.request("http://example.test/", get))
                @Expect(route.assembleCalls, 2)
                stopped.cancel()
                old.resume()
                let failure = replacing.await()
                @Expect(failure.kind == IOErrorKind.Cancelled && failure.transferred == 0)
                @Expect(old.isClosed() && fresh.isClosed() && candidate.length == 0)
                @Expect(old.abortCalls == 1 && fresh.abortCalls == 1)
                client.close()
            } finally { old.resume() }
        }.await()
    }

    @TestCase
    func logicalCloseDoesNotProveTransportRetirementAndAStopOnlyWithdrawsTheJoiner(): Unit {
        spawnScoped {
            for (owned in [false, true]) {
                let terminal = ConnHeldTerminal()
                let reader = ConnScriptedReader("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                let connection = HttpClientConnection(HttpOrigin.parse("http://example.test"),
                    HttpDuplex(reader, ConnRecordingWriter(), terminal),
                    ownership: if (owned) { Http1ConnectionOwnership.Owned } else { Http1ConnectionOwnership.Borrowed })
                if (owned) {
                    terminal.reenter = { => let _ = @AssertThrows[IllegalStateException](connection.discard()) }
                }
                let response = connection.sendRequest(Http1ClientRequest(HttpMethod("GET")))
                let stopped = CancellationSource()
                let closing = spawnScoped { response.release() }
                try {
                    if (owned) {
                        terminal.awaitBoundary(2)
                        @Expect(connection.isUnusable && connection.transportRetirement.isRetiring())
                        @Expect(!terminal.isClosed() && terminal.closeCalls == 1)
                        stopped.cancel()
                        let refused = @AssertThrows[IOException](connection.discard(options: IOOptions(token: stopped.token)))
                        @Expect(refused.kind == IOErrorKind.Cancelled && refused.transferred == 0)
                        @Expect(terminal.abortCalls, 0)
                        @Expect(connection.transportRetirement.isRetiring())
                    }
                    terminal.resume()
                    @Expect(closing.await() == Http1Release.Discarded)
                    if (owned) { @Expect(connection.transportRetirement.isRetired() && terminal.isClosed()) }
                    else {
                        if (let Http1TransportEnd.BorrowReturned <- connection.transportRetirement) {
                            @Expect(!terminal.isClosed())
                        } else { @Fail("borrowed release claimed an owned transport") }
                    }
                    connection.discard()
                    @Expect(terminal.closeCalls, if (owned) { 1 } else { 0 })
                    @Expect(terminal.abortCalls, 0)
                } finally { terminal.resume() }
            }
        }.await()
    }

    @TestCase
    func closeFailureDoesNotEraseEitherFallbackRetirementFate(): Unit {
        for (abortFails in [false, true]) {
            let closeFailure = IOException(IOErrorKind.Other, 0, nativeStatus: 7)
            let abortFailure = IllegalStateException("could not prove fallback abort")
            let terminal = ConnHeldTerminal(closeResult: { => throw closeFailure }, abortResult: { =>
                if (abortFails) { throw abortFailure }
            })
            terminal.resume()
            let connection = HttpClientConnection(HttpOrigin.parse("http://example.test"),
                HttpDuplex(ConnScriptedReader(""), ConnRecordingWriter(), terminal))
            @Expect(refEq(@AssertThrows[IOException](connection.close()), closeFailure))
            if (abortFails) {
                match (connection.transportRetirement) {
                    case Http1TransportEnd.Unconfirmed(Some(raise)) =>
                        @Expect(refEq(@AssertThrows[IllegalStateException](raise()), abortFailure))
                    case _ => @Fail("failed fallback incorrectly proved physical retirement")
                }
            } else { @Expect(connection.transportRetirement.isRetired()) }
            connection.close()
            @Expect(terminal.closeCalls, 1)
            @Expect(terminal.abortCalls, 1)
        }
    }

    @TestCase
    func framingAndUndeliveredScratchNeverIncreaseOutboundPayloadProgress(): Unit {
        let origin = HttpOrigin.parse("http://example.test/")
        let get = Http1ClientRequest(HttpMethod("GET"))
        let headReader = ConnScratchFailure()
        let head = HttpClientConnection(origin, HttpDuplex(headReader, ConnRecordingWriter(), ConnRecordingTerminal()))
        let fromHead = expectConnFailure(IOErrorKind.BrokenPipe, "head read", { => head.sendRequest(get); () })
        expectConnTrue("header scratch is not payload", fromHead.transferred == 0 && fromHead.nativeStatus == 54 &&
            fromHead.causes.size == 1 && refEq(fromHead.causes[0], headReader.lower))
        let stalled = ConnRecordingWriter(perCallLimit: 2, stallAfter: 1)
        let writing = HttpClientConnection(origin, HttpDuplex(ConnScriptedReader(""), stalled, ConnRecordingTerminal()))
        let zero = expectConnFailure(IOErrorKind.WriteZero, "short head then zero", { => writing.sendRequest(get); () })
        expectConnTrue("two real wire bytes but no body", stalled.length == 2 && zero.transferred == 0)
        for (chunked in [false, true]) {
            let source = ConnScratchFailure(prefix: true)
            let recording = ConnRecordingWriter()
            let sending = HttpClientConnection(origin, HttpDuplex(ConnScriptedReader(""), recording, ConnRecordingTerminal()))
            let length = if (chunked) { None<Int64> } else { Some(3i64) }
            let body = Http1MessageBody(length, { => source })
            let error = expectConnFailure(IOErrorKind.BrokenPipe, "request-body source", { =>
                sending.sendRequest(Http1ClientRequest(HttpMethod("POST"), body: Some(body))); ()
            })
            expectConnTrue("only a reached the transport", recording.text().endsWith(if (chunked) { "\r\n\r\n1\r\na\r\n" } else { "\r\n\r\na" }))
            expectConnTrue("two unsuccessful staging bytes stay in the cause", error.transferred == 1 && error.nativeStatus == 54 &&
                error.causes.size == 1 && refEq(error.causes[0], source.lower) && source.lower.transferred == 2)
        }
    }

    @TestCase
    func partiallyDeliveredChunkRequiresDiscardEvenAfterDecoderSawTheTerminator(): Unit {
        let fixture = ConnFixture("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n")
        let client = HttpClientConnection(HttpOrigin.parse("http://example.test/"), fixture.duplex())
        let response = client.sendRequest(Http1ClientRequest(HttpMethod("GET")))
        let one = Array<Byte>(1, repeat: 0)
        expectConnTrue("only the first byte was delivered", response.body.read(one) == 1 && one[0] == b'a')
        expectConnTrue("neither facade promises reuse", !response.body.isComplete && !response.isReusable)
        expectConnTrue("early release discards", response.release() == Http1Release.Discarded && fixture.terminal.abortCalls == 1)
        let stale = expectConnFailure(IOErrorKind.Closed, "stale decoded bytes", { => response.body.read(one); () })
        expectConnTrue("no post-release payload", stale.transferred == 0 && one[0] == b'a' && response.body.bodyBytesRead == 1)
    }

    @TestCase
    func ordinaryBodyOpenersCannotStartASecondExchangeOnTheirConnection(): Unit {
        let get = Http1ClientRequest(HttpMethod("GET"))
        let fixture = ConnFixture("HTTP/1.1 204 No Content\r\n\r\n")
        let client = HttpClientConnection(HttpOrigin.parse("http://example.test/"), fixture.duplex())
        let clientBody = Http1MessageBody(Some(0), { =>
            let _ = expectConnAssembly(HttpAssemblyErrorCode.MessageFailed, "client opener reentry", { => client.sendRequest(get); () })
            expectConnRunFailure("client opener cannot join itself", { => client.close() })
            ConnScriptedReader("")
        })
        let answer = client.sendRequest(Http1ClientRequest(HttpMethod("POST"), body: Some(clientBody)))
        expectConnTrue("outer request completed", answer.release() == Http1Release.Reusable)
        expectConnTrue("one request only", fixture.writer.text().startsWith("POST / HTTP/1.1\r\n") && !fixture.writer.text().contains("GET /"))
        client.close()
        let other = ConnFixture("GET / HTTP/1.1\r\nHost: example.test\r\n\r\n")
        let server = Http1ServerConnection(other.duplex())
        let _ = server.nextRequest().getOrThrow()
        let serverBody = Http1MessageBody(Some(1), { =>
            expectConnRunFailure("server opener reentry", { => server.sendResponse(Http1ServerResponse(204)); () })
            expectConnRunFailure("server opener cannot join itself", { => server.abort() })
            ConnScriptedReader("x")
        })
        let release = server.sendResponse(Http1ServerResponse(200, reason: "OK", body: Some(serverBody)))
        expectConnTrue("one valid final reply", release == Http1Release.Reusable)
        expectConnText("exact response", other.writer.text(), "HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\nx")
    }

    @TestCase
    func closingABorrowedRequestWaitsForOnlyItsOwnDirectRead(): Unit {
        spawnScoped {
            let (input, feeder) = pipeDirect(512)
            let transport = ConnHeldPipeReturn(input)
            let terminal = ConnRecordingTerminal()
            let server = Http1ServerConnection(HttpDuplex(transport, ConnRecordingWriter(), terminal))
            let bytes = Array<Byte>(1, repeat: 0x58)
            try {
                let head = ByteView("POST / HTTP/1.1\r\nHost: example.test\r\nContent-Length: 1\r\n\r\n")
                expectConnCount("real request head", feeder.write(head), head.size)
                let request = server.nextRequest().getOrThrow()
                transport.arm()
                let worker = spawnScoped { expectConnFailure(IOErrorKind.Cancelled, "lease cancelled the pending pipe read", { => request.body.read(bytes); () }) }
                transport.awaitBoundary(1)
                expectConnCount("live empty read consumes no slot", request.body.read([]), 0)
                let closer = spawnScoped { server.close(); expectConnTrue("returned before the Direct read was quiet", transport.quiet) }
                transport.awaitBoundary(2)
                transport.resume()
                closer.await()
                let stopped = worker.await()
                expectConnTrue("no caller byte moved", stopped.transferred == 0 && bytes[0] == 0x58 && request.body.bodyBytesRead == 0)
                let _ = expectConnFailure(IOErrorKind.Closed, "old request cannot use the returned borrow", { => request.body.read(bytes); () })
                let staleEmpty = expectConnFailure(IOErrorKind.Closed, "empty read still sees revoked lease", { => request.body.read([]); () })
                expectConnCount("revoked empty read does no work", staleEmpty.transferred, 0)
                expectConnTrue("HTTP never terminated the owner's transport", !input.isClosed() && terminal.closeCalls == 0 && terminal.abortCalls == 0)
                expectConnCount("owner can still write", feeder.write(ByteView("Z")), 1)
                expectConnTrue("owner got its actual byte", input.read(bytes) == 1 && bytes[0] == b'Z')
            } finally { transport.resume(); feeder.abort(); input.abort() }
        }.await()
    }

    @TestCase
    func outerHeadersAndPayloadWritesCannotOutliveBorrowedClose(): Unit {
        spawnScoped {
            for (mode in 0..4) {
                let (input, output) = pipeDirect(1)
                let terminal = ConnRecordingTerminal()
                let origin = HttpOrigin.parse("http://example.test/")
                let get = Http1ClientRequest(HttpMethod("GET"))
                let one = Array<Byte>(1, repeat: 0)
                try {
                    if (mode < 2) {
                        let gate = ConnHeldPipeReturn(input)
                        let duplex = HttpDuplex(gate, ConnRecordingWriter(), terminal)
                        if (mode == 0) {
                            let server = Http1ServerConnection(duplex)
                            checkBorrowedStop(gate, { => server.nextRequest(); () }, { => server.close() })
                        } else {
                            let client = HttpClientConnection(origin, duplex, ownership: Http1ConnectionOwnership.Borrowed)
                            checkBorrowedStop(gate, { => client.sendRequest(get); () }, { => client.discard() })
                        }
                    } else {
                        expectConnCount("backpressure consumes the single pipe slot", output.write(ByteView("!")), 1)
                        let gate = ConnHeldPayloadWrite(output)
                        let reader = ConnScriptedReader("GET / HTTP/1.1\r\nHost: example.test\r\n\r\n")
                        let duplex = HttpDuplex(reader, gate, terminal)
                        let payload = Http1MessageBody(Some(1), { => ConnScriptedReader("x") })
                        if (mode == 2) {
                            let client = HttpClientConnection(origin, duplex, ownership: Http1ConnectionOwnership.Borrowed)
                            checkBorrowedStop(gate, { => client.sendRequest(Http1ClientRequest(HttpMethod("POST"), body: Some(payload))); () }, { => client.close() })
                        } else {
                            let server = Http1ServerConnection(duplex)
                            let _ = server.nextRequest().getOrThrow()
                            checkBorrowedStop(gate, { => server.sendResponse(Http1ServerResponse(200, body: Some(payload))); () }, { => server.abort() })
                        }
                        expectConnTrue("cancelled HTTP writer did not replace queue content", input.read(one) == 1 && one[0] == b'!')
                    }
                    expectConnTrue("HTTP never terminated either borrowed endpoint", terminal.abortCalls + terminal.closeCalls == 0 && !input.isClosed() && !output.isClosed())
                    expectConnTrue("original owner can write and read a new byte", output.write(ByteView("Z")) == 1 && input.read(one) == 1 && one[0] == b'Z')
                } finally { output.abort(); input.abort() }
            }
        }.await()
    }

    @TestCase
    func aResponseOpenerReadingTheRequestMustReceiveBothStopsBeforeJoin(): Unit {
        spawnScoped {
            let (input, output) = pipeDirect(512)
            let gate = ConnHeldPipeReturn(input)
            let terminal = ConnRecordingTerminal()
            let replies = ConnRecordingWriter()
            let server = Http1ServerConnection(HttpDuplex(gate, replies, terminal))
            let one = Array<Byte>(1, repeat: b'?')
            try {
                let head = ByteView("POST / HTTP/1.1\r\nHost: example.test\r\nContent-Length: 1\r\n\r\n")
                expectConnCount("real request header", output.write(head), head.size)
                let request = server.nextRequest().getOrThrow()
                let descriptor = Http1MessageBody(Some(1), { =>
                    request.body.read(one)
                    ConnScriptedReader("x")
                })
                checkBorrowedStop(gate, { => server.sendResponse(Http1ServerResponse(200, body: Some(descriptor))); () }, { => server.close() })
                expectConnTrue("nested default-token read delivered nothing", request.body.bodyBytesRead == 0 && one[0] == b'?' && replies.length == 0)
                expectConnTrue("neither borrowed endpoint terminated", terminal.abortCalls + terminal.closeCalls == 0 && !input.isClosed() && !output.isClosed())
                expectConnTrue("owner uses the same pipe", output.write(ByteView("Z")) == 1 && input.read(one) == 1 && one[0] == b'Z')
            } finally { gate.resume(); output.abort(); input.abort() }
        }.await()
    }

    @TestCase
    func inheritedClosedPrecedesPrefetchDialAndReuseWithoutCancellingPublicToken(): Unit {
        spawnScoped {
            let b = Http1BodyReader(Http1BodyFraming.ContentLength(1), ConnScriptedReader(""), prefetched: ByteView("A"))
            let fixture = ConnFixture("HTTP/1.1 204 No Content\r\n\r\n")
            let reusable = HttpClientConnection(HttpOrigin.parse("http://example.test/"), fixture.duplex()).sendRequest(Http1ClientRequest(HttpMethod("GET")))
            let assembly = ConnQueuedAssembly([])
            let client = HttpClient(HttpRoute(assembly))
            let forward = ConnScopedForward({ destination, child =>
                let refusal = expectConnFailure(IOErrorKind.Closed, "original parent before dial", { =>
                    client.request("http://example.test/", Http1ClientRequest(HttpMethod("GET")), options: child); ()
                })
                expectConnCount("no payload on preflight stop", refusal.transferred, 0)
                expectConnTrue("latched parent forbids pooling", reusable.release(options: child) == Http1Release.Discarded)
                b.read(destination, options: child)
            })
            let wrapper = DirectBufferedReader(forward, capacity: 1, leaveOpen: true)
            let buffer = Array<Byte>(1, repeat: b'?')
            let worker = spawnScoped { expectConnFailure(IOErrorKind.Closed, "latched parent at the buffered HTTP body", { => wrapper.read(buffer); () }) }
            let child = forward.optionsSeen()
            let close = spawnScoped { wrapper.close() }
            try {
                var observed = false
                for (_ in 0..2000) { if (child.inheritedKind() == IOErrorKind.Closed.statusCode) { observed = true; break }; sleep(Duration.millisecond) }
                expectConnTrue("real wrapper stopped independently of the caller token", observed && !child.token.isCancellationRequested)
            } finally { forward.resume() }
            expectConnCount("wrapper reported zero progress", worker.await().transferred, 0)
            close.await()
            expectConnTrue("no dial and no payload consumed", assembly.assembleCalls == 0 && b.bodyBytesRead == 0 && buffer[0] == b'?')
            expectConnTrue("live later call can still consume the same byte", b.read(buffer) == 1 && buffer[0] == b'A')
            expectConnCount("completed stopped response closed its owned handle", fixture.terminal.closeCalls, 1)
        }.await()
    }

    @TestCase
    func aSecondClockSampleFailureSettlesTheReleasedMessageForEitherOwnership(): Unit {
        let exception = IllegalStateException("clock stopped producing observations")
        let fatal = try {
            let size = Array<Byte>(Int64.Max, repeat: 0).size
            throw IllegalStateException("Expected allocator failure, got ${size}")
        } catch (error: OutOfMemoryError) { error }
        for (owned in [false, true]) {
            for (asError in [false, true]) {
                let clock = ConnThrowingClock({ => if (asError) { throw fatal } else { throw exception } })
                let terminal = ConnRecordingTerminal(failure: Some(IOException(IOErrorKind.Other, 0)))
                let origin = HttpOrigin.parse("http://example.test/")
                let reader = ConnReadClock(ConnScriptedReader("HTTP/1.1 204 No Content\r\n\r\n"), clock)
                let mode = if (owned) { Http1ConnectionOwnership.Owned } else { Http1ConnectionOwnership.Borrowed }
                let client = HttpClientConnection(origin, HttpDuplex(reader, ConnRecordingWriter(), terminal), ownership: mode)
                let response = client.sendRequest(Http1ClientRequest(HttpMethod("GET")))
                let opts = IOOptions(deadline: Some(SystemClock().now() + Duration.second * 5))
                clock.arm()
                let preserved = try { response.release(options: opts); false }
                    catch (error: Exception) { !asError && refEq(error, exception) }
                    catch (error: Error) { asError && refEq(error, fatal) }
                expectConnTrue("preserved clock failure identity despite failing abort", preserved)
                expectConnTrue("released connection is neither busy nor reusable", client.isUnusable && !client.isBusy && !response.isReusable)
                expectConnCount("ownership determines exactly one abort or none", terminal.abortCalls, if (owned) { 1 } else { 0 })
                client.close()
                expectConnCount("no duplicate terminal call", terminal.closeCalls, 0)
            }
        }
    }

    @TestCase
    func informationalMessagesDoNotTakeOrFinishTheRequest(): Unit {
        spawnScoped {
            let (input, peer) = pipeDirect(512)
            let output = ConnRecordingWriter()
            let terminal = ConnRecordingTerminal()
            let server = Http1ServerConnection(HttpDuplex(input, output, terminal))
            try {
                let head = ByteView("POST / HTTP/1.1\r\nHost: example.test\r\nExpect: 100-continue\r\nContent-Length: 1\r\n\r\n")
                let _ = peer.write(head)
                let request = server.nextRequest().getOrThrow()
                let _ = expectConnAssembly(HttpAssemblyErrorCode.UnsupportedUpgrade, "no 101 handoff", { => server.sendInformational(Http1ServerResponse(101)) })
                expectConnThrows("a final status is not provisional", { => server.sendInformational(Http1ServerResponse(204)) })
                let _ = expectConnAssembly(HttpAssemblyErrorCode.BodyNotAllowed, "interim cannot carry an entity", { =>
                    server.sendInformational(Http1ServerResponse(103, body: Some(Http1MessageBody.bytes(ByteView("x")))))
                })
                expectConnCount("rejections wrote nothing", output.length, 0)
                server.sendInformational(Http1ServerResponse(100, reason: "Continue"))
                expectConnText("peer may send the body now", output.text(), "HTTP/1.1 100 Continue\r\n\r\n")
                expectConnCount("peer held its request body until Continue", peer.write(ByteView("a")), 1)
                server.sendInformational(Http1ServerResponse(103, reason: "Early Hints"))
                expectConnRunFailure("interim retained current request", { => server.nextRequest(); () })
                expectConnText("request body lease remained usable", readConnBody(request.body), "a")
                expectConnTrue("only final status releases", server.sendResponse(Http1ServerResponse(200, reason: "OK")) == Http1Release.Reusable)
                expectConnText("two non-final heads and one final head", output.text(),
                    "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 103 Early Hints\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
                expectConnTrue("borrowed transport remains open", terminal.closeCalls + terminal.abortCalls == 0 && !input.isClosed())
            } finally { peer.abort(); input.abort() }
        }.await()
    }
}

/* Wirestack src/http/redirect_test.cj, d496a242 (Apache-2.0): exercise the
 * redirected bytes, release and route on the target's actual HTTP client. */
@When[test]
@Test
class HttpRedirectDriverTest {
    @TestCase
    func sameOriginReusesOnlyIfTheDrainProvedTheBoundary(): Unit {
        let done = "HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\nx"
        for ((framing, data, limit, reuse) in [
            ("Content-Length: 100", "b" * 100, 100, true),
            ("Content-Length: 101", "b" * 101, 100, false),
            ("Transfer-Encoding: chunked", "64\r\n" + "b" * 100 + "\r\n0\r\n\r\n", 100, false),
            ("Content-Length: 1", "b", 0, false)]) {
            let head = "HTTP/1.1 307 Move\r\nLocation: ../two\r\n${framing}\r\n\r\n"
            let first = ConnFixture(head + data + done, maxPerRead: 1)
            let second = ConnFixture(done)
            let assembly = ConnQueuedAssembly([first.duplex(), second.duplex()])
            let client = HttpClient(HttpRoute(assembly), readSize: 1)
            let r = client.requestFollowingRedirects("http://example.test/a/one", Http1ClientRequest(HttpMethod("GET")),
                policy: HttpRedirectPolicy(maximumDrainBytes: limit))
            @Expect(readConnBody(r.body), "x")
            @Expect(r.release() == Http1Release.Reusable)
            @Expect(assembly.assembleCalls, if (reuse) { 1 } else { 2 })
            @Expect(first.terminal.abortCalls, if (reuse) { 0 } else { 1 })
            if (limit == 0) { @Expect(first.reader.readCalls, head.size) }
            @Expect((if (reuse) { first } else { second }).writer.text().contains("GET /two HTTP/1.1"))
            client.close()
        }
    }

    @TestCase
    func redirectRewritesPostAndOmitsCredentialsOnAnotherOrigin(): Unit {
        for (status in [301, 302, 303]) {
            let first = ConnFixture("HTTP/1.1 ${status} Move\r\nLocation: //other.test/p\r\nContent-Length: 0\r\n\r\n")
            let second = ConnFixture("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
            let assembly = ConnQueuedAssembly([first.duplex(), second.duplex()])
            let client = HttpClient(HttpRoute(assembly))
            let h = HttpHeaders.builder().add("Authorization", "a").add("Cookie", "c").add("Cookie2", "c2")
                .add("Proxy-Authorization", "p").add("Content-Type", "text/plain").add("Content-Language", "en")
                .add("Content-Location", "/one").add("Content-Digest", "digest-value").add("X-Keep", "k").build()
            let body = Http1MessageBody.bytes(ByteView([1, 2]))
            let r = client.requestFollowingRedirects("http://example.test/a",
                Http1ClientRequest(HttpMethod("POST"), headers: h, body: Some(body)))
            @Expect(r.head.status, 200)
            let _ = r.release()
            let wire = second.writer.text().toAsciiLower()
            @Expect(wire.startsWith("get /p http/1.1\r\n") && wire.contains("host: other.test\r\n"))
            @Expect(wire.contains("x-keep: k\r\n") && !wire.contains("authorization:") && !wire.contains("cookie"))
            @Expect(!wire.contains("content-type:") && !wire.contains("content-length:"))
            @Expect(!wire.contains("content-language:") && !wire.contains("content-location:") && !wire.contains("content-digest:"))
            client.close()
        }
    }

    @TestCase
    func preservingRedirectReopensReplayableBodyAndKeepsItsDescription(): Unit {
        for (status in [307, 308]) {
            let first = ConnFixture("HTTP/1.1 ${status} Move\r\nLocation: //other.test/next\r\nContent-Length: 0\r\n\r\n")
            let second = ConnFixture("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
            let client = HttpClient(HttpRoute(ConnQueuedAssembly([first.duplex(), second.duplex()])))
            let h = HttpHeaders.builder().add("Content-Language", "en").add("Content-Digest", "digest-value").build()
            let payload = "Payload\u{0}\r\n"
            let b = Http1MessageBody.bytes(ByteView(payload.toArray()), ownership: HttpBodyOwnership.Replayable)
            let r = client.requestFollowingRedirects("http://example.test/start",
                Http1ClientRequest(HttpMethod("PUT"), headers: h, body: Some(b)))
            @Expect(r.release() == Http1Release.Reusable)
            let wire = second.writer.text().toAsciiLower()
            @Expect(wire.startsWith("put /next http/1.1\r\n"))
            for (writer in [first.writer, second.writer]) {
                let parts = writer.text().split("\r\n\r\n")
                @Assert(parts.size, 2)
                @Expect(parts[1].toArray(), payload.toArray())
            }
            @Expect(wire.contains("content-language: en\r\n") && wire.contains("content-digest: digest-value\r\n"))
            client.close()
        }
    }

    @TestCase
    func plainRequestAndDisabledPolicyReturnTheStillReadableRedirect(): Unit {
        for (follow in [true, false]) {
            let f = ConnFixture("HTTP/1.1 302 Move\r\nLocation: /next\r\nContent-Length: 4\r\n\r\nbody")
            let assembly = ConnQueuedAssembly([f.duplex()])
            let client = HttpClient(HttpRoute(assembly))
            let request = Http1ClientRequest(HttpMethod("GET"))
            let r = if (follow) {
                client.requestFollowingRedirects("http://example.test/a", request, policy: HttpRedirectPolicy(followRedirects: false))
            } else { client.request("http://example.test/a", request) }
            @Expect(r.head.status, 302)
            @Expect(readConnBody(r.body), "body")
            @Expect(r.release() == Http1Release.Reusable && assembly.assembleCalls == 1)
            client.close()
        }
    }

    @TestCase
    func invalidLocationAndOneShotReplayNeverReachTheNextHop(): Unit {
        for (field in ["Location: http://h:/p", "Location: //[::1]:/p", "Location: /a\r\nLocation: /b",
            "Location: http://name@example.test/", "Location: /p#fragment", "Location: file:///tmp"]) {
            let f = ConnFixture("HTTP/1.1 302 Move\r\n${field}\r\nContent-Length: 0\r\n\r\n")
            let assembly = ConnQueuedAssembly([f.duplex()])
            let client = HttpClient(HttpRoute(assembly))
            let err = @AssertThrows[HttpRedirectException](client.requestFollowingRedirects("http://example.test/",
                Http1ClientRequest(HttpMethod("GET"))))
            @Expect(match (err.code) { case InvalidLocation => true; case _ => false })
            @Expect(assembly.assembleCalls == 1 && f.terminal.abortCalls == 1)
            @Expect(f.writer.text(), "GET / HTTP/1.1\r\nHost: example.test\r\n\r\n")
        }
        for (status in [307, 308]) {
            let f = ConnFixture("HTTP/1.1 ${status} Move\r\nLocation: /p\r\nContent-Length: 0\r\n\r\n")
            let assembly = ConnQueuedAssembly([f.duplex()])
            let client = HttpClient(HttpRoute(assembly))
            let e = @AssertThrows[HttpRedirectException](client.requestFollowingRedirects("http://example.test/",
                Http1ClientRequest(HttpMethod("PUT"), body: Some(Http1MessageBody.bytes(ByteView([42]))))))
            @Expect(match (e.code) { case BodyNotReplayable => true; case _ => false })
            @Expect(f.terminal.abortCalls, 1)
            @Expect(assembly.assembleCalls, 1)
            @Expect(f.writer.text(), "PUT / HTTP/1.1\r\nHost: example.test\r\nContent-Length: 1\r\n\r\n*")
        }
    }

    @TestCase
    func drainFailureWinsOverFailedAbortAndReleaseFailureStopsFollowing(): Unit {
        let cleanup = IOException(IOErrorKind.Other, 0, nativeStatus: 73)
        for (short in [true, false]) {
            let f = ConnFixture("HTTP/1.1 302 Move\r\nConnection: close\r\nLocation: /new\r\nContent-Length: 1\r\n\r\n" +
                (if (short) { "" } else { "x" }))
            let term = ConnRecordingTerminal(failure: Some(cleanup))
            let assembly = ConnQueuedAssembly([HttpDuplex(f.reader, f.writer, term)])
            let client = HttpClient(HttpRoute(assembly))
            let e = @AssertThrows[IOException](client.requestFollowingRedirects("http://example.test/",
                Http1ClientRequest(HttpMethod("GET"))))
            if (short) { @Expect(e.kind == IOErrorKind.UnexpectedEof && term.abortCalls == 1) }
            else { @Expect(refEq(e, cleanup) && term.closeCalls == 1) }
            @Expect(assembly.assembleCalls, 1)
            @Expect(!f.writer.text().contains("GET /new"))
        }
    }
}
