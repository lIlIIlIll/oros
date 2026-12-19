/*
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/flow_control.cj, under Apache-2.0. Modified for Oros:
 * final package `oros.http.h2`.
 *
 * Protocol credit and fair reservation eligibility share one monitor.
 * Only the parent connection waits; the frame package never parks a task.
 */
internal package oros.http.h2

import oros.binary.{getU32BE, putU32BE}
import oros.bytes.ByteView
import std.collection.ArrayList
import std.sync.Monitor

private let Http2DefaultWindow: Int64 = 65535
private let Http2MaxWindow: Int64 = 2147483647
private let Http2ConnectionUpdateThreshold: Int64 = Http2DefaultWindow / 2

public enum Http2SendPermitState {
    | Reserved
    | Sending
    | Cancelled
}

public enum Http2SendAdmission {
    | Granted(Http2SendPermit)
    | Enrolled(Http2SendEnrollment)
    | Retired
    | Full
}

public enum Http2SendPoll {
    | Granted(Http2SendPermit)
    | Pending
    | Retired
}

/** Private-to-assembly handle for one blocked producer. The parent parks
 * under the same monitor that guards credit and notifies readiness. */
public struct Http2SendEnrollment {
    public let monitor: Monitor
    private let flow: Http2FlowController
    private let stream: Http2FlowStream
    private let requested: Int64

    init(flow: Http2FlowController, stream: Http2FlowStream, requested: Int64, monitor: Monitor) {
        this.flow = flow
        this.stream = stream
        this.requested = requested
        this.monitor = monitor
    }

    /** The caller holds `monitor`, so checking and parking are indivisible. */
    public func pollLocked(): Http2SendPoll { flow.pollSendLocked(stream, requested) }

    public func withdraw(publishGrant!: Bool = false): Unit { flow.withdrawSend(stream, publishGrant) }
}

/** Immutable view of one stream's current flow-control accounting. */
public class Http2FlowSnapshot {
    public let sendWindow: Int64
    public let receiveWindow: Int64
    public let reservedSendBytes: Int64
    public let bufferedReceiveBytes: Int64

    public init(
        sendWindow: Int64,
        receiveWindow: Int64,
        reservedSendBytes: Int64,
        bufferedReceiveBytes: Int64
    ) {
        this.sendWindow = sendWindow
        this.receiveWindow = receiveWindow
        this.reservedSendBytes = reservedSendBytes
        this.bufferedReceiveBytes = bufferedReceiveBytes
    }
}

/**
 * A bounded outbound DATA reservation.
 *
 * `beginSend` consumes protocol credit immediately before a writer emits the
 * frame. Before that point `cancel` returns the reservation exactly once. This
 * separation lets a SETTINGS decrease pause already-reserved DATA without
 * leaking connection credit or buffering body bytes inside the controller.
 * `beginSend` never waits in this slice: it returns false while credit is
 * insufficient and leaves the permit reserved.
 */
public class Http2SendPermit {
    internal let id: Int64
    public let streamId: Http2StreamId
    public let amount: Int64
    private let controller: Http2FlowController
    internal var current = Http2SendPermitState.Reserved

    public prop state: Http2SendPermitState { get() { controller.permitState(this) } }

    internal init(
        id: Int64,
        controller: Http2FlowController,
        streamId: Http2StreamId,
        amount: Int64
    ) {
        this.id = id
        this.controller = controller
        this.streamId = streamId
        this.amount = amount
    }

    /** Consumes connection and stream credit if both currently cover `amount`. */
    public func beginSend(): Bool { controller.beginPermit(this) }

    /** Returns reserved capacity before sending; repeated cancellation is a no-op. */
    public func cancel(): Bool { controller.cancelPermit(this) }
}

