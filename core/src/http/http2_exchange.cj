/*
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/duplex_stream.cj plus the stream-ownership halves of
 * src/internal/http2/client_connection.cj and server_connection.cj, under
 * Apache-2.0. Modified for Oros: final package `oros.http`; the duplex
 * transport SPI disappears and a stream exposes the same public capability
 * shapes HTTP/1.1 already uses (`DirectReader`, `DirectWriter`,
 * `DirectResource`), so a caller can treat both protocol versions alike
 * without a second transport abstraction.
 *
 * One stream owns:
 *   - an inbound byte queue fed by the connection reader (DATA sections only,
 *     padding and framing already removed);
 *   - a write path that reserves flow credit, then enqueues a DATA frame with
 *     that permit, so credit is consumed by the writer and never by the caller;
 *   - a terminal state reached by local END_STREAM, peer END_STREAM, RST_STREAM
 *     or connection termination, exactly once.
 */
package oros.http

import std.sync.Monitor
import oros.bytes.ByteView
import oros.concurrent.CancellationToken
import oros.http.h2.{
    Http2BodyCredit,
    Http2DataClaim,
    Http2ErrorCode,
    Http2ErrorScope,
    Http2Flags,
    Http2Frame,
    Http2FrameHeader,
    Http2FrameType,
    Http2FlowController,
    Http2GoAway,
    Http2GoAwayRequestDisposition,
    Http2GoAwayRetryEvidence,
    Http2SendPermit,
    Http2StreamId,
    Http2StreamRegistry,
    Http2StreamState,
    Http2StreamStateMachine
}
import oros.io.{DirectReader, DirectResource, DirectWriter, IOErrorKind, IOException, IOOptions}
import oros.time.{Clock, MonotonicInstant}

enum Http2ReceivedDisposition { | Retained | Discarded | Refused }

enum Http2FinalHead {
    Received(Http2ResponseHead) | Ended(IOException) | Excluded(IOException)
}

// A single stream may not indefinitely defer its final head with 1xx responses.
private const MaxInformationalResponses: Int64 = 16

/**
 * One HTTP/2 stream as a duplex capability.
 *
 * The reader blocks on the connection's queue; it never reads the transport.
 * The writer reserves credit and hands the frame to the connection writer; it
 * never writes the transport. Neither direction opens a second connection.
 */
public class Http2Stream <: DirectResource {
    public let id: Http2StreamId
    let flow: Http2FlowController
    let writer: Http2WriteScheduler
    private let machine: Http2StreamStateMachine
    private let connection: ?Http2Connection
    private var bodyCredit: ?Http2BodyCredit = None
    let limits: Http2ConnectionLimits
    let clockSource: Clock
    // Set by connection admission before publishing the stream to any writer.
    var outboundOwner: ?Http2OutboundOwner = None
    let gate = Monitor()
    let inbound = Http2ReceivedBody()
    var peerEnded = false
    var localEnded = false
    var localEndTicket: ?Http2WriteTicket = None
    var ending: ?Http2StreamEnding = None<Http2StreamEnding>
    var readActive = false
    var writeActive = false
    var closed = false
    // Only the owning connection's gate publishes and claims a validated request.
    var awaitingAccept = false
    private var method = ""
    private var viewOwner = Http2ViewOwner.OpenStream
    private var receiveRemaining: ?Int64 = None
    private var canReceiveData = false
    private var responseHeadWritten: ?Http2WriteTicket = None
    var initialHeadWrites: Array<Http2WriteTicket> = []
    var initialWriteCutoff: ?MonotonicInstant = None
    private var sendRemaining: ?Int64 = None
    private var orderlyPeerReset: ?Http2PeerUploadClosed = None
    var sentFinalStatus: ?Int64 = None
    var pushInbox: ?Http2PushSource = None
    // The connection gate owns the parent's cumulative push count.
    var promisedChildren: UInt32 = 0u32
    var promiseWritten: ?Http2WriteTicket = None
    var lastChildPromise: ?Http2WriteTicket = None
    var lastPushHeadWritten: ?Http2WriteTicket = None
    private var trailingFields: ?Http2HeaderList = None
    public prop trailers: ?Http2HeaderList { get() { synchronized(gate) { trailingFields } } }

    internal func acceptTrailers(fields: Http2HeaderList): Unit {
        synchronized(gate) {
            if (isTunnelLocked()) { invalidPeerBody("HEADERS are not tunnel bytes") }
            validatePeerEndLocked()
            if (peerEnded) { invalidPeerBody("trailing HEADERS after END_STREAM") }
            trailingFields = Some(fields)
            peerEnded = true
            gate.notifyAll()
        }
    }
    private var responseHead: ?Http2ResponseHead = None<Http2ResponseHead>
    private var requestHead: ?Http2RequestHead = None<Http2RequestHead>
    private var informationalCount: Int64 = 0
    private var receiver: ?Http2StreamReceiver = None<Http2StreamReceiver>
    private var peerGoAway: ?Http2GoAway = None
    private var excludedByGoAway = false
    private var onViewRetired: ?(IOOptions) -> Unit = None
    private var duringViewRetirement: ?(() -> Unit) -> Unit = None
    // Reads and writes consult the pool's original configuration authority
    // before observable progress. The local bit owns the one-time discard of
    // detached credit. The combined fence is immutable once installed, so a
    // body that outlives its wire entry still reads the same authority.
    private var configurationFence: ?HttpConfigurationFence = None
    // Sticky at the terminal fence drop. Releasing the fence object must not
    // resurrect a revoked head through the public snapshot, so the last
    // observed denial is latched and outlives the fence itself.
    private var configurationRevoked = false
    private var generationDiscarded = false

