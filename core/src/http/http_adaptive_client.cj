package oros.http

import oros.io.{DirectResource, IOException, IOOptions}
import oros.net.{NetworkStage, Resolver}
import oros.time.Clock
import std.collection.ArrayList

/** The final response reached on the authenticated connection. Each case
 * owns only the HTTP message or stream, not the shared pool. */
public enum HttpAdaptiveResponse {
    | Http1(Http1Response)
    | Http2(Http2Stream)

    /** Snapshot the final head, prior informational heads and any validated
     * trailers without reading or waiting for I/O. None before a final head
     * or after H2 configuration revocation. Serialize with H1 body access. */
    public func metadata(): ?HttpResponseMetadata {
        match (this) {
            case Http1(response) => Some(HttpResponseMetadata(response))
            case Http2(stream) => stream.receivedMetadata
        }
    }
}

/** Explicit opt-in for authenticated ALPN. Strict clients do not change
 * protocol. This client uses one physical connection ledger, including while
 * the handshake has not yet selected a protocol or retirement is unconfirmed. */
public class HttpAdaptiveClient <: DirectResource {
    private let pool: Http2Client

    public init(route: HttpRoute, policy!: Http2PoolPolicy = Http2PoolPolicy(),
        connectionLimits!: Http2ConnectionLimits = Http2ConnectionLimits()) {
        pool = Http2Client(route, policy: policy, connectionLimits: connectionLimits)
    }

    /** Admits one offline-prepared adaptive binding. The same pool selects the
     * protocol from ALPN and serves later TLS generations in place. */
    public init(route: HttpRoute, security: HttpClientSecurityBinding,
        policy!: Http2PoolPolicy = Http2PoolPolicy(),
        connectionLimits!: Http2ConnectionLimits = Http2ConnectionLimits()) {
        pool = Http2Client(route, security, HttpClientSecurityRole.Adaptive, policy: policy,
            connectionLimits: connectionLimits)
    }

    public prop clock: Clock { get() { pool.clock } }

    /** The body is opened only after authenticated protocol selection. An
     * explicit retry permits a settled exchange, not a failed TLS handshake.
     * One logical request covers both protocols: neither ALPN selection nor a
     * retry opens a second admission. */
    public func request(url: String, request: Http1ClientRequest, options!: IOOptions = IOOptions(),
        retry!: ?HttpRetryPolicy = None): HttpAdaptiveResponse {
        let origin = HttpOrigin.parse(url)
        checkHttpRequestEntry(pool.requests, options, clock)
        checkCompleteRequest(request)
        let lease = pool.beginRequest(origin, options, HttpClientSecurityRole.Adaptive)
        var delivered = false
        try {
            let response = performRequest(origin, request, options, retry, lease)
            if (let Some(active) <- lease) { let _ = active.deliver(response) }
            delivered = true
            response
        } finally { if (!delivered && let Some(active) <- lease) { active.fail() } }
    }

    private func performRequest(origin: HttpOrigin, request: Http1ClientRequest, options: IOOptions,
        retry: ?HttpRetryPolicy, lease: ?HttpRequestLease): HttpAdaptiveResponse {
        pool.withResolverPlan(origin, { epoch =>
            if (let Some(policy) <- retry && policy.permits(request) && policy.maximumAttempts > 1) {
                requestWithRetries(origin, epoch, request, options, policy.maximumAttempts, lease)
            } else { attemptAdaptive(origin, epoch, request, options, lease, None<HttpAdaptiveRetryEvidence>) }
        })
    }

    /* One call of `requestAuthenticated` selects a protocol and completes the
     * response head under one lease; it is exactly one attempt, whichever
     * protocol ALPN chose. */
    private func attemptAdaptive(origin: HttpOrigin, epoch: HttpRequestEpoch, request: Http1ClientRequest,
        options: IOOptions, lease: ?HttpRequestLease,
        evidence: ?HttpAdaptiveRetryEvidence): HttpAdaptiveResponse {
        if (let Some(active) <- lease) {
            return active.attempt({ => pool.requestAuthenticated(origin, epoch, request, options, evidence: evidence) })
        }
        pool.requestAuthenticated(origin, epoch, request, options, evidence: evidence)
    }

