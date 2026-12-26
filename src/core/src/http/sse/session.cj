/* One-shot request policy adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/sse/session.cj and session_policy.cj (Apache-2.0). Oros owns the HTTP
 * message through the existing single pull/close owner, not a separate transport. */
package oros.http.sse

import oros.http.{Http1ClientRequest, Http1ExchangeRetirementFailure, Http1RequestAttempt, Http1Response, HttpClient,
    HttpBufferBudget, HttpHeaders, HttpMethod, HttpOrigin}
import oros.io.{DirectReader, DirectResource, IOErrorKind, IOException, IOOptions}
import oros.time.Clock

/** Bounds one HTTP event session. The idle cap applies only to active body reads. */
public struct SseSessionPolicy {
    public let maximumDuration: Duration
    public let bodyReadIdle: ?Duration
    public let maximumReconnects: Int64
    public let initialRetryDelay: Duration
    public let minimumRetryDelay: Duration
    public let maximumRetryDelay: Duration
    public let jitterPermille: Int64
    let buffers: ?HttpBufferBudget

    /** Borrow a content budget across the entire session, including reconnects.
     * The first pull reserves the codec bound plus the read chunk, not a request slot. */
    public init(buffers: HttpBufferBudget, base!: SseSessionPolicy = SseSessionPolicy()) {
        this.buffers = Some(buffers)
        maximumDuration = base.maximumDuration
        bodyReadIdle = base.bodyReadIdle
        maximumReconnects = base.maximumReconnects
        initialRetryDelay = base.initialRetryDelay
        minimumRetryDelay = base.minimumRetryDelay
        maximumRetryDelay = base.maximumRetryDelay
        jitterPermille = base.jitterPermille
    }

    public init(maximumDuration!: Duration = 5 * Duration.minute, bodyReadIdle!: ?Duration = None,
        maximumReconnects!: Int64 = 0, initialRetryDelay!: Duration = Duration.second,
        minimumRetryDelay!: Duration = 50 * Duration.millisecond, maximumRetryDelay!: Duration = 30 * Duration.second,
        jitterPermille!: Int64 = 200) {
        if (maximumDuration <= Duration.Zero || maximumDuration > 24 * Duration.hour) {
            throw IllegalArgumentException("SSE lifetime must be positive and at most 24 hours")
        }
        if (let Some(idle) <- bodyReadIdle && idle <= Duration.Zero) {
            throw IllegalArgumentException("SSE body read idle cap must be positive")
        }
        if (maximumReconnects < 0 || maximumReconnects > 1000 || minimumRetryDelay <= Duration.Zero ||
            maximumRetryDelay < minimumRetryDelay || maximumRetryDelay > Duration.hour ||
            initialRetryDelay < minimumRetryDelay || initialRetryDelay > maximumRetryDelay ||
            jitterPermille < 0 || jitterPermille > 1000) {
            throw IllegalArgumentException("SSE reconnect policy exceeds its bounds")
        }
        this.maximumDuration = maximumDuration
        this.bodyReadIdle = bodyReadIdle
        this.maximumReconnects = maximumReconnects
        this.initialRetryDelay = initialRetryDelay
        this.minimumRetryDelay = minimumRetryDelay
        this.maximumRetryDelay = maximumRetryDelay
        this.jitterPermille = jitterPermille
        buffers = None
    }
}

/** Pull-owned event session. Only an explicit EventSource policy may resubmit a GET. */
public class SseSession {
    private let reader: SseEventReader
    private let lifetime: IOOptions

    private init(reader: SseEventReader, lifetime: IOOptions) {
        this.reader = reader
        this.lifetime = lifetime
    }

    /** The first receive sends the request. Accept is set to text/event-stream;
     * the caller's method, body and other headers (including Last-Event-ID) remain intact. */
    public static func oneShot(client: HttpClient, url: String, request: Http1ClientRequest,
        limits!: SseLimits = SseLimits(), policy!: SseSessionPolicy = SseSessionPolicy(),
        readBufferBytes!: Int64 = 16 * 1024, options!: IOOptions = IOOptions()): SseSession {
        let lifetime = options.withTimeout(policy.maximumDuration, client.clock)
        let headers = HttpHeaders.builder(limits: client.limits)
        for (field in request.headers.entries) {
            if (field.name.toAsciiLower() != "accept") { headers.add(field.name, field.value) }
        }
        headers.add("Accept", "text/event-stream")
        let outgoing = Http1ClientRequest(request.method, request.timeouts, continueWait: request.continueWait,
            headers: headers.build(), body: request.body)
        withHttpResponse(client.clock, { child => client.request(url, outgoing, options: child) }, lifetime,
            policy, limits, readBufferBytes)
    }