    @When[test]
    internal func streamRegistryCountForTest(): Int64 { connection.getOrThrow().streamRegistryCountForTest() }

    public prop clock: Clock { get() { clockSource } }
    public prop endpoint: ?Http2StreamEnding { get() { synchronized(gate) { ending } } }

    /** What the peer's last-stream ID says about this request, not permission
     * to replay it. A received response overrides an inconsistent boundary. */
    public prop goAwayEvidence: ?Http2GoAwayRetryEvidence {
        get() {
            synchronized(gate) {
                if (let Some(observed) <- peerGoAway) {
                    let excluded = id.value > observed.lastStreamId.value && responseHead.isNone() && informationalCount == 0
                    return Some(Http2GoAwayRetryEvidence(id, observed.lastStreamId, observed.errorCode,
                        if (excluded) { Http2GoAwayRequestDisposition.DefinitelyNotProcessed }
                        else { Http2GoAwayRequestDisposition.MayHaveBeenProcessed }))
                }
                None<Http2GoAwayRetryEvidence>
            }
        }
    }

    internal func observePeerGoAway(value: Http2GoAway): Unit {
        synchronized(gate) { peerGoAway = Some(value) }
    }
    public prop isPeerEnded: Bool { get() { synchronized(gate) { peerEnded } } }
    public prop isLocallyEnded: Bool {
        get() { synchronized(gate) { locallyEndedLocked() } }
    }

    private func locallyEndedLocked(): Bool {
        if (let Some(ticket) <- localEndTicket) {
            return match (ticket.state) { case Http2WriteState.Written => true; case _ => false }
        }
        localEnded
    }
    /* The parsed head, unchanged, except that a revoked client configuration
     * authority hides it. It is not a delivery path: a retained head stays
     * visible here until that authority is replaced. Intake and trailer
     * classification read the raw state below, so masking this snapshot can
     * never desynchronize the HEADERS-versus-trailers decision. */
    public prop response: ?Http2ResponseHead {
        get() {
            synchronized(gate) {
                if (generationIsRevokedLocked()) { return None<Http2ResponseHead> }
                responseHead
            }
        }
    }

    /* Internal, non-blocking: the observed final-head state, independent of
     * delivery. Never guard this behind a wait. The caller must already hold
     * this stream's gate. */
    func existingResponseLocked(): ?Http2ResponseHead { responseHead }

    /* The same state for a cross-object caller that does not hold this gate
     * (connection intake, push mailbox). Also never a delivery path. */
    internal func retainedResponse(): ?Http2ResponseHead { synchronized(gate) { responseHead } }

    public prop request: ?Http2RequestHead { get() { synchronized(gate) { requestHead } } }

    public prop bufferedBytes: Int64 {
        get() { synchronized(gate) { inbound.length } }
    }

    internal init(
        id: Http2StreamId,
        flow: Http2FlowController,
        writer: Http2WriteScheduler,
        machine: Http2StreamStateMachine,
        limits: Http2ConnectionLimits,
        clock: Clock, connection!: ?Http2Connection = None
    ) {
        this.id = id
        this.flow = flow
        this.writer = writer
        this.machine = machine
        this.limits = limits
        clockSource = clock
        this.connection = connection
    }

    /** The reader half; a second simultaneous read is a caller error. */
    public func reader(): DirectReader {
        synchronized(gate) {
            match (receiver) {
                case Some(value) => value
                case None =>
                    let created = Http2StreamReceiver(this)
                    receiver = Some(created)
                    created
            }
        }
    }

    /** The writer half; a second simultaneous write is a caller error. */
    public func output(): DirectWriter { Http2StreamWriter(this) }

    /** The terminal half. */
    public func resource(): DirectResource { this }

    // ---- inbound (connection reader only) --------------------------------

