package oros.http

import oros.text.asciiCaseEquals
import std.collection.ArrayList

/*
 * HTTP/1.1 message model adapted from Wirestack `src/http_model.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-intake.md).
 *
 * Changed for Oros: the package is `oros.http`; the HTTP/2 version member is
 * gone, so `HttpVersion` spells only the version this head grammar accepts;
 * token, field-value and collection bounds are checked by byte index instead of
 * materialising arrays, and `HttpHeadersBuilder` keeps running totals instead
 * of copying the whole collection on every added field. Field spelling,
 * insertion order, lookup and every configured limit are unchanged. Nothing
 * here owns a connection, a body or TLS state.
 */

/* An HTTP method token. Extension methods are ordinary tokens, so no enum closes the set. */
public struct HttpMethod <: Equatable<HttpMethod> & Hashable & ToString {
    public let value: String

    public init(value: String) {
        validateHttpToken(value, "HTTP method")
        this.value = value
    }

    public operator func ==(other: HttpMethod): Bool { value == other.value }

    public func hashCode(): Int64 { value.hashCode() }

    public func toString(): String { value }
}

/* The one wire version this head grammar accepts; HTTP/2 is not representable here. */
public enum HttpVersion <: Equatable<HttpVersion> {
    | Http11

    /* Total on the single member, so version equality needs no second variant. */
    public operator func ==(other: HttpVersion): Bool {
        match (other) {
            case HttpVersion.Http11 => true
        }
    }
}

/* Parser bounds shared by the request and response head paths. */
public class HttpLimits {
    public let maxHeaderLineBytes: Int64
    public let maxHeaderBytes: Int64
    public let maxHeaderCount: Int64
    public let maxChunkLineBytes: Int64
    public let maxTrailerBytes: Int64
    public let maxTrailerCount: Int64
    public let maxBodyBytes: Int64

    public init(
        maxHeaderLineBytes!: Int64 = 8192,
        maxHeaderBytes!: Int64 = 65536,
        maxHeaderCount!: Int64 = 100,
        maxChunkLineBytes!: Int64 = 8192,
        maxTrailerBytes!: Int64 = 16384,
        maxTrailerCount!: Int64 = 32,
        maxBodyBytes!: Int64 = 1073741824
    ) {
        if (maxHeaderLineBytes <= 0 || maxHeaderBytes <= 0 || maxHeaderCount <= 0 ||
            maxChunkLineBytes <= 0 || maxTrailerBytes <= 0 || maxTrailerCount <= 0 ||
            maxBodyBytes < 0) {
            throw IllegalArgumentException("HTTP limits must be positive (body may be zero)")
        }
        if (maxHeaderLineBytes > maxHeaderBytes) {
            throw IllegalArgumentException("header line limit cannot exceed total header limit")
        }
        this.maxHeaderLineBytes = maxHeaderLineBytes
        this.maxHeaderBytes = maxHeaderBytes
        this.maxHeaderCount = maxHeaderCount
        this.maxChunkLineBytes = maxChunkLineBytes
        this.maxTrailerBytes = maxTrailerBytes
        this.maxTrailerCount = maxTrailerCount
        this.maxBodyBytes = maxBodyBytes
    }
}

/* One ordered header field. Names retain spelling while lookup is ASCII-insensitive. */
public struct HttpHeader <: Equatable<HttpHeader> {
    public let name: String
    public let value: String

    public init(name: String, value: String) {
        validateHttpToken(name, "header name")
        validateHeaderValue(value)
        this.name = name
        this.value = value
    }

    public operator func ==(other: HttpHeader): Bool {
        name == other.name && value == other.value
    }
}

/* Immutable, insertion-ordered, multi-value HTTP headers. */
public class HttpHeaders {
    private let ownedEntries: Array<HttpHeader>

    public prop size: Int64 {
        get() { ownedEntries.size }
    }

    public prop entries: Array<HttpHeader> {
        get() { ownedEntries.clone() }
    }

    public init(entries!: Array<HttpHeader> = Array<HttpHeader>(), limits!: HttpLimits = HttpLimits()) {
        validateHeaderCollection(entries, limits)
        ownedEntries = entries.clone()
    }

    // HTTP/2 already enforced its negotiated limits. Do not reapply the
    // unrelated HTTP/1 parser defaults to an accepted head or trailer.
    init(fields: Http2HeaderList, regularStart!: Int64) {
        ownedEntries = Array<HttpHeader>(fields.size - regularStart, { i =>
            HttpHeader(fields.nameAt(i + regularStart), fields.valueAt(i + regularStart))
        })
    }

