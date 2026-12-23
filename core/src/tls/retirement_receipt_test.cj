/*
 * Physical retirement receipts for a `TlsSession`.
 *
 * A refused transport stop is an attempt diagnostic, not a permanent veto: the
 * engine is still released later, and a retried stop that really completes is
 * the fact that decides. These cases therefore assert the two independent
 * receipts separately — native release and transport stop — plus the optional
 * endpoint evidence a tracked stream can offer.
 *
 * The tracked transport is a real `oros.io` duplex stream bound to a scripted
 * provider, so `endpointRetirementConfirmed` is the production value and not a
 * test double.
 */

package oros.tls

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.{CancellationSource, spawnScoped}
@When[test]
import oros.io.{AdmittedRequest, AttachedProvider, CapabilitySet, Completion, DirectReader, DirectResource,
    DirectStream, DirectWriter, EngineLimits, IOErrorKind, IOException, IOOptions, ProviderBinding, ProviderEngine,
    ProviderHost, ProviderStreamRetirement}
@When[test]
import oros.time.{Clock, ClockDomain, MonotonicInstant, SystemClock, WakeToken}
@When[test]
import std.sync.{AtomicInt64, SyncCounter}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

/* One provider whose close can be refused and later accept, with an optional
 * endpoint receipt; the same shape the HTTP pool fixtures use. */
@When[test]
private class RetiringBinding <: ProviderBinding & AttachedProvider {
    private var host: ?ProviderHost = None
    var closes = 0
    var refuseClose = true
    /* Refuse only the first attempt: the later retry that `releaseResources`
     * performs is the one that must be able to prove retirement. */
    var refuseOnlyOnce = false
    var reportReceipt = false
    /* Runs while the provider settles the terminal, before the endpoint receipt
     * is committed: the only point where "closed but not yet released" exists. */
    var observeSettlement: () -> Unit = { => () }

    public func attach(port: ProviderHost): AttachedProvider { host = Some(port); this }

    public func invoke(request: AdmittedRequest): Unit {
        match (request.request) {
            case Close =>
                closes++
                let refuse = refuseClose
                if (refuseOnlyOnce) { refuseClose = false }
                let completion = if (refuse) {
                    Completion.forIOFailure(IOErrorKind.Faulted.statusCode, 0, nativeStatus: 5)
                } else {
                    Completion(0)
                }
                host.getOrThrow().publish(request.admission, completion, true)
            case _ => throw IllegalStateException("expected terminal request only")
        }
    }

    public func shutdown(): Unit {
        observeSettlement()
        if (reportReceipt) {
            (host.getOrThrow() as ProviderStreamRetirement).getOrThrow().confirmStreamEndpointReleased()
        }
    }
}

/* A minimal engine: the handshake completes immediately and nothing else is
 * ever asked of it. */
@When[test]
private class ReceiptEngine <: TlsEngine & TlsPeerEvidenceReporting {
    let closes = AtomicInt64(0)
    let steps = AtomicInt64(0)
    let sampling = SyncCounter(1)
    let resume = SyncCounter(1)

    public func peerEvidence(): TlsPeerEvidence {
        sampling.dec()
        resume.waitUntilZero(timeout: 5 * Duration.second)
        if (isClosed()) { throw IllegalStateException("Engine released during evidence capture") }
        TlsPeerEvidence.Resumed
    }

    public func handshakeStep(): TlsHandshakeStep {
        steps.fetchAdd(1)
        TlsHandshakeStep.Complete
    }
    public func pendingCiphertext(): Int64 { 0 }
    public func drainCiphertext(destination: Array<Byte>): Int64 { 0 }
    public func feedCiphertext(source: ByteView): Int64 { source.size }
    public func readPlaintext(destination: Array<Byte>): TlsPlaintextRead { TlsPlaintextRead.WantRead }
    public func writePlaintext(source: ByteView): TlsPlaintextWrite { TlsPlaintextWrite.Consumed(source.size) }
    public func shutdownStep(): TlsShutdownStep { TlsShutdownStep.Complete }
    public func close(): Unit { closes.fetchAdd(1) }
    public func isClosed(): Bool { closes.load() > 0 }
}

