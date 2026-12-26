/*
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/frame_codec.cj, under Apache-2.0. Modified for Oros:
 * final package `oros.http.h2`; the transport-carrying write helper is gone —
 * this slice never touches a duplex; DATA payload admission is an explicit,
 * non-blocking hook (`Http2ReceiveAdmission`) for the parent connection
 * assembly instead of a per-stream resource budget read out of another
 * package's write scheduler.
 */
internal package oros.http.h2

import oros.binary.{u24BE, u32BE}
import oros.bytes.ByteView
import std.collection.ArrayList
import std.sync.AtomicBool

public let Http2FrameEnvelopeBytes: Int64 = 9

/**
 * Connection-level DATA admission, implemented by the `oros.http` connection
 * assembly that owns the resource ledger.
 *
 * The frame parser consults it before it retains a DATA payload, one payload
 * at a time. `tryAdmitData` must not block and must not throw for ordinary
 * exhaustion; returning a refused claim is how the parser omits the payload.
 * The claim is released exactly once, either by the body owner after
 * consumption or by the parser when a frame is discarded.
 */
public interface Http2ReceiveAdmission {
    func tryAdmitData(streamId: Http2StreamId, flowControlledBytes: UInt64): Option<Http2DataClaim>
}

/** One admitted DATA payload reservation. `release` is idempotent and nonthrowing. */
public interface Http2DataClaim {
    func release(): Unit
}

/** One complete HTTP/2 frame with an owned, immutable payload. */
public class Http2Frame {
    public let header: Http2FrameHeader
    private var ownedPayload: ?Array<Byte>
    private let receivedClaim: ?Http2DataClaim
    private let omittedLead: ?Byte
    private let claimTransferred = AtomicBool(false)

    public prop payload: Array<Byte> { get() { payloadView().clone() } }

    /** True when DATA admission refused this payload, which is therefore empty. */
    public prop wasReceiveRejected: Bool { get() { omittedLead.isSome() } }

    public init(header: Http2FrameHeader, payload: Array<Byte>) {
        if (payload.size != Int64(header.length)) {
            throw IllegalArgumentException("HTTP/2 frame header length must equal its payload length")
        }
        this.header = header
        ownedPayload = Some(payload.clone())
        receivedClaim = None<Http2DataClaim>
        omittedLead = None
    }

    init(
        header: Http2FrameHeader,
        payload: Array<Byte>,
        claim: ?Http2DataClaim,
        omittedLead: ?Byte,
        adoptPayload: Bool
    ) {
        if (omittedLead.isSome()) {
            if (!payload.isEmpty() || !isDataFrameType(header.frameType)) {
                throw IllegalArgumentException("only refused DATA frames may omit their payload")
            }
        } else if (payload.size != Int64(header.length)) {
            throw IllegalArgumentException("HTTP/2 frame header length must equal its payload length")
        }
        if (claim.isSome() && (!isDataFrameType(header.frameType) || omittedLead.isSome())) {
            throw IllegalArgumentException("DATA admission requires admitted DATA")
        }
        this.header = header
        ownedPayload = Some(if (adoptPayload) { payload } else { payload.clone() })
        receivedClaim = claim
        this.omittedLead = omittedLead
    }

    func payloadView(): Array<Byte> {
        ownedPayload.getOrThrow({ => IllegalStateException("HTTP/2 frame payload has already retired") })
    }

    /** Validated DATA body offset and length, even when storage was refused. */
    public func dataRange(): (Int64, Int64) {
        let length = Int64(header.length)
        if (!header.flags.isPadded()) { return (0, length) }
        if (length != 0) {
            let padding = Int64(omittedLead.getOrDefault({ => payloadView()[0] }))
            if (padding < length) { return (1, length - 1 - padding) }
        }
        throw Http2ProtocolException(Http2ErrorCode.ProtocolError, Http2ErrorScope.Connection,
            "invalid HTTP/2 DATA padding")
    }