    /** Validates DATA, retaining the payload only while its view owns delivery. */
    internal func acceptData(payload: ?ByteView, count: Int64, end: Bool, claim: ?Http2DataClaim):
        Http2ReceivedDisposition {
        synchronized(gate) {
            if (peerEnded) { throw IOException(IOErrorKind.Closed, "HTTP/2 DATA arrived after the stream ended") }
            validateReceivedDataLocked(count, end)
            let retain = !closed && !generationIsRevokedLocked()
            if (retain) {
                let bytes = match (payload) {
                    case Some(data) => data
                    case None => return Http2ReceivedDisposition.Refused
                }
                if (UInt64(count) > limits.maxRetainedDataBytes - UInt64(inbound.length)) {
                    throw IOException(IOErrorKind.LimitExceeded, "HTTP/2 stream buffered bytes exceed the limit")
                }
                inbound.append(bytes, claim)
            }
            if (let Some(left) <- receiveRemaining) { receiveRemaining = Some(left - count) }
            if (end) { peerEnded = true }
            gate.notifyAll()
            if (retain) { Http2ReceivedDisposition.Retained } else { Http2ReceivedDisposition.Discarded }
        }
    }

    private func validateReceivedDataLocked(count: Int64, end: Bool): Unit {
        if (!canReceiveData) { invalidPeerBody("DATA before a valid head or on a bodyless message") }
        if (let Some(left) <- receiveRemaining && (count > left || (end && count != left))) {
            invalidPeerBody("DATA does not match Content-Length")
        }
    }

    internal func canRetainReceivedData(): Bool {
        synchronized(gate) { !closed && !peerEnded && !generationIsRevokedLocked() }
    }

    /** Retains one decoded response head; 1xx heads do not replace the final one. */
    internal func acceptResponseHead(head: Http2ResponseHead, end!: Bool = false): Unit {
        synchronized(gate) {
            let status = head.status
            let values = if (!isSuccessfulConnect(method, status) && head.fields.first("content-length").isSome()) {
                head.fields.all("content-length")
            } else { Array<String>() }
            let length = try { http2ResponseRemaining(method, status, end, values, false) }
                catch (failure: IllegalArgumentException) { invalidPeerBody(failure.message) }
            if (head.status >= 100 && head.status <= 199) {
                if (informationalCount == MaxInformationalResponses) {
                    throw Http2HeadException(Http2HeadErrorCode.InvalidStatus, Http2ErrorScope.Stream(id),
                        "too many informational HTTP/2 responses")
                }
                informationalCount += 1
                gate.notifyAll()
                return
            }
            setPeerBodyLocked(true, length, end)
            responseHead = Some(Http2ResponseHead(status, head.fields, informationalCount))
            gate.notifyAll()
        }
    }

    /** Retains the decoded request head on the server side. */
    internal func acceptRequestHead(head: Http2RequestHead, end!: Bool = false): Unit {
        synchronized(gate) {
            method = head.method
            let length = http2ContentLength(head.fields, id)
            if (method == "CONNECT" && length.isSome()) { invalidPeerBody("CONNECT request carries Content-Length") }
            setPeerBodyLocked(true, length, end)
            requestHead = Some(head)
            gate.notifyAll()
        }
    }

    // Called before registration. A pending CONNECT is not a public stream owner.
    internal func setMethod(value: String): Unit {
        method = value
        if (value == "CONNECT") { viewOwner = Http2ViewOwner.PendingConnect }
    }

    internal func isPublished(): Bool {
        synchronized(gate) { if (let Http2ViewOwner.OpenStream <- viewOwner) { true } else { false } }
    }

    func checkProtocolHandoffLocked(): Unit {
        checkViewLocked(false)
        requireGenerationViewLocked()
        if (let Some(reason) <- ending) { throw endingFailure(reason) }
        if (closed || (peerEnded && inbound.isEmpty) || localEnded || localEndTicket.isSome()) {
            throw IOException(IOErrorKind.Closed, "HTTP/2 tunnel was closed during handoff")
        }
        if (readActive || writeActive) { throw IOException(IOErrorKind.Busy, "HTTP/2 tunnel is active during handoff") }
    }

    func checkBodyReplyLocked(): Unit {
        if (method == "CONNECT" || !peerEnded || !inbound.isEmpty) {
            throw IllegalStateException("HTTP/2 streaming response requires a completed non-tunnel request body")
        }
        if (readActive || writeActive) { throw IOException(IOErrorKind.Busy, "HTTP/2 stream is still borrowed") }
    }

    func transferProtocolLocked(): Unit {
        viewOwner = Http2ViewOwner.ProtocolSession
    }

    func checkViewLocked(adopted: Bool): Unit {
        let protocolOwned = if (let Http2ViewOwner.ProtocolSession <- viewOwner) { true } else { false }
        if (protocolOwned != adopted) {
            throw IOException(IOErrorKind.Closed, "HTTP/2 stream ownership transferred")
        }
    }

    func adoptedReader(): DirectReader { Http2StreamReceiver(this, adopted: true) }
    func adoptedWriter(): DirectWriter { Http2StreamWriter(this, adopted: true) }

    func claimProtocol(options: IOOptions): Unit {
        synchronized(gate) {
            options.checkActive(clockSource)
            checkProtocolHandoffLocked()
            transferProtocolLocked()
        }
    }

