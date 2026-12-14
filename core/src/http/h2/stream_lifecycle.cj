/*
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/stream_lifecycle.cj and the terminal fan-out types from
 * src/internal/http2/reader_loop.cj, under Apache-2.0. Modified for Oros: final
 * package `oros.http.h2`; the reader-loop type is replaced by a transport-free
 * exactly-once terminal registry so stream state does not import a connection
 * reader or any I/O type.
 *
 * One stream has one state machine. Local END_STREAM half-closes the sending
 * side, peer END_STREAM half-closes the receiving side, and the stream closes
 * when both happened or when RST_STREAM / connection termination wins. A
 * half-closed application direction is not a TCP half-close: it changes this
 * state machine only.
 */
internal package oros.http.h2

import std.collection.ArrayList
import std.collection.HashMap
import std.sync.{AtomicBool, Monitor}

public enum Http2StreamState {
    | Idle
    | ReservedLocal
    | ReservedRemote
    | Open
    | HalfClosedLocal
    | HalfClosedRemote
    | Closed
}

public enum Http2StreamInitiator {
    | Local
    | Peer
}

/** Immutable terminal evidence retained by a stream after registry cleanup. */
public class Http2StreamCompletion {
    public let code: Http2ErrorCode
    public let reason: String

    public init(code: Http2ErrorCode, reason: String) {
        this.code = code
        this.reason = reason
    }
}

public class Http2StreamLimitException <: Exception {
    public init(message: String) { super(message) }
    protected override func getClassName(): String { "Http2StreamLimitException" }
}

/**
 * One RFC 9113 stream state machine.
 *
 * State is independently synchronized so a connection terminal event may race
 * either END_STREAM direction without double completion. Registry mutation is
 * deliberately separate and never occurs while this lock is held.
 */
public class Http2StreamStateMachine {
    public let id: Http2StreamId
    public let initiator: Http2StreamInitiator
    private let gate = Monitor()
    private var current = Http2StreamState.Idle
    private var terminal: ?Http2StreamCompletion = None<Http2StreamCompletion>
    private var terminalTransitions: Int64 = 0

    public prop state: Http2StreamState { get() { synchronized(gate) { current } } }
    public prop completion: ?Http2StreamCompletion { get() { synchronized(gate) { terminal } } }
    public prop completionCount: Int64 { get() { synchronized(gate) { terminalTransitions } } }

    internal init(id: Http2StreamId, initiator: Http2StreamInitiator) {
        if (!id.isStream()) { throw IllegalArgumentException("HTTP/2 stream id must be non-zero") }
        this.id = id
        this.initiator = initiator
    }

    /** Opens an idle stream; an initial END_STREAM half-closes its sender. */
    internal func open(endStream: Bool): Unit {
        synchronized(gate) {
            if (!isStreamIdle(current)) {
                invalidLocalStreamState("HTTP/2 stream was already opened")
            }
            current = if (!endStream) { Http2StreamState.Open }
                else if (isLocalInitiator(initiator)) { Http2StreamState.HalfClosedLocal }
                else { Http2StreamState.HalfClosedRemote }
        }
    }

    /** Reserves an idle push stream without opening either direction. */
    internal func reserve(): Unit {
        synchronized(gate) {
            if (!isStreamIdle(current)) {
                invalidLocalStreamState("HTTP/2 stream was already reserved")
            }
            current = if (isLocalInitiator(initiator)) {
                Http2StreamState.ReservedLocal
            } else {
                Http2StreamState.ReservedRemote
            }
        }
    }

    /** Opens a reserved push stream when its response HEADERS is emitted or received. */
    internal func openReserved(endStream: Bool): Bool {
        synchronized(gate) {
            match (current) {
                case Http2StreamState.ReservedLocal =>
                    if (endStream) {
                        completeLocked(Http2ErrorCode.NoError, "HTTP/2 pushed stream completed on headers")
                    } else {
                        current = Http2StreamState.HalfClosedRemote
                        false
                    }
                case Http2StreamState.ReservedRemote =>
                    if (endStream) {
                        completeLocked(Http2ErrorCode.NoError, "HTTP/2 pushed stream completed on headers")
                    } else {
                        current = Http2StreamState.HalfClosedLocal
                        false
                    }
                case _ => invalidLocalStreamState("HTTP/2 stream is not reserved")
            }
        }
    }

