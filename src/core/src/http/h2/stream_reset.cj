/*
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/stream_reset.cj, under Apache-2.0. Modified for Oros:
 * final package `oros.http.h2`; the write scheduler is not part of this slice,
 * so this manager returns the RST_STREAM and credit frames the caller must
 * write instead of enqueueing them. Admission is still bounded and still
 * happens before local cancellation becomes visible.
 */
internal package oros.http.h2

import oros.binary.{getU32BE, putU32BE}
import oros.bytes.ByteView
import std.collection.ArrayList
import std.sync.{AtomicBool, Monitor}

private let Http2ResetReasonLimit: Int64 = 256

/** Immutable evidence delivered once to a stream owner after either reset direction wins. */
public class Http2StreamResetEvent {
    public let streamId: Http2StreamId
    public let code: Http2ErrorCode
    public let reason: String
    public let peerInitiated: Bool

    public init(streamId: Http2StreamId, code: Http2ErrorCode, reason: String, peerInitiated: Bool) {
        this.streamId = streamId
        this.code = code
        this.reason = reason
        this.peerInitiated = peerInitiated
    }
}

/** Stream-owned wakeup target. Implementations must not block the connection reader. */
public interface Http2StreamResetListener {
    func streamReset(event: Http2StreamResetEvent): Unit
}

public class Http2StreamResetRegistration {
    private let manager: Http2StreamResetManager
    private let streamId: Http2StreamId
    private let removed = AtomicBool(false)

    internal init(manager: Http2StreamResetManager, streamId: Http2StreamId) {
        this.manager = manager
        this.streamId = streamId
    }

    public func unregister(): Unit {
        if (!removed.swap(true)) { manager.unregister(streamId) }
    }
}

/** One accepted reset: the frame to emit plus the credit frames it released. */
public class Http2StreamResetOutcome {
    private let ownedOutbound: Array<Http2Frame>
    public let event: ?Http2StreamResetEvent

    public prop outbound: Array<Http2Frame> { get() { ownedOutbound.clone() } }

    public init(outbound: Array<Http2Frame>, event: ?Http2StreamResetEvent) {
        ownedOutbound = outbound.clone()
        this.event = event
    }
}

/**
 * Coordinates RST_STREAM with lifecycle and flow permits, without terminating
 * the containing connection. Emission is the caller's job; a `None` outcome
 * means the reset lost the race to an already-terminal stream.
 */
public class Http2StreamResetManager {
    private let registry: Http2StreamRegistry
    private let flow: Http2FlowController
    private let listenerLimit: Int64
    private let gate = Monitor()
    private let listeners = ArrayList<Http2ResetListenerEntry>()

    public prop activeListenerCount: Int64 { get() { synchronized(gate) { listeners.size } } }

    public init(
        registry: Http2StreamRegistry,
        flow: Http2FlowController,
        limits!: Http2Limits = Http2Limits(),
        additionalStreamListeners!: UInt32 = 0u32
    ) {
        this.registry = registry
        this.flow = flow
        listenerLimit = Int64(limits.maxConcurrentStreams) + Int64(additionalStreamListeners)
    }

    /** Registers at most one removable wakeup target for one currently active stream. */
    public func register(
        streamId: Http2StreamId,
        listener: Http2StreamResetListener
    ): Http2StreamResetRegistration {
        synchronized(gate) {
            if (registry.stream(streamId).isNone()) {
                throw IllegalStateException("HTTP/2 reset listener requires an active stream")
            }
            if (findListenerIndexLocked(streamId) >= 0) {
                throw IllegalStateException("HTTP/2 stream already has a reset listener")
            }
            if (listeners.size >= listenerLimit) {
                throw IllegalStateException("HTTP/2 reset listener limit reached")
            }
            listeners.add(Http2ResetListenerEntry(streamId, listener))
        }
        Http2StreamResetRegistration(this, streamId)
    }

    /** Resets a local stream and returns the RST_STREAM and credit frames to emit. */
    public func cancelLocal(
        streamId: Http2StreamId,
        code!: Http2ErrorCode = Http2ErrorCode.Cancel,
        reason!: String = "HTTP/2 stream cancelled locally"
    ): ?Http2StreamResetOutcome {
        validateResetReason(reason)
        var listener: ?Http2StreamResetListener = None<Http2StreamResetListener>
        var event: ?Http2StreamResetEvent = None<Http2StreamResetEvent>
        let won = synchronized(gate) {
            if (registry.stream(streamId).isNone()) { return None<Http2StreamResetOutcome> }
            let resetWon = try {
                registry.reset(streamId, code, reason)
            } catch (error: Http2ProtocolException) {
                if (isClosedReset(error)) { return None<Http2StreamResetOutcome> }
                throw error
            }
            if (!resetWon) { return None<Http2StreamResetOutcome> }
            listener = claimListenerLocked(streamId)
            event = Some(Http2StreamResetEvent(streamId, code, reason, false))
            true
        }
        if (!won) { return None<Http2StreamResetOutcome> }
        let frames = ArrayList<Http2Frame>()
        frames.add(encodeHttp2RstStream(streamId, code))
        for (frame in flow.closeStream(streamId)) { frames.add(frame) }
        let claimedEvent = event
        notifyResetListener(listener, claimedEvent)
        Some(Http2StreamResetOutcome(frames.toArray(), claimedEvent))
    }