    func checkAdoptedHandoff(options: IOOptions): Unit {
        synchronized(gate) {
            options.checkActive(clockSource)
            requireGenerationViewLocked()
            if (let Some(reason) <- ending) { throw endingFailure(reason) }
            if (closed || (peerEnded && inbound.isEmpty)) { throw IOException(IOErrorKind.Closed, 0) }
        }
    }

    internal func transferConnect(): Unit {
        synchronized(gate) {
            requireGenerationViewLocked()
            viewOwner = Http2ViewOwner.OpenStream
        }
    }

    internal func methodForHeadLocked(): String { method }

    func stageLocalPush(): Unit {
        viewOwner = Http2ViewOwner.PushSend
        method = "GET"
        peerEnded = true
    }

    func stagePeerPush(): Unit {
        viewOwner = Http2ViewOwner.PushReceive
        method = "GET"
        localEnded = true
    }

    /** Mailbox for validated server Push offers. Close it separately from
     * the original message body to reject remaining unclaimed offers. */
    public prop pushes: ?Http2PushSource { get() { pushInbox } }

    func isLocalPushLocked(): Bool { if (let Http2ViewOwner.PushSend <- viewOwner) { true } else { false } }

    func isReservedPush(): Bool {
        match (machine.state) {
            case Http2StreamState.ReservedLocal | Http2StreamState.ReservedRemote => true
            case _ => false
        }
    }

    func canReleaseLocalPush(): Bool {
        synchronized(gate) {
            if (writeActive || (!closed && ending.isNone() && !locallyEndedLocked())) { return false }
            pushWriteRetired(promiseWritten) && pushWriteRetired(lastPushHeadWritten) && pushWriteRetired(localEndTicket)
        }
    }

    private func isTunnelLocked(): Bool {
        if (let Some(head) <- responseHead) { return isSuccessfulConnect(method, head.status) }
        if (let Some(status) <- sentFinalStatus) { isSuccessfulConnect(method, status) } else { false }
    }

    private func setPeerBodyLocked(body: Bool, length: ?Int64, end: Bool): Unit {
        canReceiveData = body
        receiveRemaining = if (body) { length } else { None<Int64> }
        if (end) { validatePeerEndLocked(); peerEnded = true }
    }

    private func validatePeerEndLocked(): Unit {
        if (let Some(count) <- receiveRemaining && count != 0) {
            invalidPeerBody("incomplete HTTP/2 Content-Length")
        }
    }

    private func invalidPeerBody(reason: String): Nothing {
        throw Http2HeadException(Http2HeadErrorCode.InvalidValue, Http2ErrorScope.Stream(id), reason)
    }

    // RFC 9113: a NO_ERROR reset after a complete final response may end
    // the request upload, but it does not invalidate the response.
    internal func acceptNoErrorAfterResponse(): Bool {
        synchronized(gate) {
            if (!peerEnded || responseHead.isNone() || isTunnelLocked()) { return false }
            let closure = orderlyPeerReset.getOrDefault({ => Http2PeerUploadClosed() })
            orderlyPeerReset = Some(closure)
            writer.stopUpload(id, closure)
            localEndTicket = None
            localEnded = true
            gate.notifyAll()
            true
        }
    }

    internal func finishRejectedConnect(options: IOOptions): Unit {
        try { endLocalStream(options: options) }
        catch (failure: IOException) {
            options.checkActive(clock)
            if (!synchronized(gate) { orderlyPeerReset.isSome() }) { throw failure }
        }
    }

    internal func publishResponseLocked(status: Int64, length: ?Int64, head: Http2WriteTicket): Unit {
        sentFinalStatus = Some(status)
        sendRemaining = length
        responseHeadWritten = Some(head)
    }

    internal func awaitFinalHead(options: IOOptions): ?Int64 {
        let (head, remaining) = synchronized(gate) {
            if ((requestHead.isNone() && !isLocalPushLocked()) || localEnded) { return None<Int64> }
            let written = responseHeadWritten.getOrThrow(
                { => IllegalStateException("send final HTTP/2 response HEADERS before DATA") })
            (written, sendRemaining)
        }
        if (let Http2WriteState.Written <- head.state) { return remaining }
        awaitQueuedFinalHead(head, options)
        remaining
    }

    private func awaitQueuedFinalHead(head: Http2WriteTicket, options: IOOptions): Unit {
        options.withStopNotifications(clockSource, { => wake() }, { =>
            synchronized(gate) {
                while (true) {
                    options.checkActive(clockSource)
                    if (closed) { throw IOException(IOErrorKind.Closed, 0) }
                    if (let Some(reason) <- ending) { throw endingFailure(reason) }
                    match (head.state) {
                        case Http2WriteState.Written => return
                        case Http2WriteState.Queued | Http2WriteState.Writing => gate.wait()
                        case _ => throw IOException(IOErrorKind.BrokenPipe, "HTTP/2 response HEADERS did not commit")
                    }
                }
            }
        })
    }

    internal func accountSent(bytes: Int64, previous: Int64): Unit {
        if (bytes == 0) { return }
        synchronized(gate) { sendRemaining = Some(previous - bytes) }
    }