@When[test]
private class ReceiptProvider <: TlsProvider & TlsRoutedServerProvider {
    private let manifestValue = TlsProviderManifest("receipt", "1", "fingerprint", "receipt", "0", 0x63fu64)
    let engine = ReceiptEngine()
    let serverRefusal = IllegalStateException("test server refuses native engine creation")
    var refuseServer = true
    var clientFactories = 0
    var serverFactories = 0
    var routedFactories = 0

    public func manifest(): TlsProviderManifest { manifestValue }
    public func capabilities(): TlsCapabilities {
        TlsCapabilities.fromManifest(manifestValue, systemTrustAvailable: true)
    }
    public func runtimeSnapshot(): TlsRuntimeSnapshot {
        TlsRuntimeSnapshot(manifestValue, "receipt", "receipt", false, "none", Array<String>(), Array<String>(),
            Array<String>())
    }
    public func createClientEngine(context: TlsClientContext, reference: TlsReferenceIdentity,
        serverName!: ?String, peerPort!: ?UInt16): TlsEngine { clientFactories++; engine }
    public func createServerEngine(context: TlsServerContext): TlsEngine {
        serverFactories++
        if (refuseServer) { throw serverRefusal }
        engine
    }
    public func createRoutedServerEngine(selector: TlsServerContextSelector): TlsEngine {
        routedFactories++
        engine
    }
    public func fillSecureRandom(output: Array<Byte>): Unit { () }
    public func close(): Unit { () }
}

/* A transport with no endpoint evidence at all. */
@When[test]
private class UntrackedResource <: DirectResource {
    private let time = ReceiptClock()
    let aborts = AtomicInt64(0)
    let stopped = SyncCounter(1)
    public prop clock: Clock { get() { time } }
    public func close(options!: IOOptions = IOOptions()): Unit { aborts.fetchAdd(1) }
    public func abort(): Unit {
        if (aborts.fetchAdd(1) == 0) { stopped.dec() }
    }
    public func isClosed(): Bool { aborts.load() > 0 }
}

@When[test]
private class UntrackedReader <: DirectReader {
    private let time = ReceiptClock()
    public prop clock: Clock { get() { time } }
    let reads = AtomicInt64(0)
    public func read(destination: Array<Byte>, options!: IOOptions): Int64 {
        reads.fetchAdd(1)
        0
    }
}

@When[test]
private class UntrackedWriter <: DirectWriter {
    private let time = ReceiptClock()
    public prop clock: Clock { get() { time } }
    let writes = AtomicInt64(0)
    public func write(source: ByteView, options!: IOOptions): Int64 {
        writes.fetchAdd(1)
        source.size
    }
}

/* Holds the verdict observed from inside settlement (closures cannot capture a
 * mutable local here). */
@When[test]
private class ObservedVerdict {
    var value: ?Bool = None
}

@When[test]
private class ReceiptClock <: Clock {
    private var current: MonotonicInstant = SystemClock().now()
    public func now(): MonotonicInstant { current }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        throw IllegalStateException("this clock installs no alarms")
    }
}

@When[test]
private func receiptContext(provider: TlsProvider): TlsClientContext {
    let trust = TlsTrustPolicy.customRoots(TlsCertificateChain([TlsCertificate(Array<Byte>(32, repeat: 7))]))
    TlsClientContext.builder(provider.capabilities()).trust(trust).build()
}

