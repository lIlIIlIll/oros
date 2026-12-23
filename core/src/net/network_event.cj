package oros.net

import oros.time.MonotonicInstant

/* Adapted for Oros from Wirestack src/{network_event,network_error,operation_context}.cj at
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0).
 * Secret-safe event values only: use the Oros stage and monotonic instant. */
public struct NetworkTraceContext {
    public let traceId: String
    public let spanId: String

    public init(traceId: String, spanId!: String = "") {
        if (traceId.isEmpty()) {
            throw IllegalArgumentException("traceId must not be empty")
        }
        if (traceId.size > 128 || spanId.size > 128) {
            throw IllegalArgumentException("trace identifiers must not exceed 128 bytes")
        }
        this.traceId = traceId
        this.spanId = spanId
    }
}

public enum NetworkPhase {
    | Dns
    | AddressSelection
    | TcpConnect
    | TcpRead
    | TcpWrite
    | TransportClose
    | ProxyConnect
    | TlsHandshake
    | TlsRead
    | TlsWrite
    | HttpHeaders
    | HttpBody
    | PoolAcquire
    | ServerAccept
/** Datagram send phase. */
    | DatagramSend
/** Datagram receive phase. */
    | DatagramReceive
/** Unix-domain socket phase. */
    | UnixSocket
/** Raw socket phase. */
    | RawSocket
}

public enum NetworkErrorCode {
    | Resolve
    | NameNotFound
    | NoData
    | TemporaryFailure
    | InvalidName
    | UnsupportedFamily
    | ConnectRefused
    | NetworkUnreachable
    | HostUnreachable
    | ConnectionReset
    | BrokenPipe
    | TimedOut
    | Cancelled
    | Closed
    | AddressInUse
    | PermissionDenied
    | ResourceExhausted
    | ConcurrentOperation
    | UnexpectedEof
    | Unsupported
    | SystemFailure
    | InvalidState
    | InvalidArgument
/** The payload does not fit in one datagram. */
    | MessageTooLarge
/** The operation requires a connected peer. */
    | NotConnected
}

public enum NetworkEventKind {
    | DnsStarted
    | DnsCompleted
    | ConnectAttemptStarted
    | ConnectAttemptCompleted
    /** One usable binding transferred to the caller, after any race losers retire. */
    | TcpConnected
    | ProxyTunnelEstablished
    | TlsHandshakeStarted
    | TlsHandshakeCompleted
    | HttpConnectionAcquired
    | HttpConnectionReleased
    | Http2StreamOpened
    | Http2StreamClosed
    | ConnectionClosed
    /** Actual beginning of the stage field. */
    | StageStarted
    /** Actual completion or failure of the stage field. */
    | StageCompleted
    /** Logical request started, before admission. */
    | RequestStarted
    /** Logical request terminal result, emitted once across retries. */
    | RequestCompleted
    /** One protocol attempt began. */
    | AttemptStarted
    /** One protocol attempt produced headers or failed. */
    | AttemptCompleted
    /** Returned response body lifecycle began. */
    | BodyStarted
    /** Response body lifecycle ended by consumption, close, or failure. */
    | BodyCompleted
    /** Physical connection stopped accepting new exchanges. */
    | ConnectionDraining
    /** An actual TLS or resolver generation was published. */
    | ConfigurationRotated
    /** Actual local protocol flow-control capacity wait began. */
    | LocalBackpressureStarted
    /** Actual local protocol flow-control capacity wait ended. */
    | LocalBackpressureCompleted
}

public enum NetworkEventOutcome {
    | Started
    | Succeeded
    | Failed
    | Reused
    | Released
    | Discarded
    /** Stage did not run, for example DNS and TLS on a reused connection. */
    | NotExecuted
}

public enum NetworkTimeoutReason {
    /** The caller or instance's total absolute operation deadline. */
    | TotalDeadline
    /** A configured stage cap shortened the total absolute deadline. */
    | StageLimit
}

public struct NetworkEvent {
    public let kind: NetworkEventKind
    public let outcome: NetworkEventOutcome
    public let trace: ?NetworkTraceContext
    public let phase: ?NetworkPhase
    public let errorCode: ?NetworkErrorCode
    /** Observer-local route identity when reserved; otherwise assigned only at TCP transfer. */
    public let connectionId: ?Int64
    /** Logical request identifier shared by all attempts. */
    public let requestId: ?Int64
    /** Identifier for one protocol or connection attempt. */
    public let attemptId: ?Int64
    /** HTTP/2 stream identifier scoped to connectionId. */
    public let streamId: ?Int64
    /** One-based Happy Eyeballs candidate position. */
    public let connectionAttemptIndex: ?Int64
    /** Current operation stage, when applicable. */
    public let stage: ?NetworkStage
    /** Expired effective budget owner; absent for unproven native/aggregate timeout causes. */
    public let timeoutReason: ?NetworkTimeoutReason
    /** Stage that owns a shortened deadline, not necessarily the failing stage. */
    public let timeoutStage: ?NetworkStage
    /** Monotonic emission time; absent until delivered to a sink. */
    public let occurredAt: ?MonotonicInstant

    public init(kind: NetworkEventKind, outcome: NetworkEventOutcome,
        trace!: ?NetworkTraceContext = None<NetworkTraceContext>,
        phase!: ?NetworkPhase = None<NetworkPhase>, errorCode!: ?NetworkErrorCode = None<NetworkErrorCode>,
        connectionId!: ?Int64 = None<Int64>, requestId!: ?Int64 = None<Int64>,
        attemptId!: ?Int64 = None<Int64>, streamId!: ?Int64 = None<Int64>,
        connectionAttemptIndex!: ?Int64 = None<Int64>,
        stage!: ?NetworkStage = None<NetworkStage>,
        timeoutReason!: ?NetworkTimeoutReason = None<NetworkTimeoutReason>,
        timeoutStage!: ?NetworkStage = None<NetworkStage>,
        occurredAt!: ?MonotonicInstant = None<MonotonicInstant>
    ) {
        requireNetworkCorrelationId(connectionId)
        requireNetworkCorrelationId(requestId)
        requireNetworkCorrelationId(attemptId)
        requireNetworkCorrelationId(streamId)
        requireNetworkCorrelationId(connectionAttemptIndex)
        this.kind = kind; this.outcome = outcome; this.trace = trace
        this.phase = phase; this.errorCode = errorCode; this.connectionId = connectionId
        this.requestId = requestId
        this.attemptId = attemptId
        this.streamId = streamId
        this.connectionAttemptIndex = connectionAttemptIndex
        this.stage = stage
        this.timeoutReason = timeoutReason
        this.timeoutStage = timeoutStage
        this.occurredAt = occurredAt
    }
}

public interface NetworkEventSink {
    /** Receives one secret-safe event outside owner locks.
     * @param event Structured observation with no URL, headers, body, or secret fields.
     */
    func emit(event: NetworkEvent): Unit
}

internal func requireNetworkCorrelationId(identifier: ?Int64): Unit {
    if (let Some(value) <- identifier) {
        if (value <= 0) { throw IllegalArgumentException("network correlation identifiers must be positive") }
    }
}
