/*
 * Bounded Server-Sent Events reading over one already-open HTTP/2 stream.
 *
 * Reference: Wirestack `d496a242fec98cc3271f8f71b5a79a3aba60feea`,
 * `src/sse/streaming_profile_test.cj` and `src/http/sse_profile_test.cj`
 * (`http2StreamsWithoutLifetimeAccumulationAndPreservesSibling`), plus the
 * cursor handling of `src/sse/session.cj`, Apache-2.0.
 *
 * Changed for Oros - this is deliberately not Wirestack's `SseSession`:
 *   - the transport is an existing public `oros.http.Http2Stream`. The caller
 *     opened it on its own pool/connection, so this session owns exactly one
 *     logical lease and never dials, never writes a request body, never closes
 *     the connection and never touches a sibling stream;
 *   - there is no automatic resubmission. `SseSessionPolicy.maximumReconnects`
 *     is refused instead of ignored, because a resubmitted GET is a *new*
 *     logical lease here and belongs to an explicit new session built from the
 *     cursor the previous one committed;
 *   - decoding, buffering, the close token, typed stops and the rule that an
 *     incomplete event is never dispatched are the existing `SseEventReader` and
 *     `SseDecoder`. This file adds only the HTTP/2 head check, the per-body-read
 *     idle cap and the retirement of this one stream.
 *
 * Retained from the pinned cases: a bounded read buffer with no per-event
 * growth, status 200 with one `text/event-stream` media type, 204 as a normal
 * end, the committed cursor surviving EOF, `Last-Event-ID` rejected before it
 * can be submitted when it is not a legal field value, and a concurrently live
 * sibling on the same TCP connection that is unaffected by this session's normal
 * completion, cancellation or protocol failure.
 */

package oros.http.sse

import std.collection.ArrayList
import oros.concurrent.CancellationSource
import std.sync.Monitor
import oros.http.{Http2HeaderList, Http2ResponseHead, Http2Stream, HttpHeader, HttpHeaders, HttpLimits}
import oros.io.{DirectReader, DirectResource, IOErrorKind, IOException, IOOptions}
import oros.time.Clock

private enum SseHttp2End {
    | Open
    | Retiring(SseHttp2Retirement)
    | ReleaseFailed
    | Eof(String)
    | Closed
}

// Result of one release attempt, retained by its concurrent observers.
private class SseHttp2Retirement {
    let owner = Thread.currentThread
    var finished = false
    var failure: ?() -> Nothing = None
}

/*
 * One SSE body as an event source over one open HTTP/2 stream.
 *
 * `nextEvent` is the only reader; nothing runs in the background between calls.
 * Close retires this stream's lease (RST_STREAM only if the peer has not already
 * ended it) and leaves the connection and every sibling stream alone. A failure
 * closes the session with the stream's own typed `IOException`.
 */
public class SseHttp2Session <: DirectResource {
    private let stream: Http2Stream
    private let reader: SseEventReader
    private let retainedLimit: UInt64
    private let lifetime: IOOptions
    private let stop = CancellationSource()
    private let gate = Monitor()
    private var head: ?Http2ResponseHead = None
    private var end = SseHttp2End.Open
    private var active: ?Thread = None
    private var delivered: Int64 = 0

    private init(stream: Http2Stream, reader: SseEventReader, retainedLimit: UInt64, lifetime: IOOptions) {
        this.stream = stream
        this.reader = reader
        this.retainedLimit = retainedLimit
        this.lifetime = lifetime
    }