/* Only the original body holder can return this detached window debit. */
public class Http2BodyCredit {
    private let controller: Http2FlowController
    internal var remaining: Int64
    internal var settled = false
    internal init(controller: Http2FlowController, remaining: Int64) {
        this.controller = controller; this.remaining = remaining
    }
    public func consume(bytes: Int64): Array<Http2Frame> { controller.releaseBody(this, bytes, false) }
    public func discard(): Array<Http2Frame> { controller.releaseBody(this, 0, true) }
}

/**
 * Atomic connection-plus-stream HTTP/2 flow control.
 *
 * The controller stores no DATA. Receive buffering is accounting only and can
 * never exceed the protocol windows. No path blocks; reserved permits are
 * capped by `maxConcurrentStreams` so accounting cannot grow unbounded.
 */
public class Http2FlowController {
    private let limits: Http2Limits
    private let maximumStreamCount: Int64
    private let gate = Monitor()
    private let streams = ArrayList<Http2FlowStream>()
    private let permits = ArrayList<Http2SendPermit>()
    private let waiting = ArrayList<Http2FlowStream>()
    private var sendStopped = false
    private var sendConnectionWindow: Int64 = Http2DefaultWindow
    private var receiveConnectionWindow: Int64 = Http2DefaultWindow
    private var pendingConnectionReceiveCredit: Int64 = 0
    private var detachedBytes: Int64 = 0
    private var reservedConnectionBytes: Int64 = 0
    private var sendInitialStreamWindow: Int64 = Http2DefaultWindow
    private var receiveInitialStreamWindow: Int64
    private var streamUpdateThreshold: Int64
    private var peerMaxFrameSize: Int64 = 16384
    private var sendStallCount: Int64 = 0
    private var nextPermitId: Int64 = 1
    private var closed = false

    public prop sendConnectionAvailable: Int64 {
        get() { synchronized(gate) { sendConnectionWindow - reservedConnectionBytes } }
    }
    public prop receiveConnectionAvailable: Int64 {
        get() { synchronized(gate) { receiveConnectionWindow } }
    }
    public prop activeStreamCount: Int64 { get() { synchronized(gate) { streams.size } } }
    public prop pendingPermitCount: Int64 { get() { synchronized(gate) { permits.size } } }
    public prop flowControlStalls: Int64 { get() { synchronized(gate) { sendStallCount } } }
    public prop bufferedReceiveBytes: Int64 {
        get() {
            synchronized(gate) {
                var total = detachedBytes
                for (stream in streams) { total += stream.bufferedReceiveBytes }
                total
            }
        }
    }

    public init(limits!: Http2Limits = Http2Limits(), maximumStreams!: UInt32 = limits.maxConcurrentStreams) {
        if (maximumStreams < limits.maxConcurrentStreams) {
            throw IllegalArgumentException("HTTP/2 total flow stream capacity cannot reduce local admission")
        }
        this.limits = limits
        maximumStreamCount = Int64(maximumStreams)
        // The peer may have sent under the RFC default before seeing our
        // initial SETTINGS. Accept that prefix until ACK, but return consumed
        // credit at the advertised cadence even if consumption precedes ACK.
        let advertised = Int64(limits.initialWindowSize)
        receiveInitialStreamWindow = max(Http2DefaultWindow, advertised)
        streamUpdateThreshold = max(1, advertised / 2)
    }

    public func openStream(streamId: Http2StreamId): Unit {
        if (!streamId.isStream()) {
            throw IllegalArgumentException("HTTP/2 flow stream id must be non-zero")
        }
        synchronized(gate) {
            requireFlowOpenLocked()
            if (findFlowStreamLocked(streamId).isSome()) {
                throw IllegalStateException("HTTP/2 flow stream is already open")
            }
            if (streams.size >= maximumStreamCount) {
                throw Http2StreamLimitException("HTTP/2 total owned flow stream limit reached")
            }
            streams.add(Http2FlowStream(streamId, sendInitialStreamWindow, receiveInitialStreamWindow))
        }
    }

