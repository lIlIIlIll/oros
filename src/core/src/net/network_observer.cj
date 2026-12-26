package oros.net

import oros.io.{IOErrorKind, IOException}
import oros.time.{Clock, MonotonicInstant}
import std.sync.Mutex

/* Explicit diagnostics for one caller, not an operation context. The sink must
 * return without blocking network progress. No callback runs under the ID lock;
 * a failed observer can neither change the I/O outcome nor retain a connection. */
public class NetworkObserver {
    private let sink: NetworkEventSink
    private let trace: ?NetworkTraceContext
    private let requestId: ?Int64
    private let ids: NetworkObservationIds
    private let connection: ?(Int64, Clock)

    public init(sink: NetworkEventSink, trace!: ?NetworkTraceContext = None, requestId!: ?Int64 = None) {
        requireNetworkCorrelationId(requestId)
        this.sink = sink
        this.trace = trace
        this.requestId = requestId
        ids = NetworkObservationIds()
        connection = None
    }

    private init(source: NetworkObserver, id: Int64, clock: Clock) {
        sink = source.sink
        trace = source.trace
        requestId = source.requestId
        ids = source.ids
        connection = Some((id, clock))
    }

    // A shared HTTP client needs a fresh logical identity even when the
    // underlying DNS/TCP observer was constructed for a particular dial.
    protected func nextProtocolId(): Int64 { ids.reserve() }

    protected func reportProtocol(kind: NetworkEventKind, outcome: NetworkEventOutcome,
        request: Int64, attempt: ?Int64, clock: Clock, stream!: ?(Int64, Int64) = None): Unit {
        emitRequest(kind, outcome, request, attempt, clock, (stream.map { pair => pair[0] }, stream.map { pair => pair[1] }))
    }

    protected func reportHandler(kind: NetworkEventKind, outcome: NetworkEventOutcome,
        request: Int64, connection: Int64, clock: Clock, stream!: ?Int64 = None): Unit {
        if (connection == 0) { return }
        emitRequest(kind, outcome, request, None, clock, (Some(connection), stream))
    }

    private func emitRequest(kind: NetworkEventKind, outcome: NetworkEventOutcome, request: Int64,
        attempt: ?Int64, clock: Clock, peer: (?Int64, ?Int64)): Unit {
        if (request == 0 || attempt == Some(0)) { return }
        try {
            sink.emit(NetworkEvent(kind, outcome, requestId: Some(request), attemptId: attempt,
                connectionId: peer[0], streamId: peer[1], trace: trace, occurredAt: Some(clock.now())))
        } catch (_: Exception) { () } catch (_: Error) { () }
    }

    // Reserve one correlation identity; it does not certify a live socket.
    func forConnection(clock: Clock): NetworkObserver { NetworkObserver(this, ids.reserve(), clock) }

    func literalWithoutQuery(resolver: ?Resolver): Unit {
        try {
            let clock = if (let Some((_, time)) <- connection) { time }
                else if (let Some(service) <- resolver) { service.clock }
                else { return }
            report(NetworkEventKind.DnsCompleted, NetworkEventOutcome.NotExecuted, begin(None), clock)
        } catch (_: Exception) {} catch (_: Error) {}
    }

    func begin(index: ?Int64): ObservedNetworkAttempt { ObservedNetworkAttempt(ids.reserve(), index) }

    func report(kind: NetworkEventKind, outcome: NetworkEventOutcome, attempt: ObservedNetworkAttempt,
        clock: Clock, budget!: ?NetworkBudget = None, failure!: ?IOException = None): Unit {
        if (attempt.id == 0) { return }
        try {
            let now = clock.now()
            var timeout: (?NetworkTimeoutReason, ?NetworkStage) = (None, None)
            var code: ?NetworkErrorCode = None
            if (let Some(err) <- failure) {
                if (let Some(classified) <- (err as NetworkIOException)) {
                    code = Some(classified.code)
                } else {
                    code = Some(eventErrorCode(err.kind))
                    timeout = observedNetworkTimeout(err, budget, now)
                }
            }
            let (reason, owner) = timeout
            let connectionId = if (let Some((id, _)) <- connection) { if (id == 0) { None<Int64> } else { Some(id) } }
                else if (let NetworkEventKind.TcpConnected <- kind) { Some(attempt.id) }
                else { None<Int64> }
            sink.emit(NetworkEvent(kind, outcome, attemptId: Some(attempt.id), connectionAttemptIndex: attempt.index,
                connectionId: connectionId, stage: Some(attempt.stage), phase: Some(attempt.phase),
                trace: trace, requestId: requestId, errorCode: code, occurredAt: Some(now),
                timeoutReason: reason, timeoutStage: owner))
        } catch (_: Exception) { () } catch (_: Error) { () }
    }
}