    /**
     * Wraps one HTTP/2 stream the caller already opened.
     *
     * The stream must be an SSE-shaped response the caller requested without a
     * body, so this session can own the inbound direction. `Accept` is offered by
     * the caller as an ordinary field (`accept: text/event-stream`) and the cursor
     * is supplied from the previous session's committed `lastEventId`. This
     * constructor performs no I/O; validation failures do not take the stream.
     * @param stream The transferred logical stream, never its physical connection.
     * @param limits Codec storage and per-event work bounds.
     * @param policy Never-resubmitting lifetime and active-body-read idle bounds.
     * @param readBufferBytes Maximum retained unread body chunk, 1 byte to 1 MiB.
     * @param lastEventId Cursor this response resumed from; validated, never sent.
     * @param options Parent deadline and stop, tightened by `policy.maximumDuration`.
     * @return A caller-owned pull session holding this one logical lease.
     */
    public static func attach(stream: Http2Stream, limits!: SseLimits = SseLimits(),
        policy!: SseSessionPolicy = SseSessionPolicy(), readBufferBytes!: Int64 = 16 * 1024,
        lastEventId!: String = "", options!: IOOptions = IOOptions()): SseHttp2Session {
        if (policy.maximumReconnects != 0) {
            throw IllegalArgumentException(
                "HTTP/2 SSE never resubmits automatically; attach a new stream with the committed cursor")
        }
        if (readBufferBytes < 1 || readBufferBytes > 1024 * 1024) {
            throw IllegalArgumentException("SSE read buffer must be between 1 byte and 1 MiB")
        }
        if (lastEventId.size > limits.maximumIdBytes) {
            throw SseException(SseErrorCode.IdLimit, "initial SSE cursor exceeds limit")
        }
        sseHttp2CursorField(lastEventId)
        let lifetime = options.withTimeout(policy.maximumDuration, stream.clock)
        lifetime.checkClock(stream.clock)
        let body = SseHttp2IdleBody(stream.reader(), policy.bodyReadIdle)
        let reader = SseEventReader(body, limits: limits, readBufferBytes: readBufferBytes, lastEventId: lastEventId)
        SseHttp2Session(stream, reader, limits.maximumRetainedBytes + UInt64(readBufferBytes), lifetime)
    }

    /**
     * Builds the two session-owned request fields for the caller's own
     * `openRequest` call: the `Accept` offer and, when a cursor exists, the
     * `Last-Event-ID` resume field.
     *
     * The cursor is only rendered when non-empty and is rejected as
     * `SseErrorCode.InvalidMetadata` when it is not a legal HTTP field value, so a
     * poisoned cursor can never reach the wire.
     * @param lastEventId Cursor to resume from; empty sends no field.
     */
    public static func resumeFields(lastEventId!: String = ""): Array<(String, String)> {
        sseHttp2CursorField(lastEventId)
        if (lastEventId.isEmpty()) { [("accept", "text/event-stream")] }
        else { [("accept", "text/event-stream"), ("last-event-id", lastEventId)] }
    }

    /** Last cursor committed by the decoder, retained after EOF. */
    public prop lastEventId: String {
        get() {
            synchronized(gate) {
                if (let SseHttp2End.Eof(cursor) <- end) { return cursor }
            }
            reader.lastEventId
        }
    }
    public prop sourceBytesRead: Int64 { get() { reader.sourceBytesRead } }
    /** Events authorized for delivery, not events discarded as close wins. */
    public prop eventCount: Int64 { get() { synchronized(gate) { delivered } } }
    public prop retryMilliseconds: ?UInt64 { get() { reader.retryMilliseconds } }

    /** The retained final response head fields, once the first event was requested. */
    public prop responseHeaders: ?Http2HeaderList {
        get() {
            match (synchronized(gate) { head }) {
                case Some(value) => Some(value.fields)
                case None => None<Http2HeaderList>
            }
        }
    }

    /** Status of the retained final head; 0 before it arrives. */
    public prop status: Int64 {
        get() {
            match (synchronized(gate) { head }) {
                case Some(value) => value.status
                case None => 0
            }
        }
    }

    /** The HTTP/2 stream this session owns, which is exactly one logical lease. */
    public prop streamId: UInt32 { get() { stream.id.value } }

    /** Conservative codec-plus-read-buffer reservation for this one stream. */
    public prop reservedBufferBytes: UInt64 { get() { retainedLimit } }

    public prop clock: Clock { get() { stream.clock } }

    /** True until a close or EOF wins; a retiring lease is no longer live. */
    public prop isLive: Bool { get() { synchronized(gate) { isOpenLocked() } } }

    public func isClosed(): Bool {
        synchronized(gate) {
            match (end) {
                case SseHttp2End.Eof(_) | SseHttp2End.Closed => true
                case _ => false
            }
        }
    }

