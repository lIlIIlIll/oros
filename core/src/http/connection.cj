/*
 * HTTP/1.1 message connection assembly: origin routing, one message exchange
 * in each direction, and the reuse decision for the connection.
 *
 * This file is Oros-authored (no upstream source). It composes the pieces that
 * already exist in `oros.http` — the message model, the incremental head
 * parser, the framing decision and the chunked codec — plus the streaming
 * body reader. It owns no listening socket, no DNS policy and no TLS: the
 * accepted duplex and the dialed duplex both arrive through the narrow
 * assembly interfaces below, which is what keeps `oros.http` free of a second
 * TCP host and of any TLS import.
 *
 * Ownership is explicit. A client connection owns the duplex it was handed by
 * its assembly and terminates it once; a server connection borrows the duplex
 * the acceptor transferred unless the caller says otherwise, and never closes
 * what it does not own. A message body is streamed, never accumulated: request
 * payload is copied into one bounded scratch buffer per read only for chunked
 * framing, and response payload is delivered straight from the transport.
 *
 * Reuse is decided once per message and only after the framing was consumed
 * exactly. An aborted, truncated or invalid body leaves the connection
 * unusable, so it is never handed back for another message. Bytes that belong
 * to the next pipelined message are carried forward by this file, never lost.
 *
 * The caller's `IOOptions` is forwarded unchanged to every stage, so an
 * absolute deadline, a cancellation token or the host scope covers the whole
 * exchange and is never restarted between the head, the body and the response.
 */

package oros.http

import oros.bytes.{ByteBuffer, ByteView}
import oros.concurrent.TaskScope
import oros.io.{ClockedIO, DirectBytesReader, DirectReader, DirectResource, DirectStream, DirectWriteShutdown,
    DirectWriter, IOErrorKind, IOException, IOOptions}
import oros.net.{Resolver, TcpDialer, resolveEndpoints}
import oros.time.Clock
import oros.url.{parse as parseUrl, validatePathAndQuery, UrlError}
import std.collection.ArrayList
import std.sync.Monitor

/* ---- assembly errors ---- */

/* Why an HTTP/1 exchange could not be assembled or kept alive. */
public enum HttpAssemblyErrorCode {
    /* The request URL is not a usable http (s) origin: scheme, userinfo, host, port, fragment or target. */
    | InvalidOrigin
    /* `https` was requested but no secure assembly was configured. Raised before any DNS or dial. */
    | SecureRouteUnavailable
    /* The dialed duplex does not carry both directions. */
    | DuplexUnavailable
    /* A one-shot body was already handed to a connection. */
    | OneShotBodyReused
    /* A caller tried to set a field the assembly writes itself. */
    | ReservedHeader
    /* A 1xx upgrade or a CONNECT tunnel is outside the HTTP/1.1 core. */
    | TunnelNotSupported
    | UnsupportedUpgrade
    /* A response shape cannot carry the body it was given. */
    | BodyNotAllowed
    /* The connection already failed or was closed. */
    | MessageFailed

    /* Value equality so a caller can branch on the code without matching twice. */
    public operator func ==(other: HttpAssemblyErrorCode): Bool {
        match ((this, other)) {
            case (HttpAssemblyErrorCode.InvalidOrigin, HttpAssemblyErrorCode.InvalidOrigin) => true
            case (HttpAssemblyErrorCode.SecureRouteUnavailable, HttpAssemblyErrorCode.SecureRouteUnavailable) => true
            case (HttpAssemblyErrorCode.DuplexUnavailable, HttpAssemblyErrorCode.DuplexUnavailable) => true
            case (HttpAssemblyErrorCode.OneShotBodyReused, HttpAssemblyErrorCode.OneShotBodyReused) => true
            case (HttpAssemblyErrorCode.ReservedHeader, HttpAssemblyErrorCode.ReservedHeader) => true
            case (HttpAssemblyErrorCode.TunnelNotSupported, HttpAssemblyErrorCode.TunnelNotSupported) => true
            case (HttpAssemblyErrorCode.UnsupportedUpgrade, HttpAssemblyErrorCode.UnsupportedUpgrade) => true
            case (HttpAssemblyErrorCode.BodyNotAllowed, HttpAssemblyErrorCode.BodyNotAllowed) => true
            case (HttpAssemblyErrorCode.MessageFailed, HttpAssemblyErrorCode.MessageFailed) => true
            case _ => false
        }
    }
}

/* Raised for the errors above; the payload names which rule was broken. */
public class HttpAssemblyException <: Exception {
    public let code: HttpAssemblyErrorCode

    public init(code: HttpAssemblyErrorCode, message: String) {
        super(message)
        this.code = code
    }
}

/* ---- origin ---- */

/* The two schemes the HTTP/1.1 core speaks; TLS is somebody else's assembly. */
public enum HttpScheme {
    | Http
    | Https

    public operator func ==(other: HttpScheme): Bool {
        match ((this, other)) {
            case (HttpScheme.Http, HttpScheme.Http) => true
            case (HttpScheme.Https, HttpScheme.Https) => true
            case _ => false
        }
    }
}

/*
 * One request URL reduced to the facts HTTP needs: scheme, authority, effective
 * port and the origin-form request target. `oros.url` supplies the RFC 3986
 * split; the rules on top (only http/https, no userinfo, no fragment, a valid
 * host, a bounded port, an origin-form target) are HTTP's own.
 */
public class HttpOrigin {
    public let scheme: HttpScheme
    /* Host spelling as written; an IPv6 literal keeps its brackets. */
    public let host: String
    public let port: Int64
    public let explicitPort: Bool
    /* Origin-form target: absolute path plus the query when one was written. */
    public let requestTarget: String

    private init(scheme: HttpScheme, host: String, port: Int64, explicitPort: Bool, requestTarget: String) {
        this.scheme = scheme
        this.host = host
        this.port = port
        this.explicitPort = explicitPort
        this.requestTarget = requestTarget
    }

    public static func parse(text: String): HttpOrigin {
        /*
         * `oros.url` rejects a malformed reference with its own `UrlError`
         * (unterminated IPv6 literal, out-of-range port, bad escape). The HTTP
         * origin is the thing the caller asked for, so every such rejection is
         * an invalid origin here, and the URL's own diagnostic is retained.
         */
        let url = try {
            parseUrl(text)
        } catch (error: UrlError) {
            throw HttpAssemblyException(HttpAssemblyErrorCode.InvalidOrigin, error.message)
        }
        let scheme = match (url.scheme) {
            case Some(written) => httpScheme(written)
            case None => throw HttpAssemblyException(
                HttpAssemblyErrorCode.InvalidOrigin, "An HTTP request URL needs an explicit scheme")
        }
        if (url.userInfo.isSome()) {
            throw HttpAssemblyException(HttpAssemblyErrorCode.InvalidOrigin, "HTTP request URL must not carry userinfo")
        }
        if (url.fragment.isSome()) {
            throw HttpAssemblyException(
                HttpAssemblyErrorCode.InvalidOrigin, "An HTTP request target never carries a fragment")
        }
        let host = match (url.host) {
            case Some(written) => written
            case None => throw HttpAssemblyException(HttpAssemblyErrorCode.InvalidOrigin, "An HTTP request URL needs a host")
        }
        validateOriginHost(host)
        /* `oros.url` reads `http://h:/p` as "no port"; HTTP refuses the empty port instead of guessing. */
        if (hasEmptyAuthorityPort(text)) {
            throw HttpAssemblyException(HttpAssemblyErrorCode.InvalidOrigin, "An HTTP origin port is empty")
        }
        let port = match (url.port) {
            case Some(written) => if (written == 0) {
                throw HttpAssemblyException(HttpAssemblyErrorCode.InvalidOrigin, "An HTTP origin port must be 1..65535")
            } else {
                written
            }
            case None => defaultPortOf(scheme)
        }
        let path = if (url.path.size == 0) { "/" } else { url.path }
        let target = match (url.query) {
            case Some(query) => "${path}?${query}"
            case None => path
        }
        HttpOrigin(scheme, host, port, url.port.isSome(), target)
    }

    /* True for `https`; the scheme that must never reach a cleartext assembly. */
    public prop isSecure: Bool {
        get() {
            match (scheme) {
                case HttpScheme.Http => false
                case HttpScheme.Https => true
            }
        }
    }

    /* The port implied by the scheme when the URL wrote none. */
    public func defaultPort(): Int64 { defaultPortOf(scheme) }

    /* Host used for resolution: an IPv6 literal loses the brackets the URL kept. */
    public prop endpointHost: String {
        get() {
            if (host.startsWith("[")) { return host[1..host.size - 1] }
            host
        }
    }

    /* Host field value: the spelling, plus the port only when it is not the default. */
    public prop authority: String {
        get() {
            if (port == defaultPort()) { return host }
            "${host}:${port}"
        }
    }

