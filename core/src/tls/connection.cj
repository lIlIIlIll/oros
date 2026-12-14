/*
 * The TLS plaintext pump: one engine, one ciphertext duplex, one lifecycle.
 *
 * Adapted from Wirestack `src/internal/tls_engine/connection.cj` and the pump
 * of `src/internal/tls_engine/engine.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-tls.md).
 *
 * Changed for Oros: the package is `oros.tls`; the ciphertext side is the
 * existing `DirectReader` / `DirectWriter` / `DirectResource` triple, so a
 * caller passes the same capabilities it already uses for cleartext. There is
 * no `TlsTransport` and no second TCP host.
 *
 * Concurrency follows the Oros model: one read and one write may run at the
 * same time. What is *not* duplicated is the two single-owner resources a TLS
 * connection really has:
 *
 *   - the ciphertext **input** (`DirectReader`): exactly one direction may be
 *     inside `read` at a time, or records would be consumed out of order. A
 *     claimant waits for the current owner and then re-checks the feed
 *     generation, so a direction that was already fed by its partner returns
 *     instead of blocking on a second read.
 *   - the ciphertext **output** (`DirectWriter`): exactly one direction may be
 *     inside `write` at a time, which is what keeps records in generation
 *     order. Ownership is *not* waited for by an application read: a call that
 *     already delivered plaintext returns immediately, and a step that needs a
 *     flush waits for the owner to publish progress instead of reporting a
 *     false "no progress".
 *
 * Neither monitor is ever held across an engine step's transport wait, and the
 * engine is only stepped under a short lock that performs no I/O.
 *
 * Progress is per layer and never substituted: the plaintext prefix counted is
 * the bytes this call really put in (or took from) the caller's buffer, the
 * ciphertext counters are TLS record bytes, and the transport counters are the
 * bytes the duplex actually moved. A layered failure keeps the transport's own
 * `IOException` — with its own transferred count — in `causes`.
 *
 * Admission, termination and release are one atomic decision: a call is either
 * admitted before termination or refused, `abort` wakes any blocked transport
 * call and returns only after the engine has actually been released, and an
 * internal failure performs the same stop so a partner blocked in the other
 * direction never hangs.
 */

package oros.tls

import oros.bytes.ByteView
import oros.concurrent.CancellationSource
import oros.io.{DirectReader, DirectResource, DirectStream, DirectWriter, IOFailureReason, IOErrorKind, IOException,
    IOOptions}
import oros.time.Clock
import std.collection.ArrayList
import std.deriving.Derive
import std.sync.Monitor

/* Closed or not, and how the last lifecycle ended. */
@Derive[Equatable, ToString]
public enum TlsConnectionState {
    | Open
    | Closing
    | Closed
    | Aborted
}

/* Why a TLS byte stream ended; stable evidence retained after release. */
@Derive[Equatable, ToString]
public enum TlsClosureEvidence {
    /* Both directions ended with close_notify. */
    | CloseNotify
    /* The transport ended before the peer's close_notify. */
    | PeerClosedWithoutCloseNotify
    /* This side aborted; no shutdown was attempted. */
    | LocalAbort
}

private let TlsDefaultCiphertextChunk: Int64 = 16 * 1024
private let TlsMaximumCiphertextChunk: Int64 = 64 * 1024

enum TlsCleanupFailure {
    | Failed(Exception)
    | Panicked(Error)

    func raise(): Nothing {
        match (this) {
            case Failed(error) => throw error
            case Panicked(error) => throw error
        }
    }
}

/**
 * One connection's retirement evidence.
 *
 * Two independent facts are published separately and never overwrite each
 * other: the native engine release, and the transport stop together with what
 * the transport can say about its own endpoint. `requireNativeRetirement` is the
 * unchanged native-only contract existing consumers register; the combined proof
 * is a separate entry point used to settle a charged generation use. A fact is
 * stable once published: a raw stop cannot retroactively turn an already
 * reported native release into a failure, and a native failure is never
 * reported twice as both a security and a transport fault.
 */
public class TlsConnectRetirement {
    private let gate = Monitor()
    private var started = false
    private var nativeReported = false
    private var nativeFailure: ?TlsCleanupFailure = None
    private var transportReported = false
    // A refused native release is not generally safe to replay. Retain its
    // owner and the first diagnostic instead of claiming a release.
    private var unretiredEngine: ?TlsEngine = None
    private var transportFailure: ?TlsCleanupFailure = None
    /* `Some` only when the transport is a tracked stream endpoint. */
    private var endpointConfirmed: ?Bool = None
    private var unretiredTransport: ?DirectResource = None
    private var transportRetrying = false
    /* The transport really exists: a refusal from here on must account for it,
     * never read as "nothing was acquired". */
    private var acquired = false

    private let acquireAuthority: ?() -> Unit

    public init() { acquireAuthority = None }

    /** Adds one bounded synchronous engine-admission claim, without
     * retaining a credential or provider. A thrown refusal prevents factory
     * entry but does not erase ownership of the consumed transport. */
    public init(claimEngine: () -> Unit) { acquireAuthority = Some(claimEngine) }

    func claimEngine(options: IOOptions, reader: DirectReader): Unit {
        if (let Some(claim) <- acquireAuthority) {
            checkTlsOptions(options, reader.clock)
            claim()
        }
    }

    /* Begins unless this receipt already began for the same attempt; returns
     * false when it was used before, so reuse is still refused. */
    func beginOnce(): Bool {
        synchronized(gate) {
            if (started) { return false }
            started = true
            true
        }
    }

    /* Called by the owner of a wire as soon as that wire exists, before any
     * budget or engine decision. Idempotent. */
    func markAcquired(): Unit { synchronized(gate) { acquired = true } }

    /* Whether a wire of this attempt exists and therefore needs a transport
     * fact before the attempt can read as retired. */
    func wireAcquired(): Bool { synchronized(gate) { acquired } }

    /* Publishes the native half on its own; the transport half stays unknown. */
    func complete(value: ?TlsCleanupFailure, heldEngine!: ?TlsEngine = None): Unit {
        synchronized(gate) {
            if (nativeReported) { return }
            nativeFailure = value
            unretiredEngine = heldEngine
            nativeReported = true
        }
    }