    /** Marks the local direction ended after HEADERS carried END_STREAM. */
    internal func markLocalEnd(): Unit {
        synchronized(gate) { localEnded = true }
    }

    internal func acceptReset(code: Http2ErrorCode, fromGoAway!: Bool = false): Unit {
        synchronized(gate) {
            if (ending.isSome()) { return }
            excludedByGoAway = fromGoAway && responseHead.isNone() && informationalCount == 0
            ending = Some(Http2StreamEnding.Reset(code))
            inbound.clear()
            peerEnded = true
            gate.notifyAll()
        }
    }

    func withholdGoAwayReplay(): Unit { synchronized(gate) { excludedByGoAway = false } }
    func permitsGoAwayReplay(): Bool { synchronized(gate) { excludedByGoAway } }

    // Claim the producer only after committed HEADERS and before invoking
    // arbitrary application code. A later exclusion belongs to active upload.
    func exclusionBeforeUpload(): ?IOException {
        synchronized(gate) {
            if (excludedByGoAway && let Some(reason) <- ending) { Some(endingFailure(reason)) }
            else { None<IOException> }
        }
    }

    internal func acceptConnectionClose(code: Http2ErrorCode): Unit {
        synchronized(gate) {
            if (ending.isSome()) { return }
            ending = Some(Http2StreamEnding.ConnectionClosed(code))
            inbound.clear()
            gate.notifyAll()
        }
    }

    /** Fails a blocked reader immediately, e.g. on RST_STREAM. */
    internal func wake(): Unit { synchronized(gate) { gate.notifyAll() } }

    // A streamed response may be blocked on its borrowed body, not on a
    // stream wait. The scoped observer leaves this monitor before notifying it.
    func awaitOutputInterruption(finished: CancellationToken): Bool {
        let wakeup = finished.subscribe({ => wake() })
        try {
            synchronized(gate) {
                while (ending.isNone() && orderlyPeerReset.isNone() && !finished.isCancellationRequested) { gate.wait() }
                !finished.isCancellationRequested
            }
        } finally { wakeup.unsubscribe() }
    }

    func interruptedOutput(transferred: Int64): IOException {
        let failure = synchronized(gate) {
            if (let Some(value) <- ending) { endingFailure(value) } else { outboundClosureLocked() }
        }
        if (transferred == 0) { failure } else { failure.rebasedTransfer(transferred) }
    }

    func confirmInitialHead(options: IOOptions): Unit {
        let batch = initialHeadWrites
        initialHeadWrites = []
        for (ticket in batch) {
            match (ticket.wait(options: options)) {
                case Http2WriteState.Written => ()
                case Http2WriteState.Cancelled => throw IOException(IOErrorKind.Cancelled, 0)
                case _ => ticket.failWithoutData("request HEADERS")
            }
        }
        options.checkActive(clockSource)
    }

    func outboundClosureLocked(): IOException {
        if (let Some(closure) <- orderlyPeerReset) { return closure }
        IOException(IOErrorKind.Closed, "HTTP/2 stream write side already ended")
    }

    func ownsOrderlyUploadClosure(failure: IOException): Bool {
        let closure = synchronized(gate) { orderlyPeerReset }
        if (let Some(original) <- closure) { return containsOrderlyUploadClosure(failure, original) }
        false
    }

    private func containsOrderlyUploadClosure(failure: IOException, original: Http2PeerUploadClosed): Bool {
        if (refEq(failure, original)) { return true }
        for (cause in failure.causes) {
            if (let Some(io) <- (cause as IOException) && containsOrderlyUploadClosure(io, original)) { return true }
        }
        false
    }
    // ---- public terminal -------------------------------------------------

    /** Blocks until a final response head is retained, or the stream ends. */
    public func awaitResponse(options!: IOOptions = IOOptions()): Http2ResponseHead {
        match (observeFinalHead(options)) {
            case Http2FinalHead.Received(head) => head
            case Http2FinalHead.Ended(error) => throw error
            case Http2FinalHead.Excluded(error) => throw error
        }
    }

    func observeFinalHead(options: IOOptions): Http2FinalHead {
        options.withStopNotifications(clockSource, { => wake() }, { =>
            synchronized(gate) {
                // A retained head is not delivery: the original configuration
                // authority is sampled again here, and revocation breaks the
                // wait instead of leaving a stopped reader parked.
                while (responseHead.isNone() && ending.isNone() && !peerEnded && !generationIsRevokedLocked()) {
                    options.checkActive(clockSource)
                    gate.wait()
                }
                options.checkActive(clockSource)
                requireGenerationViewLocked()
                if (let Some(head) <- responseHead) { Http2FinalHead.Received(head) }
                else {
                    let failure = endingFailure(ending.getOrDefault({ => Http2StreamEnding.PeerEndStream }))
                    if (excludedByGoAway) { Http2FinalHead.Excluded(failure) } else { Http2FinalHead.Ended(failure) }
                }
            }
        })
    }