    /* Same origin means same scheme, host spelling (ASCII-insensitive) and port. */
    public func sameOrigin(other: HttpOrigin): Bool {
        sameScheme(scheme, other.scheme) && asciiCaseEquals(host, other.host) && port == other.port
    }

    /* A redirect keeps the origin but replaces the target. */
    public func withTarget(target: String): HttpOrigin {
        validateHttpTarget(target)
        HttpOrigin(scheme, host, port, explicitPort, target)
    }
}

private func httpScheme(written: String): HttpScheme {
    if (asciiCaseEquals(written, "http")) { return HttpScheme.Http }
    if (asciiCaseEquals(written, "https")) { return HttpScheme.Https }
    throw HttpAssemblyException(
        HttpAssemblyErrorCode.InvalidOrigin, "HTTP/1.1 core speaks only http and https: ${written}")
}

private func defaultPortOf(scheme: HttpScheme): Int64 {
    match (scheme) {
        case HttpScheme.Http => 80
        case HttpScheme.Https => 443
    }
}

private func sameScheme(left: HttpScheme, right: HttpScheme): Bool {
    match ((left, right)) {
        case (HttpScheme.Http, HttpScheme.Http) => true
        case (HttpScheme.Https, HttpScheme.Https) => true
        case _ => false
    }
}

/* A bracketed IPv6 literal or a DNS name; numeric hosts must be real addresses. */
private func validateOriginHost(host: String): Unit {
    try { validateHostTextOr(host, false) } catch (error: Http1ParseException) {
        throw HttpAssemblyException(HttpAssemblyErrorCode.InvalidOrigin, error.message)
    }
}


/*
 * True when the authority ends with ':' and no port digits, which `oros.url`
 * reads as "no port". HTTP has no meaning for an empty port.
 */
private func hasEmptyAuthorityPort(text: String): Bool {
    var index = 0
    while (index < text.size && text[index] != 0x2F) { index++ }
    if (index + 1 >= text.size || text[index] != 0x2F || text[index + 1] != 0x2F) { return false }
    index += 2
    while (index < text.size && text[index] != 0x2F && text[index] != 0x3F) { index++ }
    index > 0 && text[index - 1] == 0x3A
}

/* HTTP selects origin-form. RFC 3986 component bytes belong to oros.url. */
private func validateHttpTarget(target: String): Unit {
    if (target.size == 0 || target[0] != 0x2F) {
        throw HttpAssemblyException(HttpAssemblyErrorCode.InvalidOrigin, "An HTTP request target must be an absolute path")
    }
    try { validatePathAndQuery(target) } catch (error: UrlError) {
        throw HttpAssemblyException(HttpAssemblyErrorCode.InvalidOrigin, error.message)
    }
}


/* ---- owned duplex and assembly ---- */

/*
 * The duplex one message exchange runs on. It carries the two directions plus
 * the terminal handle. `DirectStream` implements `DirectResource`, so an
 * accepted or dialed stream is carried as-is without a downcast; keeping the
 * three capabilities separate is what lets a secure assembly supply its own
 * resource instead of a stream.
 */
public struct HttpDuplex {
    public let reader: DirectReader
    public let writer: DirectWriter
    public let resource: DirectResource

    public init(reader: DirectReader, writer: DirectWriter, resource: DirectResource) {
        this.reader = reader
        this.writer = writer
        this.resource = resource
    }

    /*
     * The accepted/dialed form. `DirectStream` already implements
     * `DirectResource`, so a real stream becomes a duplex with no downcast and
     * no second capability object. A missing direction is refused here, before
     * any message runs, and the stream is terminated because this call took it.
     */
    public static func of(stream: DirectStream): HttpDuplex {
        let reader = if (let Some(value) <- stream.reader) {
            value
        } else {
            terminateUnused(stream)
            throw HttpAssemblyException(HttpAssemblyErrorCode.DuplexUnavailable, "HTTP/1 duplex has no read direction")
        }
        let writer = if (let Some(value) <- stream.writer) {
            value
        } else {
            terminateUnused(stream)
            throw HttpAssemblyException(HttpAssemblyErrorCode.DuplexUnavailable, "HTTP/1 duplex has no write direction")
        }
        HttpDuplex(reader, writer, stream)
    }

    public prop clock: Clock {
        get() { reader.clock }
    }

    /*
     * Half-close is optional: a stream that also implements the shutdown
     * capability offers it, anything else refuses instead of pretending.
     */
    public func shutdownWrite(options!: IOOptions = IOOptions()): Unit {
        if (let Some(half) <- (writer as DirectWriteShutdown)) {
            half.shutdownWrite(options: options)
            return
        }
        throw HttpAssemblyException(
            HttpAssemblyErrorCode.DuplexUnavailable, "This duplex writer cannot half-close")
    }
}

/*
 * The narrow client assembly: a validated origin plus the caller's original
 * budget in, an owned duplex out. A cleartext adapter resolves and dials; a
 * secure one (outside `oros.http`) completes certificate and hostname checks
 * before returning the same duplex shape.
 */
public interface HttpConnectionAssembly <: ClockedIO {
    func assemble(origin: HttpOrigin, options!: IOOptions): HttpDuplex
}

/* What the scheme check decided, before any I/O happens. */
public enum HttpRouteSelection {
    | Cleartext
    | Secure
    | Refused

    public operator func ==(other: HttpRouteSelection): Bool {
        match ((this, other)) {
            case (HttpRouteSelection.Cleartext, HttpRouteSelection.Cleartext) => true
            case (HttpRouteSelection.Secure, HttpRouteSelection.Secure) => true
            case (HttpRouteSelection.Refused, HttpRouteSelection.Refused) => true
            case _ => false
        }
    }
}

/*
 * Cleartext assembly over an injected dialer and an optional injected resolver.
 * `oros.net` owns address policy; this adapter only turns a validated origin
 * into endpoints and one owned duplex. Numeric hosts never reach the resolver.
 */
public class HttpCleartextAssembly <: HttpConnectionAssembly {
    private let dialer: TcpDialer
    private let resolver: Option<Resolver>

    public init(dialer: TcpDialer, resolver!: Option<Resolver> = None) {
        this.dialer = dialer
        this.resolver = resolver
    }

    public prop clock: Clock {
        get() { dialer.clock }
    }

    public func assemble(origin: HttpOrigin, options!: IOOptions = IOOptions()): HttpDuplex {
        match (origin.scheme) {
            case HttpScheme.Https => throw HttpAssemblyException(
                HttpAssemblyErrorCode.SecureRouteUnavailable,
                "https cannot be assembled by the cleartext adapter")
            case HttpScheme.Http => ()
        }
        /* The caller's own budget is authoritative before any resolution or dial. */
        checkEntry(options, clock)
        let endpoints = resolveEndpoints(origin.endpointHost, UInt16(origin.port), resolver, options: options)
        if (endpoints.size == 0) {
            throw IOException(IOErrorKind.Other, "HTTP origin resolved to no address", transferred: 0)
        }
        var lastFailure: Option<IOException> = None
        let earlier = ArrayList<Exception>()
        for (endpoint in endpoints) {
            /*
             * A stop that arrived while the previous address failed ends the
             * attempt: an address list is not a reason to keep dialing after the
             * caller's budget is gone.
             */
            checkEntry(options, clock)
            try {
                let connection = dialer.connect(endpoint, options: options)
                return HttpDuplex.of(connection.views.direct)
            } catch (error: IOException) {
                if (let Some(previous) <- lastFailure) { earlier.add(previous) }
                lastFailure = Some(error)
                if (isStopFailure(error)) { throw dialFailure(error, earlier) }
            }
        }
        if (let Some(error) <- lastFailure) {
            throw dialFailure(error, earlier)
        }
        throw IOException(IOErrorKind.Other, "HTTP origin has no connectable address", transferred: 0)
    }
}

/* A stop class ends the attempt instead of moving on to the next address. */
private func isStopFailure(error: IOException): Bool {
    error.kind == IOErrorKind.Cancelled || error.kind == IOErrorKind.TimedOut ||
        error.kind == IOErrorKind.Closed
}

/* The last failure is authoritative; earlier attempts are retained as causes. */
private func dialFailure(last: IOException, earlier: ArrayList<Exception>): IOException {
    if (earlier.isEmpty()) { return last }
    IOException(last.kind, last.transferred, nativeStatus: last.nativeStatus, causes: dialCauses(last, earlier))
}

private func dialCauses(last: IOException, earlier: ArrayList<Exception>): Array<Exception> {
    let causes = ArrayList<Exception>()
    causes.add(last)
    for (failure in earlier) { causes.add(failure) }
    causes.toArray()
}