    /*
     * Publishes the transport half: whether the stop was refused, and the
     * tracked endpoint verdict when the transport has one. A generic transport
     * reports no verdict, which is a distinct state from `false`.
     */
    func completeTransport(resource: DirectResource, value: ?TlsCleanupFailure, endpoint!: ?Bool = None): Unit {
        synchronized(gate) {
            if (transportReported) { return }
            transportFailure = value
            endpointConfirmed = endpoint
            if (value.isSome() || !(endpoint ?? true)) { unretiredTransport = Some(resource) }
            transportReported = true
        }
    }

    /* Package-visible: the cross-package surface is the combined proof below. */
    func nativeRetirementConfirmed(): Bool {
        synchronized(gate) { !started || (nativeReported && nativeFailure.isNone()) }
    }

    /* The transport was stopped without refusal and, when tracked, its endpoint
     * confirmation is true. */
    func transportRetirementConfirmed(): Bool {
        synchronized(gate) {
            /* Nothing was ever begun, so no transport was taken. */
            if (!started) { return true }
            if (!transportReported || transportFailure.isSome()) { return false }
            match (endpointConfirmed) {
                case Some(confirmed) => confirmed
                case None => true
            }
        }
    }

    /*
     * The native-only contract, unchanged for existing consumers: no engine was
     * created, or its release finished without cleanup failure. Transport facts
     * never influence it, so a raw stop failure is never reported twice as both
     * a transport and a security failure.
     */
    public func requireNativeRetirement(): Unit {
        let problem = synchronized(gate) {
            if (started && !nativeReported) { throw IllegalStateException("TLS native retirement is not confirmed") }
            nativeFailure
        }
        if (let Some(error) <- problem) { error.raise() }
    }

    /**
     * The combined proof used to settle an admitted generation use: the native
     * half above, the transport half of this attempt, and — when the transport
     * can state one — its endpoint verdict. A wire that was acquired but never
     * stopped refuses here even though no engine failure exists.
     */
    public func requireCombinedRetirement(): Unit {
        let (problem, native, transport) = synchronized(gate) {
            (if (nativeFailure.isSome()) { nativeFailure } else { transportFailure },
                nativeConfirmedLocked(), transportConfirmedLocked())
        }
        if (!native && problem.isNone()) { throw IllegalStateException("TLS native retirement is not confirmed") }
        if (let Some(error) <- problem) { error.raise() }
        if (!transport) { throw IllegalStateException("TLS transport retirement is not confirmed") }
    }

    private func nativeConfirmedLocked(): Bool { !started || (nativeReported && nativeFailure.isNone()) }

    private func transportConfirmedLocked(): Bool {
        !acquired || (transportReported && transportFailure.isNone() && (endpointConfirmed ?? true))
    }

    /* Whether both halves are proven, without raising. A caller that owns a
     * charged attempt uses this to decide settlement and to keep an explicit
     * retry owner otherwise; it never reports a failure. */
    public func combinedRetirementConfirmed(): Bool {
        synchronized(gate) { nativeConfirmedLocked() && transportConfirmedLocked() }
    }

    /** Retries only an acquired ciphertext stop that kept its original
     * owner. An unconfirmed native release is never replayed. Concurrent
     * callers observe false until the in-flight retry has actually settled. */
    public func retryCombinedRetirement(): Bool {
        let selected: ?DirectResource = synchronized(gate) {
            if (!nativeConfirmedLocked()) { return false }
            if (transportConfirmedLocked()) { return true }
            if (transportRetrying) { return false }
            if (unretiredTransport.isSome()) { transportRetrying = true }
            unretiredTransport
        }
        if (let Some(resource) <- selected) {
            var confirmed = false
            try {
                resource.abort()
                confirmed = trackedEndpoint(resource) ?? true
            } catch (_: Exception) { () }
              catch (_: Error) { () }
            finally {
                synchronized(gate) {
                    if (confirmed) {
                        endpointConfirmed = Some(true)
                        transportFailure = None
                        unretiredTransport = None
                    }
                    transportRetrying = false
                }
            }
            return confirmed
        }
        false
    }
}

/* Admission and real release: one decision, one counter. */
private enum TlsLane { | Control | Read | Write }

private enum TlsAdmission {
    | Open
    | ClosingGracefully
    | Stopped

    func isOpen(): Bool { if (let Open <- this) { true } else { false } }
}

private class TlsLifecycle {
    private let gate = Monitor()
    private var admission = TlsAdmission.Open
    private var active = 0
    private var reading = false
    private var writing = false
    private var claimed = false
    private var releaseFailure: ?TlsCleanupFailure = None
    private var nativeFailure: ?TlsCleanupFailure = None
    private var nativeReleased = false
    private var released = false

    /* False once admission stopped: the caller must not touch the engine. */
    func admit(lane!: TlsLane = TlsLane.Control): Bool {
        synchronized(gate) {
            if (!admission.isOpen()) {
                if (let TlsLane.Read <- lane && let TlsAdmission.ClosingGracefully <- admission) {
                    throw TlsException(IOFailureReason.LocalReadRetired)
                }
                return false
            }
            match (lane) {
                case TlsLane.Read =>
                    if (reading) { throw IOException(IOErrorKind.Busy, 0) }
                    reading = true
                case TlsLane.Write =>
                    if (writing) { throw IOException(IOErrorKind.Busy, 0) }
                    writing = true
                case TlsLane.Control => ()
            }
            active += 1
            true
        }
    }

    /* The last returning direction releases the engine. */
    func leave(lane!: TlsLane = TlsLane.Control): Bool {
        synchronized(gate) {
            match (lane) {
                case TlsLane.Read => reading = false
                case TlsLane.Write => writing = false
                case TlsLane.Control => ()
            }
            active -= 1
            gate.notifyAll()
            active == 0 && !admission.isOpen() && !claimed
        }
    }

    /* Stops admission once and reports whether this caller must release. */
    func stop(clean!: Bool = false): Bool {
        synchronized(gate) {
            if (!clean || admission.isOpen()) { admission = TlsAdmission.Stopped }
            gate.notifyAll()
            active == 0 && !claimed
        }
    }

    func admitShutdown(): Bool {
        synchronized(gate) {
            if (!admission.isOpen()) { return false }
            admission = TlsAdmission.ClosingGracefully
            active++
            true
        }
    }

    func awaitOtherCalls(clock: Clock, options: IOOptions): Unit {
        options.withStopNotifications(clock, { => synchronized(gate) { gate.notifyAll() } }, { =>
            synchronized(gate) {
                while (active > 1) {
                    options.checkActive(clock)
                    gate.wait()
                }
                options.checkActive(clock)
            }
        })
    }