@When[test]
@Test
func abortWaitsForAdmittedPeerEvidenceAndRefusesNewQueries(): Unit {
    let provider = ReceiptProvider()
    let transport = UntrackedResource()
    let session = TlsSession.connect(provider, receiptContext(provider), TlsReferenceIdentity.dns("example.test"),
        UntrackedReader(), UntrackedWriter(), transport)
    let sampling = spawnScoped { session.peerEvidence() }
    try {
        provider.engine.sampling.waitUntilZero(timeout: 5 * Duration.second)
        let ending = spawnScoped { session.abort() }
        try {
            transport.stopped.waitUntilZero(timeout: 5 * Duration.second)
            @Expect(ending.tryAwait().isNone() && !provider.engine.isClosed())
            @Expect(@AssertThrows[TlsException](session.peerEvidence()).tlsCode, TlsErrorCode.Closed)
        } finally { provider.engine.resume.dec() }
        @Expect(match (sampling.await()) { case Some(TlsPeerEvidence.Resumed) => true; case _ => false })
        ending.await()
        @Expect(provider.engine.closes.load() == 1 && transport.aborts.load() == 1)
    } finally { session.abort() }
}

/* A transport whose first stop is refused and whose retry really stops it. */
@When[test]
private class FlakyResource <: DirectResource {
    private let time = ReceiptClock()
    let aborts = AtomicInt64(0)
    var failFirst = true

    public prop clock: Clock { get() { time } }

    public func close(options!: IOOptions = IOOptions()): Unit { () }

    public func abort(): Unit {
        aborts.fetchAdd(1)
        if (failFirst) {
            failFirst = false
            throw IOException(IOErrorKind.Faulted, 0, nativeStatus: 5)
        }
    }

    public func isClosed(): Bool { aborts.load() >= 2 }
}

@When[test]
@Test
func serverEngineRefusalKeepsTheAcceptedTransportUntilItsExactRetry(): Unit {
    let provider = ReceiptProvider()
    let identity = TlsLocalIdentity(TlsCertificateChain([TlsCertificate([0x30, 0x00])]),
        TlsPrivateKey.pkcs8([0x30, 0x02, 0x01, 0x00]))
    let context = TlsServerContext.builder(provider.capabilities()).identity(identity).build()
    let resource = FlakyResource()
    let receipt = TlsConnectRetirement()
    try {
        let failure = @AssertThrows[IllegalStateException](TlsSession.accept(provider, context,
            UntrackedReader(), UntrackedWriter(), resource, retirement: Some(receipt)))
        @Expect(refEq(failure, provider.serverRefusal))
        receipt.requireNativeRetirement()
        @Expect(!receipt.combinedRetirementConfirmed() && resource.aborts.load() == 1)
        let raw = @AssertThrows[IOException](receipt.requireCombinedRetirement())
        @Expect(raw.kind == IOErrorKind.Faulted && raw.transferred == 0 && raw.nativeStatus == 5)
        @Expect(receipt.retryCombinedRetirement() && resource.aborts.load() == 2)
        receipt.requireCombinedRetirement()
        let unrelated = UntrackedResource()
        let _ = @AssertThrows[IllegalStateException](TlsSession.accept(provider, context,
            UntrackedReader(), UntrackedWriter(), unrelated, retirement: Some(receipt)))
        @Expect(unrelated.aborts.load() == 1 && resource.aborts.load() == 2)
        receipt.requireCombinedRetirement()
    } finally { identity.privateKey.close() }
}