private func terminateUnused(direct: DirectResource): Unit {
    try {
        direct.abort()
    } catch (_: Exception) {
        /* The assembly failure is authoritative; this handle is already unusable. */
    } catch (_: Error) {
        ()
    }
}

/*
 * Scheme routing. `https` without an explicit secure assembly is refused here,
 * before the cleartext adapter can resolve or dial; the same decision is
 * re-made for every URL, so a redirect cannot smuggle https into cleartext.
 */
public class HttpRoute <: ClockedIO {
    private let cleartext: HttpConnectionAssembly
    private let secure: Option<HttpConnectionAssembly>

    public init(cleartext: HttpConnectionAssembly, secure!: Option<HttpConnectionAssembly> = None) {
        this.cleartext = cleartext
        this.secure = secure
    }

    public prop clock: Clock {
        get() { cleartext.clock }
    }

    /* Pure decision; no resolver, dialer or provider is touched. */
    public func selection(origin: HttpOrigin): HttpRouteSelection {
        match (origin.scheme) {
            case HttpScheme.Http => HttpRouteSelection.Cleartext
            case HttpScheme.Https => match (secure) {
                case Some(_) => HttpRouteSelection.Secure
                case None => HttpRouteSelection.Refused
            }
        }
    }

    public func assemble(origin: HttpOrigin, options!: IOOptions = IOOptions()): HttpDuplex {
        match (selection(origin)) {
            case HttpRouteSelection.Cleartext => cleartext.assemble(origin, options: options)
            case HttpRouteSelection.Secure => secure.getOrThrow().assemble(origin, options: options)
            case HttpRouteSelection.Refused => throw HttpAssemblyException(
                HttpAssemblyErrorCode.SecureRouteUnavailable,
                "https requires an explicit secure assembly; refusing before any resolution or dial")
        }
    }
}

/* ---- message bodies ---- */

/* Who may hand a body to a connection more than once. */
public enum HttpBodyOwnership {
    /* A stream that was handed over is gone: a second open is a violation. */
    | OneShot
    /* A body that can be opened again, for a retry the caller explicitly asks for. */
    | Replayable
}

/*
 * One streamable message body. `length` is what the head will declare: a known
 * count uses `Content-Length`, `None` uses chunked coding. Opening is the
 * ownership transfer, so a one-shot body cannot be reused by a second attempt.
 */
public class Http1MessageBody {
    public let ownership: HttpBodyOwnership
    public let length: Option<Int64>

    private let replayable: Bool
    private let opener: () -> DirectReader
    private let gate = Monitor()
    private var opened = false

    public init(length: Option<Int64>, open: () -> DirectReader,
        ownership!: HttpBodyOwnership = HttpBodyOwnership.OneShot) {
        if (let Some(value) <- length) {
            if (value < 0) { throw IllegalArgumentException("HTTP/1 body length cannot be negative") }
        }
        this.length = length
        this.ownership = ownership
        this.replayable = match (ownership) {
            case HttpBodyOwnership.OneShot => false
            case HttpBodyOwnership.Replayable => true
        }
        this.opener = open
    }

    /* An in-memory body; the default one-shot policy matches a buffered payload. */
    public static func bytes(source: ByteView,
        ownership!: HttpBodyOwnership = HttpBodyOwnership.OneShot): Http1MessageBody {
        Http1MessageBody(Some(source.size), { => DirectBytesReader(source) }, ownership: ownership)
    }

    /*
     * Whether this body was already handed to a message. A one-shot body is
     * unusable after that; asking never opens or spends anything, so a caller
     * can refuse a spent body before it dials.
     */
    prop isSpent: Bool {
        get() { synchronized(gate) { opened } }
    }

    /*
     * Transfers the body to one message attempt. The reader it returns is
     * borrowed from this body and never closed here.
     */
    public func open(): DirectReader {
        synchronized(gate) {
            if (!replayable && opened) {
                throw HttpAssemblyException(HttpAssemblyErrorCode.OneShotBodyReused,
                    "A one-shot HTTP/1 body was already handed to a connection")
            }
            opened = true
        }
        opener()
    }
}

/* ---- client request and connection ---- */

/* The parts of a client request the assembly does not derive from the URL. */
public class Http1ClientRequest {
    public let method: HttpMethod
    public let headers: HttpHeaders
    public let body: Option<Http1MessageBody>

    public init(method: HttpMethod, headers!: HttpHeaders = HttpHeaders(),
        body!: Option<Http1MessageBody> = None) {
        this.method = method
        this.headers = headers
        this.body = body
    }
}

/*
 * Whether one message left the connection usable for the next one. The value is
 * decided by the release point, after the framing was validated.
 */
public enum Http1Release {
    | Reusable
    | Discarded

    public operator func ==(other: Http1Release): Bool {
        match ((this, other)) {
            case (Http1Release.Reusable, Http1Release.Reusable) => true
            case (Http1Release.Discarded, Http1Release.Discarded) => true
            case _ => false
        }
    }
}

/* Who terminates the duplex when the connection stops being used. */
public enum Http1ConnectionOwnership {
    /* The caller (acceptor, listener, tunnel) terminates it; HTTP only stops. */
    | Borrowed
    /* The connection terminates it once, on the terminal path. */
    | Owned

    public operator func ==(other: Http1ConnectionOwnership): Bool {
        match ((this, other)) {
            case (Http1ConnectionOwnership.Borrowed, Http1ConnectionOwnership.Borrowed) => true
            case (Http1ConnectionOwnership.Owned, Http1ConnectionOwnership.Owned) => true
            case _ => false
        }
    }
}

private func isOwned(ownership: Http1ConnectionOwnership): Bool {
    match (ownership) {
        case Http1ConnectionOwnership.Borrowed => false
        case Http1ConnectionOwnership.Owned => true
    }
}

/*
 * One HTTP/1.1 connection's framing state: the borrowed duplex directions, the
 * bytes carried over from an earlier message, one bounded scratch buffer, and
 * the terminal latch. Head parsing, head writing and body writing live here so
 * both the client and the server share exactly one implementation of the
 * message order.
 */
private class Http1MessageChannel {
    let reader: DirectReader
    let writer: DirectWriter
    let limits: HttpLimits
    let readSize: Int64

    private let storage = ByteBuffer()
    private let scratch: Array<Byte>
    private var failed = false

    init(reader: DirectReader, writer: DirectWriter, limits: HttpLimits, readSize: Int64) {
        if (readSize <= 0) { throw IllegalArgumentException("HTTP/1 message read size must be positive") }
        this.reader = reader
        this.writer = writer
        this.limits = limits
        this.readSize = readSize
        this.scratch = Array<Byte>(readSize, repeat: 0)
    }

    prop clock: Clock {
        get() { reader.clock }
    }

    prop isFailed: Bool {
        get() { failed }
    }

    func markFailed(): Unit { failed = true }

    /*
     * Buffered bytes of the next pipelined message. The view keeps the storage
     * alive; it is consumed immediately by a body reader, which copies it,
     * before anything else appends here.
     */
    func takePending(): ByteView {
        let view = storage.view()
        storage.clear()
        view
    }

    func appendPending(bytes: ByteView): Unit {
        if (bytes.size == 0) { return }
        storage.append(bytes)
    }

    private func failedState(): IOException {
        IOException(IOErrorKind.Faulted, "HTTP/1 message connection already failed", transferred: 0)
    }

    /* ---- reading ---- */

    func readRequestHead(options: IOOptions): Option<Http1RequestHead> {
        checkEntry(options, clock)
        if (failed) { throw failedState() }
        let parser = Http1RequestHeadParser(limits: limits)
        let produced = Array<Option<Http1RequestHead>>(1, repeat: None<Http1RequestHead>)
        let completed = pumpHead(options, true, { chunk =>
            let parsed = parser.feed(chunk)
            if (let Some(value) <- parsed) {
                adoptRemainder(value.remaining)
                produced[0] = Some(value.head)
                return true
            }
            false
        })
        if (!completed) { return None<Http1RequestHead> }
        produced[0]
    }

    func readResponseHead(requestMethod: HttpMethod, options: IOOptions): Http1ResponseHead {
        checkEntry(options, clock)
        if (failed) { throw failedState() }
        let parser = Http1ResponseHeadParser(requestMethod, limits: limits)
        let produced = Array<Option<Http1ResponseHead>>(1, repeat: None<Http1ResponseHead>)
        let completed = pumpHead(options, false, { chunk =>
            let parsed = parser.feed(chunk)
            if (let Some(value) <- parsed) {
                adoptRemainder(value.remaining)
                produced[0] = Some(value.head)
                return true
            }
            false
        })
        if (!completed) {
            throw IOException(IOErrorKind.UnexpectedEof,
                "HTTP/1 connection ended before a response head", transferred: 0)
        }
        produced[0].getOrThrow()
    }