    /* Marks the release so it happens exactly once. */
    func claimRelease(): Bool {
        synchronized(gate) {
            if (claimed || admission.isOpen() || active != 0) { return false }
            claimed = true
            true
        }
    }

    func isStopping(): Bool { synchronized(gate) { !admission.isOpen() } }

    func completeRelease(failure: ?TlsCleanupFailure): Unit {
        synchronized(gate) {
            releaseFailure = failure
            released = true
            gate.notifyAll()
        }
    }

    /* Engine release finished with no cleanup failure. This says nothing about
     * the transport; the session combines both facts. */
    func releaseConfirmed(): Bool { synchronized(gate) { released && releaseFailure.isNone() } }

    /* The native half alone, before any raw-stop outcome is folded in. */
    func nativeReleaseConfirmed(): Bool { synchronized(gate) { nativeReleased && nativeFailure.isNone() } }

    func completeNativeRelease(failure: ?TlsCleanupFailure): Unit {
        synchronized(gate) { nativeFailure = failure; nativeReleased = true; gate.notifyAll() }
    }

    /* Public abort waits here for the real release. */
    func awaitRelease(): Unit {
        synchronized(gate) {
            while (!released) { gate.wait() }
            if (let Some(failure) <- releaseFailure) { failure.raise() }
        }
    }
}

/*
 * The single-owner ciphertext input. Only one direction may sit in
 * `DirectReader.read`; a partner that is already fed re-checks the generation
 * and returns instead of reading again.
 */
private class TlsRecordInput {
    private let gate = Monitor()
    private var owned = false
    private var generation: Int64 = 0
    private var terminal = false

    func generationNow(): Int64 { synchronized(gate) { generation } }

    /* True when this caller may read; false when it must re-evaluate instead. */
    func claim(observed: Int64): Bool {
        synchronized(gate) {
            while (owned && !terminal && generation == observed) { gate.wait() }
            if (terminal || owned) { return false }
            if (generation != observed) { return false }
            owned = true
            true
        }
    }

    /* Blocks until ownership is available; used by shutdown, never by a read. */
    func acquire(): Bool {
        synchronized(gate) {
            while (owned && !terminal) { gate.wait() }
            if (terminal) { return false }
            owned = true
            true
        }
    }

    func publish(): Unit {
        synchronized(gate) {
            generation += 1
            // Ownership lasts until the feeder's finally; publication is not release.
            gate.notifyAll()
        }
    }

    func release(): Unit {
        synchronized(gate) {
            owned = false
            gate.notifyAll()
        }
    }

    func terminate(): Unit {
        synchronized(gate) {
            terminal = true
            gate.notifyAll()
        }
    }
}

// An owned protocol has drained its writer and handed the next record read
// to close_notify. This is neither peer EOF nor an application read failure.
private class TlsReadHandoff <: Exception {}

/*
 * The single-owner ciphertext output. `tryOwn` never blocks, so a read that
 * already delivered plaintext returns without waiting on a blocked write; a
 * step that needs a flush waits on the *generation* instead.
 */
private class TlsRecordOutput {
    private let gate = Monitor()
    private var owned = false
    private var generation: Int64 = 0
    private var terminal = false

    func generationNow(): Int64 { synchronized(gate) { generation } }

    func tryOwn(): Bool {
        synchronized(gate) {
            if (terminal || owned) { return false }
            owned = true
            true
        }
    }

    /* Blocking ownership for shutdown and for a step that must flush. */
    func acquire(): Bool {
        synchronized(gate) {
            while (owned && !terminal) { gate.wait() }
            if (terminal) { return false }
            owned = true
            true
        }
    }

    /* Waits for the current owner to publish at least one more drain. */
    func awaitProgress(observed: Int64): Bool {
        synchronized(gate) {
            while (!terminal && owned && generation == observed) { gate.wait() }
            !terminal
        }
    }

    func publish(): Unit {
        synchronized(gate) {
            generation += 1
            gate.notifyAll()
        }
    }

    func release(): Unit {
        synchronized(gate) {
            owned = false
            gate.notifyAll()
        }
    }

    func terminate(): Unit {
        synchronized(gate) {
            terminal = true
            gate.notifyAll()
        }
    }
}

/*
 * Owns one engine and the ciphertext duplex. Construction consumes reader,
 * writer and resource whether the handshake succeeds or fails.
 */
public class TlsSession {
    private let engine: TlsEngine
    private let reader: DirectReader
    private let writer: DirectWriter
    private let resource: DirectResource
    private let establishment: ?TlsConnectRetirement
    private let ciphertextChunk: Int64

    /* One scratch per plaintext direction; never shared. */
    private let readScratch: Array<Byte>
    private let writeScratch: Array<Byte>
    /* One scratch for the ciphertext output owner only. */
    private let recordScratch: Array<Byte>

    private let input = TlsRecordInput()
    private let output = TlsRecordOutput()
    private let lifecycle = TlsLifecycle()
    /* Engine steps only: never held across a transport call. */
    private let engineLock = Monitor()
    private let stateGate = Monitor()

    private var stateValue = TlsConnectionState.Open
    private var evidence: ?TlsClosureEvidence = None
    private var negotiated: ?TlsHandshakeInfo = None
    private var closedFlag = false
    private var duplexStopped = false
    /* A stop that could not be performed is a fact, never a silent success. */
    private var transportStopError: ?Exception = None
    private var stoppingNow = false
    private let closeRead = CancellationSource()

    private var plaintextReadCount: Int64 = 0
    private var plaintextWriteCount: Int64 = 0
    private var ciphertextDrainedCount: Int64 = 0
    private var ciphertextFedCount: Int64 = 0
    private var transportReadCount: Int64 = 0
    private var transportWriteCount: Int64 = 0

    private init(engine: TlsEngine, reader: DirectReader, writer: DirectWriter,
        resource: DirectResource, ciphertextChunk: Int64, establishment: ?TlsConnectRetirement) {
        this.engine = engine
        this.reader = reader
        this.writer = writer
        this.resource = resource
        this.establishment = establishment
        this.ciphertextChunk = ciphertextChunk
        readScratch = Array<Byte>(ciphertextChunk, repeat: 0)
        writeScratch = Array<Byte>(ciphertextChunk, repeat: 0)
        recordScratch = Array<Byte>(ciphertextChunk, repeat: 0)
    }

    /* ---- read-only progress, one layer per property ---- */