    /**
     * Removes one stream, cancels its unsent permits, and returns connection
     * credit for discarded inbound bytes. Stream credit is not updated after close.
     */
    public func closeStream(streamId: Http2StreamId): Array<Http2Frame> {
        let discarded = synchronized(gate) {
            let index = findFlowStreamIndexLocked(streamId)
            if (index < 0) { 0 }
            else {
                let stream = streams.remove(at: index)
                stream.active = false
                gate.notifyAll()
                cancelStreamPermitsLocked(streamId)
                // A stream boundary is a natural flush point for all coalesced
                // connection credit, including credit consumed on other streams.
                let returned = stream.bufferedReceiveBytes + pendingConnectionReceiveCredit
                pendingConnectionReceiveCredit = 0
                receiveConnectionWindow += returned
                returned
            }
        }
        if (discarded == 0) { [] }
        else { [encodeHttp2WindowUpdate(Http2StreamId(0u32), UInt32(discarded), limits: limits)] }
    }

    /** A normally ended stream no longer consumes peer concurrency or a flow
     * account. Its readable suffix still occupies the connection window. */
    public func detachBody(id: Http2StreamId): Http2BodyCredit {
        synchronized(gate) {
            let index = findFlowStreamIndexLocked(id)
            if (index < 0) { throw IllegalStateException("HTTP/2 flow stream is not active") }
            let receipt = Http2BodyCredit(this, streams[index].bufferedReceiveBytes)
            streams[index].active = false
            gate.notifyAll()
            let _ = streams.remove(at: index)
            cancelStreamPermitsLocked(id)
            detachedBytes += receipt.remaining
            receipt
        }
    }

    internal func releaseBody(receipt: Http2BodyCredit, count: Int64, discard: Bool): Array<Http2Frame> {
        synchronized(gate) {
            let bytes = if (discard) { receipt.remaining } else { count }
            if (bytes < 0 || bytes > receipt.remaining) {
                throw IllegalArgumentException("HTTP/2 body credit exceeds retained suffix")
            }
            if (receipt.settled) { return [] }
            receipt.remaining -= bytes
            receipt.settled = receipt.remaining == 0
            if (closed) { return [] }
            detachedBytes -= bytes
            returnConnectionCreditLocked(bytes, receipt.remaining == 0)
        }
    }

    /** RFC 9113 §5.1: in-flight DATA for a closed stream (including padding)
     * still counts against the connection window. Never recreate a stream. */
    public func discardClosedData(bytes: Int64): Array<Http2Frame> {
        synchronized(gate) {
            requireFlowOpenLocked()
            if (bytes < 0) { throw IllegalArgumentException("negative DATA length") }
            if (bytes > receiveConnectionWindow) {
                throw flowConnectionError("late DATA exceeded the connection receive window")
            }
            receiveConnectionWindow -= bytes
            returnConnectionCreditLocked(bytes, false)
        }
    }

    private func returnConnectionCreditLocked(bytes: Int64, flush: Bool): Array<Http2Frame> {
        pendingConnectionReceiveCredit += bytes
        let credit = pendingConnectionReceiveCredit
        if (credit == 0 || (!flush && receiveConnectionWindow != 0 && credit < Http2ConnectionUpdateThreshold)) {
            return []
        }
        let frame = encodeHttp2WindowUpdate(Http2StreamId(0u32), UInt32(credit), limits: limits)
        pendingConnectionReceiveCredit = 0
        receiveConnectionWindow += credit
        [frame]
    }

    /** Idempotently releases every permit and all bounded flow state. */
    public func close(): Unit {
        synchronized(gate) {
            if (closed) { return }
            closed = true
            gate.notifyAll()
            for (permit in permits) { permit.current = Http2SendPermitState.Cancelled }
            permits.clear()
            streams.clear()
            reservedConnectionBytes = 0
            detachedBytes = 0
            pendingConnectionReceiveCredit = 0
        }
    }

