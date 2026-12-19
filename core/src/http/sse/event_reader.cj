/*
 * Incremental SSE event extraction from an already-open byte stream.
 *
 * Adapted from the pull loop of Wirestack `src/sse/session.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-content.md).
 *
 * Changed for Oros — this is deliberately not Wirestack's `SseSession`:
 *   - there is no HTTP client, no request submission, no `Accept:
 *     text/event-stream` negotiation, no status/content-type check, no
 *     `Last-Event-ID` header and no reconnection or backoff. Those belong to a
 *     session assembled over `oros.http`, which is a separate review;
 *   - the source is a borrowed `oros.io.DirectReader`. Each read inherits the
 *     caller's deadline and stops, with this reader's close token added;
 *   - there is no event queue: one event is decoded per call and the caller
 *     pulls the next one;
 *   - a borrowed source stays open unless the caller transferred ownership.
 *
 * Retained: the cursor and retry semantics of the decoder (an `id` line commits
 * immediately, EOF keeps it, an incomplete event is never dispatched), an idle
 * byte bound between events, and single-owner access.
 */

package oros.http.sse

import oros.concurrent.CancellationSource
import oros.http.{HttpBufferBudget, HttpBufferLease}
import oros.io.{DirectReader, DirectResource, IOErrorKind, IOException, IOOptions}
import oros.time.Clock
import std.sync.Monitor

enum SseSourceMode {
    | Borrowed
    | Owned
    | OpenStream
    | Resumable(SseReconnect)
}

/*
 * One SSE body as an event source. It never waits on its own: `nextEvent` reads
 * only when its decoded buffer is empty, so the caller controls pacing.
 */
public class SseEventReader {
    private let source: DirectReader
    private let clockValue: Clock
    private let leaveOpen: Bool
    private let decoder: SseDecoder

    private let gate = Monitor()
    private let reconnect: ?SseReconnect
    private let stop = CancellationSource()
    private var active: ?Thread = None
    private var closed = false
    private var released = false
    private var atEof = false
    private var firstFailure: ?Exception = None
    private var firstError: ?Error = None
    private var releaseFailure: ?Exception = None
    private var releaseError: ?Error = None

    private let readBufferBytes: Int64
    private let buffers: ?HttpBufferBudget
    private let reserveForOpenStream: Bool
    private var reservation: ?HttpBufferLease = None
    let reservationBytes: UInt64
    private var buffer = Array<Byte>()
    private var offset: Int64 = 0
    private var count: Int64 = 0
    private var pulled: Int64 = 0
    private var events: Int64 = 0

    private var pendingFailure: ?SseReadFailure = None
    private var submitted = false
    private var reconnects: Int64 = 0
    private var lastDisconnect: ?Exception = None
    /*
     * Wraps one already-open response body.
     * @param source Borrowed body reader; bounded by the caller's HTTP framing.
     * @param limits Codec bounds.
     * @param lastEventId Cursor to resume from, as an application decision.
     * @param readBufferBytes Maximum unread wire chunk held between events.
     * @param leaveOpen Keep the source open at close (default) or own it.
     */
    public init(source: DirectReader, limits!: SseLimits = SseLimits(), lastEventId!: String = "",
        readBufferBytes!: Int64 = 16 * 1024, leaveOpen!: Bool = true) {
        this(source, limits, lastEventId, readBufferBytes,
            if (leaveOpen) { SseSourceMode.Borrowed } else { SseSourceMode.Owned }, None)
    }

    internal init(source: DirectReader, limits: SseLimits, lastEventId: String,
        readBufferBytes: Int64, mode: SseSourceMode, buffers: ?HttpBufferBudget) {
        let leaveOpen = match (mode) { case Borrowed | OpenStream => true; case _ => false }
        let reserveForOpenStream = match (mode) { case OpenStream => true; case _ => false }
        if (readBufferBytes < 1 || readBufferBytes > 1024 * 1024) {
            throw IllegalArgumentException("SSE read buffer must be between 1 byte and 1 MiB")
        }
        if (!leaveOpen && !(source is DirectResource)) {
            throw IllegalArgumentException("A transferred SSE source must be a DirectResource")
        }
        this.source = source
        this.clockValue = source.clock
        this.leaveOpen = leaveOpen
        this.decoder = SseDecoder(limits: limits, lastEventId: lastEventId)
        this.readBufferBytes = readBufferBytes
        this.reserveForOpenStream = reserveForOpenStream
        this.reconnect = match (mode) { case Resumable(driver) => Some(driver); case _ => None<SseReconnect> }
        this.buffers = buffers
        reservationBytes = limits.maximumRetainedBytes + UInt64(readBufferBytes)
    }

