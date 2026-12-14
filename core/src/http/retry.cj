package oros.http

import oros.io.{IOErrorKind, IOFailureReason, IOException, IOOptions}
import oros.net.{ConnectDisposition, ConnectRaceFailure, DnsError, DnsResolveReason, NetworkErrorCode,
    NetworkIOException, NetworkPhase}
import oros.time.Clock

/** Declares which methods the caller permits to be replayed. A one-shot body
 * is never replayable, even if the operation is explicitly safe. */
public enum HttpRetrySafety { | IdempotentMethods | ExplicitlySafe }

/** Per-call policy. The initial attempt counts toward the limit. */
public struct HttpRetryPolicy {
    public let maximumAttempts: Int64
    public let safety: HttpRetrySafety

    public init(maximumAttempts!: Int64 = 2, safety!: HttpRetrySafety = HttpRetrySafety.IdempotentMethods) {
        if (maximumAttempts < 1 || maximumAttempts > 10) {
            throw IllegalArgumentException("HTTP retry attempt limit must be in 1..10")
        }
        this.maximumAttempts = maximumAttempts
        this.safety = safety
    }

    func permits(request: Http1ClientRequest): Bool {
        if (let Some(body) <- request.body && let HttpBodyOwnership.OneShot <- body.ownership) { return false }
        if (let HttpRetrySafety.ExplicitlySafe <- safety) { return true }
        match (request.method.value) {
            case "GET" | "HEAD" | "PUT" | "DELETE" | "OPTIONS" | "TRACE" => true
            case _ => false
        }
    }
}

func retryableHttp1Failure(error: Exception, evidence: Http1AttemptEvidence): Bool {
    match (evidence.stageFor(error)) {
        case Some(Http1RequestFailureStage.Assembly) => confirmedOpeningFailure(error)
        case Some(Http1RequestFailureStage.RequestHead) | Some(Http1RequestFailureStage.ResponseHead) =>
            confirmedExchangeFailure(error)
        case None => evidence.isRetiredWireFailure(error) && confirmedExchangeFailure(error)
    }
}

func retryableOpeningFailure(error: Exception, evidence: Http1AttemptEvidence): Bool {
    if (let Some(Http1RequestFailureStage.Assembly) <- evidence.stageFor(error)) {
        return confirmedOpeningFailure(error)
    }
    false
}

func retryBudgetActive(options: IOOptions, clock: Clock): Bool {
    try { options.checkActive(clock); true } catch (_: IOException) { false }
}

private func confirmedExchangeFailure(error: Exception): Bool {
    confirmedSocketFailure(error) || (error is Http1StageTimeout)
}

private func confirmedOpeningFailure(error: Exception): Bool {
    if (let Some(dns) <- (error as DnsError)) {
        if (let DnsResolveReason.TemporaryFailure <- dns.reason) { return true }
        return false
    }
    if (let Some(lookup) <- (error as NetworkIOException) && lookup.kind == IOErrorKind.Other &&
        let NetworkPhase.Dns <- lookup.phase && let NetworkErrorCode.TemporaryFailure <- lookup.code) {
        return true
    }
    if (let Some(race) <- (error as ConnectRaceFailure)) {
        if (!race.allCandidatesFailed || race.cleanupError.isSome()) { return false }
        let attempts = race.attempts
        return !attempts.isEmpty() && attempts.all({ attempt =>
            if (let ConnectDisposition.Failed <- attempt.disposition && let Some(cause) <- attempt.error) {
                retryableTcpFailure(cause)
            } else { false }
        })
    }
    retryableTcpFailure(error)
}

private func retryableTcpFailure(error: Exception): Bool {
    if (let Some(dial) <- (error as NetworkIOException) && dial.kind == IOErrorKind.Other &&
        let NetworkPhase.TcpConnect <- dial.phase) {
        return match (dial.code) {
            case NetworkErrorCode.ConnectRefused | NetworkErrorCode.NetworkUnreachable |
                NetworkErrorCode.HostUnreachable => true
            case _ => false
        }
    }
    false
}

private func confirmedSocketFailure(error: Exception): Bool {
    if (let Some(wire) <- (error as IOException)) {
        return match ((wire.kind, wire.failureReason)) {
            case (IOErrorKind.Other, Some(IOFailureReason.SocketReset)) |
                (IOErrorKind.Other, Some(IOFailureReason.SocketBrokenPipe)) => true
            case (IOErrorKind.BrokenPipe, Some(IOFailureReason.SocketBrokenPipe)) => true
            case _ => false
        }
    }
    false
}