    /* The parser already accumulated the head, so only its tail is still ours. */
    private func adoptRemainder(tail: Array<Byte>): Unit {
        storage.clear()
        if (tail.size > 0) { storage.append(ByteView(tail)) }
    }

    /*
     * Feeds the head accumulator from buffered bytes first, then from the
     * transport, until `onChunk` reports the head complete. A clean end of
     * stream at the very first byte of a new request is not an error; anywhere
     * else the message is truncated.
     */
    private func pumpHead(options: IOOptions, allowCleanEof: Bool, onChunk: (Array<Byte>) -> Bool): Bool {
        var fedAny = false
        while (true) {
            if (storage.length > 0) {
                let chunk = storage.view().toArray()
                let complete = feedHeadChunk(onChunk, chunk)
                if (complete) { return true }
                storage.clear()
                fedAny = true
                continue
            }
            let count = readSource(options)
            if (count == 0) {
                if (allowCleanEof && !fedAny) { return false }
                markFailed()
                throw IOException(IOErrorKind.UnexpectedEof,
                    "HTTP/1 connection ended inside a message head", transferred: 0)
            }
            let complete = feedHeadChunk(onChunk, scratch.slice(0, count))
            if (complete) { return true }
            fedAny = true
        }
        throw IllegalStateException("HTTP/1 head pump exited without a decision")
    }

    private func feedHeadChunk(onChunk: (Array<Byte>) -> Bool, chunk: Array<Byte>): Bool {
        try {
            return onChunk(chunk)
        } catch (error: Exception) {
            markFailed()
            throw error
        } catch (error: Error) {
            markFailed()
            throw error
        }
    }

    private func readSource(options: IOOptions): Int64 {
        let count = try {
            reader.read(scratch, options: options)
        } catch (error: IOException) {
            markFailed()
            if (error.transferred < 0 || error.transferred > readSize) {
                throw IllegalStateException("HTTP/1 head reader reported invalid progress")
            }
            throw httpPayloadFailure(error, 0)
        }
        if (count < 0 || count > readSize) {
            markFailed()
            throw IllegalStateException("HTTP/1 reader reported an invalid byte count")
        }
        count
    }

    /* ---- writing ---- */

    /* Head bytes count as head bytes; the body writer owns the payload count. */
    func writeHead(text: String, options: IOOptions): Unit {
        checkEntry(options, clock)
        if (failed) { throw failedState() }
        let view = ByteView(text)
        var done: Int64 = 0
        while (done < view.size) {
            let piece = view.slice(done, view.size - done)
            let accepted = try {
                writer.write(piece, options: options)
            } catch (error: IOException) {
                if (error.transferred < 0 || error.transferred > piece.size) {
                    markFailed()
                    throw IllegalStateException("HTTP/1 writer reported an invalid transferred count")
                }
                markFailed()
                /*
                 * Head bytes are framing, not body payload: the failure reports
                 * zero payload progress and keeps the lower error as its cause,
                 * so a transport byte count is never mistaken for body progress.
                 */
                throw httpPayloadFailure(error, 0)
            }
            if (accepted < 0 || accepted > piece.size) {
                markFailed()
                throw IllegalStateException("HTTP/1 writer reported an invalid byte count")
            }
            if (accepted == 0) {
                markFailed()
                throw IOException(IOErrorKind.WriteZero, "HTTP/1 writer accepted no bytes")
            }
            done += accepted
        }
    }

    /*
     * Streams one body with the framing its head declared. The count reported
     * on failure is payload only: chunk size lines, extensions and terminators
     * are framing and never inflate the body's progress.
     */
    func writeBody(source: DirectReader, framing: Http1BodyFraming, options: IOOptions): Unit {
        if (failed) { throw failedState() }
        match (framing) {
            case Http1BodyFraming.Empty => ()
            case Http1BodyFraming.ContentLength(length) => writeFixedBody(source, length, options)
            case Http1BodyFraming.Chunked => writeChunkedBody(source, options)
            case Http1BodyFraming.Tunnel => throw HttpAssemblyException(
                HttpAssemblyErrorCode.TunnelNotSupported,
                "Bytes after a successful CONNECT are not an HTTP/1 message body")
            case Http1BodyFraming.CloseDelimited => throw HttpAssemblyException(
                HttpAssemblyErrorCode.BodyNotAllowed,
                "A body with no declared length must use chunked coding on HTTP/1.1")
        }
    }

    private func writeFixedBody(source: DirectReader, length: Int64, options: IOOptions): Unit {
        var remaining = length
        var written: Int64 = 0
        while (remaining > 0) {
            let want = min(remaining, readSize)
            let target = if (want == scratch.size) { scratch } else { scratch.slice(0, want) }
            let count = readPayload(source, target, written, options)
            if (count == 0) {
                markFailed()
                throw IOException(IOErrorKind.UnexpectedEof,
                    "HTTP/1 message body ended before its declared length", transferred: written)
            }
            pushPayload(ByteView(scratch).slice(0, count), written, options)
            written += count
            remaining -= count
        }
    }

    private func writeChunkedBody(source: DirectReader, options: IOOptions): Unit {
        var written: Int64 = 0
        while (true) {
            let count = readPayload(source, scratch, written, options)
            if (count == 0) { break }
            let payload = ByteView(scratch).slice(0, count)
            let encoded = try {
                encodeHttp1Chunk(payload, limits: limits)
            } catch (error: Exception) {
                markFailed()
                throw error
            }
            /* [size line][payload][CRLF] — only the middle span is body progress. */
            pushChunk(encoded, count, encoded.size - count - 2, written, options)
            written += count
        }
        pushFrame(encodeHttp1FinalChunk(limits: limits), written, options)
    }

    private func readPayload(source: DirectReader, target: Array<Byte>, written: Int64,
        options: IOOptions): Int64 {
        let count = try {
            source.read(target, options: options)
        } catch (error: IOException) {
            if (error.transferred < 0 || error.transferred > target.size) {
                markFailed()
                throw IllegalStateException("HTTP/1 body reader reported an invalid transferred count")
            }
            markFailed()
            throw httpPayloadFailure(error, written)
        }
        if (count < 0 || count > target.size) {
            markFailed()
            throw IllegalStateException("HTTP/1 body reader reported an invalid byte count")
        }
        count
    }

    /* Payload bytes already delivered to the writer stay counted on failure. */
    private func pushPayload(piece: ByteView, written: Int64, options: IOOptions): Unit {
        var done: Int64 = 0
        while (done < piece.size) {
            let view = piece.slice(done, piece.size - done)
            let accepted = try {
                writer.write(view, options: options)
            } catch (error: IOException) {
                if (error.transferred < 0 || error.transferred > view.size) {
                    markFailed()
                    throw IllegalStateException("HTTP/1 writer reported an invalid transferred count")
                }
                markFailed()
                throw httpPayloadFailure(error, written + done + error.transferred)
            }
            if (accepted < 0 || accepted > view.size) {
                markFailed()
                throw IllegalStateException("HTTP/1 writer reported an invalid byte count")
            }
            if (accepted == 0) {
                markFailed()
                throw IOException(IOErrorKind.WriteZero, "HTTP/1 writer accepted no bytes",
                    transferred: written + done)
            }
            done += accepted
        }
    }

    private func pushChunk(encoded: Array<Byte>, payloadSize: Int64, dataOffset: Int64, written: Int64,
        options: IOOptions): Unit {
        var done: Int64 = 0
        while (done < encoded.size) {
            let view = ByteView(encoded).slice(done, encoded.size - done)
            let accepted = try {
                writer.write(view, options: options)
            } catch (error: IOException) {
                if (error.transferred < 0 || error.transferred > view.size) {
                    markFailed()
                    throw IllegalStateException("HTTP/1 writer reported an invalid transferred count")
                }
                markFailed()
                throw httpPayloadFailure(error, written + chunkPayloadAccepted(done + error.transferred,
                    dataOffset, payloadSize))
            }
            if (accepted < 0 || accepted > view.size) {
                markFailed()
                throw IllegalStateException("HTTP/1 writer reported an invalid byte count")
            }
            if (accepted == 0) {
                markFailed()
                throw IOException(IOErrorKind.WriteZero, "HTTP/1 writer accepted no bytes",
                    transferred: written + chunkPayloadAccepted(done, dataOffset, payloadSize))
            }
            done += accepted
        }
    }

    private func pushFrame(encoded: Array<Byte>, written: Int64, options: IOOptions): Unit {
        var done: Int64 = 0
        while (done < encoded.size) {
            let view = ByteView(encoded).slice(done, encoded.size - done)
            let accepted = try {
                writer.write(view, options: options)
            } catch (error: IOException) {
                if (error.transferred < 0 || error.transferred > view.size) {
                    markFailed()
                    throw IllegalStateException("HTTP/1 writer reported an invalid transferred count")
                }
                markFailed()
                throw httpPayloadFailure(error, written)
            }
            if (accepted < 0 || accepted > view.size) {
                markFailed()
                throw IllegalStateException("HTTP/1 writer reported an invalid byte count")
            }
            if (accepted == 0) {
                markFailed()
                throw IOException(IOErrorKind.WriteZero, "HTTP/1 writer accepted no bytes", transferred: written)
            }
            done += accepted
        }
    }
}

