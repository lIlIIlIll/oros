/*
 * Server-Sent Events (WHATWG) codec model.
 *
 * Adapted from Wirestack `src/sse/model.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-content.md).
 *
 * Changed for Oros: the package is `oros.http.sse`; values and codec limits
 * are independent of HTTP transport or session ownership.
 *
 * The three byte budgets are deliberately not interchangeable:
 *   - `maximumLineBytes` counts one line's raw bytes, excluding its terminator
 *     and excluding an initial byte-order mark;
 *   - `maximumEventBytes` counts one blank-line-delimited block, including its
 *     terminators, with CRLF counted as one terminator;
 *   - `maximumBytesWithoutEvent` counts every accepted wire byte since the
 *     last dispatched event, including BOM bytes, terminators, comment lines
 *     and cursor-only blocks.
 */

package oros.http.sse

/* Stable SSE codec failure categories. */
public enum SseErrorCode <: Equatable<SseErrorCode> {
    /* A raw input or encoded line exceeds its configured bound. */
    | LineLimit
    /* A blank-delimited block exceeds its configured byte bound. */
    | EventLimit
    /* A block contains too many nonempty fields, including comments. */
    | FieldLimit
    /* Too many wire bytes arrived without a dispatched data event. */
    | NoProgress
    /* A decoded or encoded cursor exceeds its UTF-8 byte bound. */
    | IdLimit
    /* A value cannot be represented safely by the encoder. */
    | InvalidMetadata
    /* The decoder is closed or finished. */
    | Closed
    /* A single-owner call overlaps another call. */
    | ConcurrentOperation
    /* A response has no usable SSE representation. */
    | InvalidResponse
    /* A retryable end could not be followed by another GET within policy. */
    | ReconnectLimit

    /* Compares stable failure categories. */
    public operator func ==(other: SseErrorCode): Bool {
        match ((this, other)) {
            case (SseErrorCode.LineLimit, SseErrorCode.LineLimit) => true
            case (SseErrorCode.EventLimit, SseErrorCode.EventLimit) => true
            case (SseErrorCode.FieldLimit, SseErrorCode.FieldLimit) => true
            case (SseErrorCode.NoProgress, SseErrorCode.NoProgress) => true
            case (SseErrorCode.IdLimit, SseErrorCode.IdLimit) => true
            case (SseErrorCode.InvalidMetadata, SseErrorCode.InvalidMetadata) => true
            case (SseErrorCode.Closed, SseErrorCode.Closed) => true
            case (SseErrorCode.ConcurrentOperation, SseErrorCode.ConcurrentOperation) => true
            case (SseErrorCode.InvalidResponse, SseErrorCode.InvalidResponse) => true
            case (SseErrorCode.ReconnectLimit, SseErrorCode.ReconnectLimit) => true
            case _ => false
        }
    }

    /* Compares whether stable failure categories differ. */
    public operator func !=(other: SseErrorCode): Bool { !(this == other) }
}

/* A codec failure with a stable code and an optional original cause. */
public class SseException <: Exception {
    /* Stable machine-readable category. */
    public let code: SseErrorCode
    /* Original failure, when present. */
    public let cause: ?Exception

    public init(code: SseErrorCode, message: String, cause!: ?Exception = None<Exception>) {
        super(message)
        this.code = code
        this.cause = cause
    }

    protected override func getClassName(): String { "SseException" }
}

/*
 * One immutable decoded event. Decoding never interprets the application
 * payload; it only removes SSE framing and replaces malformed UTF-8.
 */
public class SseEvent {
    /* Payload: data lines joined by LF. An empty payload is still a dispatch. */
    public let data: String
    /* Event name; the decoder substitutes `message` for an empty wire value. */
    public let eventType: String
    /* Parsed cursor, not an application processing acknowledgement. */
    public let lastEventId: String

