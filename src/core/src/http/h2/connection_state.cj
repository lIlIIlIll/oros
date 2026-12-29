/*
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/connection_state.cj and the PING codec from
 * src/internal/http2/health_close.cj, under Apache-2.0. Modified for Oros:
 * final package `oros.http.h2`; transport I/O, the reader loop and timers are
 * not part of this slice, so this state machine is driven by already-decoded
 * frames and returns frames the caller must write.
 *
 * `receive` returning an ACK frame proves only that the ACK was produced. It
 * is not evidence that any frame reached the peer, and no method here calls a
 * transport.
 */
internal package oros.http.h2

import oros.binary.{getU32BE, putU32BE}
import oros.bytes.ByteView
import std.sync.Monitor

public enum Http2ConnectionRole {
    | Client
    | Server
}

public enum Http2ConnectionPhase {
    | Preface
    | Open
    | Draining
    | Closed
}

/** Immutable terminal evidence retained exactly once. */
public class Http2ConnectionCompletion {
    public let code: Http2ErrorCode
    public let reason: String

    public init(code: Http2ErrorCode, reason: String) {
        this.code = code
        this.reason = reason
    }
}

/** Immutable decoded PING with an owned eight-octet payload. */
public class Http2Ping {
    public let ack: Bool
    private let ownedOpaqueData: Array<Byte>

    public prop opaqueData: Array<Byte> { get() { ownedOpaqueData.clone() } }

    public init(opaqueData: Array<Byte>, ack!: Bool = false) {
        if (opaqueData.size != 8) {
            throw IllegalArgumentException("HTTP/2 PING requires eight opaque bytes")
        }
        ownedOpaqueData = opaqueData.clone()
        this.ack = ack
    }
}

public func encodeHttp2Ping(opaqueData: Array<Byte>, ack!: Bool = false): Http2Frame {
    let value = Http2Ping(opaqueData, ack: ack)
    Http2Frame(
        Http2FrameHeader(
            8u32,
            Http2FrameType.Ping,
            Http2Flags(raw: if (value.ack) { 0x01u8 } else { 0u8 }),
            Http2StreamId(0u32)
        ),
        value.opaqueData
    )
}

public func decodeHttp2Ping(frame: Http2Frame): Http2Ping {
    if (http2FrameTypeCode(frame.header.frameType) != 6u8) {
        throw IllegalArgumentException("expected HTTP/2 PING frame")
    }
    Http2Ping(frame.payload, ack: frame.header.flags.isAck())
}

/** Decoded GOAWAY payload with owned debug data. */
public class Http2GoAway {
    public let lastStreamId: Http2StreamId
    public let errorCode: Http2ErrorCode
    private let ownedDebugData: Array<Byte>

    public prop debugData: Array<Byte> { get() { ownedDebugData.clone() } }

    public init(lastStreamId: Http2StreamId, errorCode: Http2ErrorCode, debugData: Array<Byte>) {
        this.lastStreamId = lastStreamId
        this.errorCode = errorCode
        ownedDebugData = debugData.clone()
    }
}

/** One connection-level receive result; all returned collections are owned. */
public class Http2ConnectionReceiveResult {
    private let ownedOutbound: Array<Http2Frame>
    public let headerBlock: ?Http2HeaderBlock
    public let peerGoAway: ?Http2GoAway
    public let appliedSettings: ?Http2SettingsUpdate

    public prop outbound: Array<Http2Frame> { get() { ownedOutbound.clone() } }

    public init(
        outbound: Array<Http2Frame>,
        headerBlock!: ?Http2HeaderBlock = None<Http2HeaderBlock>,
        peerGoAway!: ?Http2GoAway = None<Http2GoAway>,
        appliedSettings!: ?Http2SettingsUpdate = None<Http2SettingsUpdate>
    ) {
        ownedOutbound = outbound.clone()
        this.headerBlock = headerBlock
        this.peerGoAway = peerGoAway
        this.appliedSettings = appliedSettings
    }
}