/* Payload bytes inside a partially accepted chunk frame; framing is excluded. */
private func chunkPayloadAccepted(accepted: Int64, dataOffset: Int64, payloadSize: Int64): Int64 {
    if (accepted <= dataOffset) { return 0 }
    let inside = accepted - dataOffset
    if (inside >= payloadSize) { return payloadSize }
    inside
}


/*
 * One invocation's stop sources. A deadline in another clock domain is an
 * argument error; a cancelled token or drained scope stops the exchange before
 * any buffered byte is handed over.
 */
private func checkEntry(options: IOOptions, clock: Clock): Unit {
    checkDomain(options, clock)
    let stop = httpStopKind(options, clock)
    if (stop != 0) { throw IOException(IOErrorKind.fromStatusCode(stop), 0) }
}

/* Preserve an ancestor's authoritative class before considering local intent. */
func httpStopKind(options: IOOptions, clock: Clock): Int32 {
    let inherited = options.inheritedKind()
    if (inherited != 0) { return inherited }
    if (options.token.isCancellationRequested) { return IOErrorKind.Cancelled.statusCode }
    if (let Some(scope) <- TaskScope.current()) {
        if (scope.isCancellationRequested) { return IOErrorKind.Cancelled.statusCode }
    }
    if (let Some(due) <- options.deadline) {
        if (due - clock.now() <= Duration.Zero) { return IOErrorKind.TimedOut.statusCode }
    }
    0
}

/* A deadline from another clock domain is an argument error at every entry. */
private func checkDomain(options: IOOptions, clock: Clock): Unit {
    if (let Some(due) <- options.deadline) {
        if (!refEq(due.domain, clock.now().domain)) {
            throw IllegalArgumentException("Deadline belongs to another clock domain")
        }
    }
}

/* ---- head serialization ---- */

/* What the request head will declare and what the body writer must apply. */
private struct RequestWire {
    let framing: Http1BodyFraming
    let declaredLength: Option<Int64>
    let chunked: Bool

    init(framing: Http1BodyFraming, declaredLength: Option<Int64>, chunked: Bool) {
        this.framing = framing
        this.declaredLength = declaredLength
        this.chunked = chunked
    }
}

private func requestWire(body: Option<Http1MessageBody>): RequestWire {
    if (let Some(descriptor) <- body) {
        if (let Some(length) <- descriptor.length) {
            if (length == 0) {
                return RequestWire(Http1BodyFraming.Empty, Some(0), false)
            }
            return RequestWire(Http1BodyFraming.ContentLength(length), Some(length), false)
        }
        return RequestWire(Http1BodyFraming.Chunked, None, true)
    }
    RequestWire(Http1BodyFraming.Empty, None, false)
}

/* What the response head will declare, and whether body bytes follow it. */
private struct ResponseWire {
    let framing: Http1BodyFraming
    let declaredLength: Option<Int64>
    let chunked: Bool
    let sendBody: Bool

    init(framing: Http1BodyFraming, declaredLength: Option<Int64>, chunked: Bool, sendBody: Bool) {
        this.framing = framing
        this.declaredLength = declaredLength
        this.chunked = chunked
        this.sendBody = sendBody
    }
}

/*
 * A response that cannot carry a body never declares one: 1xx and 204 forbid
 * framing fields, HEAD and 304 keep the description but send no bytes, and a
 * successful CONNECT is a tunnel the HTTP/1.1 core does not assemble.
 */
private func responseWire(status: UInt16, method: HttpMethod, body: Option<Http1MessageBody>): ResponseWire {
    let connect = method.value == "CONNECT"
    if (connect && status >= 200 && status < 300) {
        throw HttpAssemblyException(
            HttpAssemblyErrorCode.TunnelNotSupported, "A successful CONNECT response is a tunnel")
    }
    if (status == 204 || status == 304) {
        if (body.isSome()) {
            throw HttpAssemblyException(
                HttpAssemblyErrorCode.BodyNotAllowed, "This HTTP/1 status cannot carry a response body")
        }
        return ResponseWire(Http1BodyFraming.Empty, None, false, false)
    }
    let headOnly = method.value == "HEAD"
    if (let Some(descriptor) <- body) {
        if (let Some(length) <- descriptor.length) {
            let framing = if (headOnly || length == 0) { Http1BodyFraming.Empty } else {
                Http1BodyFraming.ContentLength(length)
            }
            return ResponseWire(framing, Some(length), false, !headOnly)
        }
        /* Unknown length describes chunked coding even for HEAD; no bytes follow there. */
        return ResponseWire(if (headOnly) { Http1BodyFraming.Empty } else { Http1BodyFraming.Chunked },
            None, true, !headOnly)
    }
    ResponseWire(Http1BodyFraming.Empty, Some(0), false, false)
}

/* The assembly owns framing and routing fields; a caller's copy would be ambiguous. */
private func validateReservedHeaders(entries: Array<HttpHeader>, request: Bool): Unit {
    for (entry in entries) {
        if (asciiCaseEquals(entry.name, "content-length") || asciiCaseEquals(entry.name, "transfer-encoding") ||
            asciiCaseEquals(entry.name, "trailer") || asciiCaseEquals(entry.name, "upgrade")) {
            throw HttpAssemblyException(HttpAssemblyErrorCode.ReservedHeader,
                "HTTP/1 assembly writes the ${entry.name} field from the message body")
        }
        if (request && asciiCaseEquals(entry.name, "host")) {
            throw HttpAssemblyException(HttpAssemblyErrorCode.ReservedHeader,
                "HTTP/1 assembly writes the Host field from the request URL")
        }
    }
}

/* True when a `Connection` field lists `close` as its own token. */
private func connectionHasClose(entries: Array<HttpHeader>): Bool {
    for (entry in entries) {
        if (asciiCaseEquals(entry.name, "connection") && listHasToken(entry.value, "close")) { return true }
    }
    false
}

private func listHasToken(value: String, token: String): Bool {
    var start: Int64 = 0
    while (start <= value.size) {
        var end = start
        while (end < value.size && value[end] != 0x2C) { end++ }
        let left = trimTokenStart(value, start, end)
        let right = trimTokenEnd(value, left, end)
        if (right - left == token.size && asciiCaseSliceEquals(value, left, right, token)) { return true }
        if (end == value.size) { return false }
        start = end + 1
    }
    false
}

private func trimTokenStart(text: String, start: Int64, end: Int64): Int64 {
    var result = start
    while (result < end && (text[result] == 0x20 || text[result] == 0x09)) { result++ }
    result
}

private func trimTokenEnd(text: String, start: Int64, end: Int64): Int64 {
    var result = end
    while (result > start && (text[result - 1] == 0x20 || text[result - 1] == 0x09)) { result-- }
    result
}

private func asciiCaseSliceEquals(text: String, start: Int64, end: Int64, literal: String): Bool {
    for (index in start..end) {
        if (asciiFold(text[index]) != asciiFold(literal[index - start])) { return false }
    }
    true
}

private func asciiFold(value: Byte): Byte {
    if (value >= 0x41 && value <= 0x5A) { value + 32u8 } else { value }
}

private func buildRequestHead(origin: HttpOrigin, method: HttpMethod, entries: Array<HttpHeader>,
    wire: RequestWire): String {
    let builder = StringBuilder()
    builder.append(method.value)
    builder.append(" ")
    builder.append(origin.requestTarget)
    builder.append(" HTTP/1.1\r\nHost: ")
    builder.append(origin.authority)
    builder.append("\r\n")
    for (entry in entries) {
        builder.append(entry.name)
        builder.append(": ")
        builder.append(entry.value)
        builder.append("\r\n")
    }
    if (wire.chunked) { builder.append("Transfer-Encoding: chunked\r\n") }
    if (let Some(length) <- wire.declaredLength) {
        builder.append("Content-Length: ")
        builder.append(length.toString())
        builder.append("\r\n")
    }
    builder.append("\r\n")
    builder.toString()
}

private func buildResponseHead(status: UInt16, reason: String, entries: Array<HttpHeader>,
    wire: ResponseWire, addClose: Bool): String {
    let builder = StringBuilder()
    builder.append("HTTP/1.1 ")
    builder.append(status.toString())
    builder.append(" ")
    builder.append(reason)
    builder.append("\r\n")
    for (entry in entries) {
        builder.append(entry.name)
        builder.append(": ")
        builder.append(entry.value)
        builder.append("\r\n")
    }
    if (wire.chunked) { builder.append("Transfer-Encoding: chunked\r\n") }
    if (let Some(length) <- wire.declaredLength) {
        builder.append("Content-Length: ")
        builder.append(length.toString())
        builder.append("\r\n")
    }
    if (addClose) { builder.append("Connection: close\r\n") }
    builder.append("\r\n")
    builder.toString()
}

