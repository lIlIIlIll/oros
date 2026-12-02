package oros.http

import std.collection.ArrayList

/*
 * HTTP/1.1 body framing adapted from Wirestack `src/internal/http1/package.cj`
 * at commit d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-intake.md).
 *
 * Changed for Oros: the package is `oros.http`; the framing decision reads the
 * public `oros.http` model instead of an internal alias package, list splitting
 * keeps its byte offsets instead of copying each element into a fresh array,
 * and the error type keeps its own class. The accepted grammar is unchanged:
 * one bounded decimal Content-Length shared by all fields and list elements,
 * exactly one final `chunked` transfer coding, no coexistence, and no body
 * framing fields on responses that cannot carry a body. Framing decides only
 * how many body bytes follow; nothing here reads them or owns the connection.
 */

/* How the body of one HTTP/1.1 message is delimited. */
public enum Http1BodyFraming <: Equatable<Http1BodyFraming> {
    /* No body: absent framing fields on a request, or a bodyless response. */
    | Empty
    /* Exactly this many body bytes follow. */
    | ContentLength(Int64)
    /* Chunked transfer coding delimits the body. */
    | Chunked
    /* The body ends when the connection closes. */
    | CloseDelimited
    /* Bytes after a successful CONNECT are no longer HTTP/1.1 messages. */
    | Tunnel

    /* Payloads compare by value, so two ContentLength decisions are equal only for the same count. */
    public operator func ==(other: Http1BodyFraming): Bool {
        match ((this, other)) {
            case (Http1BodyFraming.Empty, Http1BodyFraming.Empty) => true
            case (Http1BodyFraming.Chunked, Http1BodyFraming.Chunked) => true
            case (Http1BodyFraming.CloseDelimited, Http1BodyFraming.CloseDelimited) => true
            case (Http1BodyFraming.Tunnel, Http1BodyFraming.Tunnel) => true
            case (Http1BodyFraming.ContentLength(first), Http1BodyFraming.ContentLength(second)) =>
                first == second
            case _ => false
        }
    }
}

/* Why a message's framing fields cannot delimit a body unambiguously. */
public enum Http1FramingErrorCode {
    /* Two Content-Length values disagree. */
    | ConflictingContentLength
    /* A Content-Length value is not one bounded decimal number. */
    | InvalidContentLength
    /* Content-Length and Transfer-Encoding both appear. */
    | ContentLengthWithTransferEncoding
    /* Transfer-Encoding is not exactly one final `chunked` coding. */
    | AmbiguousTransferEncoding
    /* A response that cannot carry a body still declared framing fields. */
    | ForbiddenBodyFraming
}

/* Raised when framing fields are ambiguous; `code` names the rejected shape. */
public class Http1FramingException <: Exception {
    public let code: Http1FramingErrorCode

    public init(code: Http1FramingErrorCode, message: String) {
        super(message)
        this.code = code
    }
}

/* Shared request framing decision used by both the parser and the serializer. */
public func resolveRequestFraming(headers: HttpHeaders): Http1BodyFraming {
    let contentLength = parseContentLength(headers)
    let chunked = parseTransferEncoding(headers)
    rejectContentLengthWithTransferEncoding(contentLength, chunked)
    if (chunked) { return Http1BodyFraming.Chunked }
    match (contentLength) {
        case Some(value) => if (value == 0) { Http1BodyFraming.Empty } else { Http1BodyFraming.ContentLength(value) }
        case None => Http1BodyFraming.Empty
    }
}

/* Shared response framing decision, including HEAD, CONNECT and bodyless statuses. */
public func resolveResponseFraming(
    headers: HttpHeaders,
    status: UInt16,
    requestMethod: HttpMethod
): Http1BodyFraming {
    if (status < 100 || status > 999) {
        throw IllegalArgumentException("HTTP response status must contain three digits")
    }
    let contentLength = parseContentLength(headers)
    let chunked = parseTransferEncoding(headers)
    rejectContentLengthWithTransferEncoding(contentLength, chunked)

    /* 1xx and 204 end at the head; framing fields would be unreadable. */
    if (status < 200 || status == 204) {
        if (contentLength.isSome() || chunked) { forbiddenBodyFraming() }
        return Http1BodyFraming.Empty
    }
    if (requestMethod.value == "CONNECT" && status >= 200 && status < 300) {
        if (contentLength.isSome() || chunked) { forbiddenBodyFraming() }
        return Http1BodyFraming.Tunnel
    }
    /* HEAD and 304 keep the framing fields but carry no body. */
    if (requestMethod.value == "HEAD" || status == 304) {
        return Http1BodyFraming.Empty
    }
    if (chunked) { return Http1BodyFraming.Chunked }
    match (contentLength) {
        case Some(value) => if (value == 0) { Http1BodyFraming.Empty } else { Http1BodyFraming.ContentLength(value) }
        case None => Http1BodyFraming.CloseDelimited
    }
}

