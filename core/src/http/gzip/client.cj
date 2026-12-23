/* Adapted from Wirestack src/gzip/client.cj at d496a242fec98cc3271f8f71b5a79a3aba60feea
 * (Apache-2.0). A selected codec owns an Oros HTTP message, not its connection pool. */
package oros.http.gzip

import oros.http.{Http1BodyFraming, Http1ClientRequest, Http1Response, HttpBufferBudget, HttpBufferLease,
    HttpClient, HttpHeaders, HttpLimits, HttpTrailer}
import oros.io.{IOErrorKind, IOException, IOOptions}
import std.sync.AtomicBool

/* Opt-in. Plain HttpClient.request never adds Accept-Encoding or interprets Content-Encoding. */
public class GzipClient {
    private let client: HttpClient
    private let limits: GzipLimits
    private let passThroughUnsupported: Bool

    private let buffers: ?HttpBufferBudget
    private let totalTimeout: ?Duration

    /** Borrow the optional shared budget. Non-HEAD requests reserve the decoder bound
     * before sending; only a decoded response retains that charge after handoff. */
    public init(client: HttpClient, limits!: GzipLimits = GzipLimits(), passThroughUnsupported!: Bool = false,
        buffers!: ?HttpBufferBudget = None) {
        this(client, limits, passThroughUnsupported, buffers, None)
    }

    /** The positive timeout starts once per request before buffer admission.
     * It can shorten, never extend, the caller's deadline. It covers reads
     * and buffered decoding, but does not close an unattended response. */
    public init(client: HttpClient, requestTimeout: Duration, limits!: GzipLimits = GzipLimits(),
        passThroughUnsupported!: Bool = false, buffers!: ?HttpBufferBudget = None) {
        this(client, limits, passThroughUnsupported, buffers, Some(requestTimeout))
    }

    private init(client: HttpClient, limits: GzipLimits, passThroughUnsupported: Bool,
        buffers: ?HttpBufferBudget, timeout: ?Duration) {
        if (let Some(cap) <- timeout && cap <= Duration.Zero) {
            throw IllegalArgumentException("gzip request timeout must be positive")
        }
        this.client = client
        this.limits = limits
        this.passThroughUnsupported = passThroughUnsupported
        this.buffers = buffers
        totalTimeout = timeout
    }

    public func request(url: String, request: Http1ClientRequest, options!: IOOptions = IOOptions()): GzipResponse {
        let effective = if (let Some(cap) <- totalTimeout) { options.withTimeout(cap, client.clock) } else { options }
        let outgoing = gzipOffer(request, client.limits)
        let lease = if (request.method.value != "HEAD" && let Some(budget) <- buffers) {
            Some(budget.reserve(limits.maximumRetainedBytes, client.clock, options: effective))
        } else { None<HttpBufferLease> }
        var opened = false
        let wire = try {
            let response = client.request(url, outgoing, options: effective)
            opened = true
            response
        } finally {
            if (!opened && let Some(held) <- lease) { held.close() }
        }
        attach(wire, request.method.value, lease, effective)
    }

    private func attach(wire: Http1Response, method: String, lease: ?HttpBufferLease, options: IOOptions): GzipResponse {
        var handedOff = false
        var retained = false
        try {
            let status = wire.head.status
            let bodyless = method == "HEAD" || status < 200 || status == 204 || status == 205 || status == 304 ||
                wire.head.framing == Http1BodyFraming.Tunnel
            let decode = !bodyless && selectCoding(wire.head.headers, passThroughUnsupported)
            let headers = if (decode) { gzipDecodedHeaders(wire.head.headers, client.limits) } else { wire.head.headers }
            let decoder = if (decode) {
                Some(GzipDecoder(wire, limits, { verified =>
                    if (let Some(held) <- lease) { held.close() }
                    if (verified) { wire.close(options: options) } else { wire.abort() }
                }))
            } else { None<GzipDecoder> }
            let response = GzipResponse(wire, headers, decoder, options)
            retained = decode
            handedOff = true
            response
        } finally {
            if (!retained && let Some(held) <- lease) { held.close() }
            if (!handedOff) {
                try { wire.abort() } catch (_: Exception) {} catch (_: Error) {}
            }
        }
    }
}