/*
 * Everything about a client request that is decidable without a connection:
 * reserved fields, a body the framing cannot carry, CONNECT and a spent
 * one-shot body. It opens nothing, so refusing a request here cannot consume a
 * valid body or leave a transport behind.
 */
private func preflightClientRequest(request: Http1ClientRequest): RequestWire {
    if (request.method.value == "CONNECT") {
        throw HttpAssemblyException(HttpAssemblyErrorCode.TunnelNotSupported,
            "CONNECT establishes a tunnel the HTTP/1.1 core does not assemble")
    }
    let entries = request.headers.entries
    validateReservedHeaders(entries, true)
    let wire = requestWire(request.body)
    if (let Some(descriptor) <- request.body) {
        if (descriptor.isSpent && !isReplayableBody(descriptor)) {
            throw HttpAssemblyException(
                HttpAssemblyErrorCode.OneShotBodyReused,
                "A one-shot HTTP/1 body was already handed to a connection")
        }
    }
    wire
}

private func isReplayableBody(body: Http1MessageBody): Bool {
    match (body.ownership) {
        case HttpBodyOwnership.OneShot => false
        case HttpBodyOwnership.Replayable => true
    }
}

/* ---- client connection ---- */

/*
 * One client-side HTTP/1.1 connection. Messages run one at a time: a response
 * must be released before the next request, which is what makes the reuse
 * decision unambiguous. The release point validates the whole message and is
 * the only place buffered pipelined bytes are carried forward.
 */
public class HttpClientConnection {
    public let origin: HttpOrigin

    private let duplex: HttpDuplex
    private let ownership: Http1ConnectionOwnership
    private let channel: Http1MessageChannel
    private let limits: HttpLimits
    private let readSize: Int64

    private let gate = Monitor()
    private let exchangeLease = HttpMessageLease()
    private var activeBody: Option<Http1BodyReader> = None
    private var reusable = true
    private var inFlight = false
    private var closed = false

    public init(origin: HttpOrigin, duplex: HttpDuplex,
        ownership!: Http1ConnectionOwnership = Http1ConnectionOwnership.Owned,
        limits!: HttpLimits = HttpLimits(), readSize!: Int64 = 8192) {
        this.origin = origin
        this.duplex = duplex
        this.ownership = ownership
        this.limits = limits
        this.readSize = readSize
        this.channel = Http1MessageChannel(duplex.reader, duplex.writer, limits, readSize)
    }

    /* True only between a successful release and the next request. */
    public prop isReusable: Bool {
        get() { synchronized(gate) { reusable && !inFlight && !closed && !channel.isFailed } }
    }

    /* A response is still outstanding on this connection. */
    prop isBusy: Bool {
        get() { synchronized(gate) { inFlight } }
    }

    /* Terminal for pooling: either it failed or it was closed. */
    prop isUnusable: Bool {
        get() { synchronized(gate) { closed || channel.isFailed } }
    }

    prop clock: Clock {
        get() { channel.clock }
    }

    public func sendRequest(request: Http1ClientRequest,
        options!: IOOptions = IOOptions()): Http1Response {
        exchange(origin, request, options)
    }

    /* A pooled transport keeps its origin; the request target belongs to the
     * current message. Only HttpClient chooses reuse across request URLs. */
    func exchange(target: HttpOrigin, request: Http1ClientRequest, options: IOOptions): Http1Response {
        synchronized(gate) {
            if (closed || channel.isFailed || inFlight) {
                throw HttpAssemblyException(HttpAssemblyErrorCode.MessageFailed,
                    "HTTP/1 client connection is closed, failed or already in flight")
            }
            exchangeLease.enter()
            inFlight = true
        }
        var delivered = false
        try {
            let response = exchangeLease.withOptions(options, { child => runExchange(target, request, child) })
            delivered = true
            response
        } finally {
            if (!delivered) { synchronized(gate) { inFlight = false } }
            exchangeLease.leave()
        }
    }

    private func runExchange(target: HttpOrigin, request: Http1ClientRequest, options: IOOptions): Http1Response {
        checkEntry(options, channel.clock)
        let wire = preflightClientRequest(request)
        let entries = request.headers.entries
        let requestKeepAlive = !connectionHasClose(entries)
        let payload = match (request.body) {
            case Some(descriptor) => Some(descriptor.open())
            case None => None<DirectReader>
        }
        try {
            if (isUnusable) { throw HttpAssemblyException(HttpAssemblyErrorCode.MessageFailed, "HTTP/1 connection closed while opening body") }
            channel.writeHead(buildRequestHead(target, request.method, entries, wire), options)
            if (let Some(source) <- payload) { channel.writeBody(source, wire.framing, options) }
            var head = channel.readResponseHead(request.method, options)
            /* Interim responses carry no body; the final one follows in order. */
            while (head.status < 200) {
                if (head.status == 101) {
                    throw HttpAssemblyException(HttpAssemblyErrorCode.UnsupportedUpgrade,
                        "HTTP/1 protocol upgrade is outside the HTTP/1.1 core")
                }
                head = channel.readResponseHead(request.method, options)
            }
            let body = Http1BodyReader(head.framing, channel.reader,
                prefetched: channel.takePending(), limits: limits, readSize: readSize,
                streamingResponse: true)
            let keepAlive = requestKeepAlive && !connectionHasClose(head.headers.entries)
            body.startLease()
            let response = Http1Response(head, body, this, keepAlive)
            synchronized(gate) {
                if (closed) { throw HttpAssemblyException(HttpAssemblyErrorCode.MessageFailed, "HTTP/1 connection closed before response delivery") }
                activeBody = Some(body)
            }
            response
        } catch (error: Exception) {
            abandon(options)
            throw error
        } catch (error: Error) {
            abandon(options)
            throw error
        }
    }

    /*
     * A failed exchange can never be completed, so the connection is finished.
     * The original failure is authoritative: cleanup cannot replace it, and the
     * owned duplex is terminated once here rather than again by the terminator.
     */
    func abandon(options: IOOptions): Unit {
        if (claimTerminal()) { terminateBestEffort(options, true) }
    }

    /* The release point: validate the message, then keep or finish the connection. */
    func completeMessage(remainder: ByteView, reusableNow: Bool, complete: Bool, options: IOOptions): Bool {
        try {
            synchronized(gate) {
                activeBody = None
                if (closed) { return false }
                if (reusableNow) {
                    channel.appendPending(remainder)
                    reusable = true
                    inFlight = false
                    return true
                }
                closed = true
                reusable = false
                inFlight = false
                channel.markFailed()
            }
        } catch (error: Exception) { abandon(options); throw error }
          catch (error: Error) { abandon(options); throw error }
        terminate(options, !complete)
        false
    }

    func checkTerminalDomain(options: IOOptions): Unit {
        checkDomain(options, channel.clock)
        if (isOwned(ownership)) { checkDomain(options, duplex.resource.clock) }
    }

    /* Do not hold the connection lock while a read returns its borrow. A
     * self-reentrant source is refused before the terminal latch is changed. */
    private func claimTerminal(): Bool {
        while (true) {
            let body = synchronized(gate) {
                if (closed) { return false }
                if (activeBody.isNone()) {
                    closed = true
                    inFlight = false
                    reusable = false
                    channel.markFailed()
                    return true
                }
                activeBody.getOrThrow()
            }
            body.endLease()
            synchronized(gate) {
                if (let Some(current) <- activeBody) {
                    if (refEq(current, body)) { activeBody = None }
                }
            }
        }
        throw IllegalStateException("Unreachable HTTP/1 close state")
    }

    private func retireExchange(): Unit {
        let pending = synchronized(gate) { activeBody }
        if (let Some(body) <- pending) { body.endWithExchange(exchangeLease) } else { exchangeLease.end() }
    }

    /* Stops using the duplex; an owned one is terminated exactly once. */
    public func discard(options!: IOOptions = IOOptions()): Unit {
        retireExchange()
        if (claimTerminal()) { terminate(options, true) }
    }

    public func close(options!: IOOptions = IOOptions()): Unit {
        checkTerminalDomain(options)
        retireExchange()
        if (claimTerminal()) { terminate(options, false) }
    }

    private func terminate(options: IOOptions, aborting: Bool): Unit {
        if (!isOwned(ownership)) { return }
        if (aborting) {
            duplex.resource.abort()
        } else {
            duplex.resource.close(options: options)
        }
    }

