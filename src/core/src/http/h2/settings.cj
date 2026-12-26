/*
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/settings.cj, under Apache-2.0. Modified for Oros: final
 * package `oros.http.h2`. The three observable points are explicit here rather
 * than implied: `advertisedLocal` is what was written and not yet confirmed,
 * `peer` takes effect on receipt, and `acknowledgedLocal` only advances when an
 * ACK resolves the oldest pending local batch. Returning a snapshot and an ACK
 * frame is not evidence that either was sent.
 */
internal package oros.http.h2

import oros.binary.{getU16BE, getU32BE, putU16BE, putU32BE}
import oros.bytes.ByteView
import std.collection.ArrayList

/** Effective, resource-capped settings used by one side of a connection. */
public class Http2SettingsSnapshot {
    public let headerTableSize: UInt32
    public let enablePush: Bool
    public let maxConcurrentStreams: UInt32
    public let initialWindowSize: UInt32
    public let maxFrameSize: UInt32
    public let maxHeaderListSize: UInt32
    public let enableConnectProtocol: Bool

    public init(
        headerTableSize: UInt32,
        enablePush: Bool,
        maxConcurrentStreams: UInt32,
        initialWindowSize: UInt32,
        maxFrameSize: UInt32,
        maxHeaderListSize: UInt32,
        enableConnectProtocol!: Bool = false
    ) {
        let _ = Http2Setting(Http2SettingId.InitialWindowSize, initialWindowSize)
        let _ = Http2Setting(Http2SettingId.MaxFrameSize, maxFrameSize)
        this.headerTableSize = headerTableSize
        this.enablePush = enablePush
        this.maxConcurrentStreams = maxConcurrentStreams
        this.initialWindowSize = initialWindowSize
        this.maxFrameSize = maxFrameSize
        this.maxHeaderListSize = maxHeaderListSize
        this.enableConnectProtocol = enableConnectProtocol
    }
}

/** Normal SETTINGS application result; the caller must enqueue `ack`. */
public class Http2SettingsUpdate {
    public let peer: Http2SettingsSnapshot
    /** Signed delta the caller must apply to every live stream's send window. */
    public let initialWindowDelta: Int64
    public let ack: Http2Frame

    public init(peer: Http2SettingsSnapshot, initialWindowDelta: Int64, ack: Http2Frame) {
        this.peer = peer
        this.initialWindowDelta = initialWindowDelta
        this.ack = ack
    }
}

public enum Http2SettingsReceiveResult {
    | Applied(Http2SettingsUpdate)
    | Acknowledged(Http2SettingsSnapshot)
}

/**
 * SETTINGS negotiation state.
 *
 * Peer settings apply atomically when received. ACK confirms the oldest local
 * SETTINGS batch; it never delays enforcement of a received peer batch.
 */
public class Http2SettingsState {
    private let role: Http2ConnectionRole
    private let limits: Http2Limits
    private let pendingLocal = ArrayList<Http2SettingsSnapshot>()
    private var peerState: Http2SettingsSnapshot
    private var advertisedLocalState: Http2SettingsSnapshot
    private var acknowledgedLocalState: Http2SettingsSnapshot

    public prop peer: Http2SettingsSnapshot { get() { peerState } }
    public prop advertisedLocal: Http2SettingsSnapshot { get() { advertisedLocalState } }
    public prop acknowledgedLocal: Http2SettingsSnapshot { get() { acknowledgedLocalState } }
    public prop pendingLocalCount: Int64 { get() { pendingLocal.size } }

    public init(role: Http2ConnectionRole, limits!: Http2Limits = Http2Limits()) {
        this.role = role
        this.limits = limits
        peerState = effectivePeerDefaults(limits)
        advertisedLocalState = rfcHttp2Defaults()
        acknowledgedLocalState = rfcHttp2Defaults()
    }

    /** Encodes and tracks one local batch; ACKs resolve these batches FIFO. */
    public func sendLocal(settings: Array<Http2Setting>): Http2Frame {
        if (pendingLocal.size >= Int64(limits.maxPendingSettings)) {
            throw IllegalStateException("HTTP/2 pending SETTINGS batches reached the configured limit")
        }
        if (isServerSettingsRole(role)) {
            for (setting in settings) {
                match (setting.identifier) {
                    case Http2SettingId.EnablePush =>
                        if (setting.value != 0u32) {
                            throw IllegalArgumentException("HTTP/2 servers cannot enable push")
                        }
                    case _ => ()
                }
            }
        }
        rejectConnectProtocolWithdrawal(advertisedLocalState, settings)
        let next = applyHttp2Settings(advertisedLocalState, settings, limits)
        let frame = encodeHttp2Settings(settings)
        advertisedLocalState = next
        pendingLocal.add(next)
        frame
    }