/* A resolver can impose a shorter real query deadline than its outer DNS
 * budget. Classify that recorded winner, not the later observer clock sample.
 * A native timeout with no DNS expiry witness does not gain one on delivery. */
private func observedNetworkTimeout(error: IOException, effective: ?NetworkBudget,
    now: MonotonicInstant): (?NetworkTimeoutReason, ?NetworkStage) {
    if (error.kind != IOErrorKind.TimedOut || effective.isNone()) { return (None, None) }
    let budget = effective.getOrThrow()
    let outer = budget.options.deadline
    if (let Some(dns) <- (error as DnsError)) {
        if (let Some(actual) <- dns.expiredDeadline) {
            if (outer.isNone() || actual < outer.getOrThrow()) {
                return (Some(NetworkTimeoutReason.StageLimit), Some(NetworkStage.Dns))
            }
        } else { return (None, None) }
    } else if (outer.isNone() || now < outer.getOrThrow()) { return (None, None) }
    let owner = budget.deadlineStage
    (Some(if (owner.isSome()) { NetworkTimeoutReason.StageLimit } else { NetworkTimeoutReason.TotalDeadline }), owner)
}

private class NetworkObservationIds {
    private let mutex = Mutex()
    private var last: Int64 = 0

    // IDs identify admitted routes or attempt observations, not delivered events.
    // On exhaustion diagnostics stay silent rather than reusing a live identity.
    func reserve(): Int64 {
        synchronized(mutex) {
            if (last == Int64.Max) { return 0 }
            last++
            last
        }
    }
}

struct ObservedNetworkAttempt {
    let id: Int64
    let index: ?Int64

    init(id: Int64, index: ?Int64) { this.id = id; this.index = index }

    prop stage: NetworkStage { get() { if (index.isSome()) { NetworkStage.TcpConnect } else { NetworkStage.Dns } } }
    prop phase: NetworkPhase { get() { if (index.isSome()) { NetworkPhase.TcpConnect } else { NetworkPhase.Dns } } }
    prop started: NetworkEventKind {
        get() { if (index.isSome()) { NetworkEventKind.ConnectAttemptStarted } else { NetworkEventKind.DnsStarted } }
    }
    prop completed: NetworkEventKind {
        get() { if (index.isSome()) { NetworkEventKind.ConnectAttemptCompleted } else { NetworkEventKind.DnsCompleted } }
    }
}

private func eventErrorCode(kind: IOErrorKind): NetworkErrorCode {
    match (kind) {
        case IOErrorKind.Cancelled => NetworkErrorCode.Cancelled
        case IOErrorKind.TimedOut => NetworkErrorCode.TimedOut
        case IOErrorKind.Closed => NetworkErrorCode.Closed
        case IOErrorKind.BrokenPipe => NetworkErrorCode.BrokenPipe
        case IOErrorKind.UnexpectedEof => NetworkErrorCode.UnexpectedEof
        case _ => NetworkErrorCode.SystemFailure
    }
}

/* Only entered on the selected diagnostic path, after IOOptions admission
 * checks. Observe the primitive error, before the caller aggregates attempts. */
func observeNetworkCall<T>(observer: NetworkObserver, index: ?Int64, clock: Clock, budget: NetworkBudget,
    operation: () -> T): (T, ObservedNetworkAttempt) {
    let attempt = observer.begin(index)
    observer.report(attempt.started, NetworkEventOutcome.Started, attempt, clock)
    let value = try { operation() }
        catch (err: IOException) {
            observer.report(attempt.completed, NetworkEventOutcome.Failed, attempt, clock, budget: Some(budget),
                failure: Some(err))
            throw err
        } catch (err: Exception) {
            observer.report(attempt.completed, NetworkEventOutcome.Failed, attempt, clock)
            throw err
        } catch (err: Error) {
            observer.report(attempt.completed, NetworkEventOutcome.Failed, attempt, clock)
            throw err
        }
    observer.report(attempt.completed, NetworkEventOutcome.Succeeded, attempt, clock)
    (value, attempt)
}