    /** Applies a locally sent END_STREAM and returns whether this closed the stream. */
    internal func localEnd(): Bool {
        synchronized(gate) {
            match (current) {
                case Http2StreamState.Open => current = Http2StreamState.HalfClosedLocal; false
                case Http2StreamState.HalfClosedRemote => completeLocked(
                    Http2ErrorCode.NoError, "HTTP/2 stream completed normally"
                )
                case Http2StreamState.Idle =>
                    invalidLocalStreamState("HTTP/2 idle stream cannot send END_STREAM")
                case Http2StreamState.ReservedLocal | Http2StreamState.ReservedRemote =>
                    invalidLocalStreamState("HTTP/2 reserved stream cannot send DATA END_STREAM")
                case Http2StreamState.HalfClosedLocal =>
                    invalidLocalStreamState("HTTP/2 local stream side is already closed")
                case Http2StreamState.Closed =>
                    invalidLocalStreamState("HTTP/2 stream is closed")
            }
        }
    }

    /** Applies a peer END_STREAM and returns whether this closed the stream. */
    internal func peerEnd(): Bool {
        synchronized(gate) {
            match (current) {
                case Http2StreamState.Open => current = Http2StreamState.HalfClosedRemote; false
                case Http2StreamState.HalfClosedLocal => completeLocked(
                    Http2ErrorCode.NoError, "HTTP/2 stream completed normally"
                )
                case Http2StreamState.Idle => throw streamProtocolFailure(
                    id, Http2ErrorCode.ProtocolError, "HTTP/2 idle stream cannot receive END_STREAM"
                )
                case Http2StreamState.ReservedLocal | Http2StreamState.ReservedRemote =>
                    throw streamProtocolFailure(
                        id, Http2ErrorCode.ProtocolError,
                        "HTTP/2 reserved stream cannot receive DATA END_STREAM"
                    )
                case Http2StreamState.HalfClosedRemote => throw streamProtocolFailure(
                    id, Http2ErrorCode.StreamClosed, "HTTP/2 remote stream side is already closed"
                )
                case Http2StreamState.Closed => throw streamProtocolFailure(
                    id, Http2ErrorCode.StreamClosed, "HTTP/2 stream is closed"
                )
            }
        }
    }

    /** RST_STREAM is terminal and idempotent against all other terminal races. */
    internal func reset(code: Http2ErrorCode, reason: String): Bool {
        synchronized(gate) {
            if (isStreamIdle(current)) {
                throw streamProtocolFailure(
                    id, Http2ErrorCode.ProtocolError, "HTTP/2 idle stream cannot be reset"
                )
            }
            completeLocked(code, reason)
        }
    }

    /** Connection termination closes every live stream exactly once. */
    internal func connectionTerminated(completion: Http2ConnectionCompletion): Bool {
        synchronized(gate) { completeLocked(completion.code, completion.reason) }
    }

    private func completeLocked(code: Http2ErrorCode, reason: String): Bool {
        if (isStreamClosed(current)) { return false }
        current = Http2StreamState.Closed
        terminal = Some(Http2StreamCompletion(code, reason))
        terminalTransitions += 1
        true
    }
}

/**
 * Bounded active-stream registry for one HTTP/2 connection.
 *
 * Closed streams are removed immediately. Only the greatest peer id and the
 * next local id are retained, so rejecting reused/skipped ids requires O(1)
 * metadata rather than an unbounded closed-stream tombstone set.
 */
public class Http2StreamRegistry {
    private let role: Http2ConnectionRole
    private let hardMaximum: UInt32
    private let gate = Monitor()
    private let streams = ArrayList<Http2ManagedStream>()
    private var localMaximum: UInt32
    private var peerMaximum: UInt32
    private var nextLocalId: UInt32
    private var localIdsExhausted = false
    private var greatestPeerId: UInt32 = 0u32
    private var terminal: ?Http2ConnectionCompletion = None<Http2ConnectionCompletion>
    private var terminations: ?Http2StreamTerminationRegistry = None<Http2StreamTerminationRegistry>
    private var readerRegistration: ?Http2StreamTerminationRegistration =
        None<Http2StreamTerminationRegistration>

    public prop activeCount: Int64 { get() { synchronized(gate) { streams.size } } }
    public prop activeLocalCount: Int64 { get() { synchronized(gate) { countInitiatorLocked(true) } } }
    public prop activePeerCount: Int64 { get() { synchronized(gate) { countInitiatorLocked(false) } } }
    public prop peerMaxConcurrentStreams: UInt32 { get() { synchronized(gate) { peerMaximum } } }
    public prop completion: ?Http2ConnectionCompletion { get() { synchronized(gate) { terminal } } }