    /** Blocks until the request head is retained (server side). */
    public func awaitRequest(options!: IOOptions = IOOptions()): Http2RequestHead {
        options.withStopNotifications(clockSource, { => wake() }, { =>
            synchronized(gate) {
                while (requestHead.isNone() && ending.isNone() && !peerEnded) {
                    options.checkActive(clockSource)
                    gate.wait()
                }
                options.checkActive(clockSource)
                if (let Some(head) <- requestHead) { head }
                else { throw endingFailure(ending.getOrDefault({ => Http2StreamEnding.PeerEndStream })) }
            }
        })
    }

    // WebSocket has consumed its Close frame. Wait for the transport's own
    // END_STREAM, not another message, and keep reset distinct from EOF.
    func awaitPeerEndWithoutData(options: IOOptions): Bool {
        options.withStopNotifications(clockSource, { => wake() }, { =>
            synchronized(gate) {
                while (true) {
                    options.checkActive(clockSource)
                    if (let Some(reason) <- ending) { throw endingFailure(reason) }
                    if (closed) { throw IOException(IOErrorKind.Closed, 0) }
                    if (!inbound.isEmpty) { return false }
                    if (peerEnded) { return true }
                    gate.wait()
                }
                throw IllegalStateException("unreachable peer END_STREAM wait")
            }
        })
    }

    /** Confirm the empty END_STREAM frame was written. Stopping a waiter does
     * not unsend the frame: a subsequent call joins the original ticket. */
    public func endLocalStream(options!: IOOptions = IOOptions()): Unit {
        endOutput(options, adopted: false)
    }

    func endOutput(options: IOOptions, adopted!: Bool): Unit {
        options.checkActive(clockSource)
        synchronized(gate) { checkViewLocked(adopted); requireGenerationViewLocked() }
        let _ = awaitFinalHead(options)
        let ticket = synchronized(gate) {
            checkViewLocked(adopted)
            requireGenerationViewLocked()
            if (closed) { throw IOException(IOErrorKind.Closed, "HTTP/2 stream is closed") }
            if (orderlyPeerReset.isSome()) { return }
            if (let Some(reason) <- ending) { throw endingFailure(reason) }
            if (localEnded) { return }
            if (writeActive) { throw IOException(IOErrorKind.Busy, "HTTP/2 stream has an active writer") }
            match (localEndTicket) {
                case Some(pending) => pending
                case None =>
                    if (let Some(remaining) <- sendRemaining && remaining != 0) {
                        throw IllegalStateException("HTTP/2 response ended before the declared length")
                    }
                    let pending = writer.enqueueEndStream(id, options, after: lastChildPromise)
                    localEndTicket = Some(pending)
                    pending
            }
        }
        match (ticket.wait(options: options)) {
            case Http2WriteState.Written =>
                synchronized(gate) { localEnded = true; localEndTicket = None }
                if (let Some(parent) <- connection) { parent.retireIfEnded(this) }
            case Http2WriteState.Cancelled => throw IOException(IOErrorKind.Cancelled, 0)
            case _ => ticket.failWithoutData("END_STREAM")
        }
    }

    // Reader, close and detachment serialize on this stream, not on a sibling.
    // The public holder keeps exactly its own unread receive-window debit.
    internal func detachIfEnded(registry: Http2StreamRegistry): Bool {
        synchronized(gate) {
            if (bodyCredit.isSome() || ending.isSome() || !peerEnded || !locallyEndedLocked()) { return false }
            match (machine.state) {
                case Http2StreamState.Open => registry.localEnd(id); registry.peerEnd(id)
                case Http2StreamState.HalfClosedLocal => registry.peerEnd(id)
                case Http2StreamState.HalfClosedRemote => registry.localEnd(id)
                case _ => throw IllegalStateException("HTTP/2 active stream has inconsistent state")
            }
            let credit = flow.detachBody(id)
            bodyCredit = Some(credit)
            if (inbound.isEmpty) { publishReadCredit(credit.discard()) }
            true
        }
    }

    internal func consumeCredit(count: Int64): Unit {
        let updates = match (bodyCredit) {
            case Some(rest) => rest.consume(count)
            case None => flow.consumeReceived(id, count)
        }
        publishReadCredit(updates)
    }

    private func publishReadCredit(updates: Array<Http2Frame>, outsideGate!: Bool = false): Unit {
        for (frame in updates) {
            try { let _ = writer.enqueueStreamControl(frame) }
            catch (error: IllegalStateException) {
                // A completed body can still be consumed after transport shutdown.
                match (writer.state) { case Http2WriteSchedulerState.Open => throw error; case _ => return }
            } catch (error: Exception) {
                failReadCredit(outsideGate)
                throw error
            } catch (error: Error) {
                failReadCredit(outsideGate)
                throw error
            }
        }
    }

