package oros.http

/*
 * Regression tests for the HTTP/1.1 head grammar and framing decision, adapted
 * from Wirestack `src/internal/http1/head_parser_test.cj` and
 * `src/internal/http1/package_test.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-intake.md).
 *
 * Changed for Oros: the package is `oros.http`; the framing cases of
 * `package_test.cj` are merged here because both files are one package and the
 * approved first batch carries a single test file; assertions use explicit
 * failure messages instead of `@Expect`; new cases cover a two-message pipeline,
 * `oros.url`-backed absolute-form and Host defaults, builder limits, and the
 * trailer/limit policy that the body codec relies on. Every upstream wire
 * fixture, error code and framing expectation is preserved.
 */

@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private func expectCount(what: String, actual: Int64, expected: Int64): Unit {
    if (actual != expected) { throw IllegalStateException("${what}: ${actual} != ${expected}") }
}

@When[test]
private func expectText(what: String, actual: String, expected: String): Unit {
    if (actual != expected) { throw IllegalStateException("${what}: \"${actual}\" != \"${expected}\"") }
}

@When[test]
private func expectBytes(what: String, actual: Array<Byte>, expected: String): Unit {
    let text = String.fromUtf8(actual)
    if (text != expected) { throw IllegalStateException("${what}: \"${text}\" != \"${expected}\"") }
}

@When[test]
private func expectTexts(what: String, actual: Array<String>, expected: Array<String>): Unit {
    if (actual.size != expected.size) {
        throw IllegalStateException("${what}: size ${actual.size} != ${expected.size}")
    }
    for (index in 0..expected.size) {
        if (actual[index] != expected[index]) {
            throw IllegalStateException("${what}[${index}]: \"${actual[index]}\" != \"${expected[index]}\"")
        }
    }
}

@When[test]
private func expectTrue(what: String, value: Bool): Unit {
    if (!value) { throw IllegalStateException(what) }
}

@When[test]
private func requireRequest(value: ?Http1ParsedRequestHead): Http1ParsedRequestHead {
    match (value) {
        case Some(result) => result
        case None => throw IllegalStateException("request head did not complete")
    }
}

@When[test]
private func requireResponse(value: ?Http1ParsedResponseHead): Http1ParsedResponseHead {
    match (value) {
        case Some(result) => result
        case None => throw IllegalStateException("response head did not complete")
    }
}

@When[test]
private func parseRequest(wire: String, limits!: HttpLimits = HttpLimits()): Http1ParsedRequestHead {
    requireRequest(Http1RequestHeadParser(limits: limits).feed(wire.toArray()))
}

@When[test]
private func headers(name: String, value: String): HttpHeaders {
    HttpHeaders.builder().add(name, value).build()
}

@When[test]
private func expectParseFailure(what: String, code: Http1ParseErrorCode, wire: String): Unit {
    try {
        let _ = Http1RequestHeadParser().feed(wire.toArray())
    } catch (error: Http1ParseException) {
        if (isParseCode(error.code, code)) { return }
        throw IllegalStateException("${what}: rejected with the wrong parse code")
    }
    throw IllegalStateException("${what}: a malformed head was accepted")
}

@When[test]
private func expectFramingFailure(what: String, code: Http1FramingErrorCode, action: () -> Http1BodyFraming): Unit {
    try {
        let _ = action()
    } catch (error: Http1FramingException) {
        if (isFramingCode(error.code, code)) { return }
        throw IllegalStateException("${what}: rejected with the wrong framing code")
    }
    throw IllegalStateException("${what}: ambiguous framing was accepted")
}

@When[test]
private func expectIllegalArgument(what: String, action: () -> Unit): Unit {
    try {
        action()
    } catch (_: IllegalArgumentException) {
        return
    }
    throw IllegalStateException("${what}: expected IllegalArgumentException")
}

@When[test]
private func contentLength(framing: Http1BodyFraming): Int64 {
    match (framing) {
        case Http1BodyFraming.ContentLength(value) => value
        case _ => -1
    }
}

@When[test]
private func isFraming(framing: Http1BodyFraming, expected: Http1BodyFraming): Bool {
    framing == expected
}