    public func snapshot(streamId: Http2StreamId): Http2FlowSnapshot {
        synchronized(gate) {
            let stream = requireFlowStreamLocked(streamId)
            Http2FlowSnapshot(
                stream.sendWindow, stream.receiveWindow,
                stream.reservedSendBytes, stream.bufferedReceiveBytes
            )
        }
    }

    /** Returns immediately with None when either current window has no reservable credit. */
    public func tryReserveSend(streamId: Http2StreamId, requested: Int64): ?Http2SendPermit {
        requirePositiveFlowBytes(requested)
        synchronized(gate) {
            requireFlowOpenLocked()
            if (sendStopped || permits.size >= Int64(limits.maxConcurrentStreams) || eligibleWaiterLocked().isSome()) {
                return None<Http2SendPermit>
            }
            let stream = requireFlowStreamLocked(streamId)
            let amount = reservableLocked(stream, requested)
            if (amount <= 0) { None<Http2SendPermit> }
            else { Some(reserveLocked(stream, amount)) }
        }
    }

    /** Attempts credit now or enrolls one bounded producer without waiting. */
    public func tryReserveOrEnroll(id: Http2StreamId, requested: Int64): Http2SendAdmission {
        requirePositiveFlowBytes(requested)
        synchronized(gate) {
            if (closed || sendStopped) { return Http2SendAdmission.Retired }
            let stream = match (findFlowStreamLocked(id)) {
                case Some(value) => value
                case None => return Http2SendAdmission.Retired
            }
            if (stream.waiting) { throw IllegalStateException("duplicate HTTP/2 send waiter") }
            let amount = reservableLocked(stream, requested)
            if (amount > 0 && permits.size < Int64(limits.maxConcurrentStreams) && eligibleWaiterLocked().isNone()) {
                return Http2SendAdmission.Granted(reserveLocked(stream, amount))
            }
            if (waiting.size >= maximumStreamCount) { return Http2SendAdmission.Full }
            let admission = Http2SendAdmission.Enrolled(Http2SendEnrollment(this, stream, requested, gate))
            waiting.add(stream)
            stream.waiting = true
            sendStallCount++
            gate.notifyAll()
            admission
        }
    }

    func pollSendLocked(stream: Http2FlowStream, requested: Int64): Http2SendPoll {
        if (closed || sendStopped || !stream.active) { return Http2SendPoll.Retired }
        if (permits.size < Int64(limits.maxConcurrentStreams) &&
            let Some(chosen) <- eligibleWaiterLocked() && refEq(chosen, stream)) {
            let permit = reserveLocked(stream, reservableLocked(stream, requested), publishOrder: false)
            stream.waitingGrantId = permit.id
            return Http2SendPoll.Granted(permit)
        }
        Http2SendPoll.Pending
    }

    func withdrawSend(stream: Http2FlowStream, publishGrant: Bool): Unit {
        synchronized(gate) {
            for (index in 0..waiting.size) {
                if (refEq(waiting[index], stream)) { let _ = waiting.remove(at: index); break }
            }
            if (publishGrant) {
                stream.lastSendGrantOrder = max(stream.lastSendGrantOrder, stream.waitingGrantId)
            }
            stream.waiting = false
            stream.waitingGrantId = 0
            gate.notifyAll()
        }
    }

    private func eligibleWaiterLocked(): ?Http2FlowStream {
        if (sendConnectionWindow <= reservedConnectionBytes) { return None }
        var best: ?Http2FlowStream = None
        for (stream in waiting) {
            if (!stream.active || stream.waitingGrantId != 0 || stream.sendWindow <= stream.reservedSendBytes) { continue }
            if (let Some(previous) <- best) {
                if (previous.lastSendGrantOrder < stream.lastSendGrantOrder ||
                    (previous.lastSendGrantOrder == stream.lastSendGrantOrder && previous.id.value < stream.id.value)) { continue }
            }
            best = Some(stream)
        }
        best
    }