    public prop plaintextBytesRead: Int64 { get() { synchronized(stateGate) { plaintextReadCount } } }
    public prop plaintextBytesWritten: Int64 {
        get() { synchronized(stateGate) { plaintextWriteCount } }
    }
    public prop ciphertextBytesDrained: Int64 {
        get() { synchronized(stateGate) { ciphertextDrainedCount } }
    }
    public prop ciphertextBytesFed: Int64 { get() { synchronized(stateGate) { ciphertextFedCount } } }
    public prop transportBytesRead: Int64 { get() { synchronized(stateGate) { transportReadCount } } }
    public prop transportBytesWritten: Int64 {
        get() { synchronized(stateGate) { transportWriteCount } }
    }

    public prop state: TlsConnectionState { get() { synchronized(stateGate) { stateValue } } }
    public prop closureEvidence: ?TlsClosureEvidence {
        get() { synchronized(stateGate) { evidence } }
    }
    public prop clock: Clock { get() { reader.clock } }

    /*
     * The transport stop that `abort` attempted but could not perform. While
     * this is set, ownership is still held by the blocked direction and the
     * session must not be reported as having retired cleanly.
     */
    public prop transportStopFailure: ?Exception {
        get() { synchronized(stateGate) { transportStopError } }
    }

    public func handshakeInfo(): ?TlsHandshakeInfo { negotiated }

    /* ---- construction ---- */

    public static func connect(provider: TlsProvider, context: TlsClientContext,
        reference: TlsReferenceIdentity, reader: DirectReader, writer: DirectWriter,
        resource: DirectResource, serverName!: ?String = None, peerPort!: ?UInt16 = None,
        signer!: ?TlsExternalSigner = None, decryptor!: ?TlsExternalDecryptor = None,
        ciphertextChunk!: Int64 = TlsDefaultCiphertextChunk,
        options!: IOOptions = IOOptions(), retirement!: ?TlsConnectRetirement = None): TlsSession {
        let services = beginKeyDispatch(provider, resource, retirement, signer, decryptor)
        establish({ =>
            if (let Some(identity) <- context.identity) { services.bind(identity.privateKey) }
            if (let Some(record) <- retirement) { record.claimEngine(options, reader) }
            provider.createClientEngine(context, reference, serverName: serverName, peerPort: peerPort)
        }, reader, writer, resource, ciphertextChunk, services, options, retirement: retirement)
    }

    /** Consumes the ciphertext duplex on entry. Optional one-shot retirement
     * evidence covers failure before publication and the eventual terminal of
     * a returned session; engine and transport facts are independent. */
    public static func accept(provider: TlsProvider, context: TlsServerContext,
        reader: DirectReader, writer: DirectWriter, resource: DirectResource,
        signer!: ?TlsExternalSigner = None, decryptor!: ?TlsExternalDecryptor = None,
        ciphertextChunk!: Int64 = TlsDefaultCiphertextChunk,
        options!: IOOptions = IOOptions(), retirement!: ?TlsConnectRetirement = None): TlsSession {
        let services = beginKeyDispatch(provider, resource, retirement, signer, decryptor)
        establish({ =>
            services.bind(context.identity.privateKey)
            if (let Some(record) <- retirement) { record.claimEngine(options, reader) }
            provider.createServerEngine(context)
        }, reader, writer, resource, ciphertextChunk, services, options, retirement: retirement)
    }

    /* Consumes the transport on entry, even when the selected provider cannot route. */
    public static func accept(provider: TlsProvider, selector: TlsServerContextSelector,
        reader: DirectReader, writer: DirectWriter, resource: DirectResource,
        ciphertextChunk!: Int64 = TlsDefaultCiphertextChunk, options!: IOOptions = IOOptions(),
        retirement!: ?TlsConnectRetirement = None): TlsSession {
        let services = beginKeyDispatch(provider, resource, retirement, None, None, routed: true)
        establish({ =>
            match (provider as TlsRoutedServerProvider) {
                case Some(routed) =>
                    if (let Some(record) <- retirement) { record.claimEngine(options, reader) }
                    routed.createRoutedServerEngine(selector)
                case None => throw TlsException(TlsErrorCode.UnsupportedCapability, "provider does not implement TLS SNI routing")
            }
        }, reader, writer, resource, ciphertextChunk, services, options, retirement: retirement)
    }

    private static func establish(acquire: () -> TlsEngine, reader: DirectReader, writer: DirectWriter,
        resource: DirectResource, ciphertextChunk: Int64, services: TlsKeyDispatch,
        options: IOOptions, retirement!: ?TlsConnectRetirement = None): TlsSession {
        let engine = try { acquire() }
            catch (error: Exception) {
                /* No engine exists, but the transport stop is still a fact this
                 * receipt must carry: a swallowed refusal would otherwise let a
                 * caller read this attempt as retired. */
                if (let Some(record) <- retirement) { record.complete(None) }
                stopUnused(resource, retirement)
                throw error
            } catch (error: Error) {
                if (let Some(record) <- retirement) { record.complete(None) }
                stopUnused(resource, retirement)
                throw error
            }
        if (ciphertextChunk <= 0 || ciphertextChunk > TlsMaximumCiphertextChunk) {
            discardBeforeHandshake(engine, resource, retirement)
            throw IllegalArgumentException("TLS ciphertext chunk size must be in 1..65536")
        }
        let session = try {
            TlsSession(engine, reader, writer, resource, ciphertextChunk, retirement)
        } catch (error: Exception) { discardBeforeHandshake(engine, resource, retirement); throw error }
          catch (error: Error) { discardBeforeHandshake(engine, resource, retirement); throw error }
        if (!session.lifecycle.admit()) {
            session.terminate(TlsClosureEvidence.LocalAbort)
            throw TlsException(TlsErrorCode.Closed, "the TLS session is closed")
        }
        try {
            session.handshake(options, services)
            if (let Some(reporting) <- (engine as TlsHandshakeReporting)) {
                session.negotiated = Some(reporting.handshakeInfo())
            }
            checkTlsOptions(options, session.clock)
            session
        } catch (error: Exception) {
            session.terminate(TlsClosureEvidence.LocalAbort)
            throw error
        } catch (error: Error) {
            session.terminate(TlsClosureEvidence.LocalAbort)
            throw error
        } finally {
            if (session.lifecycle.leave()) { session.releaseResources() }
        }
    }

    /* ---- handshake: exclusive, before application traffic ---- */