    public init(role: Http2ConnectionRole, limits!: Http2Limits = Http2Limits()) {
        this.role = role
        hardMaximum = limits.maxConcurrentStreams
        localMaximum = limits.maxConcurrentStreams
        peerMaximum = limits.maxConcurrentStreams
        nextLocalId = if (isStreamClient(role)) { 1u32 } else { 2u32 }
    }

    /**
     * Binds one connection-level termination registry so the registry itself
     * closes every active stream exactly once when the connection ends.
     */
    public init(
        role: Http2ConnectionRole,
        limits!: Http2Limits = Http2Limits(),
        terminationRegistry!: Http2StreamTerminationRegistry
    ) {
        this.role = role
        hardMaximum = limits.maxConcurrentStreams
        localMaximum = limits.maxConcurrentStreams
        peerMaximum = limits.maxConcurrentStreams
        nextLocalId = if (isStreamClient(role)) { 1u32 } else { 2u32 }
        terminations = Some(terminationRegistry)
        let registration = terminationRegistry.register(RegistryTerminationBridge(this))
        let discard = synchronized(gate) {
            if (terminal.isSome()) { true }
            else { readerRegistration = Some(registration); false }
        }
        if (discard) { registration.unregister() }
    }

    /** Applies the peer's current SETTINGS_MAX_CONCURRENT_STREAMS to new local streams. */
    public func updatePeerMaxConcurrentStreams(value: UInt32): Unit {
        synchronized(gate) { peerMaximum = min(value, hardMaximum) }
    }

    /** Applies the locally advertised bound to subsequently opened peer streams. */
    public func updateLocalMaxConcurrentStreams(value: UInt32): Unit {
        synchronized(gate) { localMaximum = min(value, hardMaximum) }
    }

    /** Candidate only; it cannot reserve an ID or authorize admission. */
    public func nextLocalStreamCandidate(): ?Http2StreamId {
        synchronized(gate) {
            if (localIdsExhausted || terminal.isSome() || countInitiatorLocked(true) >= Int64(peerMaximum)) {
                None
            } else { Some(Http2StreamId(nextLocalId)) }
        }
    }

    /** Allocates the next role-correct stream id and admits it under the peer limit. */
    public func openLocal(endStream!: Bool = false): Http2StreamStateMachine {
        synchronized(gate) {
            requireRegistryOpenLocked()
            if (countInitiatorLocked(true) >= Int64(peerMaximum)) {
                throw Http2StreamLimitException("HTTP/2 peer concurrent stream limit reached")
            }
            let id = claimNextLocalIdLocked()
            addStreamLocked(Http2StreamId(id), Http2StreamInitiator.Local, endStream)
        }
    }

    /** Reserves a server-push ID within an explicit, non-RFC application bound. */
    public func reserveLocal(maxReserved: UInt32): Http2StreamStateMachine {
        synchronized(gate) {
            requireRegistryOpenLocked()
            if (isStreamClient(role)) { invalidLocalStreamState("an HTTP/2 client cannot issue PUSH_PROMISE") }
            if (countInitiatorLocked(true, reserved: true) >= Int64(maxReserved)) {
                throw Http2StreamLimitException("HTTP/2 local reserved push limit reached")
            }
            let id = claimNextLocalIdLocked()
            addReservedStreamLocked(Http2StreamId(id), Http2StreamInitiator.Local)
        }
    }

    /** Admits a strictly increasing, role-correct peer stream under the local limit. */
    public func openPeer(streamId: Http2StreamId, endStream!: Bool = false): Http2StreamStateMachine {
        synchronized(gate) {
            consumePeerIdLocked(streamId)
            if (countInitiatorLocked(false) >= Int64(localMaximum)) {
                throw streamProtocolFailure(
                    streamId, Http2ErrorCode.RefusedStream,
                    "HTTP/2 local concurrent stream limit reached"
                )
            }
            addStreamLocked(streamId, Http2StreamInitiator.Peer, endStream)
        }
    }

    /** Consumes a malformed first HEADERS stream ID without allocating a stream. */
    public func discardUnadmittedPeer(streamId: Http2StreamId): Unit {
        synchronized(gate) { consumePeerIdLocked(streamId) }
    }