    /** Stop only outbound admission. Already delivered bodies retain their receive debit. */
    public func stopSending(): Unit {
        synchronized(gate) { sendStopped = true; gate.notifyAll() }
    }

    @When[test]
    public func sendMonitorForTest(): Monitor { gate }

    @When[test]
    public func sendEnrollmentsForTestLocked(): Int64 { waiting.size }

    /** Applies an inbound WINDOW_UPDATE to outbound protocol credit. */
    public func receiveWindowUpdate(frame: Http2Frame): Unit {
        let increment = decodeHttp2WindowUpdate(frame)
        synchronized(gate) {
            requireFlowOpenLocked()
            if (frame.header.streamId.isConnection()) {
                if (sendConnectionWindow > Http2MaxWindow - Int64(increment)) {
                    throw flowConnectionError("HTTP/2 connection send window overflow")
                }
                sendConnectionWindow += Int64(increment)
            } else {
                let stream = requireFlowStreamProtocolLocked(frame.header.streamId)
                if (stream.sendWindow > Http2MaxWindow - Int64(increment)) {
                    throw flowStreamError(frame.header.streamId, "HTTP/2 stream send window overflow")
                }
                stream.sendWindow += Int64(increment)
            }
            gate.notifyAll()
        }
    }

    /**
     * Atomically applies the peer SETTINGS initial-window delta to every live
     * stream. A shrink may legitimately leave a stream window negative; the
     * connection window is not touched. Nothing changes if any stream would
     * exceed the 31-bit range.
     */
    public func applyPeerSettings(update: Http2SettingsUpdate): Unit {
        synchronized(gate) {
            requireFlowOpenLocked()
            let nextInitial = Int64(update.peer.initialWindowSize)
            let delta = nextInitial - sendInitialStreamWindow
            for (stream in streams) {
                let next = stream.sendWindow + delta
                if (next > Http2MaxWindow || next < -Http2MaxWindow) {
                    throw flowConnectionError("HTTP/2 SETTINGS caused a stream send window overflow")
                }
            }
            for (stream in streams) { stream.sendWindow += delta }
            sendInitialStreamWindow = nextInitial
            peerMaxFrameSize = Int64(update.peer.maxFrameSize)
            gate.notifyAll()
        }
    }

    /** Mirrors a locally emitted SETTINGS_INITIAL_WINDOW_SIZE for inbound validation. */
    public func updateLocalInitialWindowSize(value: UInt32): Unit {
        if (value > UInt32(Http2MaxWindow)) {
            throw IllegalArgumentException("HTTP/2 local initial window must fit 31 bits")
        }
        synchronized(gate) {
            requireFlowOpenLocked()
            let nextInitial = Int64(value)
            let delta = nextInitial - receiveInitialStreamWindow
            if (delta == 0) { return }
            for (stream in streams) {
                let next = stream.receiveWindow + delta
                if (next > Http2MaxWindow || next < -Http2MaxWindow) {
                    throw IllegalStateException("HTTP/2 local SETTINGS caused a receive window overflow")
                }
            }
            for (stream in streams) { stream.receiveWindow += delta }
            receiveInitialStreamWindow = nextInitial
            streamUpdateThreshold = max(1, nextInitial / 2)
        }
    }

    /** Accounts the full flow-controlled DATA payload, including padding fields. */
    public func receiveData(streamId: Http2StreamId, flowControlledBytes: Int64): Unit {
        if (flowControlledBytes < 0) {
            throw IllegalArgumentException("HTTP/2 DATA length must not be negative")
        }
        synchronized(gate) {
            requireFlowOpenLocked()
            let stream = requireFlowStreamProtocolLocked(streamId)
            if (flowControlledBytes > receiveConnectionWindow) {
                throw flowConnectionError("HTTP/2 DATA exceeded the connection receive window")
            }
            // A shrink can leave a negative window. Empty END_STREAM costs
            // nothing, unlike an empty body with a nonzero padding envelope.
            if (flowControlledBytes > 0 && flowControlledBytes > stream.receiveWindow) {
                throw flowStreamError(streamId, "HTTP/2 DATA exceeded the stream receive window")
            }
            receiveConnectionWindow -= flowControlledBytes
            stream.receiveWindow -= flowControlledBytes
            stream.bufferedReceiveBytes += flowControlledBytes
        }
    }