    private func handshake(options: IOOptions, services: TlsKeyDispatch): Unit {
        // The handshake exclusively owns the unpublished engine and duplex.
        let handshakeClock = clock
        while (true) {
            checkTlsOptions(options, handshakeClock)
            let observed = input.generationNow()
            let step = stepHandshake()
            let flushed = match (step) {
                // Pending private operations own their flush and refusal.
                case TlsHandshakeStep.NeedSignature | TlsHandshakeStep.NeedDecryption => 0
                case _ => flushOwned(options)
            }
            match (step) {
                case TlsHandshakeStep.Complete =>
                    checkTlsOptions(options, handshakeClock)
                    return
                case TlsHandshakeStep.WantWrite => requireFlush(flushed)
                case TlsHandshakeStep.WantRead => feedOnce(readScratch, observed, options)
                case TlsHandshakeStep.NeedSignature => serviceSignature(options, services, handshakeClock)
                case TlsHandshakeStep.NeedDecryption => serviceDecryption(options, services, handshakeClock)
                case TlsHandshakeStep.NeedServerSelection => serviceServerSelection(options)
            }
        }
        throw tlsNoProgress("TLS handshake loop")
    }

    /* ---- application data ---- */

    /*
     * One plaintext read step. Returns the application bytes written into the
     * destination, or 0 only for a clean close_notify end of stream.
     */
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        if (destination.isEmpty()) { requireOpen(options); return 0 }
        checkTlsOptions(options, clock)
        if (!lifecycle.admit(lane: TlsLane.Read)) {
            throw TlsException(TlsErrorCode.Closed, "the TLS session is closed")
        }
        try {
            return readLoop(destination, options)
        } catch (_: TlsReadHandoff) {
            throw TlsException(IOFailureReason.LocalReadRetired)
        } catch (error: Exception) {
            /* Stop both directions so a partner blocked in write is woken. */
            terminate(TlsClosureEvidence.LocalAbort)
            throw error
        } catch (error: Error) {
            terminate(TlsClosureEvidence.LocalAbort)
            throw error
        } finally {
            if (lifecycle.leave(lane: TlsLane.Read)) { releaseResources() }
        }
    }

    private func readLoop(destination: Array<Byte>, options: IOOptions): Int64 {
        var delivered: Int64 = 0
        try {
            while (true) {
                checkTlsOptions(options, clock)
                let observed = input.generationNow()
                let step = stepRead(destination)
                /* A Data step already wrote the caller's array: it is theirs. */
                match (step) {
                    case TlsPlaintextRead.Data(count) =>
                        if (count <= 0 || count > destination.size) {
                            throw tlsNoProgress("TLS plaintext read")
                        }
                        delivered = count
                        synchronized(stateGate) { plaintextReadCount += count }
                    case _ => ()
                }
                /* Never block here: if the partner owns the writer it will flag. */
                let flushed = tryFlush(options)
                match (step) {
                    case TlsPlaintextRead.Data(count) => return count
                    case TlsPlaintextRead.PeerClosed => return 0
                    case TlsPlaintextRead.WantRead => feedOnce(readScratch, observed, options, applicationRead: true)
                    case TlsPlaintextRead.WantWrite => awaitFlush(flushed, options)
                }
            }
            throw tlsNoProgress("TLS plaintext read loop")
        } catch (error: IOException) {
            throw tlsAttemptFailure(error, delivered)
        }
    }

    /*
     * One plaintext write step. Returns the prefix the engine consumed, so a
     * caller retries exactly the remainder and never replays an accepted byte.
     */
    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        requireOpen(options)
        if (source.size == 0) { return 0 }
        if (!lifecycle.admit(lane: TlsLane.Write)) {
            throw TlsException(TlsErrorCode.Closed, "the TLS session is closed")
        }
        try {
            return writeLoop(source, options)
        } catch (error: Exception) {
            terminate(TlsClosureEvidence.LocalAbort)
            throw error
        } catch (error: Error) {
            terminate(TlsClosureEvidence.LocalAbort)
            throw error
        } finally {
            if (lifecycle.leave(lane: TlsLane.Write)) { releaseResources() }
        }
    }

    private func writeLoop(source: ByteView, options: IOOptions): Int64 {
        var accepted: Int64 = 0
        try {
            while (true) {
                checkTlsOptions(options, clock)
                let observed = input.generationNow()
                let step = stepWrite(source)
                match (step) {
                    case TlsPlaintextWrite.Consumed(count) =>
                        if (count <= 0 || count > source.size) {
                            throw tlsNoProgress("TLS plaintext write")
                        }
                        accepted = count
                        synchronized(stateGate) { plaintextWriteCount += count }
                    case _ => ()
                }
                let flushed = tryFlush(options)
                match (step) {
                    case TlsPlaintextWrite.Consumed(count) => return count
                    case TlsPlaintextWrite.PeerClosed =>
                        throw TlsException(TlsErrorCode.PeerClosedWithoutCloseNotify,
                            "TLS peer closed before plaintext write completed")
                    case TlsPlaintextWrite.WantRead => feedOnce(writeScratch, observed, options)
                    case TlsPlaintextWrite.WantWrite => awaitFlush(flushed, options)
                }
            }
            throw tlsNoProgress("TLS plaintext write loop")
        } catch (error: IOException) {
            throw tlsAttemptFailure(error, accepted)
        }
    }

    /*
     * Only this attempt's plaintext prefix reaches `IOException.transferred`;
     * the transport failure keeps its own count and identity in `causes`.
     */
    private func tlsAttemptFailure(error: IOException, plaintext: Int64): IOException {
        if (let Some(classified) <- (error as TlsException)) {
            if (classified.transferred == plaintext) { return error }
        }
        let causes = ArrayList<Exception>()
        causes.add(error)
        for (cause in error.causes) { causes.add(cause) }
        match (error as TlsException) {
            case Some(classified) => TlsException(classified.tlsCode, error.message, transferred: plaintext,
                verificationCode: classified.verificationCode, providerStatus: classified.providerStatus,
                peerAlert: classified.peerAlert, causes: causes.toArray())
            case None => error.rebasedTransfer(plaintext, causes.toArray())
        }
    }

    /* ---- lifecycle ---- */

    /*
     * Graceful close: stop admission and request that the application reader
     * retire. Wait for both record owners before sending and receiving
     * close_notify on the caller's budget. Release the engine and duplex once.
     */
    public func close(options!: IOOptions = IOOptions()): Unit {
        if (!lifecycle.admitShutdown()) {
            lifecycle.awaitRelease()
            return
        }
        synchronized(stateGate) {
            if (!closedFlag) { stateValue = TlsConnectionState.Closing }
        }
        try {
            closeRead.cancel()
            lifecycle.awaitOtherCalls(clock, options)
            shutdownLoop(options)
            terminate(TlsClosureEvidence.CloseNotify)
        } catch (error: Exception) {
            terminate(TlsClosureEvidence.LocalAbort)
            throw error
        } catch (error: Error) {
            terminate(TlsClosureEvidence.LocalAbort)
            throw error
        } finally {
            if (lifecycle.leave()) { releaseResources() }
        }
        lifecycle.awaitRelease()
    }

    /*
     * Never sends close_notify. Wakes a blocked transport call, stops admission
     * and returns only after the engine really was released.
     */
    /*
     * Requests a local abort. The stop is attempted first; if the transport
     * refuses to stop, that failure is recorded and reported, the session does
     * not pretend to have retired, and in-flight ownership stays owned until the
     * blocked direction really returns.
     */
    public func abort(): Unit {
        if (isClosed()) {
            lifecycle.awaitRelease()
            return
        }
        let releaseNow = lifecycle.stop()
        input.terminate()
        output.terminate()
        let stopFailure = stopDuplexOnce()
        if (releaseNow) {
            markAborted()
            releaseResources()
        }
        if (let Some(failure) <- stopFailure) { failure.raise() }
        markAborted()
        lifecycle.awaitRelease()
    }

    /* Terminal state for a local abort; release is decided by the caller. */
    private func markAborted(): Unit {
        synchronized(stateGate) {
            if (closedFlag) { return }
            closedFlag = true
            evidence = Some(TlsClosureEvidence.LocalAbort)
            stateValue = TlsConnectionState.Aborted
        }
    }

    public func isClosed(): Bool { synchronized(stateGate) { closedFlag } }

    /* The native half: the engine was released and no cleanup failure was
     * recorded for it. This says nothing about the transport. */
    func nativeRetirementConfirmed(): Bool { lifecycle.nativeReleaseConfirmed() }

    /*
     * The transport half: the duplex stop really happened and none is in
     * flight.
     *
     * `transportStopFailure` is a diagnostic about an attempt, never a veto: a
     * refused first stop is retried while the engine is released, and a later
     * stop that really completed is the fact that decides. The failure stays
     * observable through `transportStopFailure` either way.
     */
    func transportRetirementConfirmed(): Bool {
        synchronized(stateGate) { duplexStopped && !stoppingNow }
    }

    /*
     * What this transport can say about its endpoint, when it can say anything.
     *
     * `Some(...)` only for a tracked stream endpoint, whose own release is
     * independent of this session's stop call. `None` means the resource offers
     * no equivalent evidence; that is a distinct state from "endpoint not
     * retired" and is never reported as a confirmation.
     */
    func transportEndpointRetirement(): ?Bool { trackedEndpoint(resource) }

    /*
     * A physical retirement receipt for a wrapper such as an HTTP protocol
     * owner: the terminal is closed, the engine was released without cleanup
     * failure, and the duplex really stopped. A no-op close or a stop still in
     * flight reports false.
     *
     * When the transport is a tracked stream, its endpoint receipt is
     * authoritative and must confirm. A generic transport without that evidence
     * is accepted only because a successful stop is the one fact this layer can
     * observe; `transportEndpointRetirement()` reports `None` there, so a caller
     * that requires a tracked endpoint can refuse it instead of guessing.
     */
    public func physicalRetirementConfirmed(): Bool {
        synchronized(stateGate) { if (!closedFlag) { return false } }
        if (!transportRetirementConfirmed() || !nativeRetirementConfirmed()) { return false }
        match (transportEndpointRetirement()) {
            case Some(confirmed) => confirmed
            case None => true
        }
    }

    private func shutdownLoop(options: IOOptions): Unit {
        while (true) {
            checkTlsOptions(options, clock)
            let observed = input.generationNow()
            let step = stepShutdown()
            let flushed = flushOwned(options)
            match (step) {
                case TlsShutdownStep.Complete =>
                    checkTlsOptions(options, clock)
                    return
                case TlsShutdownStep.Sent => requireFlush(flushed)
                case TlsShutdownStep.WantWrite => requireFlush(flushed)
                case TlsShutdownStep.WantRead => feedOnce(writeScratch, observed, options)
            }
        }
        throw tlsNoProgress("TLS shutdown loop")
    }

    /*
     * Delegated key operations. The callback runs between two native calls, never
     * inside one, and a callback failure is converted to `fail` so no exception
     * crosses the provider boundary. Absence of a service is a refusal, never an
     * unverified continuation.
     */
    private func serviceSignature(options: IOOptions, services: TlsKeyDispatch, handshakeClock: Clock): Unit {
        let signing = match (engine as TlsExternalSigningEngine) {
            case Some(value) => value
            case None => throw TlsException(TlsErrorCode.UnsupportedCapability,
                "the engine requested a signature but exposes no signing facet")
        }
        let operation = TlsPrivateOperation(options, handshakeClock)
        operation.run({ =>
            let _ = flushOwned(options)
            let algorithm = signing.pendingSignatureAlgorithm()
            let service = services.signer(engine, algorithm)
            let request = TlsSignatureRequest(algorithm, signing.pendingSignatureInput())
            let signature = operation.invoke({ => service.sign(request, options) })
            operation.submit({ =>
                if (signature.isEmpty() || signature.size > 16 * 1024) {
                    throw TlsException(TlsErrorCode.PrivateKeyFailure, "the external signature must contain 1..16384 bytes")
                }
                signing.completeSignature(signature)
            })
        }, signing.failSignature)
    }

    private func serviceDecryption(options: IOOptions, services: TlsKeyDispatch, handshakeClock: Clock): Unit {
        let decrypting = match (engine as TlsExternalDecryptingEngine) {
            case Some(value) => value
            case None => throw TlsException(TlsErrorCode.UnsupportedCapability,
                "the engine requested decryption but exposes no decryption facet")
        }
        let operation = TlsPrivateOperation(options, handshakeClock)
        operation.run({ =>
            let _ = flushOwned(options)
            let service = services.decryptor(engine)
            let ciphertext = decrypting.pendingDecryptionCiphertext()
            let request = TlsDecryptionRequest(ciphertext)
            let block = operation.invoke({ => service.decrypt(request, options) })
            try {
                operation.submit({ =>
                    if (block.size != ciphertext.size) {
                        throw TlsException(TlsErrorCode.PrivateKeyFailure,
                            "the raw RSA result must equal the ciphertext length")
                    }
                    decrypting.completeDecryption(block)
                })
            } finally {
                for (index in 0..block.size) { block[index] = 0 }
            }
        }, decrypting.failDecryption)
    }

    private func serviceServerSelection(options: IOOptions): Unit {
        let selecting = match (engine as TlsServerNameSelectingEngine) {
            case Some(value) => value
            case None => throw TlsException(TlsErrorCode.UnsupportedCapability,
                "the engine requested server-name selection but exposes no selection facet")
        }
        checkTlsOptions(options, clock)
        selecting.selectServerContext()
    }

    /* ---- ciphertext plumbing ---- */

    /* Engine steps: short lock, never held across a transport call. */
    private func stepHandshake(): TlsHandshakeStep {
        synchronized(engineLock) { engine.handshakeStep() }
    }

    private func stepRead(destination: Array<Byte>): TlsPlaintextRead {
        synchronized(engineLock) { engine.readPlaintext(destination) }
    }

    private func stepWrite(source: ByteView): TlsPlaintextWrite {
        synchronized(engineLock) { engine.writePlaintext(source) }
    }

    private func stepShutdown(): TlsShutdownStep {
        synchronized(engineLock) { engine.shutdownStep() }
    }

    private func pendingCiphertext(): Int64 {
        synchronized(engineLock) { engine.pendingCiphertext() }
    }

    private func drainCiphertext(destination: Array<Byte>): Int64 {
        synchronized(engineLock) { engine.drainCiphertext(destination) }
    }

    private func feedCiphertext(source: ByteView): Int64 {
        synchronized(engineLock) { engine.feedCiphertext(source) }
    }

    /*
     * Flush when no other direction owns the writer. A non-owner returns
     * `None`, which is not a failure: the owner drains before it releases.
     */
    private func tryFlush(options: IOOptions): ?Int64 {
        if (!output.tryOwn()) { return None }
        try {
            return Some(drainAndWrite(options))
        } finally {
            output.release()
        }
    }

    /* Flush with ownership already held; used by handshake and shutdown. */
    private func flushOwned(options: IOOptions): Int64 {
        drainAndWrite(options)
    }

    /*
     * One owner, generation order: every record drained here is written before
     * the next drain, and the write never happens under the engine lock.
     */
    private func drainAndWrite(options: IOOptions): Int64 {
        var total: Int64 = 0
        while (true) {
            let pending = pendingCiphertext()
            if (pending <= 0) { return total }
            checkTlsOptions(options, clock)
            let drained = drainCiphertext(recordScratch)
            if (drained <= 0 || drained > recordScratch.size) {
                throw tlsNoProgress("TLS ciphertext drain")
            }
            synchronized(stateGate) { ciphertextDrainedCount += drained }
            var view = ByteView(recordScratch).slice(0, drained)
            while (view.size > 0) {
                checkTlsOptions(options, clock)
                let written = try {
                    writer.write(view, options: options)
                } catch (error: IOException) {
                    synchronized(stateGate) { transportWriteCount += error.transferred }
                    throw error
                }
                if (written <= 0 || written > view.size) {
                    throw tlsNoProgress("TLS ciphertext transport write")
                }
                synchronized(stateGate) { transportWriteCount += written }
                total += written
                view = view.slice(written, view.size - written)
            }
            /* Publishing lets a waiting partner re-evaluate instead of retrying. */
            output.publish()
        }
        total
    }

    /*
     * A step that needs a flush either drains itself or waits for the owner to
     * publish progress. It never reports "no progress" merely because another
     * direction legitimately owns the writer.
     */
    private func awaitFlush(flushed: ?Int64, options: IOOptions): Unit {
        match (flushed) {
            case Some(written) => if (written <= 0) { throw tlsNoProgress("TLS ciphertext flush") }
            case None =>
                while (true) {
                    checkTlsOptions(options, clock)
                    if (pendingCiphertext() <= 0) { return }
                    let observed = output.generationNow()
                    if (!output.awaitProgress(observed)) {
                        throw TlsException(TlsErrorCode.Closed, "the TLS session is closed")
                    }
                    if (pendingCiphertext() <= 0) { return }
                    /* The owner released after draining; take over if free. */
                    let again = tryFlush(options)
                    match (again) {
                        case Some(written) =>
                            if (written <= 0) { throw tlsNoProgress("TLS ciphertext flush") }
                            return
                        case None => ()
                    }
                }
        }
    }

    private func requireFlush(flushed: Int64): Unit {
        if (flushed <= 0) { throw tlsNoProgress("TLS ciphertext flush") }
    }

    /*
     * Feeds at least one transport read into the engine. The reader is a single
     * owner: a direction that was already fed by its partner re-checks the
     * generation and returns without a second, out-of-order read.
     */
    private func feedOnce(buffer: Array<Byte>, observed: Int64, options: IOOptions,
        applicationRead!: Bool = false): Unit {
        if (!input.claim(observed)) {
            /* Partner advanced the generation (already fed) or the session ended. */
            if (lifecycle.isStopping()) {
                throw TlsException(TlsErrorCode.Closed, "the TLS session is closed")
            }
            return
        }
        try {
            if (input.generationNow() != observed) { return }
            checkTlsOptions(options, clock)
            let count = try {
                if (applicationRead) {
                    options.withAdditionalCancellation(closeRead.token, { active => reader.read(buffer, options: active) })
                } else { reader.read(buffer, options: options) }
            } catch (error: IOException) {
                synchronized(stateGate) { transportReadCount += error.transferred }
                if (applicationRead && closeRead.token.isCancellationRequested && error.kind == IOErrorKind.Cancelled) {
                    // Ordinary cancellation and deadlines retain their existing
                    // behavior. For a drain, conserve any ciphertext delivered
                    // by the retiring request before releasing its read lane.
                    try { checkTlsOptions(options, clock) }
                    catch (_: IOException) { throw error }
                    if (error.transferred < 0 || error.transferred > buffer.size) {
                        throw tlsNoProgress("TLS ciphertext transport read during drain")
                    }
                    if (error.transferred > 0) { feedPrefix(buffer, error.transferred) }
                    throw TlsReadHandoff()
                }
                throw error
            }
            /* Count the real transfer before any stop decision. */
            synchronized(stateGate) { transportReadCount += count }
            checkTlsOptions(options, clock)
            if (count == 0) {
                throw TlsException(TlsErrorCode.PeerClosedWithoutCloseNotify,
                    "the ciphertext duplex reached end of stream while TLS expected a record")
            }
            if (count < 0 || count > buffer.size) {
                throw tlsNoProgress("TLS ciphertext transport read")
            }
            feedPrefix(buffer, count)
        } finally {
            input.release()
        }
    }

    private func feedPrefix(buffer: Array<Byte>, count: Int64): Unit {
        var view = ByteView(buffer).slice(0, count)
        while (view.size > 0) {
            let accepted = feedCiphertext(view)
            if (accepted <= 0 || accepted > view.size) { throw tlsNoProgress("TLS ciphertext feed") }
            synchronized(stateGate) { ciphertextFedCount += accepted }
            view = view.slice(accepted, view.size - accepted)
        }
        input.publish()
    }

    private func requireOpen(options: IOOptions): Unit {
        checkTlsOptions(options, clock)
        if (isClosed()) { throw TlsException(TlsErrorCode.Closed, "the TLS session is closed") }
    }

    /*
     * Records a terminal outcome, stops admission, wakes both directions and
     * the blocked transport call. The engine is released by the last returning
     * direction (or here, when nothing is in flight).
     */
    private func terminate(outcome: TlsClosureEvidence): Unit {
        let releaseNow = lifecycle.stop(clean: outcome == TlsClosureEvidence.CloseNotify)
        input.terminate()
        output.terminate()
        let _ = stopDuplexOnce()
        synchronized(stateGate) {
            if (!closedFlag) {
                closedFlag = true
                evidence = Some(outcome)
                stateValue = match (outcome) {
                    case TlsClosureEvidence.LocalAbort => TlsConnectionState.Aborted
                    case _ => TlsConnectionState.Closed
                }
            }
        }
        if (releaseNow) { releaseResources() }
    }

    /*
     * Closes the ciphertext duplex once so a blocked call returns. A failure is
     * recorded and rethrown: "stop requested" is not "stop succeeded", and an
     * unperformed stop must never let the session claim it retired.
     */
    private func stopDuplexOnce(): ?TlsCleanupFailure {
        synchronized(stateGate) {
            while (stoppingNow) { stateGate.wait() }
            if (duplexStopped) { return None }
            stoppingNow = true
        }
        var failure: ?TlsCleanupFailure = None
        try {
            resource.abort()
        } catch (error: Exception) {
            synchronized(stateGate) {
                if (transportStopError.isNone()) { transportStopError = Some(error) }
            }
            failure = Some(TlsCleanupFailure.Failed(error))
        } catch (error: Error) {
            failure = Some(TlsCleanupFailure.Panicked(error))
        } finally {
            synchronized(stateGate) {
                if (failure.isNone()) { duplexStopped = true }
                stoppingNow = false
                stateGate.notifyAll()
            }
        }
        failure
    }

    /* Releases the engine once, then the duplex; the first error is preserved. */
    private func releaseResources(): Unit {
        if (!lifecycle.claimRelease()) { return }
        let failure = synchronized(engineLock) { retireEngine(engine) }
        lifecycle.completeNativeRelease(failure)
        if (let Some(record) <- establishment) {
            record.complete(failure, heldEngine: if (failure.isSome()) { Some(engine) } else { None })
        }
        let stopFailure = stopDuplexOnce()
        if (let Some(record) <- establishment) {
            record.completeTransport(resource, stopFailure, endpoint: transportEndpointRetirement())
        }
        lifecycle.completeRelease(if (failure.isSome()) { failure } else { stopFailure })
    }
}