    private func requestWithRetries(origin: HttpOrigin, epoch: HttpRequestEpoch, request: Http1ClientRequest,
        options: IOOptions, maximumAttempts: Int64, lease: ?HttpRequestLease): HttpAdaptiveResponse {
        var original: ?Exception = None
        for (_ in 1..maximumAttempts) {
            let evidence = HttpAdaptiveRetryEvidence()
            try {
                return attemptAdaptive(origin, epoch, request, options, lease, Some(evidence))
            }
            catch (failure: HttpResolverLegSealed) { throw original.getOrDefault({ => failure }) }
            catch (failure: Exception) {
                if (!evidence.authorizes(failure) || !pool.canRetryExchange(options, epoch)) { throw failure }
                original = Some(failure)
            }
        }
        try { attemptAdaptive(origin, epoch, request, options, lease, None<HttpAdaptiveRetryEvidence>) }
        catch (failure: HttpResolverLegSealed) { throw original.getOrDefault({ => failure }) }
    }

    /** Snapshots physical slots; available streams includes idle H1 connections as one each. */
    public func observationSnapshot(): Http2PoolSnapshot { pool.observationSnapshot() }
    /** Snapshots the one logical ledger both protocols share. */
    public func requestSnapshot(): ?HttpRequestSnapshot { pool.requestSnapshot() }
    /** Replaces only the chosen DNS leg for future authenticated exchanges. */
    public func rotateResolver(resolver: Resolver, side!: HttpDnsRoute,
        options!: IOOptions = IOOptions()): HttpResolverPublication {
        pool.rotateResolver(resolver, side: side, options: options)
    }
    public func rotateResolver(resolver: Resolver, side!: HttpDnsRoute, mode!: HttpPoolRetirementMode,
        options!: IOOptions = IOOptions()): HttpResolverPublication {
        pool.rotateResolver(resolver, side: side, mode: mode, options: options)
    }
    /** Publishes a prepared TLS generation for both selected protocols. */
    public func rotateTls(binding: HttpClientSecurityBinding, mode!: HttpPoolRetirementMode =
        HttpPoolRetirementMode.Graceful, options!: IOOptions = IOOptions()): HttpTlsPublication {
        pool.rotateTls(binding, mode: mode, options: options)
    }
    public func retire(options!: IOOptions = IOOptions()): Unit { pool.retire(options: options) }
    /** Seals this generation across both selected protocols; the shared
     * receipt is the H2 client's own, never a second ledger. */
    public func retireGeneration(mode: HttpPoolRetirementMode,
        options!: IOOptions = IOOptions()): HttpPoolRetirement {
        pool.retireGeneration(mode, options: options)
    }
    public func close(options!: IOOptions = IOOptions()): Unit { pool.close(options: options) }
    public func abort(): Unit { pool.abort() }
    public func isClosed(): Bool { pool.isClosed() }
}

func checkCompleteRequest(request: Http1ClientRequest): Unit {
    if (request.method.value == "CONNECT") {
        throw HttpAssemblyException(HttpAssemblyErrorCode.TunnelNotSupported, "Use the explicit CONNECT capability")
    }
    if (request.headers.contains("content-length") || request.headers.contains("transfer-encoding")) {
        throw HttpAssemblyException(HttpAssemblyErrorCode.ReservedHeader, "The body descriptor owns request framing")
    }
    if (let Some(body) <- request.body && body.isSpent) {
        if (let HttpBodyOwnership.OneShot <- body.ownership) {
            throw HttpAssemblyException(HttpAssemblyErrorCode.OneShotBodyReused, "HTTP request body has already been sent")
        }
    }
}

func adaptiveH2Request(origin: HttpOrigin, request: Http1ClientRequest): Http2OutgoingRequest {
    let fields = ArrayList<(String, String)>()
    for (header in request.headers.entries) {
        if (!http1ProxyOwnedHeader(header.name)) { fields.add((header.name, header.value)) }
    }
    var end = true
    if (let Some(body) <- request.body) {
        end = false
        if (let Some(length) <- body.length) {
            fields.add(("content-length", "${length}"))
            end = length == 0
        }
    }
    let headers = encodeCompleteHttp2RequestFields(request.method.value, origin, fields.toArray())
    Http2OutgoingRequest(request.method.value, headers, end, confirmHead: true,
        writeTimeout: request.timeouts.cap(NetworkStage.RequestWrite))
}