    /** Starts a lazy, bodyless HTTP/1 GET. Owns Accept and Last-Event-ID.
     * Reconnect is opt-in; the parsed cursor does not acknowledge processing. */
    public static func eventSource(client: HttpClient, url: String, headers!: HttpHeaders = HttpHeaders(),
        limits!: SseLimits = SseLimits(), policy!: SseSessionPolicy = SseSessionPolicy(),
        readBufferBytes!: Int64 = 16 * 1024, options!: IOOptions = IOOptions()): SseSession {
        let origin = HttpOrigin.parse(url)
        let lifetime = options.withTimeout(policy.maximumDuration, client.clock)
        let builder = HttpHeaders.builder(limits: client.limits)
        for (field in headers.entries) {
            let name = field.name.toAsciiLower()
            if (name != "accept" && name != "last-event-id") { builder.add(field.name, field.value) }
        }
        builder.add("Accept", "text/event-stream")
        let template = builder.build()
        let get = HttpMethod("GET")
        let withoutId = Http1ClientRequest(get, headers: template)
        let open: (String, IOOptions, (IOOptions) -> Unit) -> Http1RequestAttempt = { cursor, child, claim =>
            let outgoing = if (cursor.isEmpty()) { withoutId } else {
                let fields = HttpHeaders.builder(limits: client.limits)
                for (entry in template.entries) { fields.add(entry.name, entry.value) }
                try { fields.add("Last-Event-ID", cursor) }
                catch (error: Exception) {
                    throw SseException(SseErrorCode.InvalidMetadata, "SSE cursor cannot be sent as a header", cause: Some(error))
                }
                Http1ClientRequest(get, headers: fields.build())
            }
            claim(child)
            client.requestAttempt(origin, outgoing, options: child)
        }
        let body = SseHttpBody(client.clock, open, lifetime, policy.bodyReadIdle, singleUse: false)
        let driver = SseReconnect(body, policy)
        SseSession(SseEventReader(body, limits, "", readBufferBytes, SseSourceMode.Resumable(driver),
            policy.buffers), lifetime)
    }

    internal static func withHttpResponse(clock: Clock, open: (IOOptions) -> Http1Response, lifetime: IOOptions,
        policy: SseSessionPolicy, limits: SseLimits, readBufferBytes: Int64): SseSession {
        let body = SseHttpBody(clock, { _, options, _ => Http1RequestAttempt.Response(open(options)) },
            lifetime, policy.bodyReadIdle, singleUse: true)
        SseSession(SseEventReader(body, limits, "", readBufferBytes, SseSourceMode.Owned, policy.buffers), lifetime)
    }

    public prop lastEventId: String { get() { reader.lastEventId } }
    public prop retryMilliseconds: ?UInt64 { get() { reader.retryMilliseconds } }
    public prop lastFailure: ?Exception { get() { reader.sessionFailure } }
    public prop reconnectCount: Int64 { get() { reader.reconnectCount } }
    public func receive(): ?SseEvent { reader.nextBoundedEvent(lifetime) }
    public func isClosed(): Bool { reader.isClosed }
    public func close(): Unit { reader.close() }
}

/* Called only by the active owner in SseEventReader, including release. A
 * response is owned as soon as request returns and never published to an
 * application. If the child stop already won, the same callback aborts it;
 * otherwise the reader's release path owns it. An HTTP request that throws
 * before returning still owns its unfinished exchange inside HttpClient. */
class SseHttpBody <: DirectReader & DirectResource {
    private let clockValue: Clock
    private var acquire: ?((String, IOOptions, (IOOptions) -> Unit) -> Http1RequestAttempt)
    private let singleUse: Bool
    private let lifetime: IOOptions
    private let bodyReadIdle: ?Duration
    private var response: ?Http1Response = None
    private var handoffFailure: ?(() -> Unit) = None
    private var closed = false
    private var noContent = false

    init(clock: Clock, open: (String, IOOptions, (IOOptions) -> Unit) -> Http1RequestAttempt,
        lifetime: IOOptions, bodyReadIdle: ?Duration, singleUse!: Bool) {
        this.clockValue = clock
        this.acquire = Some(open)
        this.lifetime = lifetime
        this.bodyReadIdle = bodyReadIdle
        this.singleUse = singleUse
    }