    private func consumePeerIdLocked(streamId: Http2StreamId): Unit {
        requireRegistryOpenLocked()
        requirePeerStreamIdLocked(streamId)
        if (streamId.value <= greatestPeerId) {
            throw streamConnectionFailure("HTTP/2 peer stream ids must increase monotonically")
        }
        // Refused and malformed streams consume their IDs without tombstones.
        greatestPeerId = streamId.value
    }

    /** Consumes the wire ID even if the application's reserved-push bound refuses it. */
    public func reservePeer(streamId: Http2StreamId, maxReserved: UInt32): Http2StreamStateMachine {
        synchronized(gate) {
            if (!isStreamClient(role)) { throw streamConnectionFailure("an HTTP/2 server cannot receive PUSH_PROMISE") }
            consumePeerIdLocked(streamId)
            if (countInitiatorLocked(false, reserved: true) >= Int64(maxReserved)) {
                throw streamProtocolFailure(
                    streamId, Http2ErrorCode.RefusedStream,
                    "HTTP/2 peer reserved push limit reached"
                )
            }
            addReservedStreamLocked(streamId, Http2StreamInitiator.Peer)
        }
    }

    /** Checks reserved local HEADERS admission without opening the stream. */
    public func checkReservedLocalOpening(streamId: Http2StreamId): Unit {
        synchronized(gate) { let _ = requireReservedOpeningLocked(streamId, true) }
    }

    /** Transitions a locally promised stream when response HEADERS are emitted. */
    public func openReservedLocal(streamId: Http2StreamId, endStream!: Bool = false): Unit {
        openReservedStream(streamId, true, endStream)
    }

    /** Transitions a peer-promised stream when response HEADERS are received. */
    public func openReservedPeer(streamId: Http2StreamId, endStream!: Bool = false): Unit {
        openReservedStream(streamId, false, endStream)
    }

    public func stream(streamId: Http2StreamId): ?Http2StreamStateMachine {
        synchronized(gate) {
            match (findStreamLocked(streamId)) {
                case Some(value) => Some(value.machine)
                case None => None<Http2StreamStateMachine>
            }
        }
    }

    public func localEnd(streamId: Http2StreamId): Unit {
        let managed = requireActiveStream(streamId, false)
        let _ = managed.machine.localEnd()
        cleanupClosed(streamId, managed.machine)
    }

    public func peerEnd(streamId: Http2StreamId): Unit {
        let managed = requireActiveStream(streamId, true)
        let _ = managed.machine.peerEnd()
        cleanupClosed(streamId, managed.machine)
    }

    /** Terminal lifecycle primitive for RST_STREAM; emission belongs to the caller. */
    public func reset(streamId: Http2StreamId, code: Http2ErrorCode, reason: String): Bool {
        let managed = requireActiveStream(streamId, true)
        let won = managed.machine.reset(code, reason)
        cleanupClosed(streamId, managed.machine)
        won
    }

    /** Idempotently closes and removes every active stream; first caller wins. */
    public func closeConnection(completion: Http2ConnectionCompletion): Bool {
        let (won, claimed) = synchronized(gate) {
            if (terminal.isSome()) { (false, Array<Http2ManagedStream>()) }
            else {
                terminal = Some(completion)
                let result = streams.toArray()
                streams.clear()
                (true, result)
            }
        }
        let registration = synchronized(gate) {
            let current = readerRegistration
            readerRegistration = None<Http2StreamTerminationRegistration>
            current
        }
        if (let Some(value) <- registration) { value.unregister() }
        for (managed in claimed) {
            let _ = managed.machine.connectionTerminated(completion)
        }
        won
    }

    /** Entry point used by the bound termination registry. */
    func readerTerminated(completion: Http2ConnectionCompletion): Unit {
        closeConnection(completion)
    }

    /** Transitions a reserved stream without admitting a second owner. */
    private func openReservedStream(streamId: Http2StreamId, local: Bool, endStream: Bool): Unit {
        synchronized(gate) {
            let managed = requireReservedOpeningLocked(streamId, local)
            if (managed.machine.openReserved(endStream)) { removeClosedLocked(streamId) }
            else { managed.reserved = false }
        }
    }

    private func requireReservedOpeningLocked(streamId: Http2StreamId, local: Bool): Http2ManagedStream {
        let managed = requireActiveStreamLocked(streamId, !local)
        if (isLocalInitiator(managed.machine.initiator) != local || !managed.reserved) {
            invalidLocalStreamState("HTTP/2 stream is not reserved for this initiator")
        }
        let limit = if (local) { peerMaximum } else { localMaximum }
        if (countInitiatorLocked(local) >= Int64(limit)) {
            if (local) { throw Http2StreamLimitException("HTTP/2 peer concurrent stream limit reached") }
            throw streamProtocolFailure(streamId, Http2ErrorCode.RefusedStream,
                "HTTP/2 local concurrent stream limit reached")
        }
        managed
    }