/* The upstream incremental case, split into one-byte feeding and a whole-feed remainder check. */
@When[test]
@Test
func requestParsesIncrementallyAndReturnsBodyRemainder(): Unit {
    let parser = Http1RequestHeadParser()
    let wire = "POST /upload?q=1 HTTP/1.1\r\nHost: Example.COM\r\nContent-Length: 4\r\nX-Multi: one\r\nX-Multi: two\r\n\r\nbody".toArray()
    var parsed: ?Http1ParsedRequestHead = None<Http1ParsedRequestHead>
    for (index in 0..wire.size) {
        let result = parser.feed([wire[index]])
        if (result.isSome()) {
            parsed = result
            break
        }
    }
    /* Byte-at-a-time feeding completes at the head boundary, so this feed had no tail. */
    let incremental = requireRequest(parsed)
    expectText("method", incremental.head.method.value, "POST")
    expectText("target", incremental.head.target, "/upload?q=1")
    expectTexts("repeated field", incremental.head.headers.getAll("x-multi"), ["one", "two"])
    expectCount("content length", contentLength(incremental.head.framing), 4)
    expectBytes("incremental remainder", incremental.remaining, "")

    /* The same bytes in one feed keep the body as the remainder, in order. */
    let whole = requireRequest(Http1RequestHeadParser().feed(wire))
    expectBytes("whole-feed remainder", whole.remaining, "body")
    expectText("spelled host", whole.head.headers.getFirst("host").getOrThrow(), "Example.COM")
}

/* A completed head leaves the next message untouched, byte for byte. */
@When[test]
@Test
func oneFeedRetainsPipelinedBytesAfterTheHead(): Unit {
    let wire = "GET / HTTP/1.1\r\nHost: example.com\r\n\r\nGET /b?q=2 HTTP/1.1\r\nHost: b.test\r\n\r\n".toArray()
    let first = requireRequest(Http1RequestHeadParser().feed(wire))
    expectText("first target", first.head.target, "/")
    let rest = first.remaining
    let second = requireRequest(Http1RequestHeadParser().feed(rest))
    expectText("pipelined target", second.head.target, "/b?q=2")
    expectText("pipelined host", second.head.headers.getFirst("host").getOrThrow(), "b.test")
    expectBytes("pipelined remainder", second.remaining, "")
}

/* `remaining` is an independent copy of the tail. */
@When[test]
@Test
func remainderOwnsItsBytes(): Unit {
    let result = requireRequest(Http1RequestHeadParser().feed(
        "GET / HTTP/1.1\r\nHost: example.com\r\n\r\nnext-message".toArray()
    ))
    expectBytes("first read", result.remaining, "next-message")
    let copy = result.remaining
    copy[0] = 0x58u8
    expectBytes("second read", result.remaining, "next-message")
}

@When[test]
@Test
func responseParsesStatusReasonHeadersAndFraming(): Unit {
    let parser = Http1ResponseHeadParser(HttpMethod("GET"))
    expectTrue("split head stays incomplete", parser.feed("HTTP/1.1 200 O".toArray()).isNone())
    let result = requireResponse(parser.feed(
        "K\r\nContent-Length: 5\r\nSet-Cookie: a=1\r\nSet-Cookie: b=2\r\n\r\nhello".toArray()
    ))
    expectCount("status", Int64(result.head.status), 200)
    expectText("reason", result.head.reason, "OK")
    expectTexts("repeated cookie", result.head.headers.getAll("set-cookie"), ["a=1", "b=2"])
    expectCount("content length", contentLength(result.head.framing), 5)
    expectBytes("response remainder", result.remaining, "hello")
    expectTrue("version", result.head.version == HttpVersion.Http11)
}

@When[test]
@Test
func acceptsOriginAbsoluteAuthorityAndAsteriskFormsOnlyWhereValid(): Unit {
    let absolute = parseRequest("GET HTTPS://example.com:443/a HTTP/1.1\r\nHost: example.com\r\n\r\n")
    expectText("absolute target", absolute.head.target, "HTTPS://example.com:443/a")
    expectCount("absolute framing", contentLength(absolute.head.framing), -1)

    let connect = parseRequest("CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n")
    expectText("authority target", connect.head.target, "example.com:443")

    let options = parseRequest("OPTIONS * HTTP/1.1\r\nHost: example.com\r\n\r\n")
    expectText("asterisk target", options.head.target, "*")

    /* The default port of the target scheme and the written Host port agree. */
    let defaulted = parseRequest("GET http://example.com/a HTTP/1.1\r\nHost: example.com:80\r\n\r\n")
    expectText("default-port target", defaulted.head.target, "http://example.com/a")

    let ipv6 = parseRequest("GET http://[::1]:8080/a HTTP/1.1\r\nHost: [::1]:8080\r\n\r\n")
    expectText("ipv6 target", ipv6.head.target, "http://[::1]:8080/a")
    let origin = parseRequest("GET //p/a%5Bb?u=x/y?z HTTP/1.1\r\nHost: example.test\r\n\r\n")
    expectText("double slash remains an origin-form path", origin.head.target, "//p/a%5Bb?u=x/y?z")
}