private func discardBeforeHandshake(engine: TlsEngine, resource: DirectResource, retirement: ?TlsConnectRetirement): Unit {
    let failure = retireEngine(engine)
    if (let Some(record) <- retirement) {
        record.complete(failure, heldEngine: if (failure.isSome()) { Some(engine) } else { None })
    }
    let stopFailure = try {
        resource.abort()
        None<TlsCleanupFailure>
    } catch (failure: Exception) { Some(TlsCleanupFailure.Failed(failure)) }
      catch (failure: Error) { Some(TlsCleanupFailure.Panicked(failure)) }
    if (let Some(record) <- retirement) {
        record.completeTransport(resource, stopFailure, endpoint: trackedEndpoint(resource))
    }
}

/* What a transport says about its own endpoint, when it can say anything. */
private func trackedEndpoint(resource: DirectResource): ?Bool {
    if (let Some(stream) <- (resource as DirectStream)) { return Some(stream.endpointRetirementConfirmed()) }
    None<Bool>
}

private func retireEngine(engine: TlsEngine): ?TlsCleanupFailure {
    try { engine.close(); None<TlsCleanupFailure> }
    catch (failure: Exception) { Some(TlsCleanupFailure.Failed(failure)) }
    catch (failure: Error) { Some(TlsCleanupFailure.Panicked(failure)) }
}