    /** Moves the decoded backing array and its claim before body publication.
     * The dispatch owner cannot read payload bytes after this handoff. */
    public func takeDataBody(start: Int64, length: Int64): (ByteView, ?Http2DataClaim) {
        if (wasReceiveRejected || !isDataFrameType(header.frameType)) {
            throw IllegalStateException("HTTP/2 frame has no admitted DATA body")
        }
        let bytes = ByteView(payloadView()).slice(start, length)
        let claim = takeDataClaim()
        if (claim.isNone()) { ownedPayload = None }
        (bytes, claim)
    }

    /**
     * Transfers the DATA claim and retires the frame's payload. Requires
     * exclusive frame access. A frame that did not carry a claim is unchanged.
     */
    public func takeDataClaim(): ?Http2DataClaim {
        match (receivedClaim) {
            case Some(value) =>
                if (!claimTransferred.compareAndSwap(false, true)) {
                    throw IllegalStateException("HTTP/2 DATA claim was already transferred")
                }
                ownedPayload = None
                Some(value)
            case None => None<Http2DataClaim>
        }
    }

    /** Returns an unclaimed DATA claim; safe after a successful `takeDataClaim`. */
    public func releaseUnclaimedDataClaim(): Unit {
        if (let Some(value) <- receivedClaim) {
            if (claimTransferred.compareAndSwap(false, true)) {
                ownedPayload = None
                value.release()
            }
        }
    }
}

/**
 * Incremental frame decoder.
 *
 * Input may end at any header or payload byte. Complete frames are returned in
 * wire order. DATA payload storage is admitted before allocation and the claim
 * is transferred with the frame to its retained body owner.
 */
public class Http2FrameParser {
    private let limits: Http2Limits
    private let admission: ?Http2ReceiveAdmission
    private let headerBytes = ArrayList<Byte>()
    private var payloadBytes: Array<Byte> = []
    private var payloadOffset: Int64 = 0
    private var currentHeader: ?Http2FrameHeader = None<Http2FrameHeader>
    private var currentClaim: ?Http2DataClaim = None<Http2DataClaim>
    private var omittedLead: Byte = 0u8
    private var rejectingDataPayload = false
    private var failed = false

    public init(limits!: Http2Limits = Http2Limits()) {
        this.limits = limits
        admission = None<Http2ReceiveAdmission>
    }

    public init(limits: Http2Limits, admission: ?Http2ReceiveAdmission) {
        this.limits = limits
        this.admission = admission
    }

    public func feed(input: Array<Byte>): Array<Http2Frame> {
        let frames = ArrayList<Http2Frame>()
        var delivered = false
        try {
            consume(input, 0, input.size, { frame => frames.add(frame) })
            let output = frames.toArray()
            delivered = true
            output
        } finally {
            if (!delivered) {
                for (frame in frames) { frame.releaseUnclaimedDataClaim() }
                failed = true
                releasePartialFrame()
            }
        }
    }

    /**
     * Consumes a half-open range of the supplied input. A complete frame is
     * offered before inspecting the next envelope, independent of read size.
     * A returned callback owns the frame; on throw the parser releases only
     * that frame's unclaimed reservation and stops. The callback must not
     * feed this parser again or modify the input range.
     */
    public func consume(input: Array<Byte>, start: Int64, end: Int64, accept: (Http2Frame) -> Unit): Unit {
        if (start < 0 || end < start || end > input.size) {
            throw IllegalArgumentException("invalid HTTP/2 input range")
        }
        if (failed) { throw IllegalStateException("HTTP/2 frame parser cannot continue after a failure") }
        var completed = false
        try {
            for (index in start..end) {
                let value = input[index]
                match (currentHeader) {
                    case None =>
                        headerBytes.add(value)
                        if (headerBytes.size == Http2FrameEnvelopeBytes) { beginFrame(accept) }
                    case Some(header) =>
                        if (!rejectingDataPayload) { payloadBytes[payloadOffset] = value }
                        else if (payloadOffset == 0) { omittedLead = value }
                        payloadOffset++
                        if (payloadOffset == Int64(header.length)) { finishFrame(header, accept) }
                }
            }
            completed = true
        } finally {
            if (!completed) {
                failed = true
                releasePartialFrame()
            }
        }
    }