    /** Applies a peer batch or acknowledges exactly one pending local batch. */
    public func receive(frame: Http2Frame): Http2SettingsReceiveResult {
        let decoded = decodeHttp2Settings(frame)
        if (decoded.acknowledgement) {
            if (pendingLocal.isEmpty()) {
                throw Http2ProtocolException(
                    Http2ErrorCode.ProtocolError,
                    Http2ErrorScope.Connection,
                    "HTTP/2 received an unexpected SETTINGS acknowledgement"
                )
            }
            let acknowledged = pendingLocal.remove(at: 0)
            acknowledgedLocalState = acknowledged
            return Http2SettingsReceiveResult.Acknowledged(acknowledged)
        }

        // Build the entire next snapshot before mutating state. A malformed
        // entry therefore leaves all previously effective settings unchanged.
        if (!isServerSettingsRole(role)) {
            for (setting in decoded.settings) {
                match (setting.identifier) {
                    case Http2SettingId.EnablePush =>
                        if (setting.value != 0u32) {
                            throw Http2ProtocolException(Http2ErrorCode.ProtocolError, Http2ErrorScope.Connection,
                                "HTTP/2 server enabled push")
                        }
                    case _ => ()
                }
            }
        }
        rejectConnectProtocolWithdrawal(peerState, decoded.settings)
        let next = applyHttp2Settings(peerState, decoded.settings, limits)
        let delta = Int64(next.initialWindowSize) - Int64(peerState.initialWindowSize)
        peerState = next
        Http2SettingsReceiveResult.Applied(Http2SettingsUpdate(next, delta, http2SettingsAck()))
    }
}

public class Http2DecodedSettings {
    public let acknowledgement: Bool
    private let ownedSettings: Array<Http2Setting>

    public prop settings: Array<Http2Setting> { get() { ownedSettings.clone() } }

    public init(acknowledgement: Bool, settings: Array<Http2Setting>) {
        if (acknowledgement && !settings.isEmpty()) {
            throw IllegalArgumentException("HTTP/2 SETTINGS acknowledgement cannot contain entries")
        }
        this.acknowledgement = acknowledgement
        ownedSettings = settings.clone()
    }
}

public func decodeHttp2Settings(frame: Http2Frame): Http2DecodedSettings {
    if (!isSettingsFrame(frame.header.frameType)) {
        throw IllegalArgumentException("expected an HTTP/2 SETTINGS frame")
    }
    let payload = frame.payloadView()
    if (frame.header.flags.isAck()) {
        if (!payload.isEmpty()) {
            throw Http2ProtocolException(
                Http2ErrorCode.FrameSizeError,
                Http2ErrorScope.Connection,
                "HTTP/2 SETTINGS acknowledgement must be empty"
            )
        }
        return Http2DecodedSettings(true, [])
    }
    let settings = ArrayList<Http2Setting>(payload.size / 6)
    let view = ByteView(payload)
    var offset: Int64 = 0
    while (offset < payload.size) {
        let identifier = getU16BE(view, offset)
        let value = getU32BE(view, offset + 2)
        settings.add(Http2Setting(http2SettingIdFromWire(identifier), value))
        offset += 6
    }
    Http2DecodedSettings(false, settings.toArray())
}

public func encodeHttp2Settings(settings: Array<Http2Setting>): Http2Frame {
    let payload = Array<Byte>(settings.size * 6, repeat: 0u8)
    for (index in 0..settings.size) {
        let offset = index * 6
        let identifier = http2SettingIdToWire(settings[index].identifier)
        let value = settings[index].value
        putU16BE(payload, offset, identifier)
        putU32BE(payload, offset + 2, value)
    }
    Http2Frame(
        Http2FrameHeader(
            UInt32(payload.size), Http2FrameType.Settings, Http2Flags(), Http2StreamId(0u32)
        ),
        payload
    )
}

public func http2SettingsAck(): Http2Frame {
    Http2Frame(
        Http2FrameHeader(0u32, Http2FrameType.Settings, Http2Flags(raw: 0x01u8), Http2StreamId(0u32)),
        []
    )
}

private func rfcHttp2Defaults(): Http2SettingsSnapshot {
    Http2SettingsSnapshot(4096u32, true, 4294967295u32, 65535u32, 16384u32, 4294967295u32)
}