@When[test]
@Test
func rejectsBareLfObsFoldAndInvalidHeaderSyntax(): Unit {
    expectParseFailure("bare LF", Http1ParseErrorCode.InvalidLineEnding, "GET / HTTP/1.1\nHost: example.com\n\n")
    expectParseFailure(
        "obs-fold",
        Http1ParseErrorCode.ObsoleteLineFolding,
        "GET / HTTP/1.1\r\nHost: example.com\r\n folded\r\n\r\n"
    )
    expectParseFailure("space before colon", Http1ParseErrorCode.InvalidHeader, "GET / HTTP/1.1\r\nHost : example.com\r\n\r\n")
    expectParseFailure("leading colon", Http1ParseErrorCode.InvalidHeader, "GET / HTTP/1.1\r\nHost: example.com\r\n: x\r\n\r\n")
    expectParseFailure("control byte in value", Http1ParseErrorCode.InvalidHeader,
        "GET / HTTP/1.1\r\nHost: example.com\r\nX: a\u{0}b\r\n\r\n")
}

@When[test]
@Test
func requiresOneValidHostAndMatchingAbsoluteAuthority(): Unit {
    expectParseFailure("missing host", Http1ParseErrorCode.MissingOrDuplicateHost, "GET / HTTP/1.1\r\n\r\n")
    expectParseFailure(
        "duplicate host",
        Http1ParseErrorCode.MissingOrDuplicateHost,
        "GET / HTTP/1.1\r\nHost: a.test\r\nHost: a.test\r\n\r\n"
    )
    expectParseFailure(
        "absolute authority mismatch",
        Http1ParseErrorCode.MissingOrDuplicateHost,
        "GET https://a.test/ HTTP/1.1\r\nHost: b.test\r\n\r\n"
    )
    expectParseFailure(
        "absolute port mismatch",
        Http1ParseErrorCode.MissingOrDuplicateHost,
        "GET https://a.test:444/ HTTP/1.1\r\nHost: a.test\r\n\r\n"
    )
    expectParseFailure(
        "connect authority mismatch",
        Http1ParseErrorCode.MissingOrDuplicateHost,
        "CONNECT a.test:443 HTTP/1.1\r\nHost: b.test:443\r\n\r\n"
    )
    expectParseFailure(
        "connect host port mismatch",
        Http1ParseErrorCode.MissingOrDuplicateHost,
        "CONNECT a.test:443 HTTP/1.1\r\nHost: a.test:8443\r\n\r\n"
    )

    for (host in ["", "a.test:", "user@a.test", "a.test/path", "a..test", "-bad.test", "a.test:99999",
        "192.0.2.1.", "999.0.0.1", "123456789012345678901234.0.0.1"]) {
        expectParseFailure("host \"${host}\"", Http1ParseErrorCode.MissingOrDuplicateHost,
            "GET / HTTP/1.1\r\nHost: ${host}\r\n\r\n")
    }
}