    /**
     * Returns credit only after application consumption and coalesces small
     * reads until half-window thresholds. This bounds WINDOW_UPDATE pressure
     * without retaining body bytes or delaying a peer once useful credit is
     * available.
     */
    public func consumeReceived(streamId: Http2StreamId, bytes: Int64): Array<Http2Frame> {
        consumeReceivedWithPolicy(streamId, bytes, false)
    }

    /**
     * Returns consumed credit immediately when an application discards a body.
     * This prevents an abandoned stream from withholding connection capacity.
     */
    public func consumeReceivedNow(streamId: Http2StreamId, bytes: Int64): Array<Http2Frame> {
        consumeReceivedWithPolicy(streamId, bytes, true)
    }

    /** Flushes coalesced connection credit only when the peer cannot send more DATA. */
    public func flushStalledConnectionReceiveCredit(): Array<Http2Frame> {
        let credit = synchronized(gate) {
            if (closed || receiveConnectionWindow != 0 || pendingConnectionReceiveCredit == 0) {
                0
            } else {
                let claimed = pendingConnectionReceiveCredit
                if (receiveConnectionWindow > Http2MaxWindow - claimed) {
                    throw IllegalStateException("HTTP/2 connection receive credit accounting overflow")
                }
                receiveConnectionWindow += claimed
                pendingConnectionReceiveCredit = 0
                claimed
            }
        }
        if (credit == 0) { [] }
        else { [encodeHttp2WindowUpdate(Http2StreamId(0u32), UInt32(credit), limits: limits)] }
    }

    private func consumeReceivedWithPolicy(
        streamId: Http2StreamId,
        bytes: Int64,
        force: Bool
    ): Array<Http2Frame> {
        requirePositiveFlowBytes(bytes)
        synchronized(gate) {
            requireFlowOpenLocked()
            let stream = requireFlowStreamLocked(streamId)
            if (bytes > stream.bufferedReceiveBytes) {
                throw IllegalArgumentException("HTTP/2 cannot consume more DATA than was received")
            }
            if (pendingConnectionReceiveCredit > Http2MaxWindow - bytes ||
                stream.pendingReceiveCredit > Http2MaxWindow - bytes) {
                throw IllegalStateException("HTTP/2 receive credit accounting overflow")
            }
            stream.bufferedReceiveBytes -= bytes
            pendingConnectionReceiveCredit += bytes
            stream.pendingReceiveCredit += bytes
            let updates = ArrayList<Http2Frame>()
            if (force || stream.pendingReceiveCredit >= streamUpdateThreshold) {
                let credit = stream.pendingReceiveCredit
                if (stream.receiveWindow > Http2MaxWindow - credit) {
                    throw IllegalStateException("HTTP/2 stream receive credit accounting overflow")
                }
                stream.receiveWindow += credit
                stream.pendingReceiveCredit = 0
                updates.add(encodeHttp2WindowUpdate(streamId, UInt32(credit), limits: limits))
            }
            if (force || pendingConnectionReceiveCredit >= Http2ConnectionUpdateThreshold) {
                let credit = pendingConnectionReceiveCredit
                if (receiveConnectionWindow > Http2MaxWindow - credit) {
                    throw IllegalStateException("HTTP/2 connection receive credit accounting overflow")
                }
                receiveConnectionWindow += credit
                pendingConnectionReceiveCredit = 0
                updates.add(encodeHttp2WindowUpdate(Http2StreamId(0u32), UInt32(credit), limits: limits))
            }
            updates.toArray()
        }
    }