    public prop clock: Clock { get() { clockValue } }

    prop needsResponse: Bool { get() { response.isNone() && !noContent } }
    prop isNoContent: Bool { get() { noContent } }

    public func read(destination: Array<Byte>, options!: IOOptions): Int64 {
        if (needsResponse) {
            match (open("", options, { _ => () })) {
                case Http1RequestAttempt.Response(opened) => install(opened, options)
                case Http1RequestAttempt.Failed(error, _) => throw error
            }
        }
        if (noContent) { return 0 }
        readBody(destination, options)
    }

    func readResumable(destination: Array<Byte>, options: IOOptions): SseReadResult {
        if (noContent) { return SseReadResult(0) }
        try { SseReadResult(readBody(destination, options)) }
        catch (error: IOException) {
            /* A stopped body read may own a verified prefix, but that stop
             * (including the per-read idle bound) ends event publication. */
            if (error.kind == IOErrorKind.Cancelled || error.kind == IOErrorKind.TimedOut || error.kind == IOErrorKind.Closed) {
                throw error
            }
            let admissible = sseRecoverableBody(error) && response.getOrThrow().body.failurePrefixAllowsReplay
            SseReadResult(error.transferred, failure: Some(SseReadFailure(error, admissible)))
        }
    }

    func openResumable(cursor: String, options: IOOptions, claim: (IOOptions) -> Unit): ?SseReadFailure {
        match (open(cursor, options, claim)) {
            case Http1RequestAttempt.Response(opened) => install(opened, options); None
            case Http1RequestAttempt.Failed(error, phase) =>
                if (let Some(io) <- (error as IOException)) { return Some(SseReadFailure(io, sseRecoverableOpen(phase, io))) }
                throw error
        }
    }

    private func open(cursor: String, options: IOOptions, claim: (IOOptions) -> Unit): Http1RequestAttempt {
        let invoke = acquire.getOrThrow()
        if (singleUse) { acquire = None }
        let result = try { invoke(cursor, options, claim) }
            catch (error: Http1ExchangeRetirementFailure) { rejectUnretired(error) }
        if (let Http1RequestAttempt.Failed(failure, _) <- result &&
            let Some(error) <- (failure as Http1ExchangeRetirementFailure)) { rejectUnretired(error) }
        result
    }

    private func rejectUnretired(error: Http1ExchangeRetirementFailure): Nothing {
        handoffFailure = Some({ => error.rethrowRetirement() })
        throw error.primary
    }

    private func install(opened: Http1Response, options: IOOptions): Unit {
        try {
            options.checkActive(clock)
            if (opened.head.status != 204 && (opened.head.status != 200 ||
                !opened.head.headers.hasMediaType("text", "event-stream"))) {
                throw SseException(SseErrorCode.InvalidResponse, "SSE requires status 200 and one text/event-stream Content-Type")
            }
        } catch (error: Exception) {
            try { retireOnHandoff(opened, aborting: true) } finally { throw error }
        } catch (error: Error) {
            try { retireOnHandoff(opened, aborting: true) } finally { throw error }
        }
        if (opened.head.status == 204) {
            retireOnHandoff(opened, aborting: false)
            noContent = true
        } else { response = Some(opened) }
    }

    private func readBody(destination: Array<Byte>, options: IOOptions): Int64 {
        let active = if (let Some(idle) <- bodyReadIdle) { options.withTimeout(idle, clock) } else { options }
        response.getOrThrow().read(destination, options: active)
    }

    func retireResponse(options: IOOptions, discard!: Bool): Unit {
        if (let Some(owned) <- response) {
            response = None
            if (discard) { owned.abort() } else { owned.close(options: options) }
        }
    }

    public func close(options!: IOOptions): Unit { release(false) }
    public func abort(): Unit { release(true) }
    public func isClosed(): Bool { closed }

    /* The adapter has not installed this response. Preserve the primary
     * receive result; its owner obtains retirement failure from close. */
    private func retireOnHandoff(opened: Http1Response, aborting!: Bool): Unit {
        try {
            if (aborting) { opened.abort() } else { opened.close(options: lifetime) }
        }
        catch (error: Exception) { handoffFailure = Some({ => throw error }); throw error }
        catch (error: Error) { handoffFailure = Some({ => throw error }); throw error }
    }

    private func release(discard: Bool): Unit {
        closed = true
        acquire = None
        retireResponse(lifetime, discard: discard)
        if (let Some(raise) <- handoffFailure) {
            handoffFailure = None
            raise()
        }
    }
}