@When[test]
@Test
func rejectsInvalidTargetVersionAndBoundViolations(): Unit {
    expectParseFailure("bad percent escape", Http1ParseErrorCode.InvalidRequestTarget,
        "GET /bad%zz HTTP/1.1\r\nHost: example.com\r\n\r\n")
    expectParseFailure("raw bracket in path", Http1ParseErrorCode.InvalidRequestTarget,
        "GET /a[ HTTP/1.1\r\nHost: example.test\r\n\r\n")
    expectParseFailure("asterisk on GET", Http1ParseErrorCode.InvalidRequestTarget, "GET * HTTP/1.1\r\nHost: example.com\r\n\r\n")
    expectParseFailure("relative origin form", Http1ParseErrorCode.InvalidRequestTarget,
        "GET a/b HTTP/1.1\r\nHost: example.com\r\n\r\n")
    expectParseFailure("fragment in target", Http1ParseErrorCode.InvalidRequestTarget,
        "GET /a#b HTTP/1.1\r\nHost: example.com\r\n\r\n")
    expectParseFailure("backslash in target", Http1ParseErrorCode.InvalidRequestTarget,
        "GET /a\\b HTTP/1.1\r\nHost: example.com\r\n\r\n")
    expectParseFailure("CONNECT without port", Http1ParseErrorCode.InvalidRequestTarget,
        "CONNECT a.test HTTP/1.1\r\nHost: a.test\r\n\r\n")
    expectParseFailure("CONNECT with path", Http1ParseErrorCode.InvalidRequestTarget,
        "CONNECT a.test:443/ HTTP/1.1\r\nHost: a.test:443\r\n\r\n")
    expectParseFailure("absolute target with userinfo", Http1ParseErrorCode.InvalidRequestTarget,
        "GET http://user@a.test/ HTTP/1.1\r\nHost: a.test\r\n\r\n")
    expectParseFailure("non-http absolute scheme", Http1ParseErrorCode.InvalidRequestTarget,
        "GET ftp://a.test/x HTTP/1.1\r\nHost: a.test\r\n\r\n")
    expectParseFailure("HTTP/1.0", Http1ParseErrorCode.InvalidVersion,
        "GET / HTTP/1.0\r\nHost: example.com\r\n\r\n")
    expectParseFailure("response version in request line", Http1ParseErrorCode.InvalidVersion,
        "GET / HTTP/2.0\r\nHost: example.com\r\n\r\n")

    try {
        let _ = Http1RequestHeadParser(limits: HttpLimits(maxHeaderLineBytes: 16))
            .feed("GET /this-is-too-long HTTP/1.1\r\nHost: a.test\r\n\r\n".toArray())
    } catch (error: Http1ParseException) {
        expectTrue("line bound", isParseCode(error.code, Http1ParseErrorCode.LineTooLong))
        return
    }
    throw IllegalStateException("a request line over the configured limit was accepted")
}

@When[test]
@Test
func completedParserCannotBeReused(): Unit {
    let parser = Http1RequestHeadParser()
    let _ = parser.feed("GET / HTTP/1.1\r\nHost: example.com\r\n\r\n".toArray())
    try {
        let _ = parser.feed(Array<Byte>())
    } catch (error: Http1ParseException) {
        expectTrue("completion latch", isParseCode(error.code, Http1ParseErrorCode.ParserAlreadyCompleted))
        return
    }
    throw IllegalStateException("a completed parser accepted another feed")
}

/* Framing: one shared request decision over empty, length and chunked messages. */
@When[test]
@Test
func requestUsesOneSharedEmptyLengthOrChunkedDecision(): Unit {
    expectTrue("no fields", isFraming(resolveRequestFraming(HttpHeaders()), Http1BodyFraming.Empty))
    expectCount("length", contentLength(resolveRequestFraming(headers("Content-Length", "42"))), 42)
    expectTrue("zero length", isFraming(resolveRequestFraming(headers("Content-Length", "0")), Http1BodyFraming.Empty))
    expectTrue("chunked", isFraming(resolveRequestFraming(headers("Transfer-Encoding", " chunked ")), Http1BodyFraming.Chunked))
}

@When[test]
@Test
func identicalContentLengthsAreAcceptedAcrossFieldsAndLists(): Unit {
    let values = HttpHeaders.builder()
        .add("Content-Length", "7")
        .add("content-length", "7, 7")
        .build()
    expectCount("merged repeated lengths", contentLength(resolveRequestFraming(values)), 7)
}

@When[test]
@Test
func conflictingOrInvalidContentLengthsAreRejected(): Unit {
    expectFramingFailure("conflicting fields", Http1FramingErrorCode.ConflictingContentLength) { =>
        resolveRequestFraming(HttpHeaders.builder().add("Content-Length", "5").add("Content-Length", "6").build())
    }
    expectFramingFailure("conflicting list", Http1FramingErrorCode.ConflictingContentLength) { =>
        resolveRequestFraming(headers("Content-Length", "5, 6"))
    }
    for (value in ["", "+1", "-1", "1x", "9223372036854775808", "1,"]) {
        expectFramingFailure("invalid length \"${value}\"", Http1FramingErrorCode.InvalidContentLength) { =>
            resolveRequestFraming(headers("Content-Length", value))
        }
    }
}