    private func addStreamLocked(
        id: Http2StreamId,
        initiator: Http2StreamInitiator,
        endStream: Bool
    ): Http2StreamStateMachine {
        let machine = Http2StreamStateMachine(id, initiator)
        machine.open(endStream)
        streams.add(Http2ManagedStream(machine))
        machine
    }

    private func addReservedStreamLocked(
        id: Http2StreamId,
        initiator: Http2StreamInitiator
    ): Http2StreamStateMachine {
        let machine = Http2StreamStateMachine(id, initiator)
        machine.reserve()
        streams.add(Http2ManagedStream(machine, reserved: true))
        machine
    }

    private func claimNextLocalIdLocked(): UInt32 {
        if (localIdsExhausted) {
            throw Http2StreamLimitException("HTTP/2 local stream ids are exhausted")
        }
        let id = nextLocalId
        if (id > 2147483645u32) { localIdsExhausted = true } else { nextLocalId += 2u32 }
        id
    }

    private func requireActiveStream(streamId: Http2StreamId, peerOperation: Bool): Http2ManagedStream {
        synchronized(gate) { requireActiveStreamLocked(streamId, peerOperation) }
    }

    private func requireActiveStreamLocked(streamId: Http2StreamId, peerOperation: Bool): Http2ManagedStream {
        match (findStreamLocked(streamId)) {
            case Some(value) => value
            case None =>
                if (peerOperation) { throw missingPeerStreamFailureLocked(streamId) }
                invalidLocalStreamState("HTTP/2 stream is not active")
        }
    }

    private func cleanupClosed(streamId: Http2StreamId, machine: Http2StreamStateMachine): Unit {
        if (!isStreamClosed(machine.state)) { return }
        synchronized(gate) { removeClosedLocked(streamId) }
    }

    private func removeClosedLocked(streamId: Http2StreamId): Unit {
        for (index in 0..streams.size) {
            if (streams[index].machine.id.value == streamId.value) {
                let _ = streams.remove(at: index)
                return
            }
        }
    }

    private func findStreamLocked(streamId: Http2StreamId): ?Http2ManagedStream {
        for (managed in streams) {
            if (managed.machine.id.value == streamId.value) { return Some(managed) }
        }
        None<Http2ManagedStream>
    }

    private func countInitiatorLocked(local: Bool, reserved!: Bool = false): Int64 {
        var count: Int64 = 0
        for (managed in streams) {
            if (managed.reserved == reserved && isLocalInitiator(managed.machine.initiator) == local) { count += 1 }
        }
        count
    }

    private func requireRegistryOpenLocked(): Unit {
        if (terminal.isSome()) {
            throw IllegalStateException("HTTP/2 connection stream registry is closed")
        }
    }

    private func requirePeerStreamIdLocked(streamId: Http2StreamId): Unit {
        if (!streamId.isStream()) {
            throw streamConnectionFailure("HTTP/2 peer stream id must be non-zero")
        }
        let expectedOdd = !isStreamClient(role)
        if (((streamId.value & 1u32) == 1u32) != expectedOdd) {
            throw streamConnectionFailure("HTTP/2 peer stream id has the wrong initiator parity")
        }
    }

    private func missingPeerStreamFailureLocked(streamId: Http2StreamId): Http2ProtocolException {
        if (!streamId.isStream()) {
            return streamConnectionFailure("HTTP/2 frame cannot end stream zero")
        }
        let peerOdd = !isStreamClient(role)
        let actualOdd = (streamId.value & 1u32) == 1u32
        let isUnused = if (actualOdd == peerOdd) { streamId.value > greatestPeerId }
            else { !localIdsExhausted && streamId.value >= nextLocalId }
        if (isUnused) { return streamConnectionFailure("HTTP/2 frame referenced an idle stream") }
        streamProtocolFailure(streamId, Http2ErrorCode.StreamClosed, "HTTP/2 stream is not active")
    }
}

/** Exactly-once terminal fan-out for one connection; transports never enter here. */
public interface Http2StreamTerminationListener {
    func streamTerminated(completion: Http2ConnectionCompletion): Unit
}

