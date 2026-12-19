/*
 * Explicit HTTP/2 gzip response decoding over an existing public
 * `oros.http.Http2Stream`.
 *
 * Reference: Wirestack `d496a242fec98cc3271f8f71b5a79a3aba60feea`,
 * `src/gzip/client.cj` (`GzipClient`, `GzipResponse`) and the HTTP/2 gzip
 * acceptance cases in `src/gzip/native_test.cj`
 * (`http2GzipCloseAndMalformedMemberLeaveActiveSiblingAlive`,
 * `http2TypedStreamCancellationReclaimsDecoderWithoutClosingSibling`), Apache-2.0.
 *
 * Changed for Oros: there is no second connection or protocol engine here.
 * `Http2Connection` still owns the reader and writer tasks, the caller still
 * starts it, awaits readiness and finishes it, and `Http2Stream` still owns its
 * two directions. This package only decides the response coding, projects the
 * decoded header view, and wraps the stream's retained body in the existing
 * `GzipDecoder`.
 *
 * Consequences that belong to the public contract:
 *   - `requestFields` supplies the one `accept-encoding: gzip` offer the caller
 *     passes to `Http2Connection.openRequest`; a caller value always wins, so
 *     an explicit `identity` or `br` is never rewritten.
 *   - `attach` awaits the retained final head and answers one of three ways:
 *     decode `gzip`, pass the body through untouched, or reject a layered or
 *     unknown coding with `GzipErrorCode.UnsupportedCoding`. A rejected or
 *     failed stream is released with `Http2Stream.close`/`abort`, which is
 *     stream-scoped: a sibling stream and the connection stay alive.
 *   - The decoded header view omits `content-encoding`, the compressed
 *     `content-length`, framing and the representation validators that describe
 *     the encoded bytes. The wire head stays readable through `wireHeaders`.
 *   - Trailers are visible only after the member trailer and physical stream
 *     end are verified, so unverified output is never presented as final.
 *   - No automatic replay: a reset, cancelled or malformed stream is reported,
 *     never resubmitted, and `close`/`abort` never close the connection.
 */

package oros.http.gzip

import std.collection.ArrayList
import std.sync.AtomicBool
import oros.http.{Http2HeaderList, Http2ResponseHead, Http2Stream, HttpBufferBudget, HttpBufferLease,
    HttpHeader, HttpHeaders, HttpLimits}
import oros.io.{DirectReader, DirectResource, IOErrorKind, IOException, IOOptions}
import oros.time.Clock

/* Field overhead of one HTTP field line: name, value, ": " and CRLF. Used only
 * to bound the decoded view of a head the protocol layer already admitted. */
private let gzipHttp2FieldOverhead: Int64 = 4

/*
 * One explicit HTTP/2 gzip negotiation policy.
 *
 * It owns no connection: the caller keeps its `Http2Connection` and the stream
 * lifecycle. `limits` bounds the decoder, `passThroughUnsupported` decides
 * whether an unknown or layered coding is returned raw instead of rejected.
 */
public class GzipHttp2Policy {
    private let limits: GzipLimits
    private let passThroughUnsupported: Bool
    private let buffers: ?HttpBufferBudget

    /** Creates one policy; absolute limits always win over the pass-through flag.
     * @param limits Absolute input/output and fixed-work bounds for the decoder.
     * @param passThroughUnsupported Return unknown or layered codings raw when true.
     * @param buffers Borrowed content budget. Only gzip streams reserve storage, after the final head.
     */
    public init(limits!: GzipLimits = GzipLimits(), passThroughUnsupported!: Bool = false,
        buffers!: ?HttpBufferBudget = None) {
        this.buffers = buffers
        this.limits = limits
        this.passThroughUnsupported = passThroughUnsupported
    }

    /**
     * Returns the regular request fields for `Http2Connection.openRequest`,
     * adding `accept-encoding: gzip` only when the caller supplied none.
     *
     * A caller's `Accept-Encoding` wins verbatim, including `identity` and
     * codings this package cannot decode; caller field names and order are
     * retained exactly as given, and only the added offer is lowercase, which
     * is the spelling HTTP/2 requires for a field this package originates.
     * @param existing Caller regular fields in wire order.
     */
    public func requestFields(existing!: Array<(String, String)> = []): Array<(String, String)> {
        let supplied = ArrayList<String>()
        for (entry in existing) {
            if (entry[0].toAsciiLower() == "accept-encoding") { supplied.add(entry[1]) }
        }
        let offer = gzipAcceptEncodingValue(supplied.toArray())
        if (offer.isNone()) { return existing }
        let fields = ArrayList<(String, String)>()
        for (entry in existing) { fields.add(entry) }
        fields.add(("accept-encoding", gzipAcceptEncoding))
        fields.toArray()
    }