@When[test]
@Test
func contentLengthAndTransferEncodingNeverCoexist(): Unit {
    let values = HttpHeaders.builder()
        .add("Content-Length", "5")
        .add("Transfer-Encoding", "chunked")
        .build()
    expectFramingFailure("length plus chunked", Http1FramingErrorCode.ContentLengthWithTransferEncoding) { =>
        resolveRequestFraming(values)
    }
}

@When[test]
@Test
func ambiguousTransferEncodingIsRejected(): Unit {
    for (value in ["gzip", "chunked, gzip", "gzip, chunked", "chunked, chunked", ",chunked", " \t ", "chunked, \t ,chunked"]) {
        expectFramingFailure("coding \"${value}\"", Http1FramingErrorCode.AmbiguousTransferEncoding) { =>
            resolveRequestFraming(headers("Transfer-Encoding", value))
        }
    }
}

@When[test]
@Test
func responseHandlesHeadStatusesConnectAndCloseDelimiting(): Unit {
    expectTrue("HEAD", isFraming(resolveResponseFraming(headers("Content-Length", "99"), 200, HttpMethod("HEAD")),
        Http1BodyFraming.Empty))
    expectTrue("103", isFraming(resolveResponseFraming(HttpHeaders(), 103, HttpMethod("GET")), Http1BodyFraming.Empty))
    expectTrue("204", isFraming(resolveResponseFraming(HttpHeaders(), 204, HttpMethod("GET")), Http1BodyFraming.Empty))
    expectTrue("304", isFraming(resolveResponseFraming(HttpHeaders(), 304, HttpMethod("GET")), Http1BodyFraming.Empty))
    expectTrue("200 CONNECT", isFraming(resolveResponseFraming(HttpHeaders(), 200, HttpMethod("CONNECT")),
        Http1BodyFraming.Tunnel))
    expectTrue("204 CONNECT", isFraming(resolveResponseFraming(HttpHeaders(), 204, HttpMethod("CONNECT")),
        Http1BodyFraming.Tunnel))
    expectTrue("200 GET", isFraming(resolveResponseFraming(HttpHeaders(), 200, HttpMethod("GET")),
        Http1BodyFraming.CloseDelimited))
    expectCount("200 length", contentLength(resolveResponseFraming(headers("Content-Length", "8"), 200, HttpMethod("GET"))), 8)
}

@When[test]
@Test
func bodylessAndSuccessfulConnectResponsesRejectFramingFields(): Unit {
    expectFramingFailure("103 with length", Http1FramingErrorCode.ForbiddenBodyFraming) { =>
        resolveResponseFraming(headers("Content-Length", "1"), 103, HttpMethod("GET"))
    }
    expectFramingFailure("204 with chunked", Http1FramingErrorCode.ForbiddenBodyFraming) { =>
        resolveResponseFraming(headers("Transfer-Encoding", "chunked"), 204, HttpMethod("GET"))
    }
    expectFramingFailure("200 CONNECT with length", Http1FramingErrorCode.ForbiddenBodyFraming) { =>
        resolveResponseFraming(headers("Content-Length", "1"), 200, HttpMethod("CONNECT"))
    }
    expectFramingFailure("204 CONNECT with length", Http1FramingErrorCode.ForbiddenBodyFraming) { =>
        resolveResponseFraming(headers("Content-Length", "0"), 204, HttpMethod("CONNECT"))
    }
    expectIllegalArgument("status outside three digits") { =>
        let _ = resolveResponseFraming(HttpHeaders(), 1000, HttpMethod("GET"))
        ()
    }
}