@When[test]
private func checkClaimedTlsFactory(role: Int64, allowed: Bool, identity: TlsLocalIdentity): Unit {
    let provider = ReceiptProvider()
    provider.refuseServer = false
    let contexts = TlsServerContext.builder(provider.capabilities()).identity(identity).build()
    let routes = TlsServerContextSelector([TlsServerNameRoute("example.test", contexts)])
    let resource = FlakyResource()
    resource.failFirst = !allowed
    let reader = UntrackedReader()
    let writer = UntrackedWriter()
    let refusal = IllegalStateException("generation revoked")
    let claims = AtomicInt64(0)
    let receipt = TlsConnectRetirement({ =>
        claims.fetchAdd(1)
        @Expect(provider.clientFactories == 0 && provider.serverFactories == 0 && provider.routedFactories == 0)
        if (!allowed) { throw refusal }
    })
    let acquire = { =>
        match (role) {
            case 0 => TlsSession.connect(provider, receiptContext(provider), TlsReferenceIdentity.dns("example.test"),
                reader, writer, resource, retirement: Some(receipt))
            case 1 => TlsSession.accept(provider, contexts, reader, writer, resource, retirement: Some(receipt))
            case _ => TlsSession.accept(provider, routes, reader, writer, resource, retirement: Some(receipt))
        }
    }
    if (allowed) {
        acquire().abort()
        @Expect(provider.clientFactories == (if (role == 0) { 1 } else { 0 }))
        @Expect(provider.serverFactories == (if (role == 1) { 1 } else { 0 }))
        @Expect(provider.routedFactories == (if (role == 2) { 1 } else { 0 }))
        @Expect(provider.engine.closes.load() == 1 && resource.aborts.load() == 1)
    } else {
        let failure = @AssertThrows[IllegalStateException](acquire())
        @Expect(refEq(failure, refusal))
        @Expect(provider.clientFactories == 0 && provider.serverFactories == 0 && provider.routedFactories == 0)
        receipt.requireNativeRetirement()
        @Expect(!receipt.combinedRetirementConfirmed() && resource.aborts.load() == 1)
        let cleanup = @AssertThrows[IOException](receipt.requireCombinedRetirement())
        @Expect(cleanup.kind == IOErrorKind.Faulted && cleanup.transferred == 0 && cleanup.nativeStatus == 5)
        @Expect(receipt.retryCombinedRetirement() && resource.aborts.load() == 2)
    }
    @Expect(claims.load() == 1)
    receipt.requireCombinedRetirement()
}

@When[test]
@Test
func everyRoleClaimsBeforeItsOwnFactoryAndRetainsTheOriginalRefusal(): Unit {
    let identity = TlsLocalIdentity(TlsCertificateChain([TlsCertificate([0x30, 0x00])]),
        TlsPrivateKey.pkcs8([0x30, 0x02, 0x01, 0x00]))
    try {
        for (role in 0..3) {
            checkClaimedTlsFactory(role, true, identity)
            checkClaimedTlsFactory(role, false, identity)
        }
    } finally { identity.privateKey.close() }
}

@When[test]
private func expectStoppedTlsClaim(reader: UntrackedReader, options: IOOptions, expected: ?IOErrorKind): Unit {
    let writer = UntrackedWriter()
    let provider = ReceiptProvider()
    let resource = UntrackedResource()
    let calls = AtomicInt64(0)
    let receipt = TlsConnectRetirement({ => calls.fetchAdd(1); () })
    let attempt = { wire: DirectResource =>
        TlsSession.connect(provider, receiptContext(provider), TlsReferenceIdentity.dns("example.test"),
            reader, writer, wire, options: options, retirement: Some(receipt))
    }
    receipt.requireCombinedRetirement()
    let _ = receipt.retryCombinedRetirement()
    @Expect(calls.load() == 0 && resource.aborts.load() == 0)
    if (let Some(kind) <- expected) {
        let failure = @AssertThrows[IOException](attempt(resource))
        @Expect(failure.kind == kind && failure.transferred == 0)
    } else {
        let _ = @AssertThrows[IllegalArgumentException](attempt(resource))
    }
    receipt.requireCombinedRetirement()
    let unrelated = UntrackedResource()
    let _ = @AssertThrows[IllegalStateException](attempt(unrelated))
    @Expect(calls.load() == 0 && provider.clientFactories == 0)
    @Expect(provider.engine.steps.load() == 0 && reader.reads.load() == 0 && writer.writes.load() == 0)
    @Expect(resource.aborts.load() == 1 && unrelated.aborts.load() == 1)
    receipt.requireCombinedRetirement()
}