/**
 * Serialized HTTP/2 connection state independent of transport I/O.
 *
 * A caller owns the read loop; local drain/close may race it, so every phase
 * and completion transition is protected and terminal evidence is set at most
 * once. Phase `Open` requires the peer's mandatory first SETTINGS, and new
 * streams are admitted only while that phase holds.
 */
public class Http2ConnectionStateMachine {
    private let role: Http2ConnectionRole
    private let limits: Http2Limits
    private let gate = Monitor()
    private let settingsState: Http2SettingsState
    private let headerAssembler: Http2HeaderBlockAssembler
    private var phaseState = Http2ConnectionPhase.Preface
    private var localStarted = false
    private var prefaceReceived: Int64
    private var peerInitialSettings = false
    private var terminalState: ?Http2ConnectionCompletion = None<Http2ConnectionCompletion>
    private var terminalTransitions: Int64 = 0
    private var terminalGoAway: ?Http2Frame = None<Http2Frame>
    private var localGoAwayLast: ?Http2StreamId = None<Http2StreamId>
    private var remoteGoAwayState: ?Http2GoAway = None<Http2GoAway>
    private var lastProcessedPeerStream = Http2StreamId(0u32)

    public prop phase: Http2ConnectionPhase { get() { synchronized(gate) { phaseState } } }
    public prop peerPrefaceComplete: Bool {
        get() { synchronized(gate) { prefaceReceived == http2ClientPreface().size } }
    }
    /** EOF before the initial settings or final CONTINUATION is not a clean boundary. */
    public func inputAtBoundary(): Bool {
        synchronized(gate) { peerInitialSettings && !headerAssembler.hasOpenBlock() }
    }
    public prop completion: ?Http2ConnectionCompletion { get() { synchronized(gate) { terminalState } } }
    public prop completionCount: Int64 { get() { synchronized(gate) { terminalTransitions } } }
    public prop peerSettings: Http2SettingsSnapshot { get() { synchronized(gate) { settingsState.peer } } }
    public prop localSettings: Http2SettingsSnapshot {
        get() { synchronized(gate) { settingsState.advertisedLocal } }
    }
    public prop acknowledgedPush: Bool { get() { synchronized(gate) { settingsState.acknowledgedLocal.enablePush } } }
    public prop remoteGoAway: ?Http2GoAway { get() { synchronized(gate) { remoteGoAwayState } } }

    /** True only for a peer-initiated stream beyond the GOAWAY we sent.
     * The reader must still account for connection flow and HPACK state. */
    public func excludesPeerStreamAfterLocalGoAway(id: Http2StreamId): Bool {
        if (!id.isStream() || ((id.value & 1u32) != 0u32) == isClient(role)) { return false }
        synchronized(gate) {
            if (let Some(last) <- localGoAwayLast) { id.value > last.value } else { false }
        }
    }

    public init(role: Http2ConnectionRole, limits!: Http2Limits = Http2Limits()) {
        this.role = role
        this.limits = limits
        settingsState = Http2SettingsState(role, limits: limits)
        headerAssembler = Http2HeaderBlockAssembler(limits: limits)
        prefaceReceived = if (isClient(role)) { http2ClientPreface().size } else { 0 }
    }

    /** Emits the client magic (client only) plus the mandatory initial SETTINGS exactly once. */
    public func start(settings!: Array<Http2Setting> = []): Array<Byte> {
        synchronized(gate) {
            requireNotClosedLocked()
            if (localStarted) {
                throw IllegalStateException("HTTP/2 connection was already started")
            }
            localStarted = true
            let prefix = if (isClient(role)) { http2ClientPreface() } else { Array<Byte>() }
            let frame = settingsState.sendLocal(settings)
            let encoded = serializeHttp2Frame(frame)
            let output = Array<Byte>(prefix.size + encoded.size, repeat: 0u8)
            for (index in 0..prefix.size) { output[index] = prefix[index] }
            for (index in 0..encoded.size) { output[prefix.size + index] = encoded[index] }
            output
        }
    }