    /**
     * Awaits the retained final head and returns the owned response view.
     *
     * A bodyless exchange (`HEAD`, 1xx/204/205/304) never applies the coding
     * policy, so even an invalid coding is retained as sent. A stream whose
     * coding is rejected or whose head fails is closed before the failure
     * propagates; that release is stream-scoped and never terminates the
     * connection or a sibling stream.
     * @param stream Stream the caller opened on its own connection.
     * @param method Original request method, used for the `HEAD` body rule.
     * @param options Caller budget for the head wait and the terminal close.
     */
    public func attach(stream: Http2Stream, method: String, options!: IOOptions = IOOptions()): GzipHttp2Response {
        var handedOff = false
        var reserved: ?HttpBufferLease = None
        try {
            let head = stream.awaitResponse(options: options)
            let bodyless = method == "HEAD" || head.status < 200 || head.status == 204 ||
                head.status == 205 || head.status == 304
            let coding = if (bodyless) {
                GzipCoding.Plain
            } else {
                gzipSelectedCoding(head.fields.all("content-encoding"))
            }
            let other = match (coding) { case GzipCoding.Other => true; case _ => false }
            if (other && !passThroughUnsupported) {
                throw GzipException(GzipErrorCode.UnsupportedCoding, "unsupported or layered HTTP content coding")
            }
            let decoded = match (coding) { case GzipCoding.Gzip => true; case _ => false }
            let view = gzipHttp2HeaderView(head.fields, decoded)
            let body = stream.reader()
            let decoder = if (decoded) {
                if (let Some(budget) <- buffers) {
                    reserved = Some(budget.reserveForOpenStream(
                        limits.maximumRetainedBytes, stream.clock, options: options))
                }
                let lease = reserved
                Some(GzipDecoder(body, limits, { verified =>
                    if (let Some(held) <- lease) { held.close() }
                    if (verified) { stream.close(options: options) } else { stream.abort() }
                }))
            } else { None<GzipDecoder> }
            let response = GzipHttp2Response(stream, head, view, body, decoder, options)
            handedOff = true
            response
        } finally {
            if (!handedOff) {
                if (let Some(held) <- reserved) { held.close() }
                try { stream.close(options: options) } catch (_: Exception) {} catch (_: Error) {}
            }
        }
    }
}

/*
 * One raw or decoded HTTP/2 response body.
 *
 * The stream remains the owner of the inbound direction; this type only reads
 * through its retained reader and releases that one stream. A read that returns
 * zero with a non-empty destination is the stream's real end, never a synthetic
 * EOF, and a decoded failure reports the plaintext this call wrote as
 * `IOException.transferred`.
 */
public class GzipHttp2Response <: DirectReader & DirectResource {
    /** The stream this response owns; closing it never closes the connection. */
    public let stream: Http2Stream
    /** The retained wire head, including the coding and compressed length. */
    public let wireHeaders: Http2HeaderList
    private let head: Http2ResponseHead
    private let body: DirectReader
    private let decoder: ?GzipDecoder
    private let options: IOOptions
    private let headerView: HttpHeaders
    private let rawEof = AtomicBool(false)

    internal init(stream: Http2Stream, head: Http2ResponseHead, headers: HttpHeaders,
        body: DirectReader, decoder: ?GzipDecoder, options: IOOptions) {
        this.stream = stream
        this.head = head
        this.wireHeaders = head.fields
        this.headerView = headers
        this.body = body
        this.decoder = decoder
        this.options = options
    }

    public prop clock: Clock { get() { stream.clock } }
    /** Response status, unchanged from the final head. */
    public prop status: Int64 { get() { head.status } }
    /** Decoded view: coding, compressed length and validators of encoded bytes are omitted. */
    public prop headers: HttpHeaders { get() { headerView } }
    /** True only when this optional wrapper selected gzip decoding. */
    public prop isDecoded: Bool { get() { decoder.isSome() } }
    /** Declared compressed wire length, never asserted as the decoded length.
     * A repeated or non-decimal field states no single length, so none is claimed. */
    public prop wireContentLength: ?Int64 { get() {
        let declared = wireHeaders.all("content-length")
        if (declared.size != 1) { return None<Int64> }
        gzipHttp2Length(declared[0])
    } }
    /** Decoded length is unknown until verified EOF and never the wire length. */
    public prop contentLength: ?Int64 { get() { if (decoder.isSome()) { None<Int64> } else { wireContentLength } } }
    /** Compressed bytes actually read, including bounded read-ahead. */
    public prop encodedBytesRead: Int64 { get() { match (decoder) { case Some(d) => d.encodedBytesRead; case None => 0 } } }
    /** Cumulative plaintext produced; a later integrity failure does not reduce it. */
    public prop decodedBytes: Int64 { get() { match (decoder) { case Some(d) => d.decodedBytes; case None => 0 } } }
    /** Accepted gzip members; zero for a raw view. */
    public prop memberCount: Int64 { get() { match (decoder) { case Some(d) => d.memberCount; case None => 0 } } }
    /** True only after the gzip trailer and the stream end are both verified. */
    public prop integrityVerified: Bool { get() {
        match (decoder) { case Some(d) => d.integrityVerified; case None => false }
    } }
    /** Trailers are retained only once the decoded body is verified as final. */
    public prop trailers: ?Http2HeaderList { get() {
        if (let Some(d) <- decoder && !d.integrityVerified) { return None<Http2HeaderList> }
        stream.trailers
    } }