    internal func permitState(permit: Http2SendPermit): Http2SendPermitState {
        synchronized(gate) { permit.current }
    }

    /** Consumes credit without waiting; returns false while still reserved. */
    internal func beginPermit(permit: Http2SendPermit): Bool {
        synchronized(gate) {
            if (!isPermitReserved(permit.current)) { return false }
            requireFlowOpenLocked()
            let stream = requireFlowStreamLocked(permit.streamId)
            if (sendConnectionWindow >= permit.amount && stream.sendWindow >= permit.amount) {
                sendConnectionWindow -= permit.amount
                stream.sendWindow -= permit.amount
                reservedConnectionBytes -= permit.amount
                stream.reservedSendBytes -= permit.amount
                removePermitLocked(permit)
                permit.current = Http2SendPermitState.Sending
                gate.notifyAll()
                return true
            }
            sendStallCount += 1
            false
        }
    }

    internal func cancelPermit(permit: Http2SendPermit): Bool {
        synchronized(gate) {
            if (!isPermitReserved(permit.current)) { return false }
            permit.current = Http2SendPermitState.Cancelled
            if (let Some(value) <- findFlowStreamLocked(permit.streamId)) {
                value.reservedSendBytes -= permit.amount
            }
            reservedConnectionBytes -= permit.amount
            removePermitLocked(permit)
            gate.notifyAll()
            true
        }
    }

    private func reserveLocked(stream: Http2FlowStream, amount: Int64, publishOrder!: Bool = true): Http2SendPermit {
        let successor = nextPermitId + 1
        let permit = Http2SendPermit(nextPermitId, this, stream.id, amount)
        // Allocation precedes charging the windows: no unpublished debit on failure.
        permits.add(permit)
        nextPermitId = successor
        if (publishOrder) { stream.lastSendGrantOrder = permit.id }
        stream.reservedSendBytes += amount
        reservedConnectionBytes += amount
        permit
    }

    private func reservableLocked(stream: Http2FlowStream, requested: Int64): Int64 {
        minFlow(
            minFlow(requested, peerMaxFrameSize),
            minFlow(sendConnectionWindow - reservedConnectionBytes, stream.sendWindow - stream.reservedSendBytes)
        )
    }

    private func cancelStreamPermitsLocked(streamId: Http2StreamId): Unit {
        var index: Int64 = permits.size - 1
        while (index >= 0) {
            let permit = permits[index]
            if (permit.streamId.value == streamId.value && isPermitReserved(permit.current)) {
                permit.current = Http2SendPermitState.Cancelled
                reservedConnectionBytes -= permit.amount
                let _ = permits.remove(at: index)
            }
            index -= 1
        }
    }

    private func removePermitLocked(target: Http2SendPermit): Unit {
        for (index in 0..permits.size) {
            if (permits[index].id == target.id) {
                let _ = permits.remove(at: index)
                return
            }
        }
    }

    private func findFlowStreamLocked(streamId: Http2StreamId): ?Http2FlowStream {
        for (stream in streams) {
            if (stream.id.value == streamId.value) { return Some(stream) }
        }
        None<Http2FlowStream>
    }

    private func findFlowStreamIndexLocked(streamId: Http2StreamId): Int64 {
        for (index in 0..streams.size) {
            if (streams[index].id.value == streamId.value) { return index }
        }
        -1
    }

    private func requireFlowStreamLocked(streamId: Http2StreamId): Http2FlowStream {
        match (findFlowStreamLocked(streamId)) {
            case Some(value) => value
            case None => throw IllegalStateException("HTTP/2 flow stream is not active")
        }
    }

    private func requireFlowStreamProtocolLocked(streamId: Http2StreamId): Http2FlowStream {
        match (findFlowStreamLocked(streamId)) {
            case Some(value) => value
            case None => throw Http2ProtocolException(
                Http2ErrorCode.StreamClosed, Http2ErrorScope.Stream(streamId),
                "HTTP/2 flow stream is not active"
            )
        }
    }