    /**
     * Incrementally consumes only the 24-byte client magic. The caller retains
     * any bytes after the returned count for the frame parser.
     */
    public func acceptClientPreface(input: Array<Byte>): Int64 {
        try {
            synchronized(gate) {
                requireNotClosedLocked()
                if (isClient(role)) {
                    throw IllegalStateException("HTTP/2 clients do not receive client prefaces")
                }
                let expected = http2ClientPreface()
                if (prefaceReceived == expected.size) {
                    throw IllegalStateException("HTTP/2 client preface is already complete")
                }
                let count = min(input.size, expected.size - prefaceReceived)
                for (index in 0..count) {
                    if (input[index] != expected[prefaceReceived + index]) {
                        throw Http2ProtocolException(
                            Http2ErrorCode.ProtocolError,
                            Http2ErrorScope.Connection,
                            "HTTP/2 client preface does not match the required magic"
                        )
                    }
                }
                prefaceReceived += count
                count
            }
        } catch (error: Http2ProtocolException) {
            synchronized(gate) { failLocked(error.code, error.message) }
            throw error
        }
    }

    /** Receives one already shape-validated frame from the single caller path. */
    public func receive(frame: Http2Frame): Http2ConnectionReceiveResult {
        try {
            synchronized(gate) { receiveLocked(frame) }
        } catch (error: Http2ProtocolException) {
            synchronized(gate) { failLocked(error.code, error.message) }
            throw error
        } catch (error: HpackException) {
            synchronized(gate) { failLocked(Http2ErrorCode.CompressionError, error.message) }
            throw Http2ProtocolException(
                Http2ErrorCode.CompressionError, Http2ErrorScope.Connection, error.message
            )
        }
    }

    /** Records a fully accepted peer-created stream for the next local GOAWAY boundary. */
    public func markPeerStreamProcessed(streamId: Http2StreamId): Unit {
        synchronized(gate) {
            requireNotClosedLocked()
            requirePeerInitiatedStream(streamId)
            if (streamId.value < lastProcessedPeerStream.value) {
                throw IllegalArgumentException("HTTP/2 processed peer stream ids must be monotonic")
            }
            lastProcessedPeerStream = streamId
        }
    }

    /**
     * Atomically admits one locally initiated stream only while the connection
     * is open. Serializing this check with GOAWAY reception closes the
     * check-then-open race that a pool-level phase snapshot cannot close.
     */
    public func openLocalStream(
        registry: Http2StreamRegistry,
        endStream!: Bool = false
    ): Http2StreamStateMachine {
        synchronized(gate) {
            requireOpenForNewStreamLocked()
            registry.openLocal(endStream: endStream)
        }
    }

    /** A stale capacity notification never commits an ID or a HEADERS block. */
    public func tryOpenLocalStream(registry: Http2StreamRegistry, endStream!: Bool = false): ?Http2StreamStateMachine {
        synchronized(gate) {
            match (phaseState) {
                case Http2ConnectionPhase.Open =>
                    try { Some(registry.openLocal(endStream: endStream)) }
                    catch (_: Http2StreamLimitException) { None<Http2StreamStateMachine> }
                case _ => None<Http2StreamStateMachine>
            }
        }
    }

    /** Atomically reserves a local server-push stream while admission is open. */
    public func reserveLocalStream(registry: Http2StreamRegistry, maxReserved: UInt32): Http2StreamStateMachine {
        synchronized(gate) {
            requireOpenForNewStreamLocked()
            registry.reserveLocal(maxReserved)
        }
    }

    /** Atomically admits a peer stream only before local or remote draining starts. */
    public func openPeerStream(
        registry: Http2StreamRegistry,
        streamId: Http2StreamId,
        endStream!: Bool = false
    ): Http2StreamStateMachine {
        synchronized(gate) {
            requireOpenForNewStreamLocked()
            registry.openPeer(streamId, endStream: endStream)
        }
    }