    func hasListToken(name: String, token: String): Bool {
        for (entry in ownedEntries) {
            if (asciiCaseEquals(entry.name, name) && listHasToken(entry.value, token)) { return true }
        }
        false
    }

    public func contains(name: String): Bool {
        validateHttpToken(name, "header name")
        for (entry in ownedEntries) {
            if (asciiCaseEquals(entry.name, name)) { return true }
        }
        false
    }

    public func getFirst(name: String): ?String {
        validateHttpToken(name, "header name")
        for (entry in ownedEntries) {
            if (asciiCaseEquals(entry.name, name)) { return Some(entry.value) }
        }
        None<String>
    }

    public func getAll(name: String): Array<String> {
        validateHttpToken(name, "header name")
        let values = ArrayList<String>()
        for (entry in ownedEntries) {
            if (asciiCaseEquals(entry.name, name)) { values.add(entry.value) }
        }
        values.toArray()
    }

    /** Whether the only Content-Type field has this case-insensitive media
     * type and syntactically valid parameters. A missing or duplicate field
     * is false; the two expected media tokens must be valid HTTP tokens. */
    public func hasMediaType(primary: String, subtype: String): Bool {
        validateHttpToken(primary, "media type")
        validateHttpToken(subtype, "media subtype")
        var media: ?String = None
        for (entry in ownedEntries) {
            if (asciiCaseEquals(entry.name, "Content-Type")) {
                if (media.isSome()) { return false }
                media = Some(entry.value)
            }
        }
        if (let Some(value) <- media) { return matchesHttpMediaType(value, primary, subtype) }
        false
    }

    public static func builder(limits!: HttpLimits = HttpLimits()): HttpHeadersBuilder {
        HttpHeadersBuilder(limits: limits)
    }
}

/*
 * Builds one immutable field collection. The running byte total is kept as
 * each field lands, so validation never copies the growing collection.
 */
public class HttpHeadersBuilder {
    private let limits: HttpLimits
    private var values = ArrayList<HttpHeader>()
    private var totalBytes: Int64 = 0

    public init(limits!: HttpLimits = HttpLimits()) { this.limits = limits }

    public func add(name: String, value: String): HttpHeadersBuilder {
        let candidate = HttpHeader(name, value)
        let lineBytes = headerWireSize(candidate)
        validateHeaderShape(values.size + 1, lineBytes, totalBytes + lineBytes, limits)
        values.add(candidate)
        totalBytes += lineBytes
        this
    }

    public func set(name: String, value: String): HttpHeadersBuilder {
        validateHttpToken(name, "header name")
        let replacement = HttpHeader(name, value)
        let replacementBytes = headerWireSize(replacement)
        let updated = ArrayList<HttpHeader>()
        var total: Int64 = 0
        var inserted = false
        for (entry in values) {
            if (asciiCaseEquals(entry.name, name)) {
                if (!inserted) {
                    updated.add(replacement)
                    total += replacementBytes
                    inserted = true
                }
            } else {
                updated.add(entry)
                total += headerWireSize(entry)
            }
        }
        if (!inserted) {
            updated.add(replacement)
            total += replacementBytes
        }
        validateHeaderShape(updated.size, replacementBytes, total, limits)
        values = updated
        totalBytes = total
        this
    }

    public func remove(name: String): HttpHeadersBuilder {
        validateHttpToken(name, "header name")
        let retained = ArrayList<HttpHeader>()
        var total: Int64 = 0
        for (entry in values) {
            if (!asciiCaseEquals(entry.name, name)) {
                retained.add(entry)
                total += headerWireSize(entry)
            }
        }
        values = retained
        totalBytes = total
        this
    }

    public func build(): HttpHeaders {
        HttpHeaders(entries: values.toArray(), limits: limits)
    }
}

/* Trailer fields; routing and framing fields are never representable here. */
public class HttpTrailer {
    public let headers: HttpHeaders

    private static let forbiddenNames = [
        "content-length", "transfer-encoding", "host", "connection",
        "trailer", "upgrade", "proxy-connection", "keep-alive"
    ]

    public init(headers!: HttpHeaders = HttpHeaders()) {
        for (name in forbiddenNames) {
            if (headers.contains(name)) {
                throw IllegalArgumentException("HTTP trailer contains a forbidden routing or framing field")
            }
        }
        this.headers = headers
    }

    internal static func forbids(name: String): Bool {
        for (field in forbiddenNames) { if (asciiCaseEquals(name, field)) { return true } }
        false
    }
}

/* Bytes one field occupies on the wire, including its ": " and CRLF. */
private func headerWireSize(entry: HttpHeader): Int64 {
    entry.name.size + entry.value.size + 4
}