    /*
     * During failure unwinding the original failure is authoritative, so a
     * cleanup failure is not allowed to replace it.
     */
    private func terminateBestEffort(options: IOOptions, aborting: Bool): Unit {
        if (!isOwned(ownership)) { return }
        try {
            terminate(options, aborting)
        } catch (_: Exception) {
            ()
        } catch (_: Error) {
            ()
        }
    }
}

/*
 * One response whose body is still streaming. Releasing is mandatory before
 * the connection can carry another message: the body reader is asked whether
 * the framing was consumed exactly, and anything less finishes the connection.
 */
public class Http1Response {
    public let head: Http1ResponseHead
    public let body: Http1BodyReader

    private let connection: HttpClientConnection
    private let keepAlive: Bool
    private var released = false

    init(head: Http1ResponseHead, body: Http1BodyReader, connection: HttpClientConnection, keepAlive: Bool) {
        this.head = head
        this.body = body
        this.connection = connection
        this.keepAlive = keepAlive
    }

    private let gate = Monitor()
    private var releasing = false

    /* What a release would decide right now, without consuming anything. */
    public prop isReusable: Bool {
        get() { synchronized(gate) { !released && !releasing } && keepAlive && body.isReusable &&
            !connection.isUnusable && httpStopKind(IOOptions(), connection.clock) == 0 }
    }

    public func release(options!: IOOptions = IOOptions()): Http1Release {
        synchronized(gate) {
            if (released || releasing) { throw IllegalStateException("HTTP/1 response was already released") }
            releasing = true
        }
        try {
            connection.checkTerminalDomain(options)
            body.endLease()
            synchronized(gate) { released = true }
            try {
                let reusableNow = keepAlive && body.isReusable && !connection.isUnusable &&
                    httpStopKind(options, connection.clock) == 0
                let kept = connection.completeMessage(body.messageRemainder, reusableNow, body.isComplete, options)
                if (kept) { Http1Release.Reusable } else { Http1Release.Discarded }
            } catch (error: Exception) { connection.abandon(options); throw error }
              catch (error: Error) { connection.abandon(options); throw error }
        } finally { synchronized(gate) { releasing = false } }
    }
}

/*
 * A client over a route, holding at most one connection. The next request
 * reuses the stored connection only when the previous release left it
 * reusable; otherwise the stale connection is discarded and the route decides
 * the scheme again, so a redirect to `https` is refused here before any
 * resolution when no secure assembly is configured.
 */
public class HttpClient {
    private let route: HttpRoute
    private let limits: HttpLimits
    private let readSize: Int64

    private var connection: Option<HttpClientConnection> = None
    private var origin: Option<HttpOrigin> = None

    public init(route: HttpRoute, limits!: HttpLimits = HttpLimits(), readSize!: Int64 = 8192) {
        if (readSize <= 0) { throw IllegalArgumentException("HTTP/1 message read size must be positive") }
        this.route = route
        this.limits = limits
        this.readSize = readSize
    }

    public func request(url: String, request: Http1ClientRequest,
        options!: IOOptions = IOOptions()): Http1Response {
        let target = HttpOrigin.parse(url)
        /*
         * The caller's own budget is checked before the pool or a dial is
         * touched, so a pre-cancelled, elapsed or foreign-domain request leaves
         * a healthy pooled connection exactly as it was.
         */
        checkEntry(options, route.clock)
        /* The scheme decision is pure: a refused origin cannot evict the pool. */
        if (route.selection(target) == HttpRouteSelection.Refused) {
            throw HttpAssemblyException(
                HttpAssemblyErrorCode.SecureRouteUnavailable,
                "https requires an explicit secure assembly; refusing before any resolution or dial")
        }
        /*
         * A request that is invalid on its own terms is refused before the pool
         * is consulted, so a failed dial can never stand in for the real
         * diagnostic and a healthy pooled connection is never disturbed by a
         * request that could not have been sent anyway.
         */
        let _ = preflightClientRequest(request)
        let active = connectionFor(target, options)
        let response = try {
            active.exchange(target, request, options)
        } catch (error: Exception) {
            dropConnection(options)
            throw error
        } catch (error: Error) {
            dropConnection(options)
            throw error
        }
        response
    }

    /*
     * Reuse only while the stored connection is still usable for this origin.
     * A replacement is assembled before the old connection is discarded: a
     * failed dial therefore leaves the healthy pooled connection untouched
     * instead of trading one side effect for another.
     */
    private func connectionFor(target: HttpOrigin, options: IOOptions): HttpClientConnection {
        let same = match ((connection, origin)) {
            case (Some(_), Some(previous)) => previous.sameOrigin(target)
            case _ => false
        }
        if (let Some(existing) <- connection) {
            /*
             * A response is still outstanding. For the same origin the caller
             * gets this connection back, which refuses the overlap without
             * abandoning a body it is reading; for another origin there is no
             * honest answer either, and assembling a second connection would
             * silently discard the first. Both cases end before any dial.
             */
            if (!existing.isUnusable && existing.isBusy) {
                if (same) { return existing }
                throw HttpAssemblyException(HttpAssemblyErrorCode.MessageFailed,
                    "HTTP/1 client already has a response in flight for another origin")
            }
        }
        let reuse = match (connection) {
            case Some(existing) => same && existing.isReusable
            case None => false
        }
        if (reuse) {
            if (let Some(live) <- connection) { return live }
        }
        let acquired = route.assemble(target, options: options)
        let replacement = try {
            HttpClientConnection(target, acquired, ownership: Http1ConnectionOwnership.Owned, limits: limits, readSize: readSize)
        } catch (error: Exception) { terminateUnused(acquired.resource); throw error }
          catch (error: Error) { terminateUnused(acquired.resource); throw error }
        if (let Some(existing) <- connection) {
            try {
                existing.discard(options: options)
            } catch (error: Exception) {
                terminateUnused(acquired.resource)
                throw error
            } catch (error: Error) {
                terminateUnused(acquired.resource)
                throw error
            }
        }
        connection = Some(replacement)
        origin = Some(target)
        replacement
    }

    /*
     * A failed exchange can still leave the connection usable when the refusal
     * happened before any byte moved: a spent one-shot body or a reserved field
     * is the caller's error, not a transport failure. Only a connection that is
     * already unusable is dropped, and discarding it then is a no-op.
     */
    private func dropConnection(options: IOOptions): Unit {
        if (let Some(existing) <- connection) {
            if (existing.isUnusable) {
                existing.discard(options: options)
                connection = None
                origin = None
            }
        }
    }

    public func close(options!: IOOptions = IOOptions()): Unit {
        if (let Some(existing) <- connection) { existing.close(options: options) }
        connection = None
        origin = None
    }
}

/* ---- server connection ---- */

/* One parsed request and the streaming reader for its body. */
public class Http1ServerRequest {
    public let head: Http1RequestHead
    public let body: Http1BodyReader

    init(head: Http1RequestHead, body: Http1BodyReader) {
        this.head = head
        this.body = body
    }
}

/* What a server sends back; the assembly derives the framing fields from `body`. */
public class Http1ServerResponse {
    public let status: UInt16
    public let reason: String
    public let headers: HttpHeaders
    public let body: Option<Http1MessageBody>

    public init(status: UInt16, reason!: String = "", headers!: HttpHeaders = HttpHeaders(),
        body!: Option<Http1MessageBody> = None) {
        this.status = status
        this.reason = reason
        this.headers = headers
        this.body = body
    }
}

/*
 * One accepted HTTP/1.1 connection. The listener, the TLS handshake and the
 * protocol choice stay outside: this class receives an already accepted duplex
 * and answers requests one at a time in the caller's scope.
 *
 * Reuse requires that the request body was consumed exactly before the
 * response is sent. When it was not, the response announces `Connection: close`
 * and the connection is finished, so a partial request can never be answered
 * and then reused.
 */
public class Http1ServerConnection {
    private let duplex: HttpDuplex
    private let ownership: Http1ConnectionOwnership
    private let channel: Http1MessageChannel
    private let limits: HttpLimits
    private let readSize: Int64

    private var reusable = true
    private var closed = false
    private var current: Option<(Http1RequestHead, Http1BodyReader)> = None
    private let gate = Monitor()
    private let exchangeLease = HttpMessageLease()
    private var answering = false
    private var receiving = false

    public init(duplex: HttpDuplex,
        ownership!: Http1ConnectionOwnership = Http1ConnectionOwnership.Borrowed,
        limits!: HttpLimits = HttpLimits(), readSize!: Int64 = 8192) {
        this.duplex = duplex
        this.ownership = ownership
        this.limits = limits
        this.readSize = readSize
        this.channel = Http1MessageChannel(duplex.reader, duplex.writer, limits, readSize)
    }

    public prop isReusable: Bool {
        get() { synchronized(gate) { reusable && !closed && !channel.isFailed && !answering && !receiving && current.isNone() } }
    }