@When[test]
@Test
func aStoppedClaimDoesNotTouchTheProviderOrReuseTheOriginalReceipt(): Unit {
    let reader = UntrackedReader()
    let now = reader.clock.now()
    let alien = MonotonicInstant(now.toMonoTime(), domain: ClockDomain())
    let cancelled = CancellationSource()
    cancelled.cancel()
    expectStoppedTlsClaim(reader, IOOptions(deadline: Some(alien)), None<IOErrorKind>)
    expectStoppedTlsClaim(reader, IOOptions(deadline: Some(now - Duration.second)), Some(IOErrorKind.TimedOut))
    expectStoppedTlsClaim(reader, IOOptions(token: cancelled.token), Some(IOErrorKind.Cancelled))
}

/* ---- a refused stop is a diagnostic, not a veto ---- */

@When[test]
@Test
func aRefusedStopDoesNotVetoALaterConfirmedRetirement(): Unit {
    let provider = ReceiptProvider()
    let resource = FlakyResource()
    let session = TlsSession.connect(provider, receiptContext(provider), TlsReferenceIdentity.dns("example.test"),
        UntrackedReader(), UntrackedWriter(), resource, ciphertextChunk: 64)
    /* The stop is refused, so the attempt failed. */
    try {
        session.abort()
        throw IllegalStateException("a refused stop reported success")
    } catch (_: IOException) {}
    if (session.transportStopFailure.isNone()) {
        throw IllegalStateException("the refused stop was not retained as a diagnostic")
    }
    /* The retried stop really completed and the engine was released, so both
     * receipts hold and the historical error must not veto them. */
    if (resource.aborts.load() < 2) { throw IllegalStateException("the stop was not retried") }
    if (!session.transportRetirementConfirmed() || !session.nativeRetirementConfirmed()) {
        throw IllegalStateException("a successful retry did not retire both halves")
    }
    if (!session.physicalRetirementConfirmed()) {
        throw IllegalStateException("a historical stop error still vetoed a confirmed retirement")
    }
    /* The diagnostic stays observable; it is just no longer a receipt input. */
    if (session.transportStopFailure.isNone()) {
        throw IllegalStateException("the earlier diagnostic was discarded")
    }
    if (provider.engine.closes.load() != 1) {
        throw IllegalStateException("the native engine was not released exactly once")
    }
}

/* ---- endpoint evidence is independent of the stop returning ---- */

@When[test]
@Test
func endpointEvidenceIsAControlledVerdictNotAStopReturn(): Unit {
    spawnScoped {
        let engine = ProviderEngine(EngineLimits(4096, 2, 1), ReceiptClock())
        try {
            let binding = RetiringBinding()
            binding.refuseClose = false
            let stream = engine.bindStream(binding, CapabilitySet(CapabilitySet.StreamDuplexOperations, 4096, 4096))
                .direct
            let provider = ReceiptProvider()
            let observed = ObservedVerdict()
            binding.observeSettlement = { => observed.value = Some(stream.endpointRetirementConfirmed()) }
            let session = TlsSession.connect(provider, receiptContext(provider),
                TlsReferenceIdentity.dns("example.test"), stream.reader.getOrThrow(),
                stream.writer.getOrThrow(), stream, ciphertextChunk: 64)
            session.abort()
            /* Inside settlement the stream is closed but its endpoint is not yet
             * released: the receipt is `false` there, not merely absent. */
            if (observed.value != Some(false)) {
                throw IllegalStateException("settlement did not observe an unreleased endpoint")
            }
            /* Afterwards the engine committed the release, so the verdict is a
             * real `true` and the session can attest the physical retirement. */
            if (session.transportEndpointRetirement() != Some(true)) {
                throw IllegalStateException("the settled endpoint did not report true")
            }
            if (!session.transportRetirementConfirmed() || !session.nativeRetirementConfirmed()) {
                throw IllegalStateException("a successful stop and release were not reported")
            }
            if (!session.physicalRetirementConfirmed()) {
                throw IllegalStateException("a settled tracked endpoint was not a physical retirement")
            }
        } finally { engine.shutdown() }
    }.await()
}

/* ---- a refused stop during engine acquisition is in the receipt ---- */

@When[test]
private class RefusingProvider <: TlsProvider {
    private let manifestValue = TlsProviderManifest("refusing", "1", "fingerprint", "refusing", "0", 0x63fu64)