public class Http2StreamTerminationRegistration {
    private let registry: Http2StreamTerminationRegistry
    private let id: Int64
    private let removed = AtomicBool(false)

    internal init(registry: Http2StreamTerminationRegistry, id: Int64) {
        this.registry = registry
        this.id = id
    }

    public func unregister(): Unit {
        if (!removed.swap(true)) { registry.unregister(id) }
    }
}

/**
 * Bounded exactly-once terminal fan-out. A registration after termination is
 * invoked synchronously with the retained completion, so a stream that races
 * connection teardown still observes it once.
 */
public class Http2StreamTerminationRegistry {
    private let limit: Int64
    private let gate = Monitor()
    private var nextId: Int64 = 1
    private var listeners = HashMap<Int64, Http2StreamTerminationListener>()
    private var terminal: ?Http2ConnectionCompletion = None<Http2ConnectionCompletion>

    public prop activeCount: Int64 { get() { synchronized(gate) { listeners.size } } }

    public init(maxListeners: UInt32, reservedListeners!: UInt32 = 0u32) {
        if (maxListeners == 0u32) {
            throw IllegalArgumentException("HTTP/2 stream listener limit must be positive")
        }
        limit = Int64(maxListeners) + Int64(reservedListeners)
    }

    public func register(
        listener: Http2StreamTerminationListener
    ): Http2StreamTerminationRegistration {
        var immediate: ?Http2ConnectionCompletion = None<Http2ConnectionCompletion>
        let id = synchronized(gate) {
            match (terminal) {
                case Some(value) => immediate = Some(value); 0
                case None =>
                    if (listeners.size >= limit) {
                        throw IllegalStateException("HTTP/2 stream listener limit reached")
                    }
                    let current = nextId
                    nextId += 1
                    listeners[current] = listener
                    current
            }
        }
        if (let Some(value) <- immediate) { notifyStreamListener(listener, value) }
        Http2StreamTerminationRegistration(this, id)
    }

    /** Claims every current listener and invokes each one at most once. */
    public func terminate(completion: Http2ConnectionCompletion): Bool {
        let claimed = synchronized(gate) {
            if (terminal.isSome()) { return false }
            terminal = Some(completion)
            let result = ArrayList<Http2StreamTerminationListener>()
            for (listener in listeners.values()) { result.add(listener) }
            listeners = HashMap<Int64, Http2StreamTerminationListener>()
            result
        }
        for (listener in claimed) { notifyStreamListener(listener, completion) }
        true
    }

    func unregister(id: Int64): Unit {
        if (id == 0) { return }
        synchronized(gate) { listeners.remove(id) }
    }
}

private class RegistryTerminationBridge <: Http2StreamTerminationListener {
    private let registry: Http2StreamRegistry
    init(registry: Http2StreamRegistry) { this.registry = registry }
    public func streamTerminated(completion: Http2ConnectionCompletion): Unit {
        registry.readerTerminated(completion)
    }
}

private class Http2ManagedStream {
    let machine: Http2StreamStateMachine
    var reserved: Bool
    init(machine: Http2StreamStateMachine, reserved!: Bool = false) {
        this.machine = machine
        this.reserved = reserved
    }
}

private func notifyStreamListener(
    listener: Http2StreamTerminationListener,
    completion: Http2ConnectionCompletion
): Unit {
    try { listener.streamTerminated(completion) } catch (_: Exception) {}
}

private func invalidLocalStreamState(message: String): Nothing {
    throw IllegalStateException(message)
}

private func streamConnectionFailure(message: String): Http2ProtocolException {
    Http2ProtocolException(Http2ErrorCode.ProtocolError, Http2ErrorScope.Connection, message)
}

private func streamProtocolFailure(
    streamId: Http2StreamId,
    code: Http2ErrorCode,
    message: String
): Http2ProtocolException {
    Http2ProtocolException(code, Http2ErrorScope.Stream(streamId), message)
}

private func isLocalInitiator(value: Http2StreamInitiator): Bool {
    match (value) { case Http2StreamInitiator.Local => true; case _ => false }
}

private func isStreamClient(value: Http2ConnectionRole): Bool {
    match (value) { case Http2ConnectionRole.Client => true; case _ => false }
}

private func isStreamIdle(value: Http2StreamState): Bool {
    match (value) { case Http2StreamState.Idle => true; case _ => false }
}

private func isStreamClosed(value: Http2StreamState): Bool {
    match (value) { case Http2StreamState.Closed => true; case _ => false }
}