private func rejectContentLengthWithTransferEncoding(contentLength: ?Int64, chunked: Bool): Unit {
    if (chunked && contentLength.isSome()) {
        throw Http1FramingException(
            Http1FramingErrorCode.ContentLengthWithTransferEncoding,
            "Content-Length and Transfer-Encoding cannot frame the same HTTP/1 message"
        )
    }
}

/*
 * Every Content-Length field is parsed as a comma-separated list, because a
 * proxy may join repeated fields into one line. All elements must agree; an
 * empty element is not a length.
 */
private func parseContentLength(headers: HttpHeaders): ?Int64 {
    var resolved: ?Int64 = None<Int64>
    for (field in headers.getAll("content-length")) {
        var start: Int64 = 0
        while (start <= field.size) {
            var end = start
            while (end < field.size && field[end] != 0x2C) { end++ }
            let value = parseDecimal(field, trimOwsStart(field, start, end), trimOwsEnd(field, start, end))
            if (let Some(existing) <- resolved) {
                if (existing != value) {
                    throw Http1FramingException(
                        Http1FramingErrorCode.ConflictingContentLength,
                        "HTTP/1 message contains conflicting Content-Length values"
                    )
                }
            } else {
                resolved = Some(value)
            }
            if (end == field.size) { break }
            start = end + 1
        }
    }
    resolved
}

/* True when the message is chunked; any other coding set is rejected. */
private func parseTransferEncoding(headers: HttpHeaders): Bool {
    let codings = ArrayList<String>()
    for (field in headers.getAll("transfer-encoding")) {
        var start: Int64 = 0
        while (start <= field.size) {
            var end = start
            while (end < field.size && field[end] != 0x2C) { end++ }
            let left = trimOwsStart(field, start, end)
            let right = trimOwsEnd(field, start, end)
            if (left == right) { ambiguousTransferEncoding() }
            codings.add(asciiSliceLower(field, left, right))
            if (end == field.size) { break }
            start = end + 1
        }
    }
    if (codings.isEmpty()) { return false }
    if (codings[codings.size - 1] != "chunked") { ambiguousTransferEncoding() }
    var chunkedCount: Int64 = 0
    for (coding in codings) {
        /* A coding other than chunked cannot be forwarded unread; reject it. */
        if (coding != "chunked") { ambiguousTransferEncoding() }
        chunkedCount++
    }
    if (chunkedCount != 1) { ambiguousTransferEncoding() }
    true
}

private func parseDecimal(text: String, start: Int64, end: Int64): Int64 {
    if (start >= end || end - start > 19) { invalidContentLength() }
    var value: Int64 = 0
    for (index in start..end) {
        let digit = text[index]
        if (digit < 0x30 || digit > 0x39) { invalidContentLength() }
        let numeric = Int64(digit - 0x30)
        if (value > (Int64.Max - numeric) / 10) { invalidContentLength() }
        value = value * 10 + numeric
    }
    value
}

private func invalidContentLength(): Nothing {
    throw Http1FramingException(
        Http1FramingErrorCode.InvalidContentLength,
        "HTTP/1 Content-Length must be one bounded non-negative decimal value"
    )
}

private func ambiguousTransferEncoding(): Nothing {
    throw Http1FramingException(
        Http1FramingErrorCode.AmbiguousTransferEncoding,
        "HTTP/1 Transfer-Encoding must be exactly one final chunked coding"
    )
}

private func forbiddenBodyFraming(): Nothing {
    throw Http1FramingException(
        Http1FramingErrorCode.ForbiddenBodyFraming,
        "HTTP/1 status or successful CONNECT forbids body framing fields"
    )
}

private func trimOwsStart(text: String, start: Int64, end: Int64): Int64 {
    var result = start
    while (result < end && (text[result] == 0x20 || text[result] == 0x09)) { result++ }
    result
}

private func trimOwsEnd(text: String, start: Int64, end: Int64): Int64 {
    var result = end
    while (result > start && (text[result - 1] == 0x20 || text[result - 1] == 0x09)) { result-- }
    result
}

/* Lower-cases one ASCII span for coding comparison without re-scanning it twice. */
private func asciiSliceLower(text: String, start: Int64, end: Int64): String {
    let out = Array<Byte>(end - start, repeat: 0)
    for (index in start..end) {
        let value = text[index]
        out[index - start] = if (value >= 0x41 && value <= 0x5A) { value + 32u8 } else { value }
    }
    String.fromUtf8(out)
}