/* Stops a consumed duplex and records the outcome in the receipt, so "no engine
 * was created" never hides a refused transport stop. */
private func stopUnused(resource: DirectResource, retirement: ?TlsConnectRetirement): Unit {
    let failure = try {
        resource.abort()
        None<TlsCleanupFailure>
    } catch (error: Exception) { Some(TlsCleanupFailure.Failed(error)) }
      catch (error: Error) { Some(TlsCleanupFailure.Panicked(error)) }
    if (let Some(record) <- retirement) {
        record.completeTransport(resource, failure, endpoint: trackedEndpoint(resource))
    }
}

/* Terminates the consumed duplex once; never hides the first error. */
private func abortUnused(resource: DirectResource): Unit {
    try {
        resource.abort()
    } catch (_: Exception) {
        /* The lifecycle result is authoritative; this handle is unusable. */
    } catch (_: Error) {
        ()
    }
}

private func beginKeyDispatch(provider: TlsProvider, resource: DirectResource, retirement: ?TlsConnectRetirement,
    signer: ?TlsExternalSigner, decryptor: ?TlsExternalDecryptor, routed!: Bool = false): TlsKeyDispatch {
    /* Begin before a dispatch allocation, capability query or engine creation
     * can fail. A used receipt never attaches to the new, consumed duplex. */
    if (let Some(record) <- retirement) {
        if (!record.beginOnce()) {
            abortUnused(resource)
            throw IllegalStateException("TLS retirement receipt was already used")
        }
        record.markAcquired()
    }
    try { TlsKeyDispatch(provider, signer, decryptor, routed: routed) }
    catch (failure: Exception) {
        if (let Some(record) <- retirement) { record.complete(None) }
        stopUnused(resource, retirement)
        throw failure
    } catch (failure: Error) {
        if (let Some(record) <- retirement) { record.complete(None) }
        stopUnused(resource, retirement)
        throw failure
    }
}