    /** Atomically consumes a peer-promised stream id while admission is open. */
    public func reservePeerStream(
        registry: Http2StreamRegistry,
        streamId: Http2StreamId,
        maxReserved: UInt32
    ): Http2StreamStateMachine {
        synchronized(gate) {
            requireOpenForNewStreamLocked()
            registry.reservePeer(streamId, maxReserved)
        }
    }

    /** Starts or narrows graceful drain and returns the corresponding GOAWAY. */
    public func beginDrain(
        lastStreamId!: ?Http2StreamId = None<Http2StreamId>,
        code!: Http2ErrorCode = Http2ErrorCode.NoError,
        debugData!: Array<Byte> = []
    ): Http2Frame {
        synchronized(gate) {
            requireNotClosedLocked()
            beginDrainLocked(lastStreamId ?? lastProcessedPeerStream, code, debugData)
        }
    }

    /** Produces a graceful GOAWAY or no frame when terminal completion won.
     * Both decisions use the same monitor as peer failure publication. */
    public func tryBeginDrain(): ?Http2Frame {
        synchronized(gate) {
            if (let Http2ConnectionPhase.Closed <- phaseState) { return None }
            Some(beginDrainLocked(localGoAwayLast ?? lastProcessedPeerStream, Http2ErrorCode.NoError, []))
        }
    }

    private func beginDrainLocked(boundary: Http2StreamId, code: Http2ErrorCode, debugData: Array<Byte>): Http2Frame {
        requirePeerInitiatedStreamOrZero(boundary)
        if (let Some(previous) <- localGoAwayLast && boundary.value > previous.value) {
            throw IllegalArgumentException("HTTP/2 GOAWAY boundary cannot increase while draining")
        }
        let frame = encodeHttp2GoAway(Http2GoAway(boundary, code, debugData), limits: limits)
        localGoAwayLast = Some(boundary)
        phaseState = Http2ConnectionPhase.Draining
        frame
    }

    /** Completes transport teardown; exactly one racing caller wins. */
    public func finish(
        code!: Http2ErrorCode = Http2ErrorCode.NoError,
        reason!: String = "HTTP/2 connection closed"
    ): Bool {
        synchronized(gate) { completeLocked(code, reason) }
    }

    /** Records a locally detected connection error and publishes one terminal GOAWAY. */
    public func failConnection(code: Http2ErrorCode, reason: String): Bool {
        synchronized(gate) {
            if (terminalState.isSome()) { return false }
            failLocked(code, reason)
            true
        }
    }

    /** Takes the best-effort terminal GOAWAY generated by a connection error once. */
    public func takeTerminalGoAway(): ?Http2Frame {
        synchronized(gate) {
            let frame = terminalGoAway
            terminalGoAway = None<Http2Frame>
            frame
        }
    }