/* The original request budget covers every body pull and every bounded batch of CPU work. */
public class GzipResponse {
    private let wire: Http1Response
    private let decoder: ?GzipDecoder
    private let options: IOOptions
    private let rawEof = AtomicBool(false)
    public let headers: HttpHeaders
    public prop wireHeaders: HttpHeaders { get() { wire.head.headers } }
    public prop status: UInt16 { get() { wire.head.status } }
    public prop wireContentLength: ?Int64 { get() {
        match (wire.head.framing) { case Http1BodyFraming.ContentLength(count) => Some(count); case _ => None<Int64> }
    } }
    public prop contentLength: ?Int64 { get() { if (decoder.isSome()) { None<Int64> } else { wireContentLength } } }
    public prop isDecoded: Bool { get() { decoder.isSome() } }
    public prop encodedBytesRead: Int64 { get() { match (decoder) { case Some(d) => d.encodedBytesRead; case None => 0 } } }
    public prop decodedBytes: Int64 { get() { match (decoder) { case Some(d) => d.decodedBytes; case None => 0 } } }
    public prop memberCount: Int64 { get() { match (decoder) { case Some(d) => d.memberCount; case None => 0 } } }
    public prop integrityVerified: Bool { get() { match (decoder) { case Some(d) => d.integrityVerified; case None => false } } }
    public prop trailer: ?HttpTrailer { get() {
        if (let Some(d) <- decoder && !d.integrityVerified) { return None }
        wire.body.trailer
    } }

    internal init(wire: Http1Response, headers: HttpHeaders, decoder: ?GzipDecoder, options: IOOptions) {
        this.wire = wire; this.headers = headers; this.decoder = decoder; this.options = options
    }

    public func read(destination: Array<Byte>): Int64 {
        if (let Some(d) <- decoder) { return d.read(destination, options: options) }
        if (rawEof.load()) { return 0 }
        try {
            let count = wire.read(destination, options: options)
            if (count == 0 && !destination.isEmpty()) { wire.close(options: options); rawEof.store(true) }
            count
        } catch (error: IOException) {
            if (error.kind != IOErrorKind.Busy) { discardWire() }; throw error
        } catch (error: Exception) { discardWire(); throw error }
          catch (error: Error) { discardWire(); throw error }
    }

    private func discardWire(): Unit { try { wire.abort() } catch (_: Exception) {} catch (_: Error) {} }
    public func close(): Unit {
        match (decoder) { case Some(d) => d.close(); case None => wire.close(options: options) }
    }
}

internal func gzipOffer(request: Http1ClientRequest, limits: HttpLimits): Http1ClientRequest {
    let value = gzipAcceptEncodingValue(request.headers.getAll("accept-encoding"))
    if (let Some(offer) <- value) {
        let builder = HttpHeaders.builder(limits: limits)
        for (entry in request.headers.entries) { builder.add(entry.name, entry.value) }
        Http1ClientRequest(request.method, request.timeouts, continueWait: request.continueWait,
            headers: builder.add("Accept-Encoding", offer).build(), body: request.body)
    } else { request }
}

private func selectCoding(headers: HttpHeaders, passThrough: Bool): Bool {
    match (gzipSelectedCoding(headers.getAll("content-encoding"))) {
        case GzipCoding.Gzip => true
        case GzipCoding.Plain => false
        case GzipCoding.Other =>
            if (passThrough) { false }
            else { throw GzipException(GzipErrorCode.UnsupportedCoding, "unsupported or layered HTTP content coding") }
    }
}

internal func gzipDecodedHeaders(original: HttpHeaders, limits: HttpLimits): HttpHeaders {
    let builder = HttpHeaders.builder(limits: limits)
    for (entry in original.entries) {
        if (!gzipStripsDecodedField(entry.name)) { builder.add(entry.name, entry.value) }
    }
    builder.build()
}