class HttpAdaptiveRetryEvidence {
    let http1 = Http1AttemptEvidence()
    private var returned = false
    private var exclusion: ?IOException = None

    func settledOpening(): Unit {
        http1.confirmAssemblyRetirement()
        returned = true
    }

    func settledHttp1(): Unit { returned = true }
    func excludedHttp2(error: IOException): Unit { exclusion = Some(error) }

    func authorizes(primary: Exception): Bool {
        if (let Some(error) <- exclusion && refEq(primary, error)) { return true }
        returned && retryableHttp1Failure(primary, http1)
    }
}

func finishAdaptiveH2Exchange(stream: Http2Stream, body: ?Http1MessageBody, options: IOOptions,
    authorizeDelivery: () -> Unit, evidence!: ?HttpAdaptiveRetryEvidence = None, headersTimeout!: ?Duration = None,
    duringWriteWake!: (() -> Unit) -> Unit = { action => action() }): HttpAdaptiveResponse {
    match (completeH2Exchange(stream, body, options, authorizeDelivery, headersTimeout: headersTimeout,
        duringWriteWake: duringWriteWake)) {
        case Http2CompleteAttempt.Response(response) => HttpAdaptiveResponse.Http2(response)
        case Http2CompleteAttempt.Excluded(error) =>
            if (let Some(attempt) <- evidence) { attempt.excludedHttp2(error) }
            throw error
    }
}

enum Http2CompleteAttempt {
    Response(Http2Stream) | Excluded(IOException)
}

func completeH2Exchange(stream: Http2Stream, body: ?Http1MessageBody, options: IOOptions,
    authorizeDelivery: () -> Unit, headersTimeout!: ?Duration = None,
    duringWriteWake!: (() -> Unit) -> Unit = { action => action() }): Http2CompleteAttempt {
    let writing = if (let Some(due) <- stream.initialWriteCutoff) {
        options.withEarlierDeadline(due).trackingDeadline()
    } else { options }
    let observed = try {
        stream.confirmInitialHead(writing)
        let upload = if (let Some(descriptor) <- body) {
            writeHttp2Upload(stream, descriptor, writing, options, duringWriteWake)
        } else { Http2UploadCompletion.Written(0) }
        match (upload) {
            case Http2UploadCompletion.Excluded(refusal) => Http2CompleteAttempt.Excluded(refusal)
            case Http2UploadCompletion.Written(count) =>
                try { writing.checkActive(stream.clock) }
                catch (failure: IOException) { throw failure.rebasedTransfer(count) }
                let reading = if (let Some(timeout) <- headersTimeout) { options.withTimeout(timeout, stream.clock) }
                    else { options }
                observeCompletedUpload(stream, count, reading, authorizeDelivery)
        }
    } catch (failure: Exception) { let _ = captureHttpRetirementFailure(stream.abort); throw failure }
      catch (failure: Error) { let _ = captureHttpRetirementFailure(stream.abort); throw failure }
    // The matching HEADERS batch and any upload have settled. Only after the
    // original stream view returns its logical lease may the caller replay.
    if (let Http2CompleteAttempt.Excluded(error) <- observed) {
        if (captureHttpRetirementFailure(stream.abort).isSome() || !stream.permitsGoAwayReplay()) { throw error }
    }
    observed
}

private func observeCompletedUpload(stream: Http2Stream, written: Int64, options: IOOptions,
    authorizeDelivery: () -> Unit): Http2CompleteAttempt {
    try {
        match (stream.observeFinalHead(options)) {
            case Http2FinalHead.Received(_) =>
                authorizeDelivery()
                Http2CompleteAttempt.Response(stream)
            case Http2FinalHead.Excluded(failure) =>
                Http2CompleteAttempt.Excluded(httpPayloadFailure(failure, written))
            case Http2FinalHead.Ended(failure) => throw failure
        }
    } catch (failure: IOException) { throw httpPayloadFailure(failure, written) }
}