    public func manifest(): TlsProviderManifest { manifestValue }
    public func capabilities(): TlsCapabilities {
        TlsCapabilities.fromManifest(manifestValue, systemTrustAvailable: true)
    }
    public func runtimeSnapshot(): TlsRuntimeSnapshot {
        TlsRuntimeSnapshot(manifestValue, "refusing", "refusing", false, "none", Array<String>(), Array<String>(),
            Array<String>())
    }
    public func createClientEngine(context: TlsClientContext, reference: TlsReferenceIdentity,
        serverName!: ?String, peerPort!: ?UInt16): TlsEngine {
        throw TlsException(TlsErrorCode.ProviderFailure, "this provider refuses to create an engine")
    }
    public func createServerEngine(context: TlsServerContext): TlsEngine {
        throw IllegalStateException("this fixture never accepts")
    }
    public func fillSecureRandom(output: Array<Byte>): Unit { () }
    public func close(): Unit { () }
}

@When[test]
@Test
func aRefusedStopDuringEngineFailureIsNotReportedAsRetired(): Unit {
    let provider = RefusingProvider()
    let resource = FlakyResource()
    let receipt = TlsConnectRetirement()
    /* Engine creation fails, and the transport stop that follows is refused too:
     * the original provider failure is the caller's, but the receipt must not
     * claim the attempt retired cleanly. */
    let primary = try {
        let _ = TlsSession.connect(provider, receiptContext(provider), TlsReferenceIdentity.dns("example.test"),
            UntrackedReader(), UntrackedWriter(), resource, ciphertextChunk: 64, retirement: Some(receipt))
        throw IllegalStateException("a refusing provider produced a session")
    } catch (error: TlsException) { error }
    if (primary.tlsCode != TlsErrorCode.ProviderFailure) {
        throw IllegalStateException("the provider failure identity was replaced")
    }
    if (resource.aborts.load() != 1) { throw IllegalStateException("the transport was never stopped") }
    receipt.requireNativeRetirement()
    let refused = try {
        receipt.requireCombinedRetirement()
        false
    } catch (_: IOException) { true }
    if (!refused) { throw IllegalStateException("a refused transport stop read as retirement") }
    if (!receipt.retryCombinedRetirement() || !receipt.combinedRetirementConfirmed() || resource.aborts.load() != 2) {
        throw IllegalStateException("the combined receipt did not resolve on the original resource")
    }
    receipt.requireNativeRetirement()
    receipt.requireCombinedRetirement()
}

/* ---- native release and transport stop stay distinct facts ---- */

@When[test]
@Test
func nativeReleaseIsPublishedWhileTheTransportRemainsHeld(): Unit {
    spawnScoped {
        let engine = ProviderEngine(EngineLimits(4096, 2, 1), ReceiptClock())
        try {
            /* The provider faults the close and never confirms the endpoint, so
             * the abort call returns while nothing physically retired. */
            let binding = RetiringBinding()
            binding.refuseClose = true
            binding.reportReceipt = false
            let stream = engine.bindStream(binding, CapabilitySet(CapabilitySet.StreamDuplexOperations, 4096, 4096))
                .direct
            let provider = ReceiptProvider()
            let receipt = TlsConnectRetirement()
            let session = try {
                TlsSession.connect(provider, receiptContext(provider),
                    TlsReferenceIdentity.dns("example.test"), stream.reader.getOrThrow(),
                    stream.writer.getOrThrow(), stream, ciphertextChunk: 64, retirement: Some(receipt))
            } catch (_: Exception) {
                throw IllegalStateException("the scripted session could not start")
            }
            try { session.abort() } catch (_: IOException) {}
            /* Native release is a fact; the transport is not. */
            if (!session.nativeRetirementConfirmed() || !receipt.nativeRetirementConfirmed()) {
                throw IllegalStateException("a completed engine release was denied")
            }
            /* The stop call returned, but the tracked endpoint did not retire:
             * three separate facts, and only the endpoint one is negative. */
            if (session.transportEndpointRetirement() != Some(false)) {
                throw IllegalStateException("endpoint=${session.transportEndpointRetirement()}")
            }
            if (session.physicalRetirementConfirmed() || receipt.transportRetirementConfirmed()) {
                throw IllegalStateException("an unconfirmed endpoint counted as retirement")
            }
            try {
                receipt.requireNativeRetirement()
                throw IllegalStateException("a held transport satisfied the combined proof")
            } catch (_: Exception) {}
            /* Publishing the transport half must not erase the native fact. */
            if (!receipt.nativeRetirementConfirmed()) {
                throw IllegalStateException("the transport half erased the native fact")
            }
        } finally { engine.shutdown() }
    }.await()
}