    public prop clock: Clock { get() { clockValue } }

    /* Last cursor the decoder committed, including from an id-only block. */
    public prop lastEventId: String { get() { synchronized(gate) { decoder.lastEventId } } }

    /* Last valid retry hint, clamped by the codec; None if none was seen. */
    public prop retryMilliseconds: ?UInt64 { get() { synchronized(gate) { decoder.retryMilliseconds } } }

    /* Wire bytes actually pulled from the source so far. */
    public prop sourceBytesRead: Int64 { get() { synchronized(gate) { pulled } } }

    /* Events returned so far. */
    public prop eventCount: Int64 { get() { synchronized(gate) { events } } }

    /* True once the source reported EOF or this reader was closed. */
    public prop isClosed: Bool { get() { synchronized(gate) { closed } } }

    /* True when EOF was observed; an event still in the buffer can follow. */
    public prop isAtEof: Bool { get() { synchronized(gate) { atEof } } }

    /* The failure that terminated this reader, if any; repeated calls rethrow it. */
    public prop lastFailure: ?Exception { get() { synchronized(gate) { firstFailure } } }

    internal prop reconnectCount: Int64 { get() { synchronized(gate) { reconnects } } }

    internal prop sessionFailure: ?Exception {
        get() { synchronized(gate) {
            if (let Some(error) <- firstFailure) {
                if (let Some(limit) <- (error as SseException) && limit.code == SseErrorCode.ReconnectLimit) {
                    return lastDisconnect
                }
                return firstFailure
            }
            lastDisconnect
        } }
    }

    /*
     * Returns the next dispatched event, or None at EOF. An incomplete trailing
     * event is discarded at EOF and never delivered, but its cursor is kept.
     * @param options Caller budget, forwarded unchanged to the next source read.
     */
    public func nextEvent(options!: IOOptions = IOOptions()): ?SseEvent {
        options.checkActive(clockValue)
        nextBoundedEvent(options)
    }

    /* A fixed session settles its terminal result before inspecting its old
     * budget. The public per-call entry still checks the caller's options first. */
    internal func nextBoundedEvent(options: IOOptions): ?SseEvent {
        synchronized(gate) {
            if (active.isSome()) {
                throw SseException(SseErrorCode.ConcurrentOperation, "SSE event reader already has an active call")
            }
            if (let Some(error) <- firstFailure) { throw error }
            if (let Some(error) <- firstError) { throw error }
            if (closed) {
                checkRelease()
                if (atEof) { return None<SseEvent> }
                throw closedState()
            }
            active = Some(Thread.currentThread)
        }
        try {
            options.withAdditionalCancellation(stop.token, { child => pull(child) })
        } catch (error: Exception) {
            let failure: Exception = synchronized(gate) {
                if (closed && !atEof && stop.token.isCancellationRequested && isCancel(error)) {
                    closedState()
                } else { error }
            }
            synchronized(gate) { closed = true }
            try { release(); None<SseEvent> } finally {
                synchronized(gate) { firstFailure = Some(failure) }
                throw failure
            }
        } catch (error: Error) {
            synchronized(gate) { closed = true }
            try { release(); None<SseEvent> } finally {
                synchronized(gate) { firstError = Some(error) }
                throw error
            }
        } finally { releaseCall() }
    }

    private func isCancel(error: Exception): Bool {
        if (let Some(io) <- (error as IOException)) { return io.kind == IOErrorKind.Cancelled }
        false
    }

    private func pull(options: IOOptions): ?SseEvent {
        while (true) {
            options.checkActive(clockValue)
            if (offset < count) {
                let decoded = decoder.decode(buffer, offset: offset, length: count - offset)
                offset += decoded.consumed
                if (let Some(event) <- decoded.event) {
                    synchronized(gate) {
                        checkPublication(options)
                        events++
                    }
                    return Some(event)
                }
                continue
            }
            if (let Some(failure) <- pendingFailure) {
                pendingFailure = None
                let driver = reconnect.getOrThrow()
                if (!failure.mayReconnect) { throw failure.error }
                synchronized(gate) { lastDisconnect = Some(failure.error) }
                resumeAfter(driver, Some(failure.error), options)
                continue
            }
            if (buffer.isEmpty()) {
                if (let Some(budget) <- buffers) {
                    reservation = Some(if (reserveForOpenStream) {
                        budget.reserveForOpenStream(reservationBytes, clockValue, options: options)
                    } else {
                        budget.reserve(reservationBytes, clockValue, options: options)
                    })
                }
                buffer = Array<Byte>(readBufferBytes, repeat: 0u8)
            }
            let result = readNext(options)
            let filled = result.count
            if (filled < 0 || filled > buffer.size) { throw IllegalStateException("Reader returned an invalid byte count") }
            if (filled > 0) { synchronized(gate) { pulled += filled } }
            if (let Some(failure) <- result.failure) {
                pendingFailure = Some(failure)
                offset = 0
                count = filled
                continue
            }
            if (filled == 0) {
                if (let Some(driver) <- reconnect && !driver.body.isNoContent && driver.maximum > 0) {
                    resumeAfter(driver, None, options)
                    continue
                }
                synchronized(gate) {
                    checkPublication(options)
                    atEof = true
                    closed = true
                }
                release()
                return None<SseEvent>
            }
            offset = 0
            count = filled
        }
        None<SseEvent>
    }