/* Field limits keep their configured count, line and total bounds on the builder. */
@When[test]
@Test
func builderEnforcesConfiguredHeaderBoundsWithoutLosingAcceptedFields(): Unit {
    let builder = HttpHeaders.builder(limits: HttpLimits(maxHeaderCount: 2))
    let _ = builder.add("A", "1")
    expectIllegalArgument("count bound") { => builder.add("B", "2").add("C", "3"); () }
    expectCount("count bound kept accepted fields", builder.build().size, 2)

    let lineBounded = HttpHeaders.builder(limits: HttpLimits(maxHeaderLineBytes: 16, maxHeaderBytes: 64))
    expectIllegalArgument("line bound") { => lineBounded.add("X-Long-Name", "0123456789"); () }
    /* Two 15-byte fields pass the line bound but exceed a 20-byte total bound. */
    let totalBounded = HttpHeaders.builder(limits: HttpLimits(maxHeaderLineBytes: 16, maxHeaderBytes: 20))
    let _ = totalBounded.add("A", "0123456789")
    expectIllegalArgument("total bound") { => totalBounded.add("B", "0123456789"); () }

    expectIllegalArgument("line above total") { =>
        let _ = HttpLimits(maxHeaderLineBytes: 100, maxHeaderBytes: 50)
    }
    expectIllegalArgument("zero line") { =>
        let _ = HttpLimits(maxHeaderLineBytes: 0)
    }
    expectCount("zero body allowed", HttpLimits(maxBodyBytes: 0).maxBodyBytes, 0)
}

/* Trailer fields cannot carry routing or framing, and entries are owned copies. */
@When[test]
@Test
func trailersExcludeFramingAndHeadersOwnTheirEntries(): Unit {
    for (name in ["content-length", "Transfer-Encoding", "host", "connection", "trailer", "upgrade",
        "proxy-connection", "keep-alive"]) {
        expectIllegalArgument("trailer field ${name}") { =>
            let _ = HttpTrailer(headers: headers(name, "x"))
        }
    }
    let trailer = HttpTrailer(headers: headers("X-Checksum", "abc"))
    expectText("trailer value", trailer.headers.getFirst("x-checksum").getOrThrow(), "abc")

    let source = [HttpHeader("A", "1")]
    let owned = HttpHeaders(entries: source)
    source[0] = HttpHeader("A", "2")
    expectText("owned entry", owned.getFirst("a").getOrThrow(), "1")
    let entries = owned.entries
    entries[0] = HttpHeader("A", "3")
    expectText("entries copy", owned.getFirst("a").getOrThrow(), "1")
    expectTrue("contains is case-insensitive", owned.contains("a"))
}

@When[test]
private func isParseCode(left: Http1ParseErrorCode, right: Http1ParseErrorCode): Bool {
    match ((left, right)) {
        case (Http1ParseErrorCode.HeaderTooLarge, Http1ParseErrorCode.HeaderTooLarge) => true
        case (Http1ParseErrorCode.LineTooLong, Http1ParseErrorCode.LineTooLong) => true
        case (Http1ParseErrorCode.InvalidLineEnding, Http1ParseErrorCode.InvalidLineEnding) => true
        case (Http1ParseErrorCode.InvalidStartLine, Http1ParseErrorCode.InvalidStartLine) => true
        case (Http1ParseErrorCode.InvalidVersion, Http1ParseErrorCode.InvalidVersion) => true
        case (Http1ParseErrorCode.InvalidStatus, Http1ParseErrorCode.InvalidStatus) => true
        case (Http1ParseErrorCode.InvalidRequestTarget, Http1ParseErrorCode.InvalidRequestTarget) => true
        case (Http1ParseErrorCode.InvalidHeader, Http1ParseErrorCode.InvalidHeader) => true
        case (Http1ParseErrorCode.ObsoleteLineFolding, Http1ParseErrorCode.ObsoleteLineFolding) => true
        case (Http1ParseErrorCode.MissingOrDuplicateHost, Http1ParseErrorCode.MissingOrDuplicateHost) => true
        case (Http1ParseErrorCode.ParserAlreadyCompleted, Http1ParseErrorCode.ParserAlreadyCompleted) => true
        case _ => false
    }
}

@When[test]
private func isFramingCode(left: Http1FramingErrorCode, right: Http1FramingErrorCode): Bool {
    match ((left, right)) {
        case (Http1FramingErrorCode.ConflictingContentLength, Http1FramingErrorCode.ConflictingContentLength) => true
        case (Http1FramingErrorCode.InvalidContentLength, Http1FramingErrorCode.InvalidContentLength) => true
        case (Http1FramingErrorCode.ContentLengthWithTransferEncoding, Http1FramingErrorCode.ContentLengthWithTransferEncoding) => true
        case (Http1FramingErrorCode.AmbiguousTransferEncoding, Http1FramingErrorCode.AmbiguousTransferEncoding) => true
        case (Http1FramingErrorCode.ForbiddenBodyFraming, Http1FramingErrorCode.ForbiddenBodyFraming) => true
        case _ => false
    }
}