    /**
     * Reads the next body bytes.
     *
     * A zero return with a non-empty destination means the stream ended; an
     * empty destination never consumes input. Raw reads report the stream's own
     * exceptions, and a non-`Busy` failure releases the stream.
     * @param destination Caller-owned output buffer, never retained or expanded.
     */
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        if (let Some(d) <- decoder) { return d.read(destination, options: options) }
        if (rawEof.load()) { return 0 }
        try {
            let count = body.read(destination, options: options)
            if (count == 0 && !destination.isEmpty()) {
                stream.close(options: options)
                rawEof.store(true)
            }
            count
        } catch (error: IOException) {
            if (error.kind != IOErrorKind.Busy) { discard() }
            throw error
        } catch (error: Exception) { discard(); throw error }
          catch (error: Error) { discard(); throw error }
    }

    /** Releases this stream once; a decoded body is stopped and its source joined. */
    public func close(options!: IOOptions = IOOptions()): Unit {
        match (decoder) { case Some(d) => d.close(); case None => stream.close(options: options) }
    }

    /** Releases this stream once; a release failure is reported, not hidden. */
    public func abort(): Unit {
        match (decoder) {
            case Some(d) => d.close()
            case None => stream.abort()
        }
    }

    public func isClosed(): Bool { stream.isClosed() }

    private func discard(): Unit { try { stream.abort() } catch (_: Exception) {} catch (_: Error) {} }
}

/*
 * Builds the published header view. `decoded` selects the omission of the
 * coding, the compressed length, framing and the validators of encoded bytes;
 * the wire head keeps every field.
 *
 * Pseudo-fields are protocol metadata, not HTTP fields: `:status` is exposed
 * through `status`, so it never enters the field collection (an `HttpHeaders`
 * name must be a token and cannot start with a colon).
 *
 * The view imposes no second admission: the protocol layer already bounded the
 * field list, so the view limits are derived from these same fields and cannot
 * reject a head that was accepted on the wire. A field the HTTP field model
 * cannot represent is a peer format failure, never a caller error, so the one
 * field authority reports it as `InvalidData` instead of leaking its own
 * argument exception.
 */
private func gzipHttp2HeaderView(fields: Http2HeaderList, decoded: Bool): HttpHeaders {
    var total: Int64 = 0
    var widest: Int64 = 0
    var regular: Int64 = 0
    for (index in 0..fields.size) {
        let line = Int64(fields.nameAt(index).size + fields.valueAt(index).size) + gzipHttp2FieldOverhead
        widest = max(widest, line)
        total += line
        if (!gzipHttp2IsPseudoField(fields.nameAt(index))) { regular++ }
    }
    let line = max(widest, 1)
    let limits = HttpLimits(maxHeaderLineBytes: line, maxHeaderBytes: max(total, line),
        maxHeaderCount: max(regular, 1))
    let entries = ArrayList<HttpHeader>()
    try {
        for (index in 0..fields.size) {
            let name = fields.nameAt(index)
            if (!gzipHttp2IsPseudoField(name) && (!decoded || !gzipStripsDecodedField(name))) {
                entries.add(HttpHeader(name, fields.valueAt(index)))
            }
        }
        return HttpHeaders(entries: entries.toArray(), limits: limits)
    } catch (_: IllegalArgumentException) {
        throw IOException(IOErrorKind.InvalidData, "HTTP/2 response field is not representable as an HTTP field")
    }
}

/* Pseudo-fields carry protocol metadata, never a printable HTTP field. */
private func gzipHttp2IsPseudoField(name: String): Bool {
    !name.isEmpty() && name[0] == 0x3A
}

/* Parses a `content-length` value; anything but decimal digits is unknown. */
private func gzipHttp2Length(text: String): ?Int64 {
    if (text.isEmpty()) { return None<Int64> }
    var value: Int64 = 0
    for (index in 0..text.size) {
        let byte = text[index]
        if (byte < 0x30 || byte > 0x39) { return None<Int64> }
        let digit = Int64(byte - 0x30)
        if (value > (Int64.Max - digit) / 10) { return None<Int64> }
        value = value * 10 + digit
    }
    Some(value)
}