private func effectivePeerDefaults(limits: Http2Limits): Http2SettingsSnapshot {
    Http2SettingsSnapshot(
        min(4096u32, limits.maxHeaderTableBytes),
        true,
        limits.maxConcurrentStreams,
        65535u32,
        min(16384u32, limits.maxFrameSize),
        limits.maxHeaderListBytes
    )
}

/** Every finite local receive limit that differs from an RFC default is advertised. */
public func initialHttp2Settings(
    role: Http2ConnectionRole,
    limits: Http2Limits,
    enablePush!: Bool = false,
    enableConnectProtocol!: Bool = false,
    maximumConcurrentStreams!: UInt32 = limits.maxConcurrentStreams
): Array<Http2Setting> {
    let settings = ArrayList<Http2Setting>()
    if (limits.maxHeaderTableBytes != 4096u32) {
        settings.add(Http2Setting(Http2SettingId.HeaderTableSize, limits.maxHeaderTableBytes))
    }
    if (!isServerSettingsRole(role)) {
        settings.add(Http2Setting(Http2SettingId.EnablePush, if (enablePush) { 1u32 } else { 0u32 }))
    }
    if (enableConnectProtocol && isServerSettingsRole(role)) {
        settings.add(Http2Setting(Http2SettingId.EnableConnectProtocol, 1u32))
    }
    settings.add(Http2Setting(
        Http2SettingId.MaxConcurrentStreams,
        min(maximumConcurrentStreams, limits.maxConcurrentStreams)
    ))
    if (limits.initialWindowSize != 65535u32) {
        settings.add(Http2Setting(Http2SettingId.InitialWindowSize, limits.initialWindowSize))
    }
    if (limits.maxFrameSize != 16384u32) {
        settings.add(Http2Setting(Http2SettingId.MaxFrameSize, limits.maxFrameSize))
    }
    settings.add(Http2Setting(Http2SettingId.MaxHeaderListSize, limits.maxHeaderListBytes))
    settings.toArray()
}

private func isServerSettingsRole(role: Http2ConnectionRole): Bool {
    match (role) { case Http2ConnectionRole.Server => true; case _ => false }
}

private func applyHttp2Settings(
    current: Http2SettingsSnapshot,
    settings: Array<Http2Setting>,
    limits: Http2Limits
): Http2SettingsSnapshot {
    var headerTableSize = current.headerTableSize
    var enablePush = current.enablePush
    var maxConcurrentStreams = current.maxConcurrentStreams
    var initialWindowSize = current.initialWindowSize
    var maxFrameSize = current.maxFrameSize
    var maxHeaderListSize = current.maxHeaderListSize
    var enableConnectProtocol = current.enableConnectProtocol
    for (setting in settings) {
        match (setting.identifier) {
            case Http2SettingId.HeaderTableSize =>
                headerTableSize = min(setting.value, limits.maxHeaderTableBytes)
            case Http2SettingId.EnablePush => enablePush = setting.value == 1u32
            case Http2SettingId.MaxConcurrentStreams =>
                maxConcurrentStreams = min(setting.value, limits.maxConcurrentStreams)
            case Http2SettingId.InitialWindowSize => initialWindowSize = setting.value
            case Http2SettingId.MaxFrameSize => maxFrameSize = min(setting.value, limits.maxFrameSize)
            case Http2SettingId.MaxHeaderListSize =>
                maxHeaderListSize = min(setting.value, limits.maxHeaderListBytes)
            case Http2SettingId.EnableConnectProtocol =>
                enableConnectProtocol = setting.value == 1u32
            case Http2SettingId.Unknown(_) => ()
        }
    }
    Http2SettingsSnapshot(
        headerTableSize, enablePush, maxConcurrentStreams, initialWindowSize, maxFrameSize,
        maxHeaderListSize, enableConnectProtocol: enableConnectProtocol
    )
}

private func rejectConnectProtocolWithdrawal(
    current: Http2SettingsSnapshot,
    settings: Array<Http2Setting>
): Unit {
    var enabled = current.enableConnectProtocol
    for (setting in settings) {
        match (setting.identifier) {
            case Http2SettingId.EnableConnectProtocol =>
                if (enabled && setting.value == 0u32) {
                    throw Http2ProtocolException(
                        Http2ErrorCode.ProtocolError,
                        Http2ErrorScope.Connection,
                        "HTTP/2 ENABLE_CONNECT_PROTOCOL cannot transition from one to zero"
                    )
                }
                enabled = setting.value == 1u32
            case _ => ()
        }
    }
}

private func isSettingsFrame(frameType: Http2FrameType): Bool {
    match (frameType) { case Http2FrameType.Settings => true; case _ => false }
}