    private func requireFlowOpenLocked(): Unit {
        if (closed) { throw IllegalStateException("HTTP/2 flow controller is closed") }
    }
}

class Http2FlowStream {
    let id: Http2StreamId
    var sendWindow: Int64
    var receiveWindow: Int64
    var reservedSendBytes: Int64 = 0
    var bufferedReceiveBytes: Int64 = 0
    var pendingReceiveCredit: Int64 = 0
    var lastSendGrantOrder: Int64 = 0
    var active = true
    var waiting = false
    var waitingGrantId: Int64 = 0

    init(id: Http2StreamId, sendWindow: Int64, receiveWindow: Int64) {
        this.id = id
        this.sendWindow = sendWindow
        this.receiveWindow = receiveWindow
    }
}

public func encodeHttp2WindowUpdate(
    streamId: Http2StreamId,
    increment: UInt32,
    limits!: Http2Limits = Http2Limits()
): Http2Frame {
    if (increment == 0u32 || increment > UInt32(Http2MaxWindow)) {
        throw IllegalArgumentException("HTTP/2 WINDOW_UPDATE increment must be in [1, 2^31-1]")
    }
    let payload = Array<Byte>(4, repeat: 0u8)
    putU32BE(payload, 0, increment)
    Http2Frame(
        Http2FrameHeader(4u32, Http2FrameType.WindowUpdate, Http2Flags(), streamId, limits: limits),
        payload
    )
}

public func decodeHttp2WindowUpdate(frame: Http2Frame): UInt32 {
    if (!isWindowUpdateFrame(frame.header.frameType)) {
        throw IllegalArgumentException("expected HTTP/2 WINDOW_UPDATE frame")
    }
    let payload = frame.payloadView()
    if (payload.size != 4) {
        throw Http2ProtocolException(
            Http2ErrorCode.FrameSizeError, Http2ErrorScope.Connection,
            "HTTP/2 WINDOW_UPDATE payload must contain four bytes"
        )
    }
    let increment = getU32BE(ByteView(payload), 0) & 0x7fffffffu32
    if (increment == 0u32) {
        let scope = if (frame.header.streamId.isConnection()) { Http2ErrorScope.Connection }
            else { Http2ErrorScope.Stream(frame.header.streamId) }
        throw Http2ProtocolException(
            Http2ErrorCode.ProtocolError, scope, "HTTP/2 WINDOW_UPDATE increment must not be zero"
        )
    }
    increment
}

public func http2DataFlowControlledBytes(frame: Http2Frame): Int64 {
    if (!isDataFrameForFlow(frame.header.frameType)) {
        throw IllegalArgumentException("expected HTTP/2 DATA frame")
    }
    Int64(frame.header.length)
}

private func requirePositiveFlowBytes(value: Int64): Unit {
    if (value <= 0) {
        throw IllegalArgumentException("HTTP/2 flow-control byte count must be positive")
    }
}

private func flowConnectionError(message: String): Http2ProtocolException {
    Http2ProtocolException(Http2ErrorCode.FlowControlError, Http2ErrorScope.Connection, message)
}

private func flowStreamError(streamId: Http2StreamId, message: String): Http2ProtocolException {
    Http2ProtocolException(Http2ErrorCode.FlowControlError, Http2ErrorScope.Stream(streamId), message)
}

private func minFlow(left: Int64, right: Int64): Int64 { if (left < right) { left } else { right } }

private func isPermitReserved(value: Http2SendPermitState): Bool {
    match (value) { case Http2SendPermitState.Reserved => true; case _ => false }
}

private func isWindowUpdateFrame(value: Http2FrameType): Bool {
    match (value) { case Http2FrameType.WindowUpdate => true; case _ => false }
}

private func isDataFrameForFlow(value: Http2FrameType): Bool {
    match (value) { case Http2FrameType.Data => true; case _ => false }
}