    private func receiveLocked(frame: Http2Frame): Http2ConnectionReceiveResult {
        requireNotClosedLocked()
        if (prefaceReceived != http2ClientPreface().size) {
            connectionProtocolError("HTTP/2 frame arrived before the complete client preface")
        }
        if (!peerInitialSettings) {
            if (!isSettingsFrameType(frame.header.frameType) || frame.header.flags.isAck()) {
                connectionProtocolError("HTTP/2 peer's first frame must be a non-ACK SETTINGS frame")
            }
            let result = settingsState.receive(frame)
            let applied = match (result) {
                case Http2SettingsReceiveResult.Applied(update) => update
                case Http2SettingsReceiveResult.Acknowledged(_) =>
                    throw IllegalStateException("unreachable initial SETTINGS acknowledgement")
            }
            peerInitialSettings = true
            if (localGoAwayLast.isNone()) { phaseState = Http2ConnectionPhase.Open }
            return Http2ConnectionReceiveResult([applied.ack], appliedSettings: Some(applied))
        }

        if (let Http2FrameType.PushPromise <- frame.header.frameType &&
            (!isClient(role) || !settingsState.acknowledgedLocal.enablePush)) {
            connectionProtocolError("HTTP/2 PUSH_PROMISE is not permitted")
        }
        let headerBlock = headerAssembler.accept(frame)
        if (let Http2FrameType.Priority <- frame.header.frameType && frame.header.length != 5u32) {
            return Http2ConnectionReceiveResult([encodeHttp2RstStream(frame.header.streamId, Http2ErrorCode.FrameSizeError)])
        }
        if (isSettingsFrameType(frame.header.frameType)) {
            let result = settingsState.receive(frame)
            return match (result) {
                case Http2SettingsReceiveResult.Applied(update) =>
                    Http2ConnectionReceiveResult([update.ack], appliedSettings: Some(update))
                case Http2SettingsReceiveResult.Acknowledged(_) => Http2ConnectionReceiveResult([])
            }
        }
        if (isPingFrameType(frame.header.frameType)) {
            let ping = decodeHttp2Ping(frame)
            return if (ping.ack) { Http2ConnectionReceiveResult([]) }
                else { Http2ConnectionReceiveResult([encodeHttp2Ping(ping.opaqueData, ack: true)]) }
        }
        if (isGoAwayFrameType(frame.header.frameType)) {
            let decoded = decodeHttp2GoAway(frame)
            requireLocallyInitiatedStreamOrZero(decoded.lastStreamId)
            if (let Some(previous) <- remoteGoAwayState) {
                if (decoded.lastStreamId.value > previous.lastStreamId.value) {
                    connectionProtocolError("HTTP/2 peer GOAWAY boundary increased while draining")
                }
            }
            remoteGoAwayState = Some(decoded)
            phaseState = Http2ConnectionPhase.Draining
            return Http2ConnectionReceiveResult([], peerGoAway: Some(decoded))
        }
        Http2ConnectionReceiveResult([], headerBlock: headerBlock)
    }

    private func failLocked(code: Http2ErrorCode, reason: String): Unit {
        if (terminalState.isSome()) { return }
        let last = if (let Some(advertised) <- localGoAwayLast && advertised.value < lastProcessedPeerStream.value) {
            advertised
        } else { lastProcessedPeerStream }
        terminalGoAway = Some(encodeHttp2GoAway(
            Http2GoAway(last, code, []), limits: limits
        ))
        let _ = completeLocked(code, reason)
    }

    private func completeLocked(code: Http2ErrorCode, reason: String): Bool {
        if (terminalState.isSome()) { return false }
        terminalState = Some(Http2ConnectionCompletion(code, reason))
        terminalTransitions += 1
        phaseState = Http2ConnectionPhase.Closed
        true
    }

    private func requireNotClosedLocked(): Unit {
        if (isClosedPhase(phaseState)) {
            throw IllegalStateException("HTTP/2 connection is closed")
        }
    }

    private func requireOpenForNewStreamLocked(): Unit {
        match (phaseState) {
            case Http2ConnectionPhase.Open => ()
            case Http2ConnectionPhase.Preface =>
                throw IllegalStateException("HTTP/2 connection is not ready for new streams")
            case Http2ConnectionPhase.Draining =>
                throw IllegalStateException("HTTP/2 draining connection does not accept new streams")
            case Http2ConnectionPhase.Closed =>
                throw IllegalStateException("HTTP/2 connection is closed")
        }
    }

    private func requirePeerInitiatedStream(streamId: Http2StreamId): Unit {
        if (!streamId.isStream()) {
            throw IllegalArgumentException("HTTP/2 stream id must be non-zero")
        }
        requirePeerInitiatedStreamOrZero(streamId)
    }

    private func requirePeerInitiatedStreamOrZero(streamId: Http2StreamId): Unit {
        if (streamId.isConnection()) { return }
        let expectedOdd = !isClient(role)
        if (((streamId.value & 1u32) == 1u32) != expectedOdd) {
            throw IllegalArgumentException(
                "HTTP/2 GOAWAY boundary is not a peer-initiated stream"
            )
        }
    }