    public init(data: String, eventType!: String = "message", lastEventId!: String = "") {
        this.data = data
        this.eventType = eventType
        this.lastEventId = lastEventId
    }
}

/* Immutable codec bounds. Byte limits are UTF-8 bytes, never character counts. */
public class SseLimits {
    /* Maximum raw line bytes, excluding the terminator and an initial BOM. */
    public let maximumLineBytes: Int64
    /* Maximum raw block bytes, including terminators; CRLF counts as one. */
    public let maximumEventBytes: Int64
    /* Maximum nonempty lines per block, including comments and unknown fields. */
    public let maximumFieldsPerEvent: Int64
    /* Maximum wire bytes since the last dispatched event, BOM and CRLF included. */
    public let maximumBytesWithoutEvent: Int64
    /* Maximum decoded or encoded cursor UTF-8 bytes. */
    public let maximumIdBytes: Int64
    /* Maximum accepted retry value; longer digit-only values are clamped. */
    public let maximumRetryMilliseconds: UInt64

    /*
     * Conservative peak codec-owned byte-array and string storage reservation,
     * covering replacement expansion, temporary string conversion and pending
     * metadata. Caller input chunks and returned events are excluded; the
     * decoder keeps no event queue.
     */
    public prop maximumRetainedBytes: UInt64 {
        get() { UInt64(12 * maximumEventBytes + 18 * maximumLineBytes + 6 * maximumIdBytes + 256) }
    }

    /*
     * Validates positive limits against fixed hard ceilings.
     * @param maximumLineBytes Raw line bound, at most 1 MiB.
     * @param maximumEventBytes Raw block bound, at most 16 MiB.
     * @param maximumFieldsPerEvent Field count bound, at most 65536.
     * @param maximumBytesWithoutEvent No-progress wire bound, at most 64 MiB.
     * @param maximumIdBytes Cursor bound, at most 64 KiB.
     * @param maximumRetryMilliseconds Retry cap, at most one day; zero ignores hints.
     */
    public init(maximumLineBytes!: Int64 = 16 * 1024,
        maximumEventBytes!: Int64 = 256 * 1024,
        maximumFieldsPerEvent!: Int64 = 1024,
        maximumBytesWithoutEvent!: Int64 = 1024 * 1024,
        maximumIdBytes!: Int64 = 4096,
        maximumRetryMilliseconds!: UInt64 = 60000u64) {
        checkSseLimit(maximumLineBytes, 1024 * 1024)
        checkSseLimit(maximumEventBytes, 16 * 1024 * 1024)
        checkSseLimit(maximumFieldsPerEvent, 65536)
        checkSseLimit(maximumBytesWithoutEvent, 64 * 1024 * 1024)
        checkSseLimit(maximumIdBytes, 64 * 1024)
        if (maximumRetryMilliseconds > 86400000u64) {
            throw IllegalArgumentException("SSE retry cap exceeds one day")
        }
        this.maximumLineBytes = maximumLineBytes
        this.maximumEventBytes = maximumEventBytes
        this.maximumFieldsPerEvent = maximumFieldsPerEvent
        this.maximumBytesWithoutEvent = maximumBytesWithoutEvent
        this.maximumIdBytes = maximumIdBytes
        this.maximumRetryMilliseconds = maximumRetryMilliseconds
    }
}

private func checkSseLimit(value: Int64, ceiling: Int64): Unit {
    if (value <= 0 || value > ceiling) { throw IllegalArgumentException("invalid SSE resource limit") }
}

/*
 * One incremental decode step. `consumed` is relative to the supplied window,
 * not an absolute stream offset, and the decoder retains no event queue: the
 * caller keeps every unconsumed byte.
 */
public class SseDecodeResult {
    /* Bytes consumed from the supplied window. */
    public let consumed: Int64
    /* First complete event in this window, if any. */
    public let event: ?SseEvent

    public init(consumed: Int64, event: ?SseEvent) {
        this.consumed = consumed
        this.event = event
    }
}