    /** Applies one peer reset and ignores a duplicate reset for an already-closed stream. */
    public func acceptPeer(frame: Http2Frame): ?Http2StreamResetOutcome {
        let code = decodeHttp2RstStream(frame)
        let streamId = frame.header.streamId
        var listener: ?Http2StreamResetListener = None<Http2StreamResetListener>
        var event: ?Http2StreamResetEvent = None<Http2StreamResetEvent>
        let won = synchronized(gate) {
            let resetWon = try {
                registry.reset(streamId, code, "HTTP/2 stream reset by peer")
            } catch (error: Http2ProtocolException) {
                if (isClosedReset(error)) { return None<Http2StreamResetOutcome> }
                throw error
            }
            if (!resetWon) { return None<Http2StreamResetOutcome> }
            listener = claimListenerLocked(streamId)
            event = Some(Http2StreamResetEvent(streamId, code, "HTTP/2 stream reset by peer", true))
            true
        }
        if (!won) { return None<Http2StreamResetOutcome> }
        let credit = flow.closeStream(streamId)
        let claimedEvent = event
        notifyResetListener(listener, claimedEvent)
        Some(Http2StreamResetOutcome(credit, claimedEvent))
    }

    func unregister(streamId: Http2StreamId): Unit {
        synchronized(gate) {
            let index = findListenerIndexLocked(streamId)
            if (index >= 0) { let _ = listeners.remove(at: index) }
        }
    }

    private func claimListenerLocked(streamId: Http2StreamId): ?Http2StreamResetListener {
        let index = findListenerIndexLocked(streamId)
        if (index < 0) { None<Http2StreamResetListener> }
        else { Some(listeners.remove(at: index).listener) }
    }

    private func findListenerIndexLocked(streamId: Http2StreamId): Int64 {
        for (index in 0..listeners.size) {
            if (listeners[index].streamId.value == streamId.value) { return index }
        }
        -1
    }
}

private class Http2ResetListenerEntry {
    let streamId: Http2StreamId
    let listener: Http2StreamResetListener
    init(streamId: Http2StreamId, listener: Http2StreamResetListener) {
        this.streamId = streamId
        this.listener = listener
    }
}

public func encodeHttp2RstStream(streamId: Http2StreamId, code: Http2ErrorCode): Http2Frame {
    if (!streamId.isStream()) {
        throw IllegalArgumentException("HTTP/2 RST_STREAM requires a non-zero stream")
    }
    let payload = Array<Byte>(4, repeat: 0u8)
    putU32BE(payload, 0, http2ErrorCodeToWire(code))
    Http2Frame(Http2FrameHeader(4u32, Http2FrameType.RstStream, Http2Flags(), streamId), payload)
}

public func decodeHttp2RstStream(frame: Http2Frame): Http2ErrorCode {
    if (http2FrameTypeCode(frame.header.frameType) != 3u8 || frame.payloadView().size != 4) {
        throw Http2ProtocolException(
            Http2ErrorCode.FrameSizeError, Http2ErrorScope.Connection,
            "HTTP/2 RST_STREAM payload must contain four bytes"
        )
    }
    http2ErrorCodeFromWire(getU32BE(ByteView(frame.payloadView()), 0))
}

private func notifyResetListener(
    listener: ?Http2StreamResetListener,
    event: ?Http2StreamResetEvent
): Unit {
    if (let Some(target) <- listener) {
        if (let Some(value) <- event) {
            try { target.streamReset(value) } catch (_: Exception) {}
        }
    }
}

private func validateResetReason(value: String): Unit {
    if (value.toArray().size > Http2ResetReasonLimit) {
        throw IllegalArgumentException("HTTP/2 reset reason exceeds its configured bound")
    }
}

private func isClosedReset(error: Http2ProtocolException): Bool {
    http2ErrorCodeToWire(error.code) == http2ErrorCodeToWire(Http2ErrorCode.StreamClosed)
}