    private func failReadCredit(outsideGate: Bool): Unit {
        if (outsideGate) { synchronized(gate) { discardFailedBodyLocked() } }
        else { discardFailedBodyLocked() }
        let _ = captureHttpRetirementFailure(writer.abort)
    }

    private func discardFailedBodyLocked(): Unit {
        closed = true
        inbound.clear()
        if (let Some(rest) <- bodyCredit) {
            bodyCredit = None
            // The writer is being aborted; settle the debit, but do not
            // publish fresh WINDOW_UPDATE frames on that terminal path.
            let _ = captureHttpRetirementFailure({ => let _ = rest.discard() })
        }
        gate.notifyAll()
    }

    /* Installed by connection admission before the stream is published to the
     * registry or any reader, so no observer can see it without authority. */
    internal func installConfigurationFence(authority: HttpConfigurationFence): Unit {
        synchronized(gate) {
            configurationFence = Some(authority)
            if (authority.revoked()) { configurationRevoked = true }
        }
    }

    /* Registered with the view's combined authority. The pool generation cell
     * is the fence's own pool member, so one read covers pool, DNS and TLS. */
    internal func trackPooledView(authority: HttpConfigurationFence, retire: (() -> Unit) -> Unit,
        onRelease: (IOOptions) -> Unit): Unit {
        synchronized(gate) {
            configurationFence = Some(authority)
            if (authority.revoked()) { configurationRevoked = true }
            duringViewRetirement = Some(retire)
            onViewRetired = Some(onRelease)
        }
    }

    func generationIsRevokedLocked(): Bool {
        if (configurationRevoked) { return true }
        if (let Some(combined) <- configurationFence) {
            if (combined.revoked()) { configurationRevoked = true; return true }
            return false
        }
        if (let Some(parent) <- connection) { return parent.serverGenerationRevoked() }
        false
    }

    func requireGenerationViewLocked(): Unit {
        if (generationIsRevokedLocked()) { throw IOException(IOErrorKind.Closed, 0) }
    }

    /**
     * Security replacement of the owning generation. New reads fail before
     * copying; blocked readers wake; the unread suffix and its detached
     * receive-window debit are discarded exactly once. The stream is not
     * reinserted and no RST is sent for an ended stream.
     */
    internal func revokeGenerationView(): Unit {
        var updates: Array<Http2Frame> = []
        synchronized(gate) {
            if (generationDiscarded || closed) { return }
            generationDiscarded = true
            inbound.clear()
            if (let Some(rest) <- bodyCredit) {
                bodyCredit = None
                updates = rest.discard()
            }
            gate.notifyAll()
        }
        // Credit frames go to the shared scheduler outside this stream's gate,
        // so a concurrent close or the connection writer cannot interlock with
        // the revocation on two monitors.
        if (updates.size != 0) { publishReadCredit(updates, outsideGate: true) }
    }

    public func close(options!: IOOptions = IOOptions()): Unit {
        closeView(options, adopted: false)
    }

    func closeView(options: IOOptions, adopted!: Bool): Unit {
        let owner = synchronized(gate) { duringViewRetirement }
        if (let Some(withOwner) <- owner) { withOwner({ => finishView(options, adopted) }) }
        else { finishView(options, adopted) }
    }

    private func finishView(options: IOOptions, adopted: Bool): Unit {
        options.checkClock(clockSource)
        let releaseFault = if (let Some(parent) <- connection) { parent.releaseView(this, adopted: adopted) }
            else { synchronized(gate) { checkViewLocked(adopted) }; None<() -> Nothing> }
        let (released, creditFault) = synchronized(gate) {
            let credit = captureHttpRetirementFailure(retireLocalViewLocked)
            while (writeActive) { gate.wait() }
            let completed = onViewRetired
            // Latch the denial before dropping the fence: releasing the object
            // must not make a previously revoked head visible again.
            if (let Some(combined) <- configurationFence) {
                if (combined.revoked()) { configurationRevoked = true }
                configurationFence = None
            }
            onViewRetired = None
            duringViewRetirement = None
            (completed, credit)
        }
        try { if (let Some(onRelease) <- released) { onRelease(options) } }
        finally {
            if (let Some(raise) <- releaseFault) { raise() }
            if (let Some(raise) <- creditFault) { raise() }
        }
    }

    private func retireLocalViewLocked(): Unit {
        if (closed) { return }
        closed = true
        inbound.clear()
        try {
            if (let Some(rest) <- bodyCredit) { publishReadCredit(rest.discard()) }
            else if (connection.isNone()) {
                let _ = writer.cancelStream(id)
                publishReadCredit(flow.closeStream(id))
            }
        } finally { gate.notifyAll() }
    }

    public func abort(): Unit { close() }
    public func isClosed(): Bool { synchronized(gate) { closed } }


}

private enum Http2ViewOwner { | OpenStream | PendingConnect | ProtocolSession | PushSend | PushReceive }

private func pushWriteRetired(ticket: ?Http2WriteTicket): Bool {
    if (let Some(written) <- ticket) {
        match (written.state) { case Http2WriteState.Queued | Http2WriteState.Writing => false; case _ => true }
    } else { true }
}