/* ---- an `Error` keeps its identity through the combined proof ---- */

@When[test]
private class FilteringResource <: DirectResource {
    private let time = ReceiptClock()
    let aborts = AtomicInt64(0)
    public prop clock: Clock { get() { time } }
    public func close(options!: IOOptions = IOOptions()): Unit { () }
    public func abort(): Unit { aborts.fetchAdd(1) }
    public func isClosed(): Bool { aborts.load() > 0 }
}

@When[test]
private class PanickingReceiptEngine <: TlsEngine {
    private let panic: Error
    init(panic: Error) { this.panic = panic }
    public func handshakeStep(): TlsHandshakeStep { TlsHandshakeStep.Complete }
    public func pendingCiphertext(): Int64 { 0 }
    public func drainCiphertext(destination: Array<Byte>): Int64 { 0 }
    public func feedCiphertext(source: ByteView): Int64 { source.size }
    public func readPlaintext(destination: Array<Byte>): TlsPlaintextRead { TlsPlaintextRead.WantRead }
    public func writePlaintext(source: ByteView): TlsPlaintextWrite { TlsPlaintextWrite.Consumed(source.size) }
    public func shutdownStep(): TlsShutdownStep { TlsShutdownStep.Complete }
    public func close(): Unit { throw panic }
    public func isClosed(): Bool { false }
}

@When[test]
private class PanickingReceiptProvider <: TlsProvider {
    private let manifestValue = TlsProviderManifest("panicking", "1", "fingerprint", "panicking", "0", 0x63fu64)
    private let engine: TlsEngine
    init(engine: TlsEngine) { this.engine = engine }
    public func manifest(): TlsProviderManifest { manifestValue }
    public func capabilities(): TlsCapabilities {
        TlsCapabilities.fromManifest(manifestValue, systemTrustAvailable: true)
    }
    public func runtimeSnapshot(): TlsRuntimeSnapshot {
        TlsRuntimeSnapshot(manifestValue, "panicking", "panicking", false, "none", Array<String>(), Array<String>(),
            Array<String>())
    }
    public func createClientEngine(context: TlsClientContext, reference: TlsReferenceIdentity,
        serverName!: ?String, peerPort!: ?UInt16): TlsEngine { engine }
    public func createServerEngine(context: TlsServerContext): TlsEngine {
        throw IllegalStateException("this fixture never accepts")
    }
    public func fillSecureRandom(output: Array<Byte>): Unit { () }
    public func close(): Unit { () }
}

@When[test]
@Test
func aPanickingEngineReleaseKeepsItsIdentityInTheCombinedProof(): Unit {
    let panic = cleanupPanicForTest()
    let provider = PanickingReceiptProvider(PanickingReceiptEngine(panic))
    let resource = FilteringResource()
    let receipt = TlsConnectRetirement()
    let session = TlsSession.connect(provider, receiptContext(provider), TlsReferenceIdentity.dns("example.test"),
        UntrackedReader(), UntrackedWriter(), resource, ciphertextChunk: 64, retirement: Some(receipt))
    try { session.abort() } catch (_: Error) {}
    if (receipt.nativeRetirementConfirmed()) {
        throw IllegalStateException("a panicking release read as a clean native retirement")
    }
    try {
        receipt.requireNativeRetirement()
        throw IllegalStateException("a panicking release satisfied the combined proof")
    } catch (error: OutOfMemoryError) {
        if (!refEq(error, panic)) { throw IllegalStateException("the Error identity was replaced") }
    }
    /* The transport half is independent: the stop really happened. */
    if (!receipt.transportRetirementConfirmed()) {
        throw IllegalStateException("a completed stop was denied by the native half")
    }
}