    /**
     * Returns the next complete event, or `None` after 204 or peer EOF.
     *
     * The response head is checked on the first call only. No body read happens
     * until the caller asks for another event, and an incomplete trailing event is
     * discarded at EOF while the cursor committed by its `id` line survives. A
     * caller stop or the lifetime throws the stream's typed `IOException`; a
     * rejected head throws `SseException(InvalidResponse)`. Both retire only this
     * stream.
     * @param options Caller budget, tightened to the session lifetime.
     */
    public func nextEvent(options!: IOOptions = IOOptions()): ?SseEvent {
        options.checkClock(clock)
        synchronized(gate) {
            if (let SseHttp2End.Eof(_) <- end) { return None<SseEvent> }
            requireOpenLocked()
            if (active.isSome()) { throw concurrentCall() }
            active = Some(Thread.currentThread)
        }
        try {
            options.withAdditionalBudget(lifetime, clock, { parent =>
                parent.withAdditionalCancellation(stop.token, { child => pull(child) })
            })
        } catch (failure: IOException) {
            let closing = stop.token.isCancellationRequested
            retireAfterFailure()
            if (closing && failure.kind == IOErrorKind.Cancelled) { throw closedSession() }
            throw failure
        } catch (failure: Exception) { retireAfterFailure(); throw failure }
          catch (failure: Error) { retireAfterFailure(); throw failure }
        finally { synchronized(gate) { active = None; gate.notifyAll() } }
    }

    private func pull(options: IOOptions): ?SseEvent {
        let retained = match (synchronized(gate) { head }) {
            case Some(received) => received
            case None => receiveHead(options)
        }
        let produced = if (retained.status == 204) { None<SseEvent> } else { reader.nextEvent(options: options) }
        let eof = produced.isNone()
        let owner = synchronized(gate) {
            requireOpenLocked()
            options.checkActive(clock)
            if (eof) { Some(claimRetirementLocked()) }
            else { delivered++; None<SseHttp2Retirement> }
        }
        if (let Some(attempt) <- owner) { retire(attempt, options, eof: Some(reader.lastEventId), aborting: false) }
        produced
    }

    private func receiveHead(options: IOOptions): Http2ResponseHead {
        let retained = stream.awaitResponse(options: options)
        if (retained.status != 204 && !sseHttp2EventStream(retained)) {
            throw SseException(SseErrorCode.InvalidResponse,
                "SSE over HTTP/2 requires status 200 and one text/event-stream Content-Type")
        }
        synchronized(gate) {
            requireOpenLocked()
            options.checkActive(clock)
            head = Some(retained)
        }
        retained
    }

    /** Seal publication, interrupt and join the active pull, then retire the stream. */
    public func close(options!: IOOptions = IOOptions()): Unit { terminate(options, false) }

    public func abort(): Unit { terminate(IOOptions(), true) }

    private func terminate(options: IOOptions, aborting: Bool): Unit {
        options.checkClock(clock)
        let current = Thread.currentThread
        let (attempt, owns) = synchronized(gate) {
            if (let Some(pulling) <- active && pulling.id == current.id) { throw concurrentCall() }
            match (end) {
                case SseHttp2End.Open | SseHttp2End.ReleaseFailed => (claimRetirementLocked(), true)
                case SseHttp2End.Retiring(older) =>
                    if (older.owner.id == current.id) { throw concurrentCall() }
                    (older, false)
                case _ => return
            }
        }
        if (!owns) { awaitRetirement(attempt, options); return }
        try { stop.cancel() }
        finally {
            synchronized(gate) { while (active.isSome()) { gate.wait() } }
            retire(attempt, options, aborting: aborting)
        }
    }

    private func awaitRetirement(attempt: SseHttp2Retirement, options: IOOptions): Unit {
        options.withStopNotifications(clock, { => synchronized(gate) { gate.notifyAll() } }, { =>
            let failure = synchronized(gate) {
                while (!attempt.finished) {
                    options.checkActive(clock)
                    gate.wait()
                }
                attempt.failure
            }
            if (let Some(raise) <- failure) { raise() }
        })
    }

    private func retireAfterFailure(): Unit {
        let attempt = synchronized(gate) {
            if (!isOpenLocked()) { return }
            claimRetirementLocked()
        }
        try { retire(attempt, IOOptions(), aborting: true) } catch (_: Exception) {} catch (_: Error) {}
    }