    private func requireLocallyInitiatedStreamOrZero(streamId: Http2StreamId): Unit {
        if (streamId.isConnection()) { return }
        let expectedOdd = isClient(role)
        if (((streamId.value & 1u32) == 1u32) != expectedOdd) {
            connectionProtocolError("HTTP/2 peer GOAWAY boundary is not a locally initiated stream")
        }
    }
}

public func http2ClientPreface(): Array<Byte> { "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".toArray() }

public func encodeHttp2GoAway(value: Http2GoAway, limits!: Http2Limits = Http2Limits()): Http2Frame {
    if (UInt64(value.debugData.size) + 8u64 > UInt64(limits.maxFrameSize)) {
        throw IllegalArgumentException("HTTP/2 GOAWAY debug data exceeds the configured frame limit")
    }
    let payload = Array<Byte>(8 + value.debugData.size, repeat: 0u8)
    putU32BE(payload, 0, value.lastStreamId.value)
    putU32BE(payload, 4, http2ErrorCodeToWire(value.errorCode))
    let debug = value.debugData
    debug.copyTo(payload, 0, 8, debug.size)
    Http2Frame(
        Http2FrameHeader(
            UInt32(payload.size), Http2FrameType.GoAway, Http2Flags(), Http2StreamId(0u32), limits: limits
        ),
        payload
    )
}

public func decodeHttp2GoAway(frame: Http2Frame): Http2GoAway {
    if (!isGoAwayFrameType(frame.header.frameType)) {
        throw IllegalArgumentException("expected HTTP/2 GOAWAY frame")
    }
    let payload = frame.payloadView()
    let view = ByteView(payload)
    let last = Http2StreamId.fromWire(getU32BE(view, 0))
    let code = http2ErrorCodeFromWire(getU32BE(view, 4))
    let debug = Array<Byte>(payload.size - 8, repeat: 0u8)
    payload.copyTo(debug, 8, 0, debug.size)
    Http2GoAway(last, code, debug)
}

/** Whether the peer's GOAWAY boundary proves that a request was not processed. */
public enum Http2GoAwayRequestDisposition {
    | DefinitelyNotProcessed
    | MayHaveBeenProcessed
}

/** Immutable evidence used by the HTTP retry policy; debug data is excluded. */
public class Http2GoAwayRetryEvidence {
    public let streamId: Http2StreamId
    public let lastStreamId: Http2StreamId
    public let errorCode: Http2ErrorCode
    public let disposition: Http2GoAwayRequestDisposition

    public init(
        streamId: Http2StreamId,
        lastStreamId: Http2StreamId,
        errorCode: Http2ErrorCode,
        disposition: Http2GoAwayRequestDisposition
    ) {
        if (!streamId.isStream()) {
            throw IllegalArgumentException("HTTP/2 GOAWAY evidence requires a stream")
        }
        this.streamId = streamId
        this.lastStreamId = lastStreamId
        this.errorCode = errorCode
        this.disposition = disposition
    }

    public prop definitelyNotProcessed: Bool {
        get() {
            match (disposition) {
                case Http2GoAwayRequestDisposition.DefinitelyNotProcessed => true
                case Http2GoAwayRequestDisposition.MayHaveBeenProcessed => false
            }
        }
    }
}

private func connectionProtocolError(message: String): Nothing {
    throw Http2ProtocolException(Http2ErrorCode.ProtocolError, Http2ErrorScope.Connection, message)
}

private func isClient(role: Http2ConnectionRole): Bool {
    match (role) { case Http2ConnectionRole.Client => true; case _ => false }
}

private func isClosedPhase(phase: Http2ConnectionPhase): Bool {
    match (phase) { case Http2ConnectionPhase.Closed => true; case _ => false }
}

private func isSettingsFrameType(frameType: Http2FrameType): Bool {
    match (frameType) { case Http2FrameType.Settings => true; case _ => false }
}

private func isGoAwayFrameType(frameType: Http2FrameType): Bool {
    match (frameType) { case Http2FrameType.GoAway => true; case _ => false }
}

private func isPingFrameType(frameType: Http2FrameType): Bool {
    match (frameType) { case Http2FrameType.Ping => true; case _ => false }
}