@When[test]
private func cleanupPanicForTest(): OutOfMemoryError {
    try {
        let impossible = Array<Byte>(Int64.Max, repeat: 0).size
        throw IllegalStateException("expected an allocation Error, allocated ${impossible} bytes")
    } catch (error: OutOfMemoryError) { error }
}

/* ---- a tracked endpoint that never retired is a real negative verdict ---- */

@When[test]
@Test
func aTrackedStreamThatAbortedWithoutEndpointRetirementIsHeld(): Unit {
    spawnScoped {
        let engine = ProviderEngine(EngineLimits(4096, 2, 1), ReceiptClock())
        try {
            /* The provider faults the close and never confirms the endpoint:
             * the abort call returns, but nothing physically retired. */
            let binding = RetiringBinding()
            binding.refuseClose = true
            binding.reportReceipt = false
            let stream = engine.bindStream(binding, CapabilitySet(CapabilitySet.StreamDuplexOperations, 4096, 4096))
                .direct
            let provider = ReceiptProvider()
            let receipt = TlsConnectRetirement()
            let session = try {
                TlsSession.connect(provider, receiptContext(provider),
                    TlsReferenceIdentity.dns("example.test"), stream.reader.getOrThrow(),
                    stream.writer.getOrThrow(), stream, ciphertextChunk: 64, retirement: Some(receipt))
            } catch (_: Exception) {
                throw IllegalStateException("the scripted session could not start")
            }
            try { session.abort() } catch (_: IOException) {}
            /* The engine really was released; the endpoint verdict is a real
             * `false`, not an absent one. */
            if (!session.nativeRetirementConfirmed()) {
                throw IllegalStateException("a completed engine release was denied")
            }
            if (session.transportEndpointRetirement() != Some(false)) {
                throw IllegalStateException("unreleased endpoint=${session.transportEndpointRetirement()}")
            }
            if (!session.transportRetirementConfirmed() || session.physicalRetirementConfirmed()) {
                throw IllegalStateException("a no-op endpoint counted as a physical retirement")
            }
            try {
                receipt.requireNativeRetirement()
                throw IllegalStateException("an unconfirmed tracked endpoint satisfied the proof")
            } catch (_: Exception) {}
            if (receipt.transportRetirementConfirmed()) {
                throw IllegalStateException("the receipt accepted an unconfirmed endpoint")
            }
        } finally { engine.shutdown() }
    }.await()
}

/* ---- a generic transport has no endpoint evidence, and says so ---- */

@When[test]
@Test
func aGenericTransportReportsNoEndpointEvidenceRatherThanFalse(): Unit {
    let provider = ReceiptProvider()
    let resource = UntrackedResource()
    let session = TlsSession.connect(provider, receiptContext(provider), TlsReferenceIdentity.dns("example.test"),
        UntrackedReader(), UntrackedWriter(), resource, ciphertextChunk: 64)
    session.abort()
    if (!session.transportRetirementConfirmed() || !session.nativeRetirementConfirmed()) {
        throw IllegalStateException("a generic transport stop was not reported")
    }
    if (session.transportEndpointRetirement().isSome()) {
        throw IllegalStateException("a generic transport invented endpoint evidence")
    }
    /* No tracked endpoint exists, so the observed stop plus the native release
     * is the whole receipt. */
    if (!session.physicalRetirementConfirmed()) {
        throw IllegalStateException("a generic transport could never confirm retirement")
    }
    if (resource.aborts.load() != 1) {
        throw IllegalStateException("the generic transport was stopped more than once")
    }
}