private func validateHeaderCollection(entries: Array<HttpHeader>, limits: HttpLimits): Unit {
    if (entries.size > limits.maxHeaderCount) { headerCountExceeded() }
    var total: Int64 = 0
    for (entry in entries) {
        let lineBytes = headerWireSize(entry)
        if (lineBytes > limits.maxHeaderLineBytes) { headerLineExceeded() }
        total += lineBytes
        if (total > limits.maxHeaderBytes) { headerTotalExceeded() }
    }
}

/*
 * Shape check for one mutation. Entries that stay in the collection were
 * already checked against the same limits when they were added, so only the
 * incoming field's line size and the new cumulative total need checking; the
 * count, line and total checks keep their original order.
 */
private func validateHeaderShape(count: Int64, lineBytes: Int64, totalBytes: Int64, limits: HttpLimits): Unit {
    if (count > limits.maxHeaderCount) { headerCountExceeded() }
    if (lineBytes > limits.maxHeaderLineBytes) { headerLineExceeded() }
    if (totalBytes > limits.maxHeaderBytes) { headerTotalExceeded() }
}

private func headerCountExceeded(): Nothing {
    throw IllegalArgumentException("HTTP header count exceeds configured limit")
}

private func headerLineExceeded(): Nothing {
    throw IllegalArgumentException("HTTP header line exceeds configured limit")
}

private func headerTotalExceeded(): Nothing {
    throw IllegalArgumentException("HTTP headers exceed configured total limit")
}

private func validateHeaderValue(value: String): Unit {
    for (index in 0..value.size) {
        let byte = value[index]
        if (byte == 0u8 || byte == 10u8 || byte == 13u8) {
            throw IllegalArgumentException("header value contains NUL, CR, or LF")
        }
        if ((byte < 32u8 && byte != 9u8) || byte == 127u8) {
            throw IllegalArgumentException("header value contains a control character")
        }
    }
}

private func validateHttpToken(value: String, kind: String): Unit {
    if (value.isEmpty()) { throw IllegalArgumentException("${kind} must not be empty") }
    for (index in 0..value.size) {
        if (!isHttpTokenByte(value[index])) {
            throw IllegalArgumentException("${kind} contains an invalid byte")
        }
    }
}

func isHttpTokenByte(value: Byte): Bool {
    (value >= 0x30 && value <= 0x39) || (value >= 0x41 && value <= 0x5A) ||
        (value >= 0x61 && value <= 0x7A) || value == 0x21 || value == 0x23 ||
        value == 0x24 || value == 0x25 || value == 0x26 || value == 0x27 ||
        value == 0x2A || value == 0x2B || value == 0x2D || value == 0x2E ||
        value == 0x5E || value == 0x5F || value == 0x60 || value == 0x7C || value == 0x7E
}

/* Tests one already validated HTTP field value against a media type. The
 * parameter grammar accepts HTTP tokens and quoted strings, including quoted
 * semicolons and quoted pairs; a comma-separated list is never a media type. */
private func matchesHttpMediaType(value: String, primary: String, subtype: String): Bool {
    let start = skipMediaOws(value, 0)
    let slash = start + primary.size
    if (slash >= value.size || value[slash] != b'/' ||
        !mediaTokenMatches(value, start, primary) || !mediaTokenMatches(value, slash + 1, subtype)) { return false }
    var cursor = skipMediaOws(value, slash + 1 + subtype.size)
    while (cursor < value.size) {
        if (value[cursor] != b';') { return false }
        cursor = skipMediaOws(value, cursor + 1)
        if (cursor == value.size || value[cursor] == b';') { continue }
        let name = cursor
        while (cursor < value.size && isHttpTokenByte(value[cursor])) { cursor++ }
        if (cursor == name || cursor == value.size || value[cursor] != b'=') { return false }
        cursor++
        if (cursor < value.size && value[cursor] == b'"') {
            cursor++
            while (cursor < value.size && value[cursor] != b'"') {
                if (value[cursor] == b'\\') { cursor++ }
                cursor++
            }
            if (cursor >= value.size) { return false }
            cursor++
        } else {
            let content = cursor
            while (cursor < value.size && isHttpTokenByte(value[cursor])) { cursor++ }
            if (cursor == content) { return false }
        }
        cursor = skipMediaOws(value, cursor)
    }
    true
}

private func mediaTokenMatches(value: String, start: Int64, token: String): Bool {
    if (token.size > value.size - start) { return false }
    asciiCaseEquals(value, start, start + token.size, token)
}

private func skipMediaOws(value: String, start: Int64): Int64 {
    var cursor = start
    while (cursor < value.size && (value[cursor] == b' ' || value[cursor] == b'\t')) { cursor++ }
    cursor
}