    private func retire(attempt: SseHttp2Retirement, options: IOOptions, eof!: ?String = None, aborting!: Bool): Unit {
        try {
            try { reader.close() }
            finally {
                if (aborting) { stream.abort() } else { stream.close(options: options) }
            }
            settleRetirement(attempt, eof, None)
        } catch (failure: Exception) { settleRetirement(attempt, None, Some({ => throw failure })); throw failure }
          catch (failure: Error) { settleRetirement(attempt, None, Some({ => throw failure })); throw failure }
    }

    private func settleRetirement(attempt: SseHttp2Retirement, eof: ?String, failure: ?() -> Nothing): Unit {
        synchronized(gate) {
            attempt.failure = failure
            attempt.finished = true
            end = if (failure.isSome()) { SseHttp2End.ReleaseFailed }
                else if (let Some(cursor) <- eof) { SseHttp2End.Eof(cursor) }
                else { SseHttp2End.Closed }
            gate.notifyAll()
        }
    }

    private func claimRetirementLocked(): SseHttp2Retirement {
        let attempt = SseHttp2Retirement()
        end = SseHttp2End.Retiring(attempt)
        attempt
    }

    private func isOpenLocked(): Bool {
        if (let SseHttp2End.Open <- end) { true } else { false }
    }

    private func requireOpenLocked(): Unit {
        if (!isOpenLocked()) { throw closedSession() }
    }

    private func closedSession(): IOException { IOException(IOErrorKind.Closed, "SSE HTTP/2 session is closed") }

    private func concurrentCall(): SseException {
        SseException(SseErrorCode.ConcurrentOperation, "SSE HTTP/2 session already has an active owner")
    }
}

/*
 * Applies the idle cap to a body read only, exactly like the HTTP/1.1 session
 * body: time the caller spends between events is never a body read.
 */
private class SseHttp2IdleBody <: DirectReader {
    private let body: DirectReader
    private let idle: ?Duration

    init(body: DirectReader, idle: ?Duration) {
        this.body = body
        this.idle = idle
    }

    public prop clock: Clock { get() { body.clock } }

    public func read(destination: Array<Byte>, options!: IOOptions): Int64 {
        let active = if (let Some(limit) <- idle) { options.withTimeout(limit, body.clock) } else { options }
        body.read(destination, options: active)
    }
}

/*
 * The SSE response rule for HTTP/2: status 200 and exactly one `Content-Type`
 * whose media type is `text/event-stream`. The media type grammar is the reviewed
 * `HttpHeaders.hasMediaType`, so only the field list is projected here and a value
 * the HTTP field model cannot hold is an invalid response, never a caller error.
 */
private func sseHttp2EventStream(head: Http2ResponseHead): Bool {
    if (head.status != 200) { return false }
    let fields = head.fields
    let entries = ArrayList<HttpHeader>()
    var widest: Int64 = 1
    var total: Int64 = 0
    for (index in 0..fields.size) {
        if (fields.nameAt(index) != "content-type") { continue }
        let value = fields.valueAt(index)
        let width = Int64("content-type".size + value.size) + 4
        widest = max(widest, width)
        total += width
        try { entries.add(HttpHeader("content-type", value)) }
        catch (_: IllegalArgumentException) { return false }
    }
    let limits = HttpLimits(maxHeaderLineBytes: widest, maxHeaderBytes: max(total, widest),
        maxHeaderCount: max(entries.size, 1))
    let headers = try { HttpHeaders(entries: entries.toArray(), limits: limits) }
        catch (_: IllegalArgumentException) { return false }
    headers.hasMediaType("text", "event-stream")
}

/* A cursor may never smuggle framing into a request field. */
private func sseHttp2CursorField(value: String): Unit {
    if (value.isEmpty()) { return }
    let field = { byte: Byte => byte == 32u8 || byte == 9u8 }
    try {
        let _ = HttpHeader("last-event-id", value)
        if (!field(value[0]) && !field(value[value.size - 1])) { return }
    } catch (_: IllegalArgumentException) {}
    throw SseException(SseErrorCode.InvalidMetadata, "invalid initial SSE cursor")
}
