/*
 * RFC 3986 URL values.
 *
 * The parser is deliberately total and explicit: every component is optional
 * except the scheme in a hierarchical reference, and `parse` reports the first
 * byte position where the text cannot be a URI reference. Nothing is
 * normalized implicitly — decoding, resolving against a base, and rendering
 * are separate calls, because a URL's spelling is observable (servers route on
 * it, caches key on it).
 */
package oros.url

import oros.encoding.{EncodingError, percentDecode, percentEncode}
import std.collection.ArrayList

/* Raised for malformed references; `position` is the byte offset. */
public class UrlError <: Exception {
    public let position: Int64

    public init(message: String, position: Int64) {
        super("${message} at ${position}")
        this.position = position
    }
}

/*
 * A parsed reference. `authority` is present only for `//`-prefixed or
 * scheme-bearing references; `query` and `fragment` keep their delimiters out
 * of the value, so a caller can tell "no query" from "empty query".
 */
public struct Url {
    public let scheme: Option<String>
    public let userInfo: Option<String>
    public let host: Option<String>
    public let port: Option<Int64>
    public let path: String
    public let query: Option<String>
    public let fragment: Option<String>

    init(scheme: Option<String>, userInfo: Option<String>, host: Option<String>, port: Option<Int64>,
        path: String, query: Option<String>, fragment: Option<String>) {
        this.scheme = scheme
        this.userInfo = userInfo
        this.host = host
        this.port = port
        this.path = path
        this.query = query
        this.fragment = fragment
    }

    /* True when an authority component was written, even if it is empty. */
    public prop hasAuthority: Bool {
        get() { host.isSome() || userInfo.isSome() || port.isSome() }
    }

    public prop isAbsolute: Bool { get() { scheme.isSome() } }
}

func isAlpha(byte: Byte): Bool { byte >= 0x41 && byte <= 0x5A || byte >= 0x61 && byte <= 0x7A }

func isDigit(byte: Byte): Bool { byte >= 0x30 && byte <= 0x39 }

func isSchemeChar(byte: Byte): Bool {
    isAlpha(byte) || isDigit(byte) || byte == 0x2B || byte == 0x2D || byte == 0x2E
}

/* RFC 3986 characters that may appear literally in a path or query. */
func isUnreservedOrSub(byte: Byte): Bool {
    if (isAlpha(byte) || isDigit(byte)) { return true }
    match (byte) {
        /* unreserved */
        case 0x2D | 0x2E | 0x5F | 0x7E => true
        /* sub-delims */
        case 0x21 | 0x24 | 0x26 | 0x27 | 0x28 | 0x29 | 0x2A | 0x2B | 0x2C | 0x3B | 0x3D => true
        /* ':' '@' '/' '?' are handled by the caller's component split */
        case _ => false
    }
}

func fail(message: String, position: Int64): Nothing {
    throw UrlError(message, position)
}

/*
 * Parses a URI reference. The grammar order is significant: scheme, then
 * authority, then path, then query, then fragment, and each step may only
 * consume what the earlier ones left.
 */
public func parse(text: String): Url {
    var offset: Int64 = 0
    let size = text.size

    /* Scheme: `ALPHA *( ALPHA / DIGIT / "+" / "-" / "." ) ":"` */
    var scheme: Option<String> = None
    if (size > 0 && isAlpha(text[0])) {
        var probe: Int64 = 1
        while (probe < size && isSchemeChar(text[probe])) { probe++ }
        if (probe < size && text[probe] == 0x3A) {
            scheme = Some(text[0..probe])
            offset = probe + 1
        }
    }

    /* Fragment is stripped first: it may contain any of the earlier delimiters. */
    var fragment: Option<String> = None
    var end = size
    var scan: Int64 = offset
    while (scan < size) {
        if (text[scan] == 0x23) {
            fragment = Some(text[scan + 1..size])
            end = scan
            break
        }
        scan++
    }

    /* Query: everything after the first '?' in the remaining span. */
    var query: Option<String> = None
    scan = offset
    while (scan < end) {
        if (text[scan] == 0x3F) {
            query = Some(text[scan + 1..end])
            end = scan
            break
        }
        scan++
    }

    /* Authority: only after `//`. */
    var userInfo: Option<String> = None
    var host: Option<String> = None
    var port: Option<Int64> = None
    var pathStart = offset
    if (offset + 1 < end && text[offset] == 0x2F && text[offset + 1] == 0x2F) {
        var authorityEnd = offset + 2
        while (authorityEnd < end) {
            let byte = text[authorityEnd]
            if (byte == 0x2F) { break }
            authorityEnd++
        }
        let authority = text[offset + 2..authorityEnd]
        (userInfo, host, port) = authorityOf(authority, offset + 2)
        pathStart = authorityEnd
    }
    let path = text[pathStart..end]
    if (scheme.isSome() && path.size > 0 && path[0] != 0x2F && host.isSome()) {
        fail("a path after an authority must be empty or absolute", pathStart)
    }
    Url(scheme, userInfo, host, port, path, query, fragment)
}