    /*
     * The next request, or `None` when the peer ended the connection cleanly at
     * a message boundary. A truncated head or an invalid framing field throws
     * and leaves the connection unusable.
     */
    public func nextRequest(options!: IOOptions = IOOptions()): Option<Http1ServerRequest> {
        synchronized(gate) {
            if (closed || !reusable || channel.isFailed) { return None<Http1ServerRequest> }
            if (current.isSome() || receiving || answering) {
                throw IllegalStateException("HTTP/1 request must be answered before the next one is read")
            }
            exchangeLease.enter()
            receiving = true
        }
        try { return exchangeLease.withOptions(options, { child => receiveAdmitted(child) }) }
        finally { synchronized(gate) { receiving = false; exchangeLease.leave() } }
    }

    private func receiveAdmitted(options: IOOptions): Option<Http1ServerRequest> {
        let head = channel.readRequestHead(options)
        if (let Some(value) <- head) {
            var prepared = false
            try {
                let body = Http1BodyReader(value.framing, channel.reader, prefetched: channel.takePending(),
                    limits: limits, readSize: readSize)
                body.startLease()
                let result = Http1ServerRequest(value, body)
                synchronized(gate) {
                    if (closed) { throw HttpAssemblyException(HttpAssemblyErrorCode.MessageFailed, "HTTP/1 server connection closed before request delivery") }
                    current = Some((value, body))
                }
                prepared = true
                return Some(result)
            } finally { if (!prepared) { channel.markFailed() } }
        }
        synchronized(gate) { reusable = false }
        None<Http1ServerRequest>
    }

    /* A final response decides reuse. Informational responses never consume
     * the request or its body lease and have their own non-final entry. */
    public func sendResponse(response: Http1ServerResponse,
        options!: IOOptions = IOOptions()): Http1Release {
        withPending(options, { head, body, child => sendFinal(response, head, body, child) })
    }

    public func sendInformational(response: Http1ServerResponse, options!: IOOptions = IOOptions()): Unit {
        withPending(options, { _, _, child =>
            checkEntry(child, channel.clock)
            validateStatusAndReason(response.status, response.reason)
            if (response.status == 101) { throw HttpAssemblyException(HttpAssemblyErrorCode.UnsupportedUpgrade, "HTTP/1 protocol upgrade is not supported") }
            if (response.status >= 200) { throw IllegalArgumentException("sendInformational requires a 1xx status") }
            if (response.body.isSome()) { throw HttpAssemblyException(HttpAssemblyErrorCode.BodyNotAllowed, "An informational response has no body") }
            let entries = response.headers.entries
            validateReservedHeaders(entries, false)
            if (response.headers.contains("connection")) { throw HttpAssemblyException(HttpAssemblyErrorCode.ReservedHeader, "An interim response does not decide connection reuse") }
            let wire = ResponseWire(Http1BodyFraming.Empty, None, false, false)
            let text = buildResponseHead(response.status, response.reason, entries, wire, false)
            try { channel.writeHead(text, child) }
            catch (error: Exception) { failResponse(child, true); throw error }
            catch (error: Error) { failResponse(child, true); throw error }
        })
    }

    private func withPending<T>(options: IOOptions, action: (Http1RequestHead, Http1BodyReader, IOOptions) -> T): T {
        let (requestHead, requestBody) = synchronized(gate) {
            if (closed) { throw HttpAssemblyException(HttpAssemblyErrorCode.MessageFailed, "HTTP/1 server connection is closed") }
            if (current.isNone() || answering) { throw IllegalStateException("HTTP/1 response requires an unanswered request") }
            exchangeLease.enter()
            answering = true
            current.getOrThrow()
        }
        try { return exchangeLease.withOptions(options, { child => action(requestHead, requestBody, child) }) }
        finally { synchronized(gate) { answering = false; exchangeLease.leave() } }
    }

    private func sendFinal(response: Http1ServerResponse, requestHead: Http1RequestHead,
        requestBody: Http1BodyReader, options: IOOptions): Http1Release {
        /*
         * Every refusal that happens before the first response byte leaves the
         * request unanswered but still answerable: the request is only consumed
         * once the head is certain to be written. Otherwise a rejected response
         * would desynchronize the connection against the peer's request order.
         */
        checkEntry(options, channel.clock)
        if (isOwned(ownership)) { checkDomain(options, duplex.resource.clock) }
        validateStatusAndReason(response.status, response.reason)
        if (response.status == 101) { throw HttpAssemblyException(HttpAssemblyErrorCode.UnsupportedUpgrade, "HTTP/1 protocol upgrade is not supported") }
        if (response.status < 200) { throw IllegalArgumentException("sendResponse requires a final HTTP status") }
        let entries = response.headers.entries
        validateReservedHeaders(entries, false)
        let wire = responseWire(response.status, requestHead.method, response.body)
        /* A body that is opened before the head is written cannot fail after it. */
        let payload = match (response.body) {
            case Some(descriptor) => if (wire.sendBody) { Some(descriptor.open()) } else { None<DirectReader> }
            case None => None<DirectReader>
        }
        if (synchronized(gate) { closed }) { throw HttpAssemblyException(HttpAssemblyErrorCode.MessageFailed, "HTTP/1 server connection closed while opening body") }
        requestBody.endLease()
        let requestEntries = requestHead.headers.entries
        let requestUsable = requestBody.isComplete && requestBody.isReusable &&
            !connectionHasClose(requestEntries)
        let callerClose = connectionHasClose(entries)
        let reusableNow = reusable && requestUsable && !callerClose && !channel.isFailed
        let addClose = !reusableNow && !callerClose
        synchronized(gate) { current = None }
        try {
            channel.writeHead(buildResponseHead(response.status, response.reason, entries, wire, addClose),
                options)
            if (let Some(source) <- payload) { channel.writeBody(source, wire.framing, options) }
            if (reusableNow) { channel.appendPending(requestBody.messageRemainder) }
        } catch (error: Exception) {
            failResponse(options, true)
            throw error
        } catch (error: Error) {
            failResponse(options, true)
            throw error
        }
        /* The head already announced the truth, so only the terminal action is left. */
        if (!reusableNow && claimTerminal()) { terminate(options, false) }
        if (reusableNow) { Http1Release.Reusable } else { Http1Release.Discarded }
    }

    private func failResponse(options: IOOptions, aborting: Bool): Unit {
        /*
         * A failed response finishes the connection: the peer is owed one
         * answer and never got a complete one, so this object refuses further
         * messages and its owner-level close becomes a no-op instead of a
         * second termination of the same duplex.
         */
        if (claimTerminal()) { terminateBestEffort(options, aborting) }
    }

    private func claimTerminal(): Bool {
        while (true) {
            let body = synchronized(gate) {
                if (closed) { return false }
                if (current.isNone()) {
                    closed = true
                    reusable = false
                    channel.markFailed()
                    return true
                }
                let (_, pendingBody) = current.getOrThrow()
                pendingBody
            }
            body.endLease()
            synchronized(gate) {
                if (let Some(pending) <- current) {
                    let (_, live) = pending
                    if (refEq(live, body)) { current = None }
                }
            }
        }
        throw IllegalStateException("Unreachable HTTP/1 close state")
    }

    private func retireExchange(): Unit {
        let pending = synchronized(gate) { current }
        if (let Some(message) <- pending) {
            let (_, body) = message
            body.endWithExchange(exchangeLease)
        } else { exchangeLease.end() }
    }

    /* Stops using the duplex; a borrowed one is left for its owner. */
    public func close(options!: IOOptions = IOOptions()): Unit {
        checkDomain(options, channel.clock)
        if (isOwned(ownership)) { checkDomain(options, duplex.resource.clock) }
        retireExchange()
        if (claimTerminal()) { terminate(options, false) }
    }

    public func abort(): Unit {
        retireExchange()
        if (claimTerminal()) { terminate(IOOptions(), true) }
    }

    private func terminate(options: IOOptions, aborting: Bool): Unit {
        if (!isOwned(ownership)) { return }
        if (aborting) {
            duplex.resource.abort()
        } else {
            duplex.resource.close(options: options)
        }
    }

    private func terminateBestEffort(options: IOOptions, aborting: Bool): Unit {
        if (!isOwned(ownership)) { return }
        try {
            terminate(options, aborting)
        } catch (_: Exception) {
            ()
        } catch (_: Error) {
            ()
        }
    }
}

private func validateStatusAndReason(status: UInt16, reason: String): Unit {
    if (status < 100 || status > 999) {
        throw IllegalArgumentException("HTTP/1 response status must contain three digits")
    }
    for (index in 0..reason.size) {
        let value = reason[index]
        if ((value < 0x20 && value != 0x09) || value == 0x7F) {
            throw IllegalArgumentException("HTTP/1 reason phrase contains a control byte")
        }
    }
}