    private func beginFrame(accept: (Http2Frame) -> Unit): Unit {
        let header = decodeHttp2FrameHeader(headerBytes.toArray(), limits: limits)
        currentHeader = Some(header)
        headerBytes.clear()
        if (header.length == 0u32) { finishFrame(header, accept); return }
        if (isDataFrameType(header.frameType) && let Some(ledger) <- admission) {
            currentClaim = ledger.tryAdmitData(header.streamId, UInt64(header.length))
            rejectingDataPayload = currentClaim.isNone()
        }
        if (!rejectingDataPayload) { payloadBytes = Array<Byte>(Int64(header.length), repeat: 0u8) }
    }

    public func hasIncompleteFrame(): Bool {
        !headerBytes.isEmpty() || currentHeader.isSome()
    }

    /** Releases a partial frame if the caller stops before parser reuse. */
    public func releasePartialFrame(): Unit {
        let release = currentClaim
        currentClaim = None<Http2DataClaim>
        currentHeader = None<Http2FrameHeader>
        payloadBytes = []
        payloadOffset = 0
        rejectingDataPayload = false
        headerBytes.clear()
        if (let Some(value) <- release) { value.release() }
    }

    private func finishFrame(header: Http2FrameHeader, accept: (Http2Frame) -> Unit): Unit {
        let omitted = if (rejectingDataPayload) { Some(omittedLead) } else { None<Byte> }
        let frame = Http2Frame(header, payloadBytes, currentClaim, omitted, true)
        payloadBytes = []
        payloadOffset = 0
        currentClaim = None<Http2DataClaim>
        rejectingDataPayload = false
        currentHeader = None<Http2FrameHeader>
        var delivered = false
        try { accept(frame); delivered = true }
        finally { if (!delivered) { frame.releaseUnclaimedDataClaim() } }
    }
}

private func isDataFrameType(frameType: Http2FrameType): Bool {
    match (frameType) { case Http2FrameType.Data => true; case _ => false }
}

/** Decodes exactly the nine-byte frame envelope. */
public func decodeHttp2FrameHeader(
    bytes: Array<Byte>,
    limits!: Http2Limits = Http2Limits()
): Http2FrameHeader {
    if (bytes.size != Http2FrameEnvelopeBytes) {
        throw IllegalArgumentException("HTTP/2 frame header must contain exactly nine bytes")
    }
    let length = u24BE(bytes[0], bytes[1], bytes[2])
    let rawStreamId = u32BE(bytes[5], bytes[6], bytes[7], bytes[8])
    Http2FrameHeader(
        length,
        http2FrameTypeFromCode(bytes[3]),
        Http2Flags(raw: bytes[4]),
        Http2StreamId.fromWire(rawStreamId),
        limits: limits
    )
}

/** Serializes one complete frame and always clears the stream reserved bit. */
public func serializeHttp2Frame(frame: Http2Frame): Array<Byte> {
    let payload = frame.payloadView()
    if (payload.size != Int64(frame.header.length)) {
        throw IllegalArgumentException("HTTP/2 frame payload changed after construction")
    }
    let output = allocateHttp2Frame(frame.header)
    payload.copyTo(output, 0, Http2FrameEnvelopeBytes, payload.size)
    output
}

/** Allocates one owned wire buffer with a complete header and empty byte slots
 * for the payload. The caller fills the entire payload before publishing it. */
public func allocateHttp2Frame(header: Http2FrameHeader): Array<Byte> {
    let output = Array<Byte>(Http2FrameEnvelopeBytes + Int64(header.length), repeat: 0u8)
    // The validated envelope owns these nine bytes. Keep fixed-offset stores
    // here: per-field checked writes materially slow the frame hot path.
    let length = header.length
    output[0] = UInt8((length >> 16) & 0xffu32)
    output[1] = UInt8((length >> 8) & 0xffu32)
    output[2] = UInt8(length & 0xffu32)
    output[3] = http2FrameTypeCode(header.frameType)
    output[4] = header.flags.raw
    let streamId = header.streamId.value
    output[5] = UInt8((streamId >> 24) & 0x7fu32)
    output[6] = UInt8((streamId >> 16) & 0xffu32)
    output[7] = UInt8((streamId >> 8) & 0xffu32)
    output[8] = UInt8(streamId & 0xffu32)
    output
}