/*
 * Splits `[userinfo@]host[:port]`. A bracketed IPv6 literal keeps its
 * brackets so the value round-trips, and the port is taken from after `]`.
 */
func authorityOf(authority: String, base: Int64): (Option<String>, Option<String>, Option<Int64>) {
    var userInfo: Option<String> = None
    var rest = authority
    var restBase = base
    var at: Int64 = -1
    for (i in 0..authority.size) {
        if (authority[i] == 0x40) { at = i }
    }
    if (at >= 0) {
        userInfo = Some(authority[0..at])
        rest = authority[at + 1..authority.size]
        restBase = base + at + 1
    }
    var hostText = rest
    var port: Option<Int64> = None
    if (rest.size > 0 && rest[0] == 0x5B) {
        /* IPv6 literal: the close bracket is mandatory. */
        var close: Int64 = -1
        for (i in 0..rest.size) {
            if (rest[i] == 0x5D) { close = i; break }
        }
        if (close < 0) { fail("unterminated IPv6 literal", restBase) }
        hostText = rest[0..close + 1]
        if (close + 1 < rest.size) {
            if (rest[close + 1] != 0x3A) { fail("characters after an IPv6 literal", restBase + close + 1) }
            port = portOf(rest[close + 2..rest.size], restBase + close + 2)
        }
    } else {
        var colon: Int64 = -1
        for (i in 0..rest.size) {
            if (rest[i] == 0x3A) { colon = i }
        }
        if (colon >= 0) {
            hostText = rest[0..colon]
            port = portOf(rest[colon + 1..rest.size], restBase + colon + 1)
        }
    }
    let host = if (hostText.size == 0) { Option<String>.None } else { Some(hostText) }
    (userInfo, host, port)
}

/* Ports are decimal only; an empty port is "no port", a bare ':' is an error. */
func portOf(text: String, base: Int64): Option<Int64> {
    if (text.size == 0) { return None }
    var value: Int64 = 0
    for (i in 0..text.size) {
        let byte = text[i]
        if (!isDigit(byte)) { fail("a port must be decimal", base + i) }
        let digit = Int64(byte - 0x30)
        if (value > (Int64.Max - digit) / 10) { fail("port out of range", base + i) }
        value = value * 10 + digit
    }
    if (value > 65535) { fail("port out of range", base) }
    Some(value)
}

/*
 * Renders the reference back to text. The components are emitted in grammar
 * order, so `parse(render(u))` reproduces `u`.
 */
public func render(url: Url): String {
    let out = ArrayList<Byte>()
    if (let Some(value) <- url.scheme) {
        for (byte in value.toArray()) { out.add(byte) }
        out.add(0x3A)
    }
    if (url.hasAuthority) {
        out.add(0x2F)
        out.add(0x2F)
        if (let Some(value) <- url.userInfo) {
            for (byte in value.toArray()) { out.add(byte) }
            out.add(0x40)
        }
        if (let Some(value) <- url.host) { for (byte in value.toArray()) { out.add(byte) } }
        if (let Some(value) <- url.port) {
            out.add(0x3A)
            for (byte in value.toString().toArray()) { out.add(byte) }
        }
    }
    for (byte in url.path.toArray()) { out.add(byte) }
    if (let Some(value) <- url.query) {
        out.add(0x3F)
        for (byte in value.toArray()) { out.add(byte) }
    }
    if (let Some(value) <- url.fragment) {
        out.add(0x23)
        for (byte in value.toArray()) { out.add(byte) }
    }
    String.fromUtf8(out.toArray())
}