    private func readNext(options: IOOptions): SseReadResult {
        if (let Some(driver) <- reconnect) {
            let body = driver.body
            if (body.needsResponse) {
                if (let Some(failure) <- body.openResumable(decoder.lastEventId, options, claimSubmission)) {
                    return SseReadResult(0, failure: Some(failure))
                }
            }
            return body.readResumable(buffer, options)
        }
        SseReadResult(source.read(buffer, options: options))
    }

    private func claimSubmission(options: IOOptions): Unit {
        synchronized(gate) {
            checkPublication(options)
            if (submitted) { reconnects++ } else { submitted = true }
        }
    }

    /* Publication (event or next GET claim) competes with close on this gate. */
    private func checkPublication(options: IOOptions): Unit {
        if (closed) { throw closedState() }
        options.checkActive(clockValue)
    }

    private func resumeAfter(driver: SseReconnect, primary: ?Exception, options: IOOptions): Unit {
        try { driver.body.retireResponse(options, discard: primary.isSome()) }
        catch (error: Exception) {
            releaseFailure = Some(error)
            if (let Some(original) <- primary) { throw original }
            throw error
        } catch (error: Error) {
            releaseError = Some(error)
            if (let Some(original) <- primary) { throw original }
            throw error
        }
        options.checkActive(clockValue)
        if (reconnects >= driver.maximum) {
            throw SseException(SseErrorCode.ReconnectLimit, "SSE reconnect budget exhausted", cause: primary)
        }
        driver.wait(options, decoder.responseRetry())
        decoder.resetResponse()
    }

    /*
     * Stops this reader. A borrowed source is not touched; a transferred source
     * is released exactly once, and its close failure is reported after the
     * reader is already sealed.
     */
    public func close(): Unit {
        synchronized(gate) {
            if (let Some(thread) <- active && thread.id == Thread.currentThread.id) {
                throw SseException(SseErrorCode.ConcurrentOperation, "SSE source cannot close its active reader")
            }
            closed = true
        }
        try { stop.cancel() }
        catch (error: Exception) { try { releaseWhenIdle() } finally { throw error } }
        catch (error: Error) { try { releaseWhenIdle() } finally { throw error } }
        releaseWhenIdle()
    }

    private func releaseWhenIdle(): Unit {
        synchronized(gate) {
            while (active.isSome()) { gate.wait() }
            active = Some(Thread.currentThread)
        }
        try { release() } finally { releaseCall() }
    }

    /* Called only by the active owner. EOF preserves the committed cursor. */
    private func release(): Unit {
        if (released) { checkRelease(); return }
        if (atEof || reconnect.isSome()) { decoder.finish() } else { decoder.close() }
        releaseBuffers()
        if (!leaveOpen) {
            try { (source as DirectResource).getOrThrow().close(options: IOOptions()) }
            catch (error: Exception) { releaseFailure = Some(error); throw error }
            catch (error: Error) { releaseError = Some(error); throw error }
        }
        checkRelease()
    }

    private func checkRelease(): Unit {
        if (let Some(error) <- releaseFailure) { throw error }
        if (let Some(error) <- releaseError) { throw error }
    }

    private func releaseBuffers(): Unit {
        if (released) { return }
        released = true
        buffer = Array<Byte>()
        offset = 0
        count = 0
        pendingFailure = None
        if (let Some(lease) <- reservation) {
            reservation = None
            lease.close()
        }
    }

    private func closedState(): IOException {
        IOException(IOErrorKind.Closed, "SSE event reader is closed", transferred: 0)
    }

    private func releaseCall(): Unit {
        synchronized(gate) { active = None; gate.notifyAll() }
    }
}