class Http2StreamReceiver <: DirectReader {
    private let owner: Http2Stream
    private let adopted: Bool

    init(owner: Http2Stream, adopted!: Bool = false) { this.owner = owner; this.adopted = adopted }

    public prop clock: Clock { get() { owner.clock } }

    public func read(destination: Array<Byte>, options!: IOOptions): Int64 {
        options.checkActive(owner.clock)
        if (destination.isEmpty()) {
            return synchronized(owner.gate) {
                owner.checkViewLocked(adopted)
                owner.requireGenerationViewLocked()
                0
            }
        }
        options.withStopNotifications(owner.clock, { => owner.wake() }, { =>
            synchronized(owner.gate) {
                owner.checkViewLocked(adopted)
                owner.requireGenerationViewLocked()
                if (owner.readActive) { throw IOException(IOErrorKind.Busy, 0) }
                owner.readActive = true
                try {
                    while (owner.inbound.isEmpty && !owner.peerEnded && owner.ending.isNone() && !owner.closed &&
                        !owner.generationIsRevokedLocked()) {
                        options.checkActive(owner.clock)
                        owner.gate.wait()
                    }
                    options.checkActive(owner.clock)
                    owner.requireGenerationViewLocked()
                    if (owner.closed) { throw IOException(IOErrorKind.Closed, 0) }
                    if (let Some(reason) <- owner.ending) { throw endingFailure(reason) }
                    let count = min(owner.inbound.length, destination.size)
                    if (count > 0) {
                        owner.consumeCredit(count)
                        owner.inbound.consume(destination, count)
                    }
                    count
                } finally {
                    owner.readActive = false
                }
            }
        })
    }

}

class Http2StreamWriter <: DirectWriter {
    private let owner: Http2Stream
    private let adopted: Bool

    init(owner: Http2Stream, adopted!: Bool = false) { this.owner = owner; this.adopted = adopted }


    public prop clock: Clock { get() { owner.clock } }

    public func write(source: ByteView, options!: IOOptions): Int64 {
        options.checkActive(owner.clock)
        synchronized(owner.gate) {
            owner.checkViewLocked(adopted)
            owner.requireGenerationViewLocked()
            if (source.size == 0) { return 0 }
            if (owner.closed) {
                throw IOException(IOErrorKind.Closed, "HTTP/2 stream is closed")
            }
            if (owner.localEnded || owner.localEndTicket.isSome()) {
                throw owner.outboundClosureLocked()
            }
            if (owner.ending.isSome()) {
                throw endingFailure(owner.ending.getOrThrow())
            }
            if (owner.writeActive) {
                throw IOException(IOErrorKind.Busy, "HTTP/2 stream already has an active writer")
            }
            owner.writeActive = true
        }
        try {
            let remaining = owner.awaitFinalHead(options)
            if (let Some(bytes) <- remaining && source.size > bytes) {
                throw IllegalArgumentException("HTTP/2 DATA would exceed the declared response length")
            }
            let chunk = owner.writer.dataPayloadLimit(source.size)
            while (true) {
                let allowed = match (reserveHttp2Send(owner.flow, owner.id, chunk, options, owner.clock)) {
                    case Some(permit) => permit
                    case None =>
                        synchronized(owner.gate) {
                            owner.requireGenerationViewLocked()
                            if (let Some(reason) <- owner.ending) { throw endingFailure(reason) }
                            if (owner.localEnded) { throw owner.outboundClosureLocked() }
                        }
                        throw IOException(IOErrorKind.Closed, "HTTP/2 DATA admission has ended")
                }
                try {
                    if (let Some(count) <- submit(source, allowed, options)) {
                        if (let Some(bytes) <- remaining) { owner.accountSent(count, bytes) }
                        return count
                    }
                } catch (failure: IOException) {
                    if (let Some(bytes) <- remaining) { owner.accountSent(failure.transferred, bytes) }
                    throw failure
                }
            }
            throw IllegalStateException("unreachable HTTP/2 DATA completion")
        } finally {
            synchronized(owner.gate) { owner.writeActive = false; owner.gate.notifyAll() }
        }
    }

    private func submit(source: ByteView, allowed: Http2SendPermit, options: IOOptions): ?Int64 {
        var handedOff = false
        let ticket = try {
            let validate = { => options.checkActive(owner.clock) }
            synchronized(owner.gate) {
                owner.requireGenerationViewLocked()
                if (owner.closed) { throw IOException(IOErrorKind.Closed, 0) }
                if (owner.localEnded) { throw owner.outboundClosureLocked() }
                if (let Some(reason) <- owner.ending) { throw endingFailure(reason) }
                handedOff = true
                owner.writer.enqueueDataChecked(source, allowed, validate, owner: owner.outboundOwner)
            }
        } finally { if (!handedOff) { let _ = allowed.cancel() } }
        ticket.awaitData(allowed.amount, options)
    }
}
